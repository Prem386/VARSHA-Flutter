"""Authentication verification API routes."""
from fastapi import APIRouter, Depends

from app.core.auth import AuthenticatedUser, get_current_user

router = APIRouter(prefix="/auth", tags=["auth"])


@router.get(
    "/me",
    response_model=AuthenticatedUser,
    summary="Get Authenticated User Identity",
    description=(
        "Verifies the caller's Supabase Bearer access token and returns safe "
        "identity claims only (verified user ID, email, role, audience)."
    ),
    responses={
        401: {"description": "Missing, invalid, or expired authentication token."},
        503: {"description": "Authentication service unconfigured or JWKS unavailable."},
    },
)
async def get_me(
    current_user: AuthenticatedUser = Depends(get_current_user),
) -> AuthenticatedUser:
    return current_user
