"""Targeted tests for Phase 7B.6 and 7B.6.1 global Redis HTTP 429 cooldown and Retry-After handling."""
import asyncio
import json
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from email.utils import format_datetime
from pathlib import Path
from unittest.mock import AsyncMock, MagicMock, patch

import httpx
import pytest
from fastapi.testclient import TestClient
from redis.exceptions import RedisError

from app.core.config import settings
from app.db.client import db_client
from app.main import app
from app.services.weather.grid import NAVI_MUMBAI_CELLS
from app.services.weather.open_meteo import (
    DEFAULT_RATE_LIMIT_COOLDOWN_SECONDS,
    GLOBAL_DAILY_QUOTA_KEY,
    GLOBAL_RATE_LIMIT_KEY,
    OpenMeteoProvider,
    calculate_daily_quota_cooldown_seconds,
    open_meteo_provider,
    parse_retry_after_seconds,
    register_429_cooldown,
)
from app.services.weather.redis_client import (
    DAILY_QUOTA_COOLDOWN_KEY,
    RATE_LIMIT_COOLDOWN_KEY,
    _SET_RATE_LIMIT_COOLDOWN_LUA,
    WeatherRedisClient,
    weather_redis_client,
)
from app.services.weather.scheduler import WeatherScheduler

FIXTURES_DIR = Path(__file__).parent / "fixtures" / "open_meteo"


def _read_fixture_bytes(filename: str) -> bytes:
    return (FIXTURES_DIR / filename).read_bytes()


class _FakeRedisStore:
    """Minimal in-memory Redis mock supporting GET/SET/EVAL with TTL tracking."""

    def __init__(self) -> None:
        self.data: dict[str, str] = {}
        self.ttls: dict[str, int | None] = {}

    async def get(self, key: str):
        return self.data.get(key)

    async def set(self, key: str, value: str, ex=None, nx=False, px=None):
        if nx and key in self.data:
            return None
        self.data[key] = value
        self.ttls[key] = ex
        return True

    async def eval(self, script: str, numkeys: int, *args):
        if script == _SET_RATE_LIMIT_COOLDOWN_LUA:
            key, payload, new_ttl = args[0], args[1], int(args[2])
            if key not in self.data:
                current_ttl = -2
            elif self.ttls.get(key) is None:
                current_ttl = -1
            else:
                current_ttl = int(self.ttls[key])
            if current_ttl == -1 or current_ttl >= new_ttl:
                return 0
            self.data[key] = payload
            self.ttls[key] = new_ttl
            return 1
        return 1

    async def ping(self):
        return True


class _FakeDbConn:
    def __init__(self) -> None:
        self.rows: dict[tuple[str, datetime, str], tuple] = {}

    async def execute(self, query: str, *args):
        key = (args[0], args[1], args[5])
        if key in self.rows:
            return "INSERT 0 0"
        self.rows[key] = args
        return "INSERT 0 1"


def _patch_db(conn: _FakeDbConn):
    @asynccontextmanager
    async def fake_acquire():
        yield conn

    return patch.object(db_client, "acquire", side_effect=fake_acquire)


@pytest.fixture(autouse=True)
def clean_state():
    open_meteo_provider.cache.clear()
    yield
    open_meteo_provider.cache.clear()


# --- Retry-After parsing ---

def test_parse_retry_after_integer() -> None:
    now = datetime(2026, 12, 30, 12, 0, 0, tzinfo=timezone.utc)
    assert parse_retry_after_seconds("120", now=now) == 120.0
    assert parse_retry_after_seconds(" 3600 ", now=now) == 3600.0


def test_parse_retry_after_http_date() -> None:
    now = datetime(2026, 12, 30, 12, 0, 0, tzinfo=timezone.utc)
    future = now + timedelta(seconds=185)
    header = format_datetime(future, usegmt=True)
    assert parse_retry_after_seconds(header, now=now) == 185.0


