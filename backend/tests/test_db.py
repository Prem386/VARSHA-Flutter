"""Focused unit tests for DB config, asyncpg pool lifecycle, graceful failure, and migrations.

NOTE: These tests use fakes/mocks only and do NOT verify live PostgreSQL/PostGIS execution.
"""
import asyncio
import os
from pathlib import Path
from unittest import mock

import pytest
from fastapi.testclient import TestClient

from app.core.config import Settings
from app.db.client import DatabaseClient
from app.db.migrate import (
    MIGRATION_ADVISORY_LOCK_ID,
    MIGRATIONS_DIR,
    apply_migrations,
    list_migration_files,
)
from app.main import app


class _FakeAcquireCtx:
    def __init__(self, conn):
        self._conn = conn

    async def __aenter__(self):
        return self._conn

    async def __aexit__(self, exc_type, exc, tb):
        return False


class _FakeTxCtx:
    def __init__(self, conn):
        self._conn = conn

    async def __aenter__(self):
        self._conn.tx_entered += 1
        return self

    async def __aexit__(self, exc_type, exc, tb):
        if exc_type is not None:
            self._conn.tx_rolled_back += 1
        else:
            self._conn.tx_committed += 1
        return False


class _FakeConn:
    def __init__(self, ping_value=1, ping_exc=None, applied=None, fail_on_substring=None):
        self.ping_value = ping_value
        self.ping_exc = ping_exc
        self.applied = set(applied or [])
        self.fail_on_substring = fail_on_substring
        self.executed = []
        self.tx_entered = 0
        self.tx_committed = 0
        self.tx_rolled_back = 0

    async def fetchval(self, query):
        if self.ping_exc is not None:
            raise self.ping_exc
        return self.ping_value

    async def fetch(self, query):
        return [{"version": v} for v in self.applied]

    async def execute(self, query, *args):
        self.executed.append((query, args))
        if self.fail_on_substring and self.fail_on_substring in query:
            raise RuntimeError("simulated migration SQL error")
        if "INSERT INTO schema_migrations" in query and args:
            self.applied.add(args[0])

    def transaction(self):
        return _FakeTxCtx(self)


class _FakePool:
    def __init__(self, conn):
        self._conn = conn
        self.closed = False

    def acquire(self):
        return _FakeAcquireCtx(self._conn)

    async def close(self):
        self.closed = True


def test_database_config_defaults_and_overrides():
    cfg = Settings(_env_file=None)
    assert cfg.DATABASE_URL is None
    assert cfg.DB_CONNECT_TIMEOUT_SECONDS == 5.0
    assert cfg.DB_COMMAND_TIMEOUT_SECONDS == 15.0
    assert cfg.DB_POOL_MIN_SIZE == 1
    assert cfg.DB_POOL_MAX_SIZE == 10

    env = {
        "DATABASE_URL": "postgresql://user:pass@localhost:5432/varsha",
        "DB_CONNECT_TIMEOUT_SECONDS": "8.5",
        "DB_COMMAND_TIMEOUT_SECONDS": "25.0",
        "DB_POOL_MIN_SIZE": "2",
        "DB_POOL_MAX_SIZE": "15",
    }
    with mock.patch.dict(os.environ, env):
        overridden = Settings(_env_file=None)
        assert overridden.DATABASE_URL == "postgresql://user:pass@localhost:5432/varsha"
        assert overridden.DB_CONNECT_TIMEOUT_SECONDS == 8.5
        assert overridden.DB_COMMAND_TIMEOUT_SECONDS == 25.0
        assert overridden.DB_POOL_MIN_SIZE == 2
        assert overridden.DB_POOL_MAX_SIZE == 15


