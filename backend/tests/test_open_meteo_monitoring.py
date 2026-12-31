"""Focused tests for Open-Meteo outbound request monitoring and 429 diagnostics."""
import logging
from datetime import datetime, timedelta, timezone
from typing import Any, Dict, List, Optional, Tuple
from unittest.mock import patch

import httpx
import pytest
from fastapi import HTTPException
from redis.exceptions import RedisError

from app.services.weather.grid import get_cell_by_id
from app.services.weather.open_meteo import OpenMeteoProvider, open_meteo_provider
from app.services.weather.redis_client import (
    OPEN_METEO_DAILY_CALLS_TTL_SECONDS,
    WeatherRedisClient,
    weather_redis_client,
)
from app.services.weather.scheduler import weather_scheduler

SAMPLE_OPEN_METEO_JSON: Dict[str, Any] = {
    "latitude": 19.07,
    "longitude": 73.0,
    "elevation": 10.0,
    "generationtime_ms": 0.1,
    "utc_offset_seconds": 0,
    "timezone": "GMT",
    "current": {"time": "2026-12-31T05:00", "interval": 900, "precipitation": 0.0},
    "hourly": {
        "time": [f"2026-12-31T{h:02d}:00" for h in range(24)],
        "precipitation": [0.0] * 24,
        "precipitation_probability": [0] * 24,
    },
}


class _FakeRedis:
    def __init__(self, fail_eval: bool = False) -> None:
        self.fail_eval = fail_eval
        self.counts: Dict[str, int] = {}
        self.ttls: Dict[str, int] = {}
        self.kv: Dict[str, str] = {}
        self.eval_calls: List[Tuple[str, int, Tuple[Any, ...]]] = []

    async def eval(self, script: str, numkeys: int, *args: Any) -> Any:
        self.eval_calls.append((script, numkeys, args))
        if self.fail_eval:
            raise RedisError("Redis eval failed")
        key = str(args[0])
        if "INCR" in script:
            ttl = int(args[1])
            self.counts[key] = self.counts.get(key, 0) + 1
            if self.counts[key] == 1 or key not in self.ttls:
                self.ttls[key] = ttl
            return self.counts[key]
        return 1

    async def get(self, key: str) -> Optional[str]:
        return self.kv.get(key)

    async def set(self, key: str, value: str, ex: Optional[int] = None, nx: bool = False, px: Optional[int] = None) -> bool:
        self.kv[key] = value
        if ex is not None:
            self.ttls[key] = ex
        return True


def _attach_fake_redis(fake: _FakeRedis) -> WeatherRedisClient:
    rc = WeatherRedisClient()
    rc._client = fake  # type: ignore[assignment]
    rc._is_available = True
    return rc


@pytest.fixture(autouse=True)
def _clean_weather_caches() -> None:
    open_meteo_provider.cache.clear()
    yield
    open_meteo_provider.cache.clear()


@pytest.mark.anyio
async def test_daily_counter_key_format_ttl_and_increments() -> None:
    fake = _FakeRedis()
    rc = _attach_fake_redis(fake)
    fixed = datetime(2026, 12, 31, 5, 30, tzinfo=timezone.utc)
    expected_key = "weather:metrics:open_meteo_calls:2026-12-31"

    assert await rc.increment_daily_open_meteo_calls(now=fixed) == 1
    assert await rc.increment_daily_open_meteo_calls(now=fixed) == 2

    assert fake.counts[expected_key] == 2
    assert fake.ttls[expected_key] == OPEN_METEO_DAILY_CALLS_TTL_SECONDS
    assert fake.eval_calls[0][2] == (expected_key, 172_800)


def test_daily_calls_key_utc_conversion_and_midnight_boundary() -> None:
    ist = timezone(timedelta(hours=5, minutes=30))
    # 2026-12-31 02:00 IST == 2026-12-30 20:30 UTC
    assert (
        WeatherRedisClient.daily_calls_key(datetime(2026, 12, 31, 2, 0, 0, tzinfo=ist))
        == "weather:metrics:open_meteo_calls:2026-12-30"
    )
    # Naive datetime is treated as UTC
    assert (
        WeatherRedisClient.daily_calls_key(datetime(2026, 12, 31, 23, 59, 59))
        == "weather:metrics:open_meteo_calls:2026-12-31"
    )
    # Midnight UTC rollover
    assert (
        WeatherRedisClient.daily_calls_key(datetime(2026, 12, 31, 23, 59, 59, tzinfo=timezone.utc))
        == "weather:metrics:open_meteo_calls:2026-12-31"
    )
    assert (
        WeatherRedisClient.daily_calls_key(datetime(2027, 1, 1, 0, 0, 0, tzinfo=timezone.utc))
        == "weather:metrics:open_meteo_calls:2027-01-01"
    )