def test_parse_retry_after_missing_or_invalid_fallback() -> None:
    now = datetime(2026, 12, 30, 12, 0, 0, tzinfo=timezone.utc)
    past = format_datetime(now - timedelta(seconds=30), usegmt=True)
    for bad in (None, "", "   ", "0", "-10", "not-a-date", past):
        assert parse_retry_after_seconds(bad, now=now) == DEFAULT_RATE_LIMIT_COOLDOWN_SECONDS


@pytest.mark.anyio
async def test_extreme_retry_after_values_do_not_overflow() -> None:
    store = _FakeRedisStore()
    client_redis = WeatherRedisClient()
    client_redis._client = store
    client_redis._is_available = True

    # 9999999999 seconds (~317 years) would overflow timedelta only in extreme cases,
    # and values past datetime.max MUST NOT crash.
    now = datetime(2026, 12, 30, 12, 0, 0, tzinfo=timezone.utc)
    assert parse_retry_after_seconds("9999999999", now=now) == 9999999999.0
    far_future = format_datetime(datetime(9999, 12, 31, 23, 59, 59, tzinfo=timezone.utc), usegmt=True)
    assert parse_retry_after_seconds(far_future, now=now) > 0

    ok_1 = await client_redis.set_rate_limit_cooldown(9_999_999_999, "Extreme integer")
    assert ok_1 is True
    assert store.ttls[RATE_LIMIT_COOLDOWN_KEY] == 9_999_999_999

    # Beyond datetime.max and Redis max EX -> stored safely without TTL rather than crashing or shortening
    huge = 9_999_999_999_999_999
    ok_2 = await client_redis.set_rate_limit_cooldown(huge, "Beyond max")
    assert ok_2 is True
    assert RATE_LIMIT_COOLDOWN_KEY in store.data
    assert store.ttls[RATE_LIMIT_COOLDOWN_KEY] is None
    payload = json.loads(store.data[RATE_LIMIT_COOLDOWN_KEY])
    assert payload["reason"] == "Beyond max"
    assert datetime.fromisoformat(payload["expires_at"]).tzinfo is not None


# --- Redis cooldown storage ---

@pytest.mark.anyio
async def test_generic_429_creates_shared_redis_cooldown_with_expiry_and_ttl() -> None:
    store = _FakeRedisStore()
    scheduler = WeatherScheduler()

    def handler_429(request: httpx.Request) -> httpx.Response:
        return httpx.Response(
            429,
            content=b"Too Many Requests",
            headers={"Retry-After": "180"},
            request=request,
        )

    transport = httpx.MockTransport(handler_429)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(weather_redis_client, "_client", store), \
             patch.object(weather_redis_client, "_is_available", True):
            res = await scheduler.refresh_cell(NAVI_MUMBAI_CELLS["vashi"], client=client)
            assert res is None

    assert RATE_LIMIT_COOLDOWN_KEY in store.data
    assert DAILY_QUOTA_COOLDOWN_KEY not in store.data
    assert store.ttls[RATE_LIMIT_COOLDOWN_KEY] == 180
    payload = json.loads(store.data[RATE_LIMIT_COOLDOWN_KEY])
    assert "HTTP 429" in payload["reason"]
    assert datetime.fromisoformat(payload["expires_at"]).tzinfo is not None


@pytest.mark.anyio
async def test_shorter_cooldown_never_overwrites_longer_active_cooldown() -> None:
    store = _FakeRedisStore()
    client_redis = WeatherRedisClient()
    client_redis._client = store
    client_redis._is_available = True

    assert await client_redis.set_rate_limit_cooldown(300, "Long limit") is True
    assert store.ttls[RATE_LIMIT_COOLDOWN_KEY] == 300

    # Concurrent shorter 429 must NOT shorten existing 300s cooldown
    assert await client_redis.set_rate_limit_cooldown(30, "Short limit") is True
    assert store.ttls[RATE_LIMIT_COOLDOWN_KEY] == 300
    assert await client_redis.get_rate_limit_cooldown() == "Long limit"

    # Longer 429 DOES extend cooldown
    assert await client_redis.set_rate_limit_cooldown(600, "Longer limit") is True
    assert store.ttls[RATE_LIMIT_COOLDOWN_KEY] == 600
    assert await client_redis.get_rate_limit_cooldown() == "Longer limit"


