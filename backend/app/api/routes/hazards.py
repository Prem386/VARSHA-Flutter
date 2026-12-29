"""Community hazard report creation and geographic retrieval routes."""
import logging
from typing import Any, List, Optional
from uuid import UUID

import asyncpg
from fastapi import APIRouter, Depends, HTTPException, Query, status

from app.core.auth import AuthenticatedUser, get_current_user, get_optional_current_user
from app.db.client import db_client
from app.schemas.hazards import (
    DEFAULT_LIST_LIMIT,
    DEFAULT_RADIUS_METERS,
    MAX_LIST_LIMIT,
    MAX_RADIUS_METERS,
    HazardReportCreate,
    HazardReportListResponse,
    HazardReportResponse,
    HazardStatus,
    HazardStatusHistoryItem,
    HazardStatusHistoryResponse,
    HazardStatusUpdateRequest,
    HazardStatusUpdateResponse,
    HazardVoteRequest,
    HazardVoteResponse,
)

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/hazards", tags=["hazards"])

_INSERT_HAZARD_SQL = """
INSERT INTO hazard_reports (
    hazard_type,
    severity,
    status,
    description,
    location,
    reporter_user_id,
    source,
    created_at,
    updated_at
)
VALUES (
    $1,
    $2,
    'active',
    $3,
    ST_SetSRID(ST_MakePoint($4, $5), 4326)::geography,
    $6,
    'community',
    NOW(),
    NOW()
)
RETURNING
    id,
    hazard_type,
    severity,
    status,
    description,
    ST_Y(location::geometry) AS latitude,
    ST_X(location::geometry) AS longitude,
    created_at,
    expires_at
"""


def _row_to_response(row: Any) -> HazardReportResponse:
    return HazardReportResponse(
        id=row["id"],
        hazard_type=row["hazard_type"],
        severity=row["severity"],
        status=row["status"],
        description=row["description"],
        latitude=row["latitude"],
        longitude=row["longitude"],
        created_at=row["created_at"],
        expires_at=row["expires_at"],
    )


@router.post(
    "",
    response_model=HazardReportResponse,
    status_code=status.HTTP_201_CREATED,
    summary="Create Community Hazard Report",
    description=(
        "Creates an active community hazard report stored as a PostGIS geography point. "
        "Requires a valid Supabase Bearer access token."
    ),
    responses={
        401: {"description": "Missing, invalid, or expired authentication token."},
        422: {"description": "Invalid hazard payload or coordinates outside pilot bounds."},
        503: {"description": "Database or authentication service unavailable."},
    },
)
async def create_hazard(
    payload: HazardReportCreate,
    current_user: AuthenticatedUser = Depends(get_current_user),
) -> HazardReportResponse:
    if not db_client.is_available:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        )

    try:
        async with db_client.acquire() as conn:
            row = await conn.fetchrow(
                _INSERT_HAZARD_SQL,
                payload.hazard_type,
                payload.severity,
                payload.description,
                payload.longitude,
                payload.latitude,
                current_user.user_id,
            )
    except (asyncpg.PostgresError, OSError, RuntimeError) as exc:
        logger.warning("Failed to insert hazard report: %s", type(exc).__name__)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        ) from exc

    if row is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        )
    return _row_to_response(row)