def test_invalid_database_pool_and_url_settings():
    with pytest.raises(ValueError, match="DB_POOL_MIN_SIZE must be >= 0"):
        Settings(_env_file=None, DB_POOL_MIN_SIZE=-1, DB_POOL_MAX_SIZE=5)

    with pytest.raises(ValueError, match="DB_POOL_MAX_SIZE must be >= 1"):
        Settings(_env_file=None, DB_POOL_MIN_SIZE=0, DB_POOL_MAX_SIZE=0)

    with pytest.raises(ValueError, match="DB_POOL_MIN_SIZE must be <= DB_POOL_MAX_SIZE"):
        Settings(_env_file=None, DB_POOL_MIN_SIZE=10, DB_POOL_MAX_SIZE=5)

    with pytest.raises(ValueError, match="postgresql:// or postgres://"):
        Settings(_env_file=None, DATABASE_URL="postgresql+asyncpg://user:pass@localhost/varsha")

    # postgres:// is also accepted by asyncpg
    cfg = Settings(_env_file=None, DATABASE_URL="postgres://user:pass@localhost/varsha")
    assert cfg.DATABASE_URL == "postgres://user:pass@localhost/varsha"


def test_init_pool_unconfigured_is_graceful():
    client = DatabaseClient()
    asyncio.run(client.init_pool(""))
    assert client.is_available is False
    assert asyncio.run(client.ping()) is False

    with mock.patch("app.db.client.settings.DATABASE_URL", None):
        asyncio.run(client.init_pool(None))
    assert client.is_available is False


def test_init_pool_connection_failure_is_graceful():
    client = DatabaseClient()
    with mock.patch("app.db.client.asyncpg.create_pool", side_effect=OSError("refused")):
        asyncio.run(client.init_pool("postgresql://bad:bad@127.0.0.1:1/varsha"))
    assert client.is_available is False
    assert asyncio.run(client.ping()) is False


def test_init_pool_partial_failure_closes_new_pool():
    conn = _FakeConn(ping_exc=RuntimeError("SELECT 1 failed"))
    pool = _FakePool(conn)
    client = DatabaseClient()

    with mock.patch("app.db.client.asyncpg.create_pool", new=mock.AsyncMock(return_value=pool)):
        asyncio.run(client.init_pool("postgresql://user:pass@localhost:5432/varsha"))

    assert pool.closed is True
    assert client.is_available is False
    assert client._pool is None


def test_init_pool_closes_existing_pool_before_reinit():
    conn1 = _FakeConn(ping_value=1)
    pool1 = _FakePool(conn1)
    conn2 = _FakeConn(ping_value=1)
    pool2 = _FakePool(conn2)
    client = DatabaseClient()

    create_pool = mock.AsyncMock(side_effect=[pool1, pool2])

    async def _run():
        with mock.patch("app.db.client.asyncpg.create_pool", new=create_pool):
            await client.init_pool("postgresql://user:pass@localhost:5432/varsha")
            assert client.is_available is True
            assert pool1.closed is False

            await client.init_pool("postgresql://user:pass@localhost:5432/varsha")
            assert pool1.closed is True
            assert pool2.closed is False
            assert client._pool is pool2
            assert client.is_available is True

            # Verify connect and command timeouts passed separately
            for call in create_pool.call_args_list:
                assert call.kwargs["timeout"] == 5.0
                assert call.kwargs["command_timeout"] == 15.0

        await client.close()
        assert pool2.closed is True

    asyncio.run(_run())


def test_pool_lifecycle_success_and_ping_failure():
    conn = _FakeConn(ping_value=1)
    pool = _FakePool(conn)
    client = DatabaseClient()

    async def _run():
        with mock.patch("app.db.client.asyncpg.create_pool", new=mock.AsyncMock(return_value=pool)):
            await client.init_pool("postgresql://user:pass@localhost:5432/varsha")
        assert client.is_available is True
        assert await client.ping() is True

        async with client.acquire() as acquired:
            assert acquired is conn

        conn.ping_exc = RuntimeError("connection lost")
        assert await client.ping() is False
        assert client.is_available is False

        await client.close()
        assert pool.closed is True
        assert client.is_available is False

        with pytest.raises(RuntimeError):
            async with client.acquire():
                pass

    asyncio.run(_run())


