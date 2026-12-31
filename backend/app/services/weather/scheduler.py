"""Scheduled background weather ingestion service for Navi Mumbai pilot cells.

Periodically fetches Open-Meteo numerical weather prediction forecasts for all
supported geographic cells, normalizes the responses, and stores them in Redis.

ARCHITECTURE & CONCURRENCY:
- Runs as an in-process asyncio background task within the FastAPI lifespan.
- Uses a distributed Redis lease lock (SET NX PX) to ensure only ONE worker
  process executes ingestion across multiple Uvicorn workers or Render instances.
- Zero heavy dependencies (no Celery, no RabbitMQ, no APScheduler) — optimal
  for Render 512 MB RAM free tier.
- Preserves the previous valid snapshot if an ingestion run fails.
- Respects Open-Meteo rate limits and daily quota cooldowns (HTTP 429).
"""
import asyncio
import json
import logging
import math
import uuid
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Tuple

import asyncpg
import httpx

from app.core.config import settings
from app.db.client import db_client
from app.schemas.rainfall import RainfallResponse
from app.services.weather.grid import PilotCell, get_all_cells
from app.services.weather.open_meteo import (
    extract_rate_limit_headers,
    get_active_global_cooldown,
    log_open_meteo_attempt,
    open_meteo_provider,
    parse_open_meteo_response,
    register_429_cooldown,
)
from app.services.weather.redis_client import weather_redis_client

logger = logging.getLogger(__name__)

SCHEDULER_LOCK_KEY = "weather:lock:scheduler"
SCHEDULER_LOCK_TTL_MS = 120_000  # 2 minutes lock lease
WEATHER_FORECAST_SOURCE = "open_meteo_forecast"

_INSERT_WEATHER_OBSERVATION_SQL = """
INSERT INTO weather_observations (
    cell_id,
    observed_at,
    precipitation_mm,
    rain_mm,
    precipitation_probability,
    source,
    payload
)
VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb)
ON CONFLICT (cell_id, observed_at, source) DO NOTHING
"""

_GET_LATEST_OBSERVATIONS_SQL = """
SELECT cell_id, MAX(observed_at) AS last_observed_at
FROM weather_observations
WHERE source = $1
GROUP BY cell_id
"""


def _finite_non_negative(value: Optional[float]) -> Optional[float]:
    if value is None:
        return None
    if not isinstance(value, (int, float)) or isinstance(value, bool):
        return None
    f = float(value)
    if not math.isfinite(f) or f < 0.0:
        return None
    return f


def _finite_probability(value: Optional[float]) -> Optional[float]:
    f = _finite_non_negative(value)
    if f is None or f > 100.0:
        return None
    return f


