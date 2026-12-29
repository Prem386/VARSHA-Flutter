"""Focused unit tests for weather_observations persistence and scheduler fallback."""
import asyncio
import json
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import AsyncMock, MagicMock, patch

import asyncpg
import httpx
import pytest

from app.core.config import settings
from app.db.client import db_client
from app.services.weather.grid import NAVI_MUMBAI_CELLS
from app.services.weather.open_meteo import open_meteo_provider, parse_open_meteo_response
from app.services.weather.redis_client import weather_redis_client
from app.services.weather.scheduler import (
    WEATHER_FORECAST_SOURCE,
    WeatherScheduler,
    extract_weather_observation,
    persist_weather_snapshot,
)

FIXTURES_DIR = Path(__file__).parent / "fixtures" / "open_meteo"


def _read_fixture(filename: str) -> dict:
    return json.loads((FIXTURES_DIR / filename).read_text(encoding="utf-8"))


def _read_fixture_bytes(filename: str) -> bytes:
    return (FIXTURES_DIR / filename).read_bytes()


class _FakeDbConn:
    """In-memory fake asyncpg connection enforcing UNIQUE(cell_id, observed_at, source)."""

    def __init__(self, fail_exc: Exception | None = None, latest_rows: list | None = None) -> None:
        self.rows: dict[tuple[str, datetime, str], tuple] = {}
        self.executed_queries: list[tuple[str, tuple]] = []
        self._fail_exc = fail_exc
        self._latest_rows = latest_rows or []

    async def execute(self, query: str, *args):
        self.executed_queries.append((query, args))
        if self._fail_exc is not None:
            raise self._fail_exc
        key = (args[0], args[1], args[5])
        if key in self.rows:
            return "INSERT 0 0"
        self.rows[key] = args
        return "INSERT 0 1"

    async def fetch(self, query: str, *args):
        if self._fail_exc is not None:
            raise self._fail_exc
        return self._latest_rows


def _patch_db(conn: _FakeDbConn):
    @asynccontextmanager
    async def fake_acquire():
        yield conn

    return patch.object(db_client, "acquire", side_effect=fake_acquire)


@pytest.fixture(autouse=True)
def clean_cache():
    open_meteo_provider.cache.clear()
    yield
    open_meteo_provider.cache.clear()


@pytest.mark.anyio
async def test_persist_weather_snapshot_success_and_field_mapping() -> None:
    """1, 2, 3: Valid forecast persists cell_id, actual UTC timestamp, source, and metadata."""
    raw = _read_fixture("forecast_success.json")
    retrieved_at = datetime(2026, 10, 23, 17, 35, 0, tzinfo=timezone.utc)
    parsed = parse_open_meteo_response(
        raw_data=raw,
        requested_lat=NAVI_MUMBAI_CELLS["vashi"].latitude,
        requested_lon=NAVI_MUMBAI_CELLS["vashi"].longitude,
        forecast_hours=24,
        endpoint_url="https://api.open-meteo.com/v1/forecast?secret=should_not_store",
        retrieved_at=retrieved_at,
    )
    parsed.model_metadata.cell_id = "vashi"

    fake_conn = _FakeDbConn()
    with patch.object(db_client, "_is_available", True), \
         patch.object(db_client, "_pool", MagicMock()), \
         _patch_db(fake_conn):
        inserted = await persist_weather_snapshot("vashi", parsed)

    assert inserted is True
    assert len(fake_conn.rows) == 1
    query, args = fake_conn.executed_queries[0]
    assert "ON CONFLICT (cell_id, observed_at, source) DO NOTHING" in query

    cell_id, observed_at, precip_mm, rain_mm, precip_prob, source, payload_json = args
    assert cell_id == "vashi"
    # Must use actual Open-Meteo current.time, not retrieved_at.
    assert observed_at == datetime(2026, 10, 23, 17, 30, 0, tzinfo=timezone.utc)
    assert precip_mm == 1.5
    assert rain_mm is None
    assert precip_prob is None
    assert source == "open_meteo_forecast"
    assert source == WEATHER_FORECAST_SOURCE

    payload = json.loads(payload_json)
    assert payload["data_type"] == "forecast_model"
    assert payload["is_model_derived"] is True
    assert payload["is_physical_observation"] is False
    assert payload["window"] == "current"
    assert payload["interval_seconds"] == 900
    assert "should_not_store" not in payload_json
    assert "endpoint_url" not in payload


