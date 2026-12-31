"""Asynchronous Redis client and weather snapshot storage layer.

Provides connection pooling, snapshot serialization, health checks, and
distributed locking for periodic background ingestion.

RESILIENCE GUARANTEES:
- Gracefully handles missing, unreachable, or failing Redis instances.
- Never raises unhandled Redis exceptions to API callers or FastAPI request handlers.
- Safe atomic distributed locks using Lua scripts for worker coordination.
"""
import json
import logging
import math
from datetime import datetime, timedelta, timezone
from typing import Optional

import redis.asyncio as aioredis
from redis.exceptions import RedisError

from app.core.config import settings
from app.schemas.rainfall import RainfallResponse

logger = logging.getLogger(__name__)

DAILY_QUOTA_COOLDOWN_KEY = "weather:cooldown:daily_quota"
RATE_LIMIT_COOLDOWN_KEY = "weather:cooldown:rate_limit"
OPEN_METEO_DAILY_CALLS_KEY_PREFIX = "weather:metrics:open_meteo_calls"
OPEN_METEO_DAILY_CALLS_TTL_SECONDS = 172_800  # 48 hours
# Redis EX internally converts to milliseconds as signed int64.
_MAX_REDIS_EX_SECONDS = 9_223_372_036_854_775

# Atomic release script: only deletes if the lock token matches
_RELEASE_LOCK_LUA = """
if redis.call("get", KEYS[1]) == ARGV[1] then
    return redis.call("del", KEYS[1])
else
    return 0
end
"""

# Atomic renew script: only extends TTL if the lock token matches
_RENEW_LOCK_LUA = """
if redis.call("get", KEYS[1]) == ARGV[1] then
    return redis.call("pexpire", KEYS[1], ARGV[2])
else
    return 0
end
"""

# Atomic rate-limit cooldown script: never shortens an existing active cooldown or overwrites no-TTL key
_SET_RATE_LIMIT_COOLDOWN_LUA = """
local current_ttl = redis.call("ttl", KEYS[1])
local new_ttl = tonumber(ARGV[2])
if current_ttl == -1 or current_ttl >= new_ttl then
    return 0
end
redis.call("set", KEYS[1], ARGV[1], "EX", new_ttl)
return 1
"""

# Atomic daily request counter: increments and ensures TTL is set on creation or missing TTL
_INCR_DAILY_COUNTER_LUA = """
local count = redis.call("INCR", KEYS[1])
if count == 1 or redis.call("TTL", KEYS[1]) == -1 then
    redis.call("EXPIRE", KEYS[1], tonumber(ARGV[1]))
end
return count
"""