def extract_weather_observation(
    cell_id: str,
    snapshot: RainfallResponse,
) -> Optional[Dict[str, Any]]:
    """Extract a single normalized row for weather_observations from a valid fresh forecast.

    Returns None for invalid, cached, stale, non-model, or timestamp-missing snapshots
    so misleading records are never written. Missing numeric values remain None (SQL NULL).
    """
    if not cell_id or not cell_id.strip():
        return None
    if snapshot.provider.status != "ok":
        return None
    if snapshot.provider.is_cached or snapshot.provider.is_stale:
        return None
    if not snapshot.is_model_derived or snapshot.is_physical_observation:
        return None

    observed_at: Optional[datetime] = None
    precipitation_mm: Optional[float] = None
    # Open-Meteo request fetches precipitation + precipitation_probability only; keep rain_mm NULL.
    rain_mm: Optional[float] = None
    precipitation_probability: Optional[float] = None
    window: str
    interval_seconds: int

    if snapshot.current is not None:
        ts = snapshot.current.timestamp
        if not isinstance(ts, datetime) or ts.tzinfo is None:
            return None
        observed_at = ts.astimezone(timezone.utc)
        precipitation_mm = _finite_non_negative(snapshot.current.precipitation_mm)
        # Do not copy hourly probability onto a 15-minute current-window accumulation row.
        precipitation_probability = None
        window = "current"
        interval_seconds = int(snapshot.current.interval_seconds)
    elif snapshot.hourly:
        step = snapshot.hourly[0]
        ts = step.timestamp
        if not isinstance(ts, datetime) or ts.tzinfo is None:
            return None
        observed_at = ts.astimezone(timezone.utc)
        precipitation_mm = _finite_non_negative(step.precipitation_mm)
        precipitation_probability = _finite_probability(step.precipitation_probability_pct)
        window = "hourly"
        interval_seconds = int(step.interval_minutes) * 60
    else:
        return None

    retrieved_at = snapshot.provider.retrieved_at
    retrieved_at_iso = (
        retrieved_at.astimezone(timezone.utc).isoformat()
        if isinstance(retrieved_at, datetime) and retrieved_at.tzinfo is not None
        else None
    )

    payload: Dict[str, Any] = {
        "data_type": snapshot.data_type,
        "is_model_derived": True,
        "is_physical_observation": False,
        "window": window,
        "interval_seconds": interval_seconds,
        "provider": snapshot.provider.provider,
        "retrieved_at": retrieved_at_iso,
        "hourly_steps_count": len(snapshot.hourly),
    }
    if snapshot.model_metadata is not None:
        payload["model_metadata"] = {
            "source": snapshot.model_metadata.source,
            "grid_latitude": snapshot.model_metadata.grid_latitude,
            "grid_longitude": snapshot.model_metadata.grid_longitude,
            "elevation_m": snapshot.model_metadata.elevation_m,
            "timezone": snapshot.model_metadata.timezone,
            "cell_id": snapshot.model_metadata.cell_id,
        }
    if snapshot.summary is not None:
        payload["summary"] = {
            "forecast_hours": snapshot.summary.forecast_hours,
            "total_precipitation_mm": snapshot.summary.total_precipitation_mm,
            "max_hourly_precipitation_mm": snapshot.summary.max_hourly_precipitation_mm,
            "max_probability_pct": snapshot.summary.max_probability_pct,
            "valid_hours": snapshot.summary.valid_hours,
            "is_complete": snapshot.summary.is_complete,
        }

    return {
        "cell_id": cell_id.strip(),
        "observed_at": observed_at,
        "precipitation_mm": precipitation_mm,
        "rain_mm": rain_mm,
        "precipitation_probability": precipitation_probability,
        "source": WEATHER_FORECAST_SOURCE,
        "payload": payload,
    }


async def persist_weather_snapshot(
    cell_id: str,
    snapshot: RainfallResponse,
) -> bool:
    """Persist a validated forecast snapshot into PostgreSQL weather_observations idempotently.

    Returns True if a new row was inserted, False if skipped (invalid, duplicate, or DB error).
    Never raises database errors to callers and never logs connection details.
    """
    if not db_client.is_available:
        return False

    record = extract_weather_observation(cell_id, snapshot)
    if record is None:
        logger.debug(
            "Skipped persisting weather snapshot for cell '%s': invalid or incomplete forecast payload.",
            cell_id,
        )
        return False

    try:
        async with db_client.acquire() as conn:
            status_tag = await conn.execute(
                _INSERT_WEATHER_OBSERVATION_SQL,
                record["cell_id"],
                record["observed_at"],
                record["precipitation_mm"],
                record["rain_mm"],
                record["precipitation_probability"],
                record["source"],
                json.dumps(record["payload"]),
            )
        inserted = isinstance(status_tag, str) and status_tag.endswith(" 1")
        if inserted:
            logger.info(
                "Persisted forecast snapshot to weather_observations: cell=%s observed_at=%s source=%s",
                record["cell_id"],
                record["observed_at"].isoformat(),
                record["source"],
            )
        else:
            logger.debug(
                "Duplicate forecast snapshot ignored: cell=%s observed_at=%s source=%s",
                record["cell_id"],
                record["observed_at"].isoformat(),
                record["source"],
            )
        return inserted
    except (asyncpg.PostgresError, OSError, RuntimeError, ValueError, TypeError) as exc:
        logger.warning(
            "Failed to persist weather snapshot for cell '%s': %s",
            record["cell_id"],
            type(exc).__name__,
        )
        return False