@pytest.mark.anyio
async def test_provider_counts_only_actual_upstream_attempts(caplog: pytest.LogCaptureFixture) -> None:
    fake = _FakeRedis()
    provider = OpenMeteoProvider(cache_ttl_seconds=900)
    http_calls = 0

    def handler(_request: httpx.Request) -> httpx.Response:
        nonlocal http_calls
        http_calls += 1
        return httpx.Response(200, json=SAMPLE_OPEN_METEO_JSON)

    with (
        patch.object(weather_redis_client, "_client", fake),
        patch.object(weather_redis_client, "_is_available", True),
        caplog.at_level(logging.INFO),
    ):
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            # First call hits upstream
            r1 = await provider.fetch_rainfall(19.033, 73.0297, 24, client=client, allow_upstream=True)
            assert r1.provider.status == "ok"
            # Second call hits cache -> must NOT increment counter or call HTTP
            r2 = await provider.fetch_rainfall(19.033, 73.0297, 24, client=client, allow_upstream=True)
            assert r2.provider.is_cached is True
            # API path allow_upstream=False for uncached coord -> must NOT increment
            with pytest.raises(HTTPException) as exc_info:
                await provider.fetch_rainfall(19.15, 73.05, 24, client=client, allow_upstream=False)
            assert exc_info.value.status_code == 503

    assert http_calls == 1
    assert sum(fake.counts.values()) == 1
    assert any("[OPEN_METEO_CALL]" in rec.message and "daily_calls=1" in rec.message and "status=200" in rec.message for rec in caplog.records)


@pytest.mark.anyio
async def test_cooldown_blocked_and_redis_failure_behaviour(caplog: pytest.LogCaptureFixture) -> None:
    # 1. Global daily cooldown blocks upstream call and does NOT increment counter
    fake = _FakeRedis()
    fake.kv["weather:cooldown:daily_quota"] = "Upstream forecast request failed: HTTP 429"
    cell = get_cell_by_id("vashi")
    assert cell is not None
    http_calls = 0

    def handler(_request: httpx.Request) -> httpx.Response:
        nonlocal http_calls
        http_calls += 1
        return httpx.Response(200, json=SAMPLE_OPEN_METEO_JSON)

    with (
        patch.object(weather_redis_client, "_client", fake),
        patch.object(weather_redis_client, "_is_available", True),
        caplog.at_level(logging.WARNING),
    ):
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            res = await weather_scheduler.refresh_cell(cell, client=client)

    assert res is None
    assert http_calls == 0
    assert fake.counts == {}
    assert any("global cooldown active" in rec.message for rec in caplog.records)

    # 2. Redis counter eval failure must NOT break weather fetch or disable Redis cache
    failing_fake = _FakeRedis(fail_eval=True)
    caplog.clear()
    with (
        patch.object(weather_redis_client, "_client", failing_fake),
        patch.object(weather_redis_client, "_is_available", True),
        caplog.at_level(logging.INFO),
    ):
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            res2 = await weather_scheduler.refresh_cell(cell, client=client)
        assert weather_redis_client.is_available is True

    assert res2 is not None and res2.provider.status == "ok"
    assert http_calls == 1
    assert any("daily_calls=unavailable" in rec.message and "success=True" in rec.message for rec in caplog.records)


@pytest.mark.anyio
async def test_scheduler_429_logs_count_retry_after_headers_and_activates_cooldown(
    caplog: pytest.LogCaptureFixture,
) -> None:
    fake = _FakeRedis()
    cell = get_cell_by_id("vashi")
    assert cell is not None

    def handler(_request: httpx.Request) -> httpx.Response:
        return httpx.Response(
            429,
            text='{"reason":"Daily API request limit exceeded. Please try again tomorrow.","error":true}',
            headers={"Retry-After": "3600", "X-RateLimit-Limit": "10000"},
        )

    with (
        patch.object(weather_redis_client, "_client", fake),
        patch.object(weather_redis_client, "_is_available", True),
        caplog.at_level(logging.INFO),
    ):
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            res = await weather_scheduler.refresh_cell(cell, client=client)

    assert res is None
    assert sum(fake.counts.values()) == 1
    assert "weather:cooldown:daily_quota" in fake.kv
    joined = "\n".join(rec.message for rec in caplog.records)
    assert "[OPEN_METEO_CALL]" in joined
    assert "cell=vashi" in joined
    assert "daily_calls=1" in joined
    assert "status=429" in joined
    assert "rate_limited=True" in joined
    assert "retry_after='3600'" in joined
    assert "x-ratelimit-limit" in joined
    assert "x-ratelimit-remaining" not in joined
    assert "redis_stored=True" in joined
    assert "Daily quota cooldown activated" in joined