@pytest.mark.anyio
async def test_persist_missing_current_uses_hourly_timestamp_and_probability() -> None:
    """When current section is absent, persist hourly[0] with real timestamp and probability."""
    raw = _read_fixture("forecast_missing_current.json")
    parsed = parse_open_meteo_response(
        raw_data=raw,
        requested_lat=NAVI_MUMBAI_CELLS["nerul"].latitude,
        requested_lon=NAVI_MUMBAI_CELLS["nerul"].longitude,
        forecast_hours=2,
        endpoint_url="https://api.open-meteo.com/v1/forecast",
        retrieved_at=datetime(2026, 10, 23, 17, 35, 0, tzinfo=timezone.utc),
    )
    fake_conn = _FakeDbConn()
    with patch.object(db_client, "_is_available", True), \
         patch.object(db_client, "_pool", MagicMock()), \
         _patch_db(fake_conn):
        inserted = await persist_weather_snapshot("nerul", parsed)

    assert inserted is True
    _, args = fake_conn.executed_queries[0]
    assert args[0] == "nerul"
    assert args[1] == parsed.hourly[0].timestamp
    assert args[2] == parsed.hourly[0].precipitation_mm
    assert args[3] is None
    assert args[4] == parsed.hourly[0].precipitation_probability_pct
    assert args[5] == "open_meteo_forecast"
    payload = json.loads(args[6])
    assert payload["window"] == "hourly"
    assert payload["interval_seconds"] == 3600


@pytest.mark.anyio
async def test_persist_missing_precipitation_remains_null() -> None:
    """4: Upstream null precipitation values stay SQL NULL (None), never coerced to 0.0."""
    raw = _read_fixture("forecast_with_nulls.json")
    parsed = parse_open_meteo_response(
        raw_data=raw,
        requested_lat=NAVI_MUMBAI_CELLS["belapur"].latitude,
        requested_lon=NAVI_MUMBAI_CELLS["belapur"].longitude,
        forecast_hours=3,
        endpoint_url="https://api.open-meteo.com/v1/forecast",
        retrieved_at=datetime(2026, 10, 23, 17, 35, 0, tzinfo=timezone.utc),
    )
    fake_conn = _FakeDbConn()
    with patch.object(db_client, "_is_available", True), \
         patch.object(db_client, "_pool", MagicMock()), \
         _patch_db(fake_conn):
        inserted = await persist_weather_snapshot("belapur", parsed)

    assert inserted is True
    _, args = fake_conn.executed_queries[0]
    assert args[2] is None  # precipitation_mm
    assert args[3] is None  # rain_mm
    assert args[4] is None  # precipitation_probability


@pytest.mark.anyio
async def test_persist_duplicate_snapshot_safely_ignored() -> None:
    """5: Duplicate (cell_id, observed_at, source) returns False without raising or duplicating."""
    raw = _read_fixture("forecast_success.json")
    parsed = parse_open_meteo_response(
        raw_data=raw,
        requested_lat=NAVI_MUMBAI_CELLS["kharghar"].latitude,
        requested_lon=NAVI_MUMBAI_CELLS["kharghar"].longitude,
        forecast_hours=24,
        endpoint_url="https://api.open-meteo.com/v1/forecast",
        retrieved_at=datetime(2026, 10, 23, 17, 35, 0, tzinfo=timezone.utc),
    )
    fake_conn = _FakeDbConn()
    with patch.object(db_client, "_is_available", True), \
         patch.object(db_client, "_pool", MagicMock()), \
         _patch_db(fake_conn):
        first = await persist_weather_snapshot("kharghar", parsed)
        second = await persist_weather_snapshot("kharghar", parsed)

    assert first is True
    assert second is False
    assert len(fake_conn.rows) == 1


