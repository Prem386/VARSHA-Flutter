"""Supabase Auth JWT verification using cached HTTPS JWKS."""
import asyncio
import logging
import time
from typing import Any, Dict, Optional
from uuid import UUID

import httpx
import jwt
from fastapi import Header, HTTPException, Security, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import BaseModel

from app.core.config import settings

logger = logging.getLogger(__name__)

# Strict allowlist matching this Supabase project's active JWKS signing algorithm (EC P-256).
ALLOWED_JWT_ALGORITHMS = ("ES256",)
DEFAULT_JWKS_REFRESH_COOLDOWN_SECONDS = 30.0

_BEARER_HEADER = {"WWW-Authenticate": "Bearer"}
_bearer_scheme = HTTPBearer(auto_error=False)


class AuthenticatedUser(BaseModel):
    """Verified caller identity extracted from a Supabase access token."""

    user_id: UUID
    email: Optional[str] = None
    role: Optional[str] = None
    audience: Optional[str] = None


class AuthVerificationError(Exception):
    """Raised when a bearer token fails verification."""


class AuthUnavailableError(Exception):
    """Raised when Supabase Auth configuration or JWKS is unavailable."""


class SupabaseJWTVerifier:
    """Verifies Supabase ES256 JWTs against the project's cached JWKS endpoint."""

    def __init__(
        self,
        cache_ttl_seconds: Optional[int] = None,
        timeout_seconds: Optional[float] = None,
        refresh_cooldown_seconds: float = DEFAULT_JWKS_REFRESH_COOLDOWN_SECONDS,
    ) -> None:
        self._cache_ttl_override = cache_ttl_seconds
        self._timeout_override = timeout_seconds
        self._refresh_cooldown_seconds = refresh_cooldown_seconds
        self._keys: Dict[str, Any] = {}
        self._fetched_at: Optional[float] = None
        self._lock = asyncio.Lock()

    @property
    def _cache_ttl(self) -> int:
        return (
            self._cache_ttl_override
            if self._cache_ttl_override is not None
            else settings.SUPABASE_JWKS_CACHE_TTL_SECONDS
        )

    @property
    def _timeout(self) -> float:
        return (
            self._timeout_override
            if self._timeout_override is not None
            else settings.SUPABASE_JWKS_TIMEOUT_SECONDS
        )

    def clear_cache(self) -> None:
        """Clear cached JWKS signing keys."""
        self._keys = {}
        self._fetched_at = None

    def _is_cache_fresh(self) -> bool:
        return (
            self._fetched_at is not None
            and (time.monotonic() - self._fetched_at) < self._cache_ttl
        )

    def _is_cooldown_active(self) -> bool:
        return (
            self._fetched_at is not None
            and (time.monotonic() - self._fetched_at) < self._refresh_cooldown_seconds
        )

    async def _fetch_jwks(self, jwks_url: str) -> Dict[str, Any]:
        """Fetch and parse JWKS over HTTPS without logging key material."""
        if not jwks_url.startswith("https://"):
            logger.error("Refusing to fetch JWKS over non-HTTPS URL.")
            raise AuthUnavailableError("Authentication service is not configured.")

        try:
            async with httpx.AsyncClient(timeout=self._timeout) as client:
                response = await client.get(jwks_url)
                response.raise_for_status()
                payload = response.json()
        except Exception as exc:
            logger.warning("Failed to fetch Supabase JWKS: %s", type(exc).__name__)
            raise AuthUnavailableError("Authentication service unavailable.") from exc

        try:
            jwk_set = jwt.PyJWKSet.from_dict(payload)
            keys: Dict[str, Any] = {
                jwk.key_id: jwk.key
                for jwk in jwk_set.keys
                if jwk.key_id
                and jwk.public_key_use in (None, "sig")
                and jwk.algorithm_name in (None, *ALLOWED_JWT_ALGORITHMS)
                and jwk.key_type == "EC"
            }
        except Exception as exc:
            logger.warning("Failed to parse Supabase JWKS payload: %s", type(exc).__name__)
            raise AuthUnavailableError("Authentication service unavailable.") from exc

        if not keys:
            logger.warning("Supabase JWKS response contained no usable keys.")
            raise AuthUnavailableError("Authentication service unavailable.")

        return keys

    async def _get_signing_key(self, kid: str, jwks_url: str) -> Any:
        """Return signing key for kid, refreshing on expiry or rotation after cooldown."""
        if self._is_cache_fresh():
            if kid in self._keys:
                return self._keys[kid]
            if self._is_cooldown_active():
                raise AuthVerificationError("Unknown signing key.")

        async with self._lock:
            if self._is_cache_fresh():
                if kid in self._keys:
                    return self._keys[kid]
                if self._is_cooldown_active():
                    raise AuthVerificationError("Unknown signing key.")

            self._keys = await self._fetch_jwks(jwks_url)
            self._fetched_at = time.monotonic()

            if kid in self._keys:
                return self._keys[kid]

        raise AuthVerificationError("Unknown signing key.")

    async def verify_token(self, token: str) -> AuthenticatedUser:
        """Verify JWT signature and required claims, returning AuthenticatedUser."""
        issuer = settings.supabase_auth_issuer
        jwks_url = settings.supabase_jwks_url
        if not issuer or not jwks_url:
            raise AuthUnavailableError("Authentication service is not configured.")

        try:
            header = jwt.get_unverified_header(token)
        except jwt.PyJWTError as exc:
            raise AuthVerificationError("Malformed token header.") from exc

        alg = header.get("alg")
        kid = header.get("kid")
        if alg not in ALLOWED_JWT_ALGORITHMS or not isinstance(kid, str) or not kid.strip():
            raise AuthVerificationError("Unsupported algorithm or missing key ID.")

        signing_key = await self._get_signing_key(kid, jwks_url)

        try:
            payload = jwt.decode(
                token,
                signing_key,
                algorithms=list(ALLOWED_JWT_ALGORITHMS),
                issuer=issuer,
                audience=settings.SUPABASE_JWT_AUDIENCE,
                options={"require": ["exp", "iss", "aud", "sub"]},
            )
        except jwt.PyJWTError as exc:
            raise AuthVerificationError("Invalid or expired token.") from exc

        raw_sub = payload.get("sub")
        if not isinstance(raw_sub, str) or not raw_sub.strip():
            raise AuthVerificationError("Missing subject claim.")
        try:
            user_id = UUID(raw_sub)
        except ValueError as exc:
            raise AuthVerificationError("Invalid subject claim.") from exc

        raw_email = payload.get("email")
        raw_role = payload.get("role")
        raw_aud = payload.get("aud")
        expected_aud = settings.SUPABASE_JWT_AUDIENCE
        audience = (
            raw_aud
            if isinstance(raw_aud, str)
            else (
                expected_aud
                if isinstance(raw_aud, list) and expected_aud in raw_aud
                else None
            )
        )

        return AuthenticatedUser(
            user_id=user_id,
            email=raw_email if isinstance(raw_email, str) else None,
            role=raw_role if isinstance(raw_role, str) else None,
            audience=audience,
        )


