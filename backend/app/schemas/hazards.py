"""Schemas for community hazard report creation and retrieval."""
from datetime import datetime
from typing import List, Literal, Optional, Self
from uuid import UUID

from pydantic import BaseModel, Field, field_validator, model_validator

from app.services.weather.grid import NAVI_MUMBAI_BOUNDS, is_within_pilot_region

HazardType = Literal[
    "waterlogging",
    "flooded_underpass",
    "submerged_road",
    "traffic_obstruction",
]
HazardSeverity = Literal["low", "medium", "high"]
HazardStatus = Literal["active", "resolved", "expired", "dismissed"]
HazardVoteType = Literal["confirm", "clear"]

MAX_DESCRIPTION_LENGTH = 500
MAX_REASON_LENGTH = 300
DEFAULT_RADIUS_METERS = 5000.0
MAX_RADIUS_METERS = 50000.0
DEFAULT_LIST_LIMIT = 50
MAX_LIST_LIMIT = 200


class HazardReportCreate(BaseModel):
    """Request payload for creating a community hazard report."""

    hazard_type: HazardType
    severity: HazardSeverity
    latitude: float = Field(..., ge=-90.0, le=90.0, allow_inf_nan=False)
    longitude: float = Field(..., ge=-180.0, le=180.0, allow_inf_nan=False)
    description: Optional[str] = Field(default=None, max_length=MAX_DESCRIPTION_LENGTH)

    @field_validator("description")
    @classmethod
    def normalize_description(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return None
        cleaned = value.strip()
        return cleaned or None

    @model_validator(mode="after")
    def validate_pilot_bounds(self) -> Self:
        if not is_within_pilot_region(self.latitude, self.longitude):
            raise ValueError(
                "Coordinates must fall within the Navi Mumbai pilot bounds "
                f"(lat {NAVI_MUMBAI_BOUNDS['min_lat']}..{NAVI_MUMBAI_BOUNDS['max_lat']}, "
                f"lon {NAVI_MUMBAI_BOUNDS['min_lon']}..{NAVI_MUMBAI_BOUNDS['max_lon']})."
            )
        return self


class HazardReportResponse(BaseModel):
    """Public representation of a community hazard report."""

    id: UUID
    hazard_type: HazardType
    severity: HazardSeverity
    status: HazardStatus
    description: Optional[str] = None
    latitude: float
    longitude: float
    created_at: datetime
    expires_at: Optional[datetime] = None


class HazardReportListResponse(BaseModel):
    """Response envelope for geographic hazard report queries."""

    total: int
    hazards: List[HazardReportResponse]


class HazardVoteRequest(BaseModel):
    """Request payload for submitting or updating a hazard vote."""

    vote: HazardVoteType


class HazardVoteResponse(BaseModel):
    """Result of submitting a vote or fetching the vote summary for a hazard report."""

    report_id: UUID
    current_user_vote: Optional[HazardVoteType] = None
    confirmation_count: int
    clearing_count: int
    status: HazardStatus
    is_owner: Optional[bool] = None


class HazardStatusUpdateRequest(BaseModel):
    """Request payload for updating a hazard report's status."""

    status: HazardStatus
    reason: Optional[str] = Field(default=None, max_length=MAX_REASON_LENGTH)

    @field_validator("reason")
    @classmethod
    def normalize_reason(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return None
        cleaned = value.strip()
        return cleaned or None


class HazardStatusUpdateResponse(BaseModel):
    """Result of a successful hazard status transition."""

    report_id: UUID
    previous_status: HazardStatus
    status: HazardStatus
    updated_at: datetime


class HazardStatusHistoryItem(BaseModel):
    """Single status transition record for a hazard report."""

    id: UUID
    from_status: Optional[HazardStatus] = None
    to_status: HazardStatus
    changed_by: Optional[UUID] = None
    reason: Optional[str] = None
    changed_at: datetime


class HazardStatusHistoryResponse(BaseModel):
    """Chronological status history for a hazard report."""

    report_id: UUID
    total: int
    history: List[HazardStatusHistoryItem]