@router.get(
    "",
    response_model=HazardReportListResponse,
    summary="List Community Hazard Reports",
    description=(
        "Public radius-based lookup using PostGIS ST_DWithin on the geography GiST index. "
        "Returns active, non-expired reports by default."
    ),
    responses={
        422: {"description": "Invalid coordinate, radius, status, or limit parameters."},
        503: {"description": "Database unavailable."},
    },
)
async def list_hazards(
    lat: float = Query(
        ...,
        ge=-90.0,
        le=90.0,
        allow_inf_nan=False,
        description="Center latitude in decimal degrees.",
    ),
    lon: float = Query(
        ...,
        ge=-180.0,
        le=180.0,
        allow_inf_nan=False,
        description="Center longitude in decimal degrees.",
    ),
    radius_m: float = Query(
        default=DEFAULT_RADIUS_METERS,
        gt=0.0,
        le=MAX_RADIUS_METERS,
        allow_inf_nan=False,
        description="Search radius in meters (default 5000, max 50000).",
    ),
    limit: int = Query(
        default=DEFAULT_LIST_LIMIT,
        ge=1,
        le=MAX_LIST_LIMIT,
        description="Maximum number of reports to return.",
    ),
    include_expired: bool = Query(
        default=False,
        description="Include reports whose expires_at timestamp is in the past.",
    ),
    report_status: Optional[HazardStatus] = Query(
        default="active",
        alias="status",
        description="Filter reports by status (defaults to 'active').",
    ),
) -> HazardReportListResponse:
    if not db_client.is_available:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        )

    # ponytail: inline SQL builder, extract query layer only if filters grow complex
    conditions = [
        "ST_DWithin(location, ST_SetSRID(ST_MakePoint($1, $2), 4326)::geography, $3)"
    ]
    params: List[Any] = [lon, lat, radius_m]

    if report_status is not None:
        params.append(report_status)
        conditions.append(f"status = ${len(params)}")

    if not include_expired:
        conditions.append("(expires_at IS NULL OR expires_at > NOW())")

    params.append(limit)
    limit_param = f"${len(params)}"
    where_clause = " AND ".join(conditions)
    query = f"""
        SELECT
            id,
            hazard_type,
            severity,
            status,
            description,
            ST_Y(location::geometry) AS latitude,
            ST_X(location::geometry) AS longitude,
            created_at,
            expires_at
        FROM hazard_reports
        WHERE {where_clause}
        ORDER BY created_at DESC
        LIMIT {limit_param}
    """

    try:
        async with db_client.acquire() as conn:
            rows = await conn.fetch(query, *params)
    except (asyncpg.PostgresError, OSError, RuntimeError) as exc:
        logger.warning("Failed to fetch hazard reports: %s", type(exc).__name__)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        ) from exc

    hazards = [_row_to_response(row) for row in rows]
    return HazardReportListResponse(total=len(hazards), hazards=hazards)


_VOTE_VALUE_MAP = {"confirm": 1, "clear": -1}
_VOTE_NAME_MAP = {1: "confirm", -1: "clear"}

_GET_REPORT_STATUS_SQL = """
SELECT id, status, reporter_user_id
FROM hazard_reports
WHERE id = $1
"""

_GET_USER_VOTE_SQL = """
SELECT vote
FROM hazard_votes
WHERE report_id = $1 AND voter_user_id = $2
"""

_LOCK_REPORT_SQL = """
SELECT id, status
FROM hazard_reports
WHERE id = $1
FOR UPDATE
"""

_GET_EXISTING_VOTE_SQL = """
SELECT vote
FROM hazard_votes
WHERE report_id = $1 AND voter_user_id = $2
FOR UPDATE
"""

_INSERT_VOTE_SQL = """
INSERT INTO hazard_votes (report_id, voter_user_id, vote, created_at, updated_at)
VALUES ($1, $2, $3, NOW(), NOW())
"""

_UPDATE_VOTE_SQL = """
UPDATE hazard_votes
SET vote = $3, updated_at = NOW()
WHERE report_id = $1 AND voter_user_id = $2
"""

_COUNT_VOTES_SQL = """
SELECT
    COUNT(*) FILTER (WHERE vote = 1) AS confirmation_count,
    COUNT(*) FILTER (WHERE vote = -1) AS clearing_count
FROM hazard_votes
WHERE report_id = $1
"""

_UPDATE_REPORT_COUNTS_SQL = """
UPDATE hazard_reports
SET upvotes = $2, downvotes = $3, updated_at = NOW()
WHERE id = $1
"""


@router.get(
    "/{report_id}/votes",
    response_model=HazardVoteResponse,
    summary="Get Community Hazard Vote Summary",
    description=(
        "Returns aggregate confirmation/clearing counts for a hazard report and, "
        "when a valid Bearer token is provided, the caller's own vote."
    ),
    responses={
        401: {"description": "Invalid or expired authentication token."},
        404: {"description": "Hazard report not found."},
        422: {"description": "Invalid report ID."},
        503: {"description": "Database or authentication service unavailable."},
    },
)
async def get_hazard_votes(
    report_id: UUID,
    current_user: Optional[AuthenticatedUser] = Depends(get_optional_current_user),
) -> HazardVoteResponse:
    if not db_client.is_available:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        )

    try:
        async with db_client.acquire() as conn:
            report = await conn.fetchrow(_GET_REPORT_STATUS_SQL, report_id)
            if report is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Hazard report not found.",
                )

            counts = await conn.fetchrow(_COUNT_VOTES_SQL, report_id)
            confirmation_count = int(counts["confirmation_count"]) if counts else 0
            clearing_count = int(counts["clearing_count"]) if counts else 0

            current_user_vote: Optional[str] = None
            if current_user is not None:
                user_vote_row = await conn.fetchrow(
                    _GET_USER_VOTE_SQL,
                    report_id,
                    current_user.user_id,
                )
                if user_vote_row is not None:
                    current_user_vote = _VOTE_NAME_MAP.get(int(user_vote_row["vote"]))
            is_owner = (
                current_user is not None
                and report["reporter_user_id"] == current_user.user_id
            )
    except HTTPException:
        raise
    except (asyncpg.PostgresError, OSError, RuntimeError) as exc:
        logger.warning("Failed to fetch hazard vote summary: %s", type(exc).__name__)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        ) from exc

    return HazardVoteResponse(
        report_id=report_id,
        current_user_vote=current_user_vote,
        confirmation_count=confirmation_count,
        clearing_count=clearing_count,
        status=report["status"],
        is_owner=is_owner,
    )