class WeatherRedisClient:
    """Centralized asynchronous Redis client for VARSHA weather service."""

    def __init__(self) -> None:
        self._client: Optional[aioredis.Redis] = None
        self._pool: Optional[aioredis.ConnectionPool] = None
        self._is_available: bool = False

    @staticmethod
    def snapshot_key(cell_id: str) -> str:
        """Construct canonical Redis key for a geographic cell weather snapshot."""
        return f"weather:rainfall:{cell_id}"

    @staticmethod
    def daily_calls_key(now: Optional[datetime] = None) -> str:
        """Construct UTC-dated Redis key for daily outbound Open-Meteo call count."""
        ts = now or datetime.now(timezone.utc)
        if ts.tzinfo is None:
            ts = ts.replace(tzinfo=timezone.utc)
        else:
            ts = ts.astimezone(timezone.utc)
        return f"{OPEN_METEO_DAILY_CALLS_KEY_PREFIX}:{ts.strftime('%Y-%m-%d')}"

    async def increment_daily_open_meteo_calls(
        self,
        now: Optional[datetime] = None,
        ttl_seconds: int = OPEN_METEO_DAILY_CALLS_TTL_SECONDS,
    ) -> Optional[int]:
        """Atomically increment UTC daily Open-Meteo call counter. Never raises or disables cache."""
        if not self.is_available or self._client is None:
            return None

        key = self.daily_calls_key(now)
        try:
            count = await self._client.eval(
                _INCR_DAILY_COUNTER_LUA, 1, key, ttl_seconds
            )
            return int(count)
        except (RedisError, ValueError, TypeError) as exc:
            logger.warning("Failed to increment daily Open-Meteo counter '%s': %s", key, type(exc).__name__)
            return None

    async def init_pool(self, redis_url: Optional[str] = None) -> None:
        """Initialize connection pool from configured REDIS_URL."""
        url = redis_url if redis_url is not None else settings.REDIS_URL
        if not url or not url.strip():
            logger.info("REDIS_URL not configured. Weather service will use in-memory cache.")
            self._is_available = False
            return

        try:
            timeout = settings.REDIS_CONNECT_TIMEOUT_SECONDS
            self._pool = aioredis.ConnectionPool.from_url(
                url.strip(),
                socket_connect_timeout=timeout,
                socket_timeout=timeout,
                max_connections=10,
                decode_responses=True,
            )
            self._client = aioredis.Redis(connection_pool=self._pool)
            await self._client.ping()
            self._is_available = True
            logger.info("Redis connection established successfully.")
        except Exception as exc:
            self._is_available = False
            logger.warning("Failed to connect to Redis at startup: %s. Using in-memory fallback.", exc)

    async def close(self) -> None:
        """Gracefully close Redis client and connection pool."""
        if self._client is not None:
            try:
                await self._client.aclose()
            except Exception as exc:
                logger.debug("Error closing Redis client: %s", exc)
            self._client = None

        if self._pool is not None:
            try:
                await self._pool.disconnect()
            except Exception as exc:
                logger.debug("Error disconnecting Redis pool: %s", exc)
            self._pool = None

        self._is_available = False

    @property
    def is_available(self) -> bool:
        """Check if Redis connection is active."""
        return self._is_available and self._client is not None

    async def ping(self) -> bool:
        """Actively verify Redis connectivity."""
        if self._client is None:
            if settings.REDIS_URL and settings.REDIS_URL.strip():
                try:
                    await self.init_pool()
                    return self._is_available
                except Exception:
                    return False
            return False
        try:
            res = await self._client.ping()
            self._is_available = bool(res)
            return self._is_available
        except Exception as exc:
            self._is_available = False
            logger.warning("Redis ping failed: %s", exc)
            return False

    async def get_snapshot(self, cell_id: str) -> Optional[RainfallResponse]:
        """Retrieve and deserialize normalized weather snapshot from Redis."""
        if not self.is_available or self._client is None:
            return None

        key = self.snapshot_key(cell_id)
        try:
            raw_data = await self._client.get(key)
            if not raw_data:
                return None
            return RainfallResponse.model_validate_json(raw_data)
        except RedisError as exc:
            logger.warning("Redis read error for key '%s': %s", key, exc)
            self._is_available = False
            return None
        except Exception as exc:
            logger.error("Failed to parse cached snapshot for '%s': %s", key, exc)
            return None

    async def set_snapshot(
        self,
        cell_id: str,
        response: RainfallResponse,
        ttl_seconds: Optional[int] = None,
    ) -> bool:
        """Store normalized weather snapshot in Redis with configurable retention TTL."""
        if not self.is_available or self._client is None:
            return False

        key = self.snapshot_key(cell_id)
        ttl = ttl_seconds if ttl_seconds is not None else settings.WEATHER_SNAPSHOT_TTL_SECONDS
        try:
            serialized = response.model_dump_json()
            if ttl > 0:
                await self._client.set(key, serialized, ex=ttl)
            else:
                await self._client.set(key, serialized)
            return True
        except RedisError as exc:
            logger.warning("Redis write error for key '%s': %s", key, exc)
            self._is_available = False
            return False

    async def acquire_lock(self, lock_key: str, token: str, timeout_ms: int = 60000) -> bool:
        """Acquire a distributed lease lock using SET NX PX."""
        if not self.is_available or self._client is None:
            return False

        try:
            result = await self._client.set(lock_key, token, nx=True, px=timeout_ms)
            return bool(result)
        except RedisError as exc:
            logger.warning("Redis lock acquire error for '%s': %s", lock_key, exc)
            return False

    async def release_lock(self, lock_key: str, token: str) -> bool:
        """Atomically release distributed lock if token matches."""
        if not self.is_available or self._client is None:
            return False

        try:
            result = await self._client.eval(_RELEASE_LOCK_LUA, 1, lock_key, token)
            return bool(result)
        except RedisError as exc:
            logger.warning("Redis lock release error for '%s': %s", lock_key, exc)
            return False

    async def renew_lock(self, lock_key: str, token: str, timeout_ms: int = 120000) -> bool:
        """Atomically renew distributed lock lease if token matches."""
        if not self.is_available or self._client is None:
            return False

        try:
            result = await self._client.eval(_RENEW_LOCK_LUA, 1, lock_key, token, timeout_ms)
            return bool(result)
        except RedisError as exc:
            logger.warning("Redis lock renew error for '%s': %s", lock_key, exc)
            return False

    async def set_daily_quota_cooldown(self, cooldown_seconds: float, reason: str) -> bool:
        """Store shared Open-Meteo HTTP 429 daily quota cooldown in Redis."""
        if not self.is_available or self._client is None:
            return False

        ex = max(1, math.ceil(cooldown_seconds))
        try:
            await self._client.set(DAILY_QUOTA_COOLDOWN_KEY, reason, ex=ex)
            logger.warning("Stored shared daily quota cooldown in Redis for %d seconds.", ex)
            return True
        except RedisError as exc:
            logger.warning("Failed to store daily quota cooldown in Redis: %s", exc)
            return False

    async def get_daily_quota_cooldown(self) -> Optional[str]:
        """Check if a shared Open-Meteo daily quota cooldown is active in Redis."""
        if not self.is_available or self._client is None:
            return None

        try:
            return await self._client.get(DAILY_QUOTA_COOLDOWN_KEY)
        except RedisError as exc:
            logger.warning("Failed to read daily quota cooldown from Redis: %s", exc)
            return None

    async def set_rate_limit_cooldown(self, cooldown_seconds: float, reason: str) -> bool:
        """Store shared Open-Meteo HTTP 429 generic rate-limit cooldown in Redis.

        Uses an atomic Lua script so a shorter concurrent cooldown never overwrites
        a longer active cooldown. Handles extreme Retry-After values safely without
        OverflowError or silently shortening the requested duration.
        """
        if not self.is_available or self._client is None:
            return False

        ex = max(1, math.ceil(cooldown_seconds))
        try:
            expires_at = (datetime.now(timezone.utc) + timedelta(seconds=ex)).isoformat()
        except OverflowError:
            expires_at = datetime.max.replace(tzinfo=timezone.utc).isoformat()
        payload = json.dumps({"reason": reason, "expires_at": expires_at})
        try:
            if ex > _MAX_REDIS_EX_SECONDS:
                await self._client.set(RATE_LIMIT_COOLDOWN_KEY, payload)
                logger.warning(
                    "Stored shared rate-limit cooldown in Redis without TTL (extreme duration=%ds).",
                    ex,
                )
                return True
            updated = await self._client.eval(
                _SET_RATE_LIMIT_COOLDOWN_LUA, 1, RATE_LIMIT_COOLDOWN_KEY, payload, ex
            )
            if updated:
                logger.warning(
                    "Stored shared rate-limit cooldown in Redis for %d seconds (until %s).",
                    ex,
                    expires_at,
                )
            else:
                logger.info(
                    "Preserved longer existing shared rate-limit cooldown in Redis (ignored %ds update).",
                    ex,
                )
            return True
        except RedisError as exc:
            logger.warning("Failed to store rate-limit cooldown in Redis: %s", exc)
            return False

    async def get_rate_limit_cooldown(self) -> Optional[str]:
        """Check if a shared Open-Meteo generic rate-limit cooldown is active in Redis."""
        if not self.is_available or self._client is None:
            return None

        try:
            raw = await self._client.get(RATE_LIMIT_COOLDOWN_KEY)
            if not raw:
                return None
            try:
                parsed = json.loads(raw)
                if isinstance(parsed, dict) and parsed.get("reason"):
                    return str(parsed["reason"])
            except (ValueError, TypeError):
                pass
            return raw
        except RedisError as exc:
            logger.warning("Failed to read rate-limit cooldown from Redis: %s", exc)
            return None

    async def get_global_cooldown(self) -> Optional[str]:
        """Check active shared Open-Meteo cooldown (daily quota first, then rate limit)."""
        daily_err = await self.get_daily_quota_cooldown()
        if daily_err is not None:
            return daily_err
        return await self.get_rate_limit_cooldown()


# Global singleton client instance
weather_redis_client = WeatherRedisClient()