@pytest.mark.anyio
async def test_database_unavailable_or_error_preserves_redis_and_refresh() -> None:
    """6: DB down or Postgres error does not fail refresh_cell or Redis caching."""
    raw_bytes = _read_fixture_bytes("forecast_success.json")
    test_cell = NAVI_MUMBAI_CELLS["panvel"]
    scheduler = WeatherScheduler()
    saved_redis = {}

    mock_redis = AsyncMock()
    mock_redis.get = AsyncMock(return_value=None)
    mock_redis.set = AsyncMock(side_effect=lambda k, v, ex=None: saved_redis.update({k: v}) or True)

    def ok_handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(200, content=raw_bytes, request=request)

    transport = httpx.MockTransport(ok_handler)
    async with httpx.AsyncClient(transport=transport) as client:
        # Case A: DB completely unavailable
        with patch.object(weather_redis_client, "_client", mock_redis), \
             patch.object(weather_redis_client, "_is_available", True), \
             patch.object(db_client, "_is_available", False), \
             patch.object(db_client, "_pool", None):
            res = await scheduler.refresh_cell(test_cell, client=client)
            assert res is not None
            assert "weather:rainfall:panvel" in saved_redis

        # Case B: DB raises PostgresError mid-insert
        failing_conn = _FakeDbConn(fail_exc=asyncpg.PostgresConnectionError("sensitive-host-secret"))
        with patch.object(weather_redis_client, "_client", mock_redis), \
             patch.object(weather_redis_client, "_is_available", True), \
             patch.object(db_client, "_is_available", True), \
             patch.object(db_client, "_pool", MagicMock()), \
             _patch_db(failing_conn):
            res2 = await scheduler.refresh_cell(test_cell, client=client)
            assert res2 is not None
            assert "weather:rainfall:panvel" in saved_redis