@router.post(
    "/{report_id}/vote",
    response_model=HazardVoteResponse,
    summary="Vote on Community Hazard Report",
    description=(
        "Submit or change the authenticated user's vote ('confirm' or 'clear') "
        "for an active hazard report."
    ),
    responses={
        401: {"description": "Missing, invalid, or expired authentication token."},
        404: {"description": "Hazard report not found."},
        409: {"description": "Report is not active and cannot accept votes."},
        422: {"description": "Invalid report ID or vote value."},
        503: {"description": "Database or authentication service unavailable."},
    },
)
async def vote_hazard(
    report_id: UUID,
    payload: HazardVoteRequest,
    current_user: AuthenticatedUser = Depends(get_current_user),
) -> HazardVoteResponse:
    if not db_client.is_available:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        )

    vote_value = _VOTE_VALUE_MAP[payload.vote]

    try:
        async with db_client.acquire() as conn:
            async with conn.transaction():
                report = await conn.fetchrow(_LOCK_REPORT_SQL, report_id)
                if report is None:
                    raise HTTPException(
                        status_code=status.HTTP_404_NOT_FOUND,
                        detail="Hazard report not found.",
                    )

                report_status = report["status"]
                if report_status != "active":
                    raise HTTPException(
                        status_code=status.HTTP_409_CONFLICT,
                        detail="Only active hazard reports accept votes.",
                    )

                existing = await conn.fetchrow(
                    _GET_EXISTING_VOTE_SQL,
                    report_id,
                    current_user.user_id,
                )
                vote_changed = False
                if existing is None:
                    await conn.execute(
                        _INSERT_VOTE_SQL,
                        report_id,
                        current_user.user_id,
                        vote_value,
                    )
                    vote_changed = True
                elif existing["vote"] != vote_value:
                    await conn.execute(
                        _UPDATE_VOTE_SQL,
                        report_id,
                        current_user.user_id,
                        vote_value,
                    )
                    vote_changed = True

                # ponytail: recount from hazard_votes under parent row lock so counts never drift
                counts = await conn.fetchrow(_COUNT_VOTES_SQL, report_id)
                confirmation_count = int(counts["confirmation_count"]) if counts else 0
                clearing_count = int(counts["clearing_count"]) if counts else 0

                if vote_changed:
                    await conn.execute(
                        _UPDATE_REPORT_COUNTS_SQL,
                        report_id,
                        confirmation_count,
                        clearing_count,
                    )
    except HTTPException:
        raise
    except (asyncpg.PostgresError, OSError, RuntimeError) as exc:
        logger.warning("Failed to record hazard vote: %s", type(exc).__name__)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        ) from exc

    return HazardVoteResponse(
        report_id=report_id,
        current_user_vote=payload.vote,
        confirmation_count=confirmation_count,
        clearing_count=clearing_count,
        status=report_status,
    )


_ALLOWED_STATUS_TRANSITIONS = {
    "active": {"resolved", "dismissed"},
}

_LOCK_REPORT_FOR_STATUS_SQL = """
SELECT id, status, reporter_user_id
FROM hazard_reports
WHERE id = $1
FOR UPDATE
"""

_UPDATE_REPORT_STATUS_SQL = """
UPDATE hazard_reports
SET
    status = $2,
    resolved_at = CASE WHEN $2 = 'resolved' THEN NOW() ELSE resolved_at END,
    updated_at = NOW()
WHERE id = $1
RETURNING updated_at
"""

_INSERT_STATUS_HISTORY_SQL = """
INSERT INTO hazard_status_history (
    report_id,
    from_status,
    to_status,
    reason,
    changed_by,
    changed_at
)
VALUES ($1, $2, $3, $4, $5, $6)
"""

