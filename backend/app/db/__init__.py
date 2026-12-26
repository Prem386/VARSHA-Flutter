"""Minimal async PostgreSQL + PostGIS database integration."""
from app.db.client import DatabaseClient, db_client

__all__ = ["DatabaseClient", "db_client"]