@pytest.mark.anyio
async def test_single_process_fallback_without_redis_and_local_lock() -> None:
    """7: When REDIS_URL is unconfigured and DB is available, scheduler persists safely under local lock."""
    raw_bytes = _read_fixture_bytes("forecast_success.json")
    scheduler = WeatherScheduler()
    fake_conn = _FakeDbConn()
    call_count = 0

    async def ok_handler(request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        await asyncio.sleep(0.01)
        return httpx.Response(200, content=raw_bytes, request=request)

    transport = httpx.MockTransport(ok_handler)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(settings, "REDIS_URL", None), \
             patch.object(weather_redis_client, "_is_available", False), \
             patch.object(weather_redis_client, "_client", None), \
             patch.object(db_client, "_is_available", True), \
             patch.object(db_client, "_pool", MagicMock()), \
             _patch_db(fake_conn):
            # Trigger two concurrent refreshes; local lock skips the overlapping run.
            results = await asyncio.gather(
                scheduler.refresh_all_cells(client=client),
                scheduler.refresh_all_cells(client=client),
            )
            assert sorted(results) == [0, 5]
            assert call_count == 5
            assert len(fake_conn.rows) == 5


@pytest.mark.anyio
async def test_redis_down_with_redis_url_configured_still_skips() -> None:
    """3/7: When REDIS_URL IS configured (multi-worker mode) and Redis is down, skip uncoordinated fetch."""
    scheduler = WeatherScheduler()
    fake_conn = _FakeDbConn()

    with patch.object(settings, "REDIS_URL", "redis://example:6379/0"), \
         patch.object(weather_redis_client, "_is_available", False), \
         patch.object(weather_redis_client, "_client", None), \
         patch.object(db_client, "_is_available", True), \
         patch.object(db_client, "_pool", MagicMock()), \
         _patch_db(fake_conn), \
         patch.object(httpx.AsyncClient, "get", new_callable=AsyncMock) as mock_get:
        refreshed = await scheduler.refresh_all_cells()
        assert refreshed == 0
        mock_get.assert_not_called()
        assert len(fake_conn.rows) == 0


@pytest.mark.anyio
async def test_redis_available_retains_lease_lock_and_db_survives_redis_write_error() -> None:
    """8: Redis available keeps distributed lock; Redis set_snapshot failure does not block DB persist."""
    raw_bytes = _read_fixture_bytes("forecast_success.json")
    scheduler = WeatherScheduler()
    fake_conn = _FakeDbConn()
    acquire_calls = []
    renew_calls = []
    release_calls = []

    def ok_handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(200, content=raw_bytes, request=request)

    transport = httpx.MockTransport(ok_handler)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(weather_redis_client, "_is_available", True), \
             patch.object(weather_redis_client, "_client", MagicMock()), \
             patch.object(weather_redis_client, "get_daily_quota_cooldown", new=AsyncMock(return_value=None)), \
             patch.object(weather_redis_client, "get_rate_limit_cooldown", new=AsyncMock(return_value=None)), \
             patch.object(weather_redis_client, "set_snapshot", new=AsyncMock(side_effect=RuntimeError("redis write boom"))), \
             patch.object(weather_redis_client, "acquire_lock", new=AsyncMock(side_effect=lambda k, t, **kw: acquire_calls.append(t) or True)), \
             patch.object(weather_redis_client, "renew_lock", new=AsyncMock(side_effect=lambda k, t, **kw: renew_calls.append(t) or True)), \
             patch.object(weather_redis_client, "release_lock", new=AsyncMock(side_effect=lambda k, t: release_calls.append(t) or True)), \
             patch.object(weather_redis_client, "get_snapshot", new=AsyncMock(return_value=None)), \
             patch.object(db_client, "_is_available", True), \
             patch.object(db_client, "_pool", MagicMock()), \
             _patch_db(fake_conn):
            count = await scheduler.refresh_all_cells(client=client)
            assert count == 5
            assert len(renew_calls) == 5
            assert len(fake_conn.rows) == 5

            # Startup recovery acquires and releases distributed lock when Redis available.
            await scheduler.check_and_initialize_snapshots()
            assert len(acquire_calls) == 1
            assert len(release_calls) == 1


@pytest.mark.anyio
async def test_invalid_or_incomplete_weather_response_not_persisted() -> None:
    """9: Invalid, cached, stale, naive-timestamp, or malformed responses never insert DB rows."""
    raw = _read_fixture("forecast_success.json")
    base = parse_open_meteo_response(
        raw_data=raw,
        requested_lat=19.0771,
        requested_lon=72.9986,
        forecast_hours=24,
        endpoint_url="https://api.open-meteo.com/v1/forecast",
        retrieved_at=datetime(2026, 10, 23, 17, 35, 0, tzinfo=timezone.utc),
    )

    cached_snap = base.model_copy(update={"provider": base.provider.model_copy(update={"is_cached": True})})
    stale_snap = base.model_copy(update={"provider": base.provider.model_copy(update={"is_stale": True})})
    degraded_snap = base.model_copy(update={"provider": base.provider.model_copy(update={"status": "degraded"})})
    unavailable_snap = base.model_copy(
        update={
            "provider": base.provider.model_copy(update={"status": "unavailable"}),
            "current": None,
            "hourly": [],
        }
    )
    empty_snap = base.model_copy(update={"current": None, "hourly": []})
    physical_snap = base.model_copy(update={"is_physical_observation": True})
    naive_ts_snap = base.model_copy(
        update={"current": base.current.model_copy(update={"timestamp": datetime(2026, 10, 23, 17, 30, 0)})}
    )

    for bad in (cached_snap, stale_snap, degraded_snap, unavailable_snap, empty_snap, physical_snap, naive_ts_snap):
        assert extract_weather_observation("vashi", bad) is None
    assert extract_weather_observation("   ", base) is None

    # Malformed upstream JSON during scheduler refresh creates zero DB records.
    fake_conn = _FakeDbConn()
    scheduler = WeatherScheduler()
    bad_bytes = _read_fixture_bytes("malformed_structure.json")

    def bad_handler(request: httpx.Request) -> httpx.Response:
        return httpx.Response(200, content=bad_bytes, request=request)

    transport = httpx.MockTransport(bad_handler)
    async with httpx.AsyncClient(transport=transport) as client:
        with patch.object(settings, "REDIS_URL", None), \
             patch.object(weather_redis_client, "_is_available", False), \
             patch.object(weather_redis_client, "_client", None), \
             patch.object(db_client, "_is_available", True), \
             patch.object(db_client, "_pool", MagicMock()), \
             _patch_db(fake_conn):
            res = await scheduler.refresh_cell(NAVI_MUMBAI_CELLS["vashi"], client=client)
            assert res is None
            assert len(fake_conn.rows) == 0


@pytest.mark.anyio
async def test_single_process_startup_recovery_skips_fresh_db_cells() -> None:
    """Single-process startup check skips cells with recent weather_observations rows."""
    scheduler = WeatherScheduler()
    now_utc = datetime.now(timezone.utc)
    latest_rows = [
        {"cell_id": cell_id, "last_observed_at": now_utc}
        for cell_id in NAVI_MUMBAI_CELLS
    ]
    fake_conn = _FakeDbConn(latest_rows=latest_rows)

    with patch.object(settings, "REDIS_URL", None), \
         patch.object(weather_redis_client, "_is_available", False), \
         patch.object(weather_redis_client, "_client", None), \
         patch.object(db_client, "_is_available", True), \
         patch.object(db_client, "_pool", MagicMock()), \
         _patch_db(fake_conn), \
         patch.object(scheduler, "refresh_cell", new=AsyncMock()) as mock_refresh:
        await scheduler.check_and_initialize_snapshots()
        mock_refresh.assert_not_called()