class WeatherScheduler:
    """Manages scheduled periodic weather ingestion for Navi Mumbai pilot nodes."""

    def __init__(self) -> None:
        self._task: Optional[asyncio.Task] = None
        self._running: bool = False
        self._worker_id: str = str(uuid.uuid4())
        self._last_refresh_time: Optional[datetime] = None
        # Single-process guard used only when REDIS_URL is unconfigured and DB is available.
        self._local_lock = asyncio.Lock()

    def _is_redis_configured(self) -> bool:
        return bool(settings.REDIS_URL and settings.REDIS_URL.strip())

    def _can_run_single_process(self) -> bool:
        return (
            not weather_redis_client.is_available
            and not self._is_redis_configured()
            and db_client.is_available
        )

    @property
    def is_running(self) -> bool:
        """Check if scheduler background loop is running."""
        return self._running and self._task is not None and not self._task.done()

    async def start(self) -> None:
        """Start the background ingestion scheduler task."""
        if self.is_running:
            logger.debug("WeatherScheduler is already running.")
            return

        if not settings.WEATHER_SCHEDULER_ENABLED:
            logger.info("WeatherScheduler is disabled via WEATHER_SCHEDULER_ENABLED.")
            return

        self._running = True
        self._task = asyncio.create_task(self._scheduler_loop(), name="varsha-weather-scheduler")
        logger.info("WeatherScheduler background task started [worker_id=%s].", self._worker_id)

    async def stop(self) -> None:
        """Gracefully stop the background ingestion scheduler."""
        self._running = False
        if self._task is not None and not self._task.done():
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
            logger.info("WeatherScheduler background task terminated cleanly.")
        self._task = None

    async def refresh_cell(
        self,
        cell: PilotCell,
        client: Optional[httpx.AsyncClient] = None,
        forecast_hours: int = 24,
    ) -> Optional[RainfallResponse]:
        """Fetch upstream weather for a single pilot cell, normalize, and store in Redis."""
        result, _ = await self._refresh_cell_with_status(
            cell, client=client, forecast_hours=forecast_hours
        )
        return result

    async def _refresh_cell_with_status(
        self,
        cell: PilotCell,
        client: Optional[httpx.AsyncClient] = None,
        forecast_hours: int = 24,
    ) -> Tuple[Optional[RainfallResponse], bool]:
        """Fetch a single cell and return (snapshot_or_none, hit_http_429)."""
        redis_available = weather_redis_client.is_available
        single_process_mode = self._can_run_single_process()
        if not redis_available and not single_process_mode:
            logger.warning(
                "Refresh for cell '%s' skipped: Redis is unavailable and distributed coordination cannot be guaranteed.",
                cell.cell_id,
            )
            return None, False

        now_utc = datetime.now(timezone.utc)
        cache_key = open_meteo_provider.cache.make_key(
            cell.latitude, cell.longitude, forecast_hours
        )

        # Check existing failure cooldown (per-cell)
        active_failure = open_meteo_provider.cache.get_failure(cache_key, now=now_utc)
        if active_failure is not None:
            logger.warning(
                "Skipping scheduled refresh for cell '%s' due to active failure cooldown: %s",
                cell.cell_id,
                active_failure[0],
            )
            return None, False

        # Check global cooldown (Redis shared first, then local in-memory fallback)
        global_cooldown_err = await get_active_global_cooldown(
            open_meteo_provider.cache, now=now_utc
        )
        if global_cooldown_err is not None:
            logger.warning(
                "Skipping scheduled refresh for cell '%s': global cooldown active: %s",
                cell.cell_id,
                global_cooldown_err,
            )
            return None, False

        should_close = False
        if client is None:
            client = httpx.AsyncClient(timeout=open_meteo_provider.timeout_seconds)
            should_close = True

        daily_calls: Optional[int] = None
        try:
            params = open_meteo_provider.build_query_params(
                cell.latitude, cell.longitude, forecast_hours
            )
            headers = {"User-Agent": "VARSHA-Scheduled-Ingestion/0.1"}
            daily_calls = await weather_redis_client.increment_daily_open_meteo_calls(
                now=now_utc
            )
            logger.info("Scheduled refresh: Fetching Open-Meteo for cell '%s' (%s, %s)", cell.cell_id, cell.latitude, cell.longitude)
            resp = await client.get(open_meteo_provider.base_url, params=params, headers=headers)
            resp.raise_for_status()
            log_open_meteo_attempt(
                cell_id=cell.cell_id,
                now_utc=now_utc,
                daily_calls=daily_calls,
                status_code=resp.status_code,
                success=True,
                rate_limited=False,
            )

            raw_json = resp.json()
            parsed = parse_open_meteo_response(
                raw_data=raw_json,
                requested_lat=cell.latitude,
                requested_lon=cell.longitude,
                forecast_hours=forecast_hours,
                endpoint_url=str(resp.url),
                retrieved_at=now_utc,
                is_cached=False,
                is_stale=False,
            )

            # Enrich model metadata with cell identifier
            if parsed.model_metadata is not None:
                parsed.model_metadata.cell_id = cell.cell_id

            # 1. Store in shared Redis layer (non-fatal if Redis write fails)
            if weather_redis_client.is_available:
                try:
                    await weather_redis_client.set_snapshot(cell.cell_id, parsed)
                except Exception as exc:
                    logger.warning(
                        "Redis snapshot write failed for cell '%s': %s. Continuing with persistence.",
                        cell.cell_id,
                        type(exc).__name__,
                    )

            # 2. Update local in-memory fallback cache
            open_meteo_provider.cache.set(cache_key, parsed, str(resp.url), cached_at=now_utc)

            # 3. Persist forecast snapshot to PostgreSQL weather_observations (non-fatal)
            await persist_weather_snapshot(cell.cell_id, parsed)

            logger.info("Successfully refreshed weather snapshot for cell '%s'.", cell.cell_id)
            return parsed, False

        except httpx.HTTPStatusError as exc:
            resp = exc.response
            status_code = resp.status_code if resp is not None else 0
            try:
                full_text = resp.text or "" if resp is not None else ""
            except Exception:
                full_text = ""
            logged_body = full_text[:200]
            rl_headers = extract_rate_limit_headers(resp)
            log_open_meteo_attempt(
                cell_id=cell.cell_id,
                now_utc=now_utc,
                daily_calls=daily_calls,
                status_code=status_code or None,
                success=False,
                rate_limited=status_code == 429,
                retry_after=rl_headers.get("retry-after"),
                rate_limit_headers=rl_headers or None,
            )
            safe_err = f"Upstream forecast request failed: HTTP {status_code}"
            logger.warning(
                "Scheduled refresh HTTP error for cell '%s': status=%s body=%s",
                cell.cell_id,
                status_code,
                logged_body,
            )

            if status_code == 429:
                await register_429_cooldown(
                    cache=open_meteo_provider.cache,
                    cache_key=cache_key,
                    response=resp,
                    raw_text=full_text,
                    now_utc=now_utc,
                    safe_err=safe_err,
                    daily_call_count=daily_calls,
                )
                return None, True
            open_meteo_provider.cache.set_failure(
                cache_key, safe_err, failed_at=now_utc
            )
            # CRITICAL: Preserve existing valid snapshot in Redis upon failure
            return None, False

        except Exception as exc:
            log_open_meteo_attempt(
                cell_id=cell.cell_id,
                now_utc=now_utc,
                daily_calls=daily_calls,
                status_code=None,
                success=False,
                rate_limited=False,
            )
            safe_err = f"Upstream forecast request failed: {type(exc).__name__}"
            logger.warning("Scheduled refresh error for cell '%s': %s", cell.cell_id, type(exc).__name__)
            open_meteo_provider.cache.set_failure(cache_key, safe_err, failed_at=now_utc)
            # CRITICAL: Preserve existing valid snapshot in Redis upon failure
            return None, False

        finally:
            if should_close:
                await client.aclose()

    async def _refresh_all_cells_unlocked(
        self,
        client: Optional[httpx.AsyncClient] = None,
        cells: Optional[List[PilotCell]] = None,
    ) -> int:
        target_cells = cells if cells is not None else get_all_cells()
        now_utc = datetime.now(timezone.utc)

        # Skip entire cycle immediately if a global cooldown is already active
        global_cooldown_err = await get_active_global_cooldown(
            open_meteo_provider.cache, now=now_utc
        )
        if global_cooldown_err is not None:
            logger.warning(
                "Skipping scheduled weather refresh cycle (%d cells): global cooldown active: %s",
                len(target_cells),
                global_cooldown_err,
            )
            return 0

        logger.info("Starting scheduled weather refresh for %d Navi Mumbai pilot cells.", len(target_cells))
        success_count = 0

        for cell in target_cells:
            # Renew distributed lock lease before processing each cell
            if weather_redis_client.is_available:
                await weather_redis_client.renew_lock(
                    SCHEDULER_LOCK_KEY, self._worker_id, timeout_ms=SCHEDULER_LOCK_TTL_MS
                )
            result, rate_limited = (
                await self._refresh_cell_with_status(cell, client=client)
                if client is not None
                else await self._refresh_cell_with_status(cell)
            )
            if result is not None:
                success_count += 1
            elif rate_limited:
                logger.warning(
                    "Stopping remaining cells in refresh cycle after HTTP 429 on cell '%s'.",
                    cell.cell_id,
                )
                break
            # Micro-pause between cells to avoid burst requests to Open-Meteo
            await asyncio.sleep(0.5)

        self._last_refresh_time = datetime.now(timezone.utc)
        logger.info(
            "Scheduled weather refresh complete: %d/%d cells refreshed.",
            success_count,
            len(target_cells),
        )
        return success_count

    async def refresh_all_cells(self, client: Optional[httpx.AsyncClient] = None) -> int:
        """Execute scheduled weather ingestion for all registered pilot cells.

        Returns count of successfully refreshed cells.
        """
        if weather_redis_client.is_available:
            return await self._refresh_all_cells_unlocked(client=client)

        if self._can_run_single_process():
            if self._local_lock.locked():
                logger.debug("Local single-process scheduler lock already held. Skipping refresh.")
                return 0
            async with self._local_lock:
                logger.info("Running scheduled weather refresh in single-process mode (REDIS_URL not configured).")
                return await self._refresh_all_cells_unlocked(client=client)

        logger.warning(
            "Scheduled refresh skipped: Redis is unavailable and distributed coordination cannot be guaranteed."
        )
        return 0

    async def _get_latest_db_observation_times(self) -> Dict[str, datetime]:
        if not db_client.is_available:
            return {}
        try:
            async with db_client.acquire() as conn:
                rows = await conn.fetch(_GET_LATEST_OBSERVATIONS_SQL, WEATHER_FORECAST_SOURCE)
            latest: Dict[str, datetime] = {}
            for row in rows:
                ts = row["last_observed_at"]
                if isinstance(ts, datetime):
                    latest[row["cell_id"]] = (
                        ts.replace(tzinfo=timezone.utc)
                        if ts.tzinfo is None
                        else ts.astimezone(timezone.utc)
                    )
            return latest
        except (asyncpg.PostgresError, OSError, RuntimeError) as exc:
            logger.warning("Failed to query latest weather observations: %s", type(exc).__name__)
            return {}

    async def check_and_initialize_snapshots(self) -> None:
        """Check if any pilot cells are missing or outdated in Redis/DB, and refresh them immediately."""
        redis_available = weather_redis_client.is_available
        single_process_mode = self._can_run_single_process()
        if not redis_available and not single_process_mode:
            logger.warning(
                "Startup snapshot recovery skipped: Redis is unavailable and distributed coordination cannot be guaranteed."
            )
            return

        cells = get_all_cells()
        cells_to_refresh: List[PilotCell] = []
        now_utc = datetime.now(timezone.utc)
        refresh_threshold = settings.WEATHER_REFRESH_INTERVAL_MINUTES * 60

        if redis_available:
            for cell in cells:
                snapshot = await weather_redis_client.get_snapshot(cell.cell_id)
                if snapshot is None:
                    cells_to_refresh.append(cell)
                else:
                    retrieved = snapshot.provider.retrieved_at
                    if retrieved is not None:
                        retrieved_utc = (
                            retrieved.replace(tzinfo=timezone.utc)
                            if retrieved.tzinfo is None
                            else retrieved.astimezone(timezone.utc)
                        )
                        age = (now_utc - retrieved_utc).total_seconds()
                        if age > refresh_threshold:
                            cells_to_refresh.append(cell)
                    else:
                        cells_to_refresh.append(cell)

            if not cells_to_refresh:
                logger.info("Startup check: all %d pilot cells are present and fresh in Redis.", len(cells))
                return

            logger.info(
                "Startup recovery: %d pilot cells missing or outdated in Redis. Refreshing...",
                len(cells_to_refresh),
            )
            locked = await weather_redis_client.acquire_lock(
                SCHEDULER_LOCK_KEY, self._worker_id, timeout_ms=SCHEDULER_LOCK_TTL_MS
            )
            if locked:
                try:
                    await self._refresh_all_cells_unlocked(cells=cells_to_refresh)
                finally:
                    await weather_redis_client.release_lock(SCHEDULER_LOCK_KEY, self._worker_id)
            else:
                logger.debug("Scheduler lock held by another worker during startup recovery. Skipping.")
            return

        # Single-process DB-only mode (REDIS_URL not configured, DB available)
        latest_times = await self._get_latest_db_observation_times()
        for cell in cells:
            last_obs = latest_times.get(cell.cell_id)
            if last_obs is None or (now_utc - last_obs).total_seconds() > refresh_threshold:
                cells_to_refresh.append(cell)

        if not cells_to_refresh:
            logger.info("Startup check: all %d pilot cells have recent weather_observations rows.", len(cells))
            return

        if self._local_lock.locked():
            logger.debug("Local single-process scheduler lock already held during startup recovery. Skipping.")
            return

        logger.info(
            "Startup recovery (single-process mode): %d pilot cells missing or outdated in DB. Refreshing...",
            len(cells_to_refresh),
        )
        async with self._local_lock:
            await self._refresh_all_cells_unlocked(cells=cells_to_refresh)

    async def _scheduler_loop(self) -> None:
        """Main periodic loop. Checks interval, coordinates lock, and triggers ingestion."""
        # 1. Initial cold-start check on startup
        try:
            await self.check_and_initialize_snapshots()
        except Exception as exc:
            logger.warning("Error during initial weather snapshot check: %s", type(exc).__name__)

        # 2. Main periodic loop
        interval_seconds = max(60, settings.WEATHER_REFRESH_INTERVAL_MINUTES * 60)
        logger.info(
            "WeatherScheduler entering periodic loop (interval: %d minutes).",
            settings.WEATHER_REFRESH_INTERVAL_MINUTES,
        )

        while self._running:
            try:
                # Sleep in short increments to allow fast shutdown cancellation
                elapsed = 0
                check_interval = 10  # check every 10 seconds
                while elapsed < interval_seconds and self._running:
                    await asyncio.sleep(min(check_interval, interval_seconds - elapsed))
                    elapsed += check_interval

                if not self._running:
                    break

                # Attempt distributed Redis lease lock when Redis is available
                if weather_redis_client.is_available:
                    locked = await weather_redis_client.acquire_lock(
                        SCHEDULER_LOCK_KEY, self._worker_id, timeout_ms=SCHEDULER_LOCK_TTL_MS
                    )
                    if locked:
                        try:
                            logger.info("Acquired scheduler lock. Executing periodic ingestion.")
                            await asyncio.wait_for(self._refresh_all_cells_unlocked(), timeout=75.0)
                        except asyncio.TimeoutError:
                            logger.warning("Scheduled refresh cycle exceeded 75.0s bounded execution deadline.")
                        finally:
                            await weather_redis_client.release_lock(SCHEDULER_LOCK_KEY, self._worker_id)
                    else:
                        logger.debug("Scheduler lock held by another worker. Skipping this cycle.")
                elif self._can_run_single_process():
                    if self._local_lock.locked():
                        logger.debug("Local scheduler lock held. Skipping this cycle.")
                    else:
                        async with self._local_lock:
                            try:
                                logger.info("Executing periodic ingestion in single-process mode (no Redis).")
                                await asyncio.wait_for(self._refresh_all_cells_unlocked(), timeout=75.0)
                            except asyncio.TimeoutError:
                                logger.warning("Scheduled refresh cycle exceeded 75.0s bounded execution deadline.")
                else:
                    logger.warning(
                        "Skipping periodic ingestion: Redis unavailable and single-process DB fallback ineligible."
                    )

            except asyncio.CancelledError:
                break
            except Exception as exc:
                logger.error("Unexpected error in WeatherScheduler loop: %s", type(exc).__name__)
                await asyncio.sleep(10)


# Global singleton scheduler
weather_scheduler = WeatherScheduler()