# ponytail: global singleton matching db_client and weather_redis_client pattern
jwt_verifier = SupabaseJWTVerifier()


async def _verify_credentials(credentials: HTTPAuthorizationCredentials) -> AuthenticatedUser:
    try:
        return await jwt_verifier.verify_token(credentials.credentials)
    except AuthUnavailableError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail=str(exc),
        ) from exc
    except AuthVerificationError as exc:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired authentication token.",
            headers=_BEARER_HEADER,
        ) from exc


async def get_current_user(
    authorization: Optional[str] = Header(default=None),
    credentials: Optional[HTTPAuthorizationCredentials] = Security(_bearer_scheme),
) -> AuthenticatedUser:
    """FastAPI dependency requiring a valid Supabase Bearer access token."""
    if credentials is None:
        detail = (
            "Invalid authentication credentials."
            if authorization is not None
            else "Authentication required."
        )
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail=detail,
            headers=_BEARER_HEADER,
        )
    return await _verify_credentials(credentials)


async def get_optional_current_user(
    authorization: Optional[str] = Header(default=None),
    credentials: Optional[HTTPAuthorizationCredentials] = Security(_bearer_scheme),
) -> Optional[AuthenticatedUser]:
    """FastAPI dependency allowing anonymous access while rejecting invalid supplied headers."""
    if credentials is None:
        if authorization is None:
            return None
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid authentication credentials.",
            headers=_BEARER_HEADER,
        )
    return await _verify_credentials(credentials)
