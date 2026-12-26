"""Application configuration and environment settings."""
import json
from pathlib import Path
from typing import List, Optional, Self, Union
from urllib.parse import urlsplit
from pydantic import field_validator, model_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

_CONFIG_DIR = Path(__file__).resolve().parent
_BACKEND_DIR = _CONFIG_DIR.parent.parent
_ROOT_DIR = _BACKEND_DIR.parent


class Settings(BaseSettings):
    PROJECT_NAME: str = "VARSHA API"
    PROJECT_VERSION: str = "0.1.0"
    PROJECT_DESCRIPTION: str = "Predictive Monsoon Mobility & Route Safety System API"
    API_V1_STR: str = "/api/v1"
    ENVIRONMENT: str = "development"

    # CORS origins: default allows local Vite dev servers and production Vercel deployment.
    # For deployment: update via CORS_ORIGINS env var with target domains
    # e.g., '["https://varsha-dun.vercel.app"]' or 'https://varsha-dun.vercel.app'.
    # Unrestricted wildcard origins ("*") should never be used in production.
    CORS_ORIGINS: Union[List[str], str] = [
        "http://localhost:5173",
        "http://127.0.0.1:5173",
        "https://varsha-dun.vercel.app",
    ]

    # NDMA SACHET alert feed settings
    # Default is the official nationwide RSS feed; state-specific feeds (e.g. rss_maharashtra.xml) are configurable.
    SACHET_FEED_URL: str = "https://sachet.ndma.gov.in/cap_public_website/rss/rss_india.xml"
    SACHET_REQUEST_TIMEOUT_SECONDS: float = 10.0
    SACHET_CACHE_TTL_SECONDS: int = 300
    SACHET_MAX_ALERTS_PER_FETCH: int = 20

    # Open-Meteo rainfall forecast settings
    # Model-derived numerical weather prediction data; not direct rain-gauge observations.
    OPEN_METEO_BASE_URL: str = "https://api.open-meteo.com/v1/forecast"
    OPEN_METEO_REQUEST_TIMEOUT_SECONDS: float = 10.0
    OPEN_METEO_CACHE_TTL_SECONDS: int = 900
    OPEN_METEO_MAX_FORECAST_HOURS: int = 72

    # Redis weather snapshot cache & ingestion settings
    REDIS_URL: Optional[str] = None
    REDIS_CONNECT_TIMEOUT_SECONDS: float = 3.0
    WEATHER_REFRESH_INTERVAL_MINUTES: int = 30
    WEATHER_SNAPSHOT_STALE_AFTER_MINUTES: int = 35
    WEATHER_SNAPSHOT_TTL_SECONDS: int = 86400  # 24 hours snapshot retention in Redis
    WEATHER_SCHEDULER_ENABLED: bool = True
    WEATHER_SUPPORTED_REGION: str = "navi_mumbai"
    WEATHER_MAX_CELL_DISTANCE_KM: float = 15.0  # Maximum permitted Haversine distance from nearest pilot station

    # PostgreSQL + PostGIS community hazard database settings
    # Supported asyncpg schemes: postgresql:// or postgres:// (not SQLAlchemy's postgresql+asyncpg://).
    DATABASE_URL: Optional[str] = None
    DB_CONNECT_TIMEOUT_SECONDS: float = 5.0
    DB_COMMAND_TIMEOUT_SECONDS: float = 15.0
    DB_POOL_MIN_SIZE: int = 1
    DB_POOL_MAX_SIZE: int = 10

    # Supabase Auth JWT verification settings
    # JWKS URL derived as {SUPABASE_URL}/auth/v1/.well-known/jwks.json
    # Issuer derived as {SUPABASE_URL}/auth/v1
    SUPABASE_URL: Optional[str] = None
    SUPABASE_JWT_AUDIENCE: str = "authenticated"
    SUPABASE_JWKS_CACHE_TTL_SECONDS: int = 3600
    SUPABASE_JWKS_TIMEOUT_SECONDS: float = 5.0

    # Geoapify place search settings
    GEOAPIFY_API_KEY: Optional[str] = None
    GEOAPIFY_BASE_URL: str = "https://api.geoapify.com/v1/geocode/autocomplete"
    GEOAPIFY_REQUEST_TIMEOUT_SECONDS: float = 8.0
    GEOAPIFY_CACHE_TTL_SECONDS: int = 300
    GEOAPIFY_DEFAULT_LIMIT: int = 5
    GEOAPIFY_MAX_LIMIT: int = 20
    GEOAPIFY_BIAS_PROXIMITY: Optional[str] = "73.0297,19.0330"  # [lon, lat] Navi Mumbai proximity bias
    GEOAPIFY_COUNTRY_FILTER: Optional[str] = "in"  # Country restriction (India), optional

    @field_validator("CORS_ORIGINS", mode="after")
    @classmethod
    def assemble_cors_origins(cls, v: Union[str, List[str]]) -> List[str]:
        raw_items: List[str] = []
        if isinstance(v, str):
            v_stripped = v.strip().strip("'\"")
            if v_stripped.startswith("[") and v_stripped.endswith("]"):
                try:
                    parsed = json.loads(v_stripped)
                    if isinstance(parsed, list):
                        raw_items = [str(item) for item in parsed]
                except json.JSONDecodeError:
                    try:
                        parsed = json.loads(v_stripped.replace("'", '"'))
                        if isinstance(parsed, list):
                            raw_items = [str(item) for item in parsed]
                    except json.JSONDecodeError:
                        raw_items = v_stripped[1:-1].split(",")
            else:
                raw_items = v_stripped.split(",")
        elif isinstance(v, (list, tuple, set)):
            raw_items = [str(item) for item in v]

        cleaned: List[str] = []
        for item in raw_items:
            # ponytail: normalize origin by stripping whitespace, wrapping quotes, and trailing slashes
            norm = item.strip().strip("'\"").rstrip("/")
            if norm and norm not in cleaned:
                cleaned.append(norm)
        return cleaned

    @property
    def supabase_auth_issuer(self) -> Optional[str]:
        if not self.SUPABASE_URL:
            return None
        return f"{self.SUPABASE_URL}/auth/v1"

    @property
    def supabase_jwks_url(self) -> Optional[str]:
        if not self.SUPABASE_URL:
            return None
        return f"{self.SUPABASE_URL}/auth/v1/.well-known/jwks.json"

    @field_validator("SUPABASE_URL", mode="after")
    @classmethod
    def normalize_supabase_url(cls, v: Optional[str]) -> Optional[str]:
        if v is None:
            return None
        cleaned = v.strip().rstrip("/")
        if not cleaned:
            return None
        parts = urlsplit(cleaned)
        if (
            parts.scheme != "https"
            or not parts.hostname
            or parts.username is not None
            or parts.password is not None
            or parts.query
            or parts.fragment
        ):
            raise ValueError(
                "SUPABASE_URL must be a valid https:// URL without credentials, query, or fragment"
            )
        return cleaned

    @model_validator(mode="after")
    def validate_auth_settings(self) -> Self:
        if not self.SUPABASE_JWT_AUDIENCE or not self.SUPABASE_JWT_AUDIENCE.strip():
            raise ValueError("SUPABASE_JWT_AUDIENCE must not be empty")
        if self.SUPABASE_JWKS_CACHE_TTL_SECONDS <= 0:
            raise ValueError("SUPABASE_JWKS_CACHE_TTL_SECONDS must be > 0")
        if self.SUPABASE_JWKS_TIMEOUT_SECONDS <= 0:
            raise ValueError("SUPABASE_JWKS_TIMEOUT_SECONDS must be > 0")
        return self

    @model_validator(mode="after")
    def validate_db_settings(self) -> Self:
        if self.DB_POOL_MIN_SIZE < 0:
            raise ValueError("DB_POOL_MIN_SIZE must be >= 0")
        if self.DB_POOL_MAX_SIZE < 1:
            raise ValueError("DB_POOL_MAX_SIZE must be >= 1")
        if self.DB_POOL_MIN_SIZE > self.DB_POOL_MAX_SIZE:
            raise ValueError("DB_POOL_MIN_SIZE must be <= DB_POOL_MAX_SIZE")
        if self.DATABASE_URL and self.DATABASE_URL.strip():
            dsn = self.DATABASE_URL.strip()
            if not dsn.startswith(("postgresql://", "postgres://")):
                raise ValueError(
                    "DATABASE_URL must use postgresql:// or postgres:// scheme for asyncpg"
                )
        return self

    model_config = SettingsConfigDict(
        env_file=[
            str(_BACKEND_DIR / ".env"),
            str(_ROOT_DIR / ".env"),
            ".env",
        ],
        env_file_encoding="utf-8",
        case_sensitive=True,
        extra="ignore",
    )


# ponytail: global singleton settings, override via env or dependency in tests
settings = Settings()
