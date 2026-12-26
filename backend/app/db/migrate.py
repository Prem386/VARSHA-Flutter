"""Minimal idempotent SQL migration runner using asyncpg.

Usage:
    python -m app.db.migrate
"""
import asyncio
import logging
from pathlib import Path
from typing import List, Optional

import asyncpg

from app.core.config import settings

logger = logging.getLogger(__name__)

MIGRATIONS_DIR = Path(__file__).resolve().parent / "migrations"
# Fixed advisory lock key preventing concurrent migration runs across instances.
MIGRATION_ADVISORY_LOCK_ID = 839201745


def list_migration_files(migrations_dir: Path = MIGRATIONS_DIR) -> List[Path]:
    """Return SQL migration files ordered by filename."""
    if not migrations_dir.exists():
        return []
    return sorted(p for p in migrations_dir.iterdir() if p.is_file() and p.suffix == ".sql")


async def apply_migrations(
    conn: asyncpg.Connection,
    migrations_dir: Path = MIGRATIONS_DIR,
) -> List[str]:
    """Apply all unapplied SQL migrations in order under a PostgreSQL advisory lock."""
    await conn.execute("SELECT pg_advisory_lock($1)", MIGRATION_ADVISORY_LOCK_ID)
    try:
        await conn.execute(
            """
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version TEXT PRIMARY KEY,
                applied_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
            );
            """
        )

        rows = await conn.fetch("SELECT version FROM schema_migrations")
        applied = {row["version"] for row in rows}
        newly_applied: List[str] = []

        for sql_file in list_migration_files(migrations_dir):
            version = sql_file.name
            if version in applied:
                continue

            sql = sql_file.read_text(encoding="utf-8")
            async with conn.transaction():
                await conn.execute(sql)
                await conn.execute(
                    "INSERT INTO schema_migrations (version) VALUES ($1)",
                    version,
                )
            newly_applied.append(version)
            logger.info("Applied migration: %s", version)

        return newly_applied
    finally:
        await conn.execute("SELECT pg_advisory_unlock($1)", MIGRATION_ADVISORY_LOCK_ID)


async def run_migrations(dsn: Optional[str] = None) -> List[str]:
    """Connect to PostgreSQL and apply pending migrations."""
    url = dsn if dsn is not None else settings.DATABASE_URL
    if not url or not url.strip():
        raise RuntimeError("DATABASE_URL is not configured.")

    conn = await asyncpg.connect(
        dsn=url.strip(),
        timeout=settings.DB_CONNECT_TIMEOUT_SECONDS,
    )
    try:
        return await apply_migrations(conn)
    finally:
        await conn.close()


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s: %(message)s")
    applied = asyncio.run(run_migrations())
    if applied:
        logger.info("Migrations applied: %s", ", ".join(applied))
    else:
        logger.info("Database schema is up to date.")


if __name__ == "__main__":
    main()