@pytest.mark.anyio
async def test_daily_quota_429_uses_existing_key_and_precedence() -> None:
    client_redis = WeatherRedisClient()
    store = _FakeRedisStore()
    client_redis._client = store
    client_redis._is_available = True

    now = datetime(2026, 12, 30, 15, 0, 0, tzinfo=timezone.utc)
    expected_daily = calculate_daily_quota_cooldown_seconds(now)
    assert expected_daily == 9 * 3600

    await client_redis.set_daily_quota_cooldown(expected_daily, "Daily quota active")
    with patch.object(weather_redis_client, "_client", store), \
         patch.object(weather_redis_client, "_is_available", True):
        await register_429_cooldown(
            cache=open_meteo_provider.cache,
            cache_key="vashi:24",
            response=httpx.Response(429, headers={"Retry-After": "45"}),
            raw_text="Too Many Requests",
            now_utc=now,
            safe_err="Generic 429",
        )

    assert DAILY_QUOTA_COOLDOWN_KEY in store.data
    assert store.data[DAILY_QUOTA_COOLDOWN_KEY] == "Daily quota active"
    assert store.ttls[DAILY_QUOTA_COOLDOWN_KEY] == 9 * 3600
    assert RATE_LIMIT_COOLDOWN_KEY in store.data
    assert await client_redis.get_global_cooldown() == "Daily quota active"


@pytest.mark.anyio
async def test_redis_errors_and_malformed_cooldown_json_handled_safely() -> None:
    client_redis = WeatherRedisClient()
    failing = AsyncMock()
    failing.eval = AsyncMock(side_effect=RedisError("boom"))
    failing.get = AsyncMock(side_effect=RedisError("boom"))
    client_redis._client = failing
    client_redis._is_available = True

    assert await client_redis.set_rate_limit_cooldown(60, "rate limit") is False
    assert await client_redis.get_rate_limit_cooldown() is None

    # Malformed JSON still fails closed as active cooldown string
    store = _FakeRedisStore()
    store.data[RATE_LIMIT_COOLDOWN_KEY] = "{not-valid-json"
    client_redis._client = store
    assert await client_redis.get_rate_limit_cooldown() == "{not-valid-json"


# --- Provider & cross-worker tests ---