def test_app_lifespan_closes_db_pool_on_shutdown():
    close_mock = mock.AsyncMock()
    init_mock = mock.AsyncMock()
    with (
        mock.patch("app.main.settings.DATABASE_URL", "postgresql://user:pass@localhost:5432/varsha"),
        mock.patch("app.main.settings.REDIS_URL", None),
        mock.patch("app.main.settings.WEATHER_SCHEDULER_ENABLED", False),
        mock.patch("app.main.db_client.init_pool", new=init_mock),
        mock.patch("app.main.db_client.close", new=close_mock),
    ):
        with TestClient(app) as test_client:
            resp = test_client.get("/api/v1/health")
            assert resp.status_code == 200
            assert resp.json()["status"] == "ok"
            init_mock.assert_awaited_once()
            close_mock.assert_not_awaited()
        close_mock.assert_awaited_once()


def test_app_lifespan_and_health_survive_unavailable_db():
    with (
        mock.patch("app.main.settings.DATABASE_URL", "postgresql://bad:bad@127.0.0.1:1/varsha"),
        mock.patch("app.main.settings.REDIS_URL", None),
        mock.patch("app.main.settings.WEATHER_SCHEDULER_ENABLED", False),
        mock.patch("app.db.client.asyncpg.create_pool", side_effect=OSError("db down")),
    ):
        with TestClient(app) as test_client:
            resp = test_client.get("/api/v1/health")
            assert resp.status_code == 200
            assert resp.json()["status"] == "ok"


def test_migrations_file_and_runner_idempotent_with_advisory_lock():
    files = list_migration_files(MIGRATIONS_DIR)
    assert any(f.name == "001_initial_community_hazards.sql" for f in files)
    sql = Path(MIGRATIONS_DIR / "001_initial_community_hazards.sql").read_text(encoding="utf-8")
    for token in (
        "CREATE EXTENSION IF NOT EXISTS postgis",
        "hazard_reports",
        "hazard_votes",
        "hazard_status_history",
        "weather_observations",
        "GEOGRAPHY(Point, 4326)",
        "USING GIST (location)",
        "from_status IS NULL",
    ):
        assert token in sql
    # No duplicate schema_migrations DDL or redundant lat/lon columns
    assert "CREATE TABLE IF NOT EXISTS schema_migrations" not in sql
    assert "latitude DOUBLE PRECISION" not in sql
    assert "longitude DOUBLE PRECISION" not in sql

    fake_conn = _FakeConn()
    first = asyncio.run(apply_migrations(fake_conn, MIGRATIONS_DIR))
    assert "001_initial_community_hazards.sql" in first
    assert any("pg_advisory_lock" in q and a == (MIGRATION_ADVISORY_LOCK_ID,) for q, a in fake_conn.executed)
    assert any("pg_advisory_unlock" in q and a == (MIGRATION_ADVISORY_LOCK_ID,) for q, a in fake_conn.executed)
    assert fake_conn.tx_committed == len(files)
    assert fake_conn.tx_rolled_back == 0

    second = asyncio.run(apply_migrations(fake_conn, MIGRATIONS_DIR))
    assert second == []


def test_migration_failure_rolls_back_skips_version_and_releases_lock(tmp_path: Path):
    bad_sql = tmp_path / "001_bad.sql"
    bad_sql.write_text("CREATE TABLE broken (id INT);", encoding="utf-8")

    fake_conn = _FakeConn(fail_on_substring="CREATE TABLE broken")
    with pytest.raises(RuntimeError, match="simulated migration SQL error"):
        asyncio.run(apply_migrations(fake_conn, tmp_path))

    assert "001_bad.sql" not in fake_conn.applied
    assert fake_conn.tx_entered == 1
    assert fake_conn.tx_rolled_back == 1
    assert fake_conn.tx_committed == 0
    assert any("pg_advisory_lock" in q and a == (MIGRATION_ADVISORY_LOCK_ID,) for q, a in fake_conn.executed)
    assert any("pg_advisory_unlock" in q and a == (MIGRATION_ADVISORY_LOCK_ID,) for q, a in fake_conn.executed)
