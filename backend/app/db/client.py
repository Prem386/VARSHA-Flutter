"""Asynchronous PostgreSQL/PostGIS connection pool client using asyncpg.

RESILIENCE GUARANTEES:
- Gracefully handles missing or unreachable DATABASE_URL at startup.
- Never raises unhandled exceptions during FastAPI lifespan init/close.
- Existing weather, rainfall, alert, and places endpoints remain unaffected when DB is down.
"""
from contextlib import asynccontextmanager
import logging
from typing import AsyncIterator, Optional

import asyncpg

from app.core.config import settings

logger = logging.getLogger(__name__)


class DatabaseClient:
    """Minimal asyncpg pool wrapper mirroring WeatherRedisClient lifecycle."""

    def __init__(self) -> None:
        self._pool: Optional[asyncpg.Pool] = None
        self._is_available: bool = False

    @property
    def is_available(self) -> bool:
        return self._is_available and self._pool is not None

    async def init_pool(self, dsn: Optional[str] = None) -> None:
        """Initialize asyncpg pool from DATABASE_URL without failing startup."""
        if self._pool is not None:
            await self.close()

        url = dsn if dsn is not None else settings.DATABASE_URL
        if not url or not url.strip():
            logger.info("DATABASE_URL not configured. Community hazard storage disabled.")
            self._is_available = False
            return

        pool: Optional[asyncpg.Pool] = None
        try:
            pool = await asyncpg.create_pool(
                dsn=url.strip(),
                min_size=settings.DB_POOL_MIN_SIZE,
                max_size=settings.DB_POOL_MAX_SIZE,
                command_timeout=settings.DB_COMMAND_TIMEOUT_SECONDS,
                timeout=settings.DB_CONNECT_TIMEOUT_SECONDS,
            )
            async with pool.acquire() as conn:
                await conn.fetchval("SELECT 1")
            self._pool = pool
            self._is_available = True
            logger.info("PostgreSQL/PostGIS connection pool established.")
        except Exception as exc:
            self._is_available = False
            self._pool = None
            if pool is not None:
                try:
                    await pool.close()
                except Exception:
                    pass
            logger.warning(
                "Failed to connect to PostgreSQL at startup: %s. Continuing without DB.", exc
            )

    async def close(self) -> None:
        """Gracefully close asyncpg pool."""
        if self._pool is not None:
            try:
                await self._pool.close()
            except Exception as exc:
                logger.debug("Error closing PostgreSQL pool: %s", exc)
            self._pool = None
        self._is_available = False

    async def ping(self) -> bool:
        """Actively verify database connectivity."""
        if self._pool is None:
            return False
        try:
            async with self._pool.acquire() as conn:
                res = await conn.fetchval("SELECT 1")
            self._is_available = res == 1
            return self._is_available
        except Exception as exc:
            self._is_available = False
            logger.warning("PostgreSQL ping failed: %s", exc)
            return False

    @asynccontextmanager
    async def acquire(self) -> AsyncIterator[asyncpg.Connection]:
        """Acquire a connection from the active pool."""
        if not self.is_available or self._pool is None:
            raise RuntimeError("Database pool is not available.")
        async with self._pool.acquire() as conn:
            yield conn


# ponytail: global singleton matching weather_redis_client pattern
db_client = DatabaseClient()