_CHECK_REPORT_EXISTS_SQL = """
SELECT id FROM hazard_reports WHERE id = $1
"""

_LIST_STATUS_HISTORY_SQL = """
SELECT
    id,
    from_status,
    to_status,
    reason,
    changed_by,
    changed_at
FROM hazard_status_history
WHERE report_id = $1
ORDER BY changed_at ASC, id ASC
"""


@router.patch(
    "/{report_id}/status",
    response_model=HazardStatusUpdateResponse,
    summary="Update Hazard Report Status",
    description=(
        "Allows the authenticated report owner to resolve or dismiss an active report. "
        "Records status history atomically in the same database transaction."
    ),
    responses={
        401: {"description": "Missing, invalid, or expired authentication token."},
        403: {"description": "Caller does not own this hazard report."},
        404: {"description": "Hazard report not found."},
        409: {"description": "Invalid or disallowed status transition."},
        422: {"description": "Invalid report ID, status, or reason."},
        503: {"description": "Database or authentication service unavailable."},
    },
)
async def update_hazard_status(
    report_id: UUID,
    payload: HazardStatusUpdateRequest,
    current_user: AuthenticatedUser = Depends(get_current_user),
) -> HazardStatusUpdateResponse:
    if not db_client.is_available:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        )

    try:
        async with db_client.acquire() as conn:
            async with conn.transaction():
                report = await conn.fetchrow(_LOCK_REPORT_FOR_STATUS_SQL, report_id)
                if report is None:
                    raise HTTPException(
                        status_code=status.HTTP_404_NOT_FOUND,
                        detail="Hazard report not found.",
                    )

                owner_id = report["reporter_user_id"]
                if owner_id is None or owner_id != current_user.user_id:
                    raise HTTPException(
                        status_code=status.HTTP_403_FORBIDDEN,
                        detail="Only the report owner can update its status.",
                    )

                from_status = report["status"]
                to_status = payload.status
                allowed = _ALLOWED_STATUS_TRANSITIONS.get(from_status, set())
                if to_status not in allowed:
                    raise HTTPException(
                        status_code=status.HTTP_409_CONFLICT,
                        detail=f"Invalid status transition from '{from_status}' to '{to_status}'.",
                    )

                updated = await conn.fetchrow(
                    _UPDATE_REPORT_STATUS_SQL,
                    report_id,
                    to_status,
                )
                if updated is None:
                    raise HTTPException(
                        status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                        detail="Database unavailable.",
                    )
                updated_at = updated["updated_at"]

                await conn.execute(
                    _INSERT_STATUS_HISTORY_SQL,
                    report_id,
                    from_status,
                    to_status,
                    payload.reason,
                    current_user.user_id,
                    updated_at,
                )
    except HTTPException:
        raise
    except (asyncpg.PostgresError, OSError, RuntimeError) as exc:
        logger.warning("Failed to update hazard status: %s", type(exc).__name__)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        ) from exc

    return HazardStatusUpdateResponse(
        report_id=report_id,
        previous_status=from_status,
        status=to_status,
        updated_at=updated_at,
    )


@router.get(
    "/{report_id}/history",
    response_model=HazardStatusHistoryResponse,
    summary="Get Hazard Report Status History",
    description="Returns chronological status transitions for a hazard report.",
    responses={
        404: {"description": "Hazard report not found."},
        422: {"description": "Invalid report ID."},
        503: {"description": "Database unavailable."},
    },
)
async def get_hazard_history(report_id: UUID) -> HazardStatusHistoryResponse:
    if not db_client.is_available:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        )

    try:
        async with db_client.acquire() as conn:
            exists = await conn.fetchrow(_CHECK_REPORT_EXISTS_SQL, report_id)
            if exists is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Hazard report not found.",
                )
            rows = await conn.fetch(_LIST_STATUS_HISTORY_SQL, report_id)
    except HTTPException:
        raise
    except (asyncpg.PostgresError, OSError, RuntimeError) as exc:
        logger.warning("Failed to fetch hazard status history: %s", type(exc).__name__)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database unavailable.",
        ) from exc

    items = [
        HazardStatusHistoryItem(
            id=row["id"],
            from_status=row["from_status"],
            to_status=row["to_status"],
            changed_by=row["changed_by"],
            reason=row["reason"],
            changed_at=row["changed_at"],
        )
        for row in rows
    ]
    return HazardStatusHistoryResponse(
        report_id=report_id,
        total=len(items),
        history=items,
    )