@pytest.mark.anyio
async def test_provider_generic_429_respects_shared_redis_cooldown_across_workers() -> None:
    store = _FakeRedisStore()
    provider_worker_a = OpenMeteoProvider(failure_cooldown_seconds=60)
    provider_worker_b = OpenMeteoProvider(failure_cooldown_seconds=60)
    call_count = 0

    def handler_429(request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        return httpx.Response(
            429,
            content=b"Rate limited",
            headers={"Retry-After": "90"},
            request=request,
        )

    transport = httpx.MockTransport(handler_429)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(weather_redis_client, "_client", store), \
             patch.object(weather_redis_client, "_is_available", True):
            r1 = await provider_worker_a.fetch_rainfall(19.0771, 72.9986, client=client)
            assert r1.provider.status == "unavailable"
            assert call_count == 1
            assert store.ttls[RATE_LIMIT_COOLDOWN_KEY] == 90

            # Separate worker with clean in-memory cache sees shared Redis cooldown
            r2 = await provider_worker_b.fetch_rainfall(18.9894, 73.1175, client=client)
            assert r2.provider.status == "unavailable"
            assert call_count == 1


@pytest.mark.anyio
async def test_provider_concurrent_different_coords_recheck_global_cooldown_under_lock() -> None:
    provider = OpenMeteoProvider(failure_cooldown_seconds=60)
    call_count = 0

    async def slow_429(request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        await asyncio.sleep(0.02)
        return httpx.Response(
            429,
            content=b"Too Many Requests",
            headers={"Retry-After": "120"},
            request=request,
        )

    transport = httpx.MockTransport(slow_429)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(weather_redis_client, "_is_available", False), \
             patch.object(weather_redis_client, "_client", None):
            results = await asyncio.gather(
                provider.fetch_rainfall(19.0771, 72.9986, client=client),
                provider.fetch_rainfall(18.9894, 73.1175, client=client),
                provider.fetch_rainfall(19.0330, 73.0297, client=client),
            )
            assert call_count == 1
            assert all(r.provider.status == "unavailable" for r in results)


@pytest.mark.anyio
async def test_provider_redis_unavailable_respects_global_in_memory_cooldown() -> None:
    provider = OpenMeteoProvider(failure_cooldown_seconds=60)
    call_count = 0

    def handler_429(request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        return httpx.Response(429, content=b"Too Many Requests", request=request)

    transport = httpx.MockTransport(handler_429)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(weather_redis_client, "_is_available", False), \
             patch.object(weather_redis_client, "_client", None):
            r1 = await provider.fetch_rainfall(19.0771, 72.9986, client=client)
            assert r1.provider.status == "unavailable"
            assert call_count == 1

            # Different coordinate blocked by global in-memory cooldown
            r2 = await provider.fetch_rainfall(18.9894, 73.1175, client=client)
            assert r2.provider.status == "unavailable"
            assert call_count == 1


def test_deterministic_global_in_memory_cooldown_expiry() -> None:
    t0 = datetime(2026, 12, 30, 12, 0, 0, tzinfo=timezone.utc)
    open_meteo_provider.cache.set_global_failure(
        GLOBAL_RATE_LIMIT_KEY, "HTTP 429", failed_at=t0, cooldown_seconds=120.0
    )
    assert open_meteo_provider.cache.get_global_failure(now=t0 + timedelta(seconds=60)) is not None
    assert open_meteo_provider.cache.get_global_failure(now=t0 + timedelta(seconds=120)) is not None
    assert open_meteo_provider.cache.get_global_failure(now=t0 + timedelta(seconds=121)) is None


# --- Scheduler behavior ---

@pytest.mark.anyio
async def test_scheduler_stops_cycle_after_429_and_skips_next_cycle() -> None:
    store = _FakeRedisStore()
    scheduler = WeatherScheduler()
    call_count = 0

    def handler_429(request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        return httpx.Response(
            429,
            content=b"Too Many Requests",
            headers={"Retry-After": "120"},
            request=request,
        )

    transport = httpx.MockTransport(handler_429)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(weather_redis_client, "_client", store), \
             patch.object(weather_redis_client, "_is_available", True):
            c1 = await scheduler.refresh_all_cells(client=client)
            assert c1 == 0
            assert call_count == 1
            assert store.ttls[RATE_LIMIT_COOLDOWN_KEY] == 120

            c2 = await scheduler.refresh_all_cells(client=client)
            assert c2 == 0
            assert call_count == 1


@pytest.mark.anyio
async def test_scheduler_daily_quota_after_200_chars_classified_and_stops_cycle() -> None:
    store = _FakeRedisStore()
    scheduler = WeatherScheduler()
    call_count = 0
    long_daily_body = (" " * 250) + "Daily API request limit exceeded"

    def handler_daily(request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        return httpx.Response(429, content=long_daily_body.encode(), request=request)

    transport = httpx.MockTransport(handler_daily)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(weather_redis_client, "_client", store), \
             patch.object(weather_redis_client, "_is_available", True):
            assert await scheduler.refresh_all_cells(client=client) == 0
            assert call_count == 1
            assert DAILY_QUOTA_COOLDOWN_KEY in store.data
            assert RATE_LIMIT_COOLDOWN_KEY not in store.data


@pytest.mark.anyio
async def test_scheduler_concurrent_cycles_do_not_clobber_rate_limit_state() -> None:
    scheduler = WeatherScheduler()
    vashi = NAVI_MUMBAI_CELLS["vashi"]
    nerul = NAVI_MUMBAI_CELLS["nerul"]

    async def fake_refresh(cell, client=None, forecast_hours=24):
        if cell.cell_id == "vashi":
            await asyncio.sleep(0.01)
            return None, True
        return None, False

    with patch.object(weather_redis_client, "_is_available", False), \
         patch.object(weather_redis_client, "_client", None), \
         patch.object(scheduler, "_refresh_cell_with_status", side_effect=fake_refresh) as mock_refresh:
        await asyncio.gather(
            scheduler._refresh_all_cells_unlocked(cells=[vashi, nerul]),
            scheduler._refresh_all_cells_unlocked(cells=[nerul, vashi]),
        )
        # First cycle stops after vashi (1 call); second cycle calls nerul then vashi (2 calls).
        called_ids = [call.args[0].cell_id for call in mock_refresh.call_args_list]
        assert called_ids.count("vashi") == 2
        assert called_ids.count("nerul") == 1


@pytest.mark.anyio
async def test_scheduler_resumes_after_cooldown_expiration_and_archives_fresh_data() -> None:
    raw_bytes = _read_fixture_bytes("forecast_success.json")
    store = _FakeRedisStore()
    fake_conn = _FakeDbConn()
    scheduler = WeatherScheduler()
    call_count = 0
    return_429 = True

    def handler(request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        if return_429:
            return httpx.Response(
                429,
                content=b"Too Many Requests",
                headers={"Retry-After": "30"},
                request=request,
            )
        return httpx.Response(200, content=raw_bytes, request=request)

    transport = httpx.MockTransport(handler)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(weather_redis_client, "_client", store), \
             patch.object(weather_redis_client, "_is_available", True), \
             patch.object(db_client, "_is_available", True), \
             patch.object(db_client, "_pool", MagicMock()), \
             _patch_db(fake_conn):
            assert await scheduler.refresh_all_cells(client=client) == 0
            assert call_count == 1
            assert len(fake_conn.rows) == 0

            # Simulate cooldown expiry in Redis and local cache clock
            store.data.pop(RATE_LIMIT_COOLDOWN_KEY, None)
            entry = open_meteo_provider.cache._global_failures[GLOBAL_RATE_LIMIT_KEY]
            entry.failed_at = entry.failed_at - timedelta(seconds=60)
            return_429 = False

            assert await scheduler.refresh_all_cells(client=client) == 5
            assert call_count == 6
            assert len(fake_conn.rows) == 5


@pytest.mark.anyio
async def test_redis_unavailable_fallback_stops_cycle_and_skips_next() -> None:
    scheduler = WeatherScheduler()
    fake_conn = _FakeDbConn()
    call_count = 0

    def handler_429(request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        return httpx.Response(429, content=b"Too Many Requests", request=request)

    transport = httpx.MockTransport(handler_429)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(settings, "REDIS_URL", None), \
             patch.object(weather_redis_client, "_is_available", False), \
             patch.object(weather_redis_client, "_client", None), \
             patch.object(db_client, "_is_available", True), \
             patch.object(db_client, "_pool", MagicMock()), \
             _patch_db(fake_conn):
            c1 = await scheduler.refresh_all_cells(client=client)
            assert c1 == 0
            assert call_count == 1
            assert GLOBAL_RATE_LIMIT_KEY in open_meteo_provider.cache._global_failures
            assert GLOBAL_DAILY_QUOTA_KEY not in open_meteo_provider.cache._global_failures

            c2 = await scheduler.refresh_all_cells(client=client)
            assert c2 == 0
            assert call_count == 1
            assert len(fake_conn.rows) == 0


def test_public_rainfall_api_during_active_generic_cooldown() -> None:
    store = _FakeRedisStore()
    store.data[RATE_LIMIT_COOLDOWN_KEY] = json.dumps(
        {"reason": "Upstream forecast request failed: HTTP 429", "expires_at": "2099-01-01T00:00:00+00:00"}
    )
    store.ttls[RATE_LIMIT_COOLDOWN_KEY] = 120

    with patch.object(weather_redis_client, "_client", store), \
         patch.object(weather_redis_client, "_is_available", True), \
         patch.object(httpx.AsyncClient, "get", new_callable=AsyncMock) as mock_get:
        client = TestClient(app)
        resp = client.get("/api/v1/rainfall?latitude=19.0771&longitude=72.9986&forecast_hours=24")
        assert resp.status_code == 200
        body = resp.json()
        assert body["provider"]["status"] == "unavailable"
        assert "HTTP 429" in body["provider"]["error_message"]
        mock_get.assert_not_called()
