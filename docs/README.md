# VARSHA Flutter Documentation

Index and technical notes for `C:\Users\Prem\Desktop\VARSHA-Flutter`. For full project setup, API table, database schema, testing counts, limitations, and roadmap, see the [root README](../README.md).

## Documents in This Folder

- [`README.md`](./README.md) — Current technical index and backend auth/caching notes.
- [`migration_audit_and_feature_inventory.md`](./migration_audit_and_feature_inventory.md) — Historical November 2026 audit mapping the original React frontend to the initial Flutter migration (predates Supabase Auth, community hazards, weather persistence, and Phase 1–3A route hazard work).
- [`react_flutter_feature_parity_audit.md`](./react_flutter_feature_parity_audit.md) — Historical November 2026 parity audit snapshot. Several weather/alerts gaps noted there (null rainfall display, stale/degraded banners, IST current-hour filtering, urgency/effective/expires fields) have since been implemented in `flutter_app/lib/features/weather/`.

## Current Backend Components

- **FastAPI API (`backend/app/api/routes/`):** Health check (`/health`), NDMA SACHET alerts (`/alerts`), Open-Meteo NWP rainfall (`/rainfall`), Geoapify geocoding proxy (`/places/search`), Supabase Auth verification (`/auth/me`), and PostGIS community hazards (`/hazards`).
- **PostgreSQL + PostGIS (`backend/app/db/`):** Idempotent migration runner (`python -m app.db.migrate`) using advisory lock; stores `hazard_reports`, `hazard_votes`, `hazard_status_history`, and `weather_observations`.
- **Redis & Weather Scheduler (`backend/app/services/weather/`):** In-process asyncio scheduler using a Redis distributed lease lock (`weather:lock:scheduler`), shared snapshot cache, and global HTTP 429 rate-limit cooldown. Falls back safely to single-process execution when `REDIS_URL` is unset.

## Supabase Auth (Backend JWT Verification)

The backend verifies Supabase Auth access tokens locally without calling the Supabase Auth API on every request or using a service-role key.

### Configuration

Set in `backend/.env` (never commit real values):

```env
SUPABASE_URL=https://<your-project-ref>.supabase.co
SUPABASE_JWT_AUDIENCE=authenticated
SUPABASE_JWKS_CACHE_TTL_SECONDS=3600
SUPABASE_JWKS_TIMEOUT_SECONDS=5.0
```

- Issuer is derived as `{SUPABASE_URL}/auth/v1`.
- JWKS URL is derived as `{SUPABASE_URL}/auth/v1/.well-known/jwks.json`.

### How Verification Works

- Signing keys are fetched over HTTPS from the JWKS endpoint and cached in memory (`SUPABASE_JWKS_CACHE_TTL_SECONDS`).
- Only asymmetric `ES256` tokens (matching the project's EC P-256 JWKS key) are accepted.
- Tokens are verified for signature, expiration (`exp`), issuer (`iss`), audience (`aud`), and UUID subject (`sub`).
- When an unknown key ID (`kid`) is seen, JWKS refreshes once (with cooldown) to handle key rotation.
- Dependencies in `backend/app/core/auth.py`:
  - `get_current_user`: requires a valid Bearer token (`401` on missing/invalid/expired).
  - `get_optional_current_user`: returns `None` when no token is sent; returns `401` if a supplied token is invalid.

### Obtaining a Test Access Token & Testing `/api/v1/auth/me`

1. Sign in via Supabase Auth password grant (use a test user created in your Supabase Dashboard):

   ```bash
   curl -X POST "https://<your-project-ref>.supabase.co/auth/v1/token?grant_type=password" \
     -H "apikey: <your-publishable-key>" \
     -H "Content-Type: application/json" \
     -d '{"email":"<test-email>","password":"<test-password>"}'
   ```

2. Call `/api/v1/auth/me` with the returned `access_token`:

   ```bash
   curl http://127.0.0.1:8000/api/v1/auth/me \
     -H "Authorization: Bearer <access-token>"
   ```

   Expected response (`200 OK`):

   ```json
   {
     "user_id": "<uuid>",
     "email": "<test-email>",
     "role": "authenticated",
     "audience": "authenticated"
   }
   ```

3. Without the `Authorization` header, the endpoint returns `401 Unauthorized`.

Public endpoints (`/api/v1/health`, `/api/v1/alerts`, `/api/v1/rainfall`, `/api/v1/places/search`, `GET /api/v1/hazards`, `GET /api/v1/hazards/{id}/history`) require no token. `GET /api/v1/hazards/{id}/votes` accepts an optional token. `POST /api/v1/hazards`, `POST /api/v1/hazards/{id}/vote`, and `PATCH /api/v1/hazards/{id}/status` require a valid Bearer token.

## Android Email Confirmation Deep Link

- Redirect URI registered in `flutter_app/android/app/src/main/AndroidManifest.xml`: `com.varsha.app://login-callback`
- Add this URI to **Authentication -> URL Configuration -> Redirect URLs** in your Supabase Dashboard.
