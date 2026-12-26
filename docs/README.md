# VARSHA Flutter Documentation

This directory contains design documents, architecture notes, and integration guidelines for the VARSHA Flutter project.

## Components

- **Flutter App**: Cross-platform mobile application supporting Android and iOS.
- **Backend API**: FastAPI service providing endpoints for weather data, rainfall forecasting, NDMA SACHET alerts, and Geoapify place geocoding.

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
- When an unknown key ID (`kid`) is seen, JWKS refreshes once to handle key rotation.
- Dependencies in `backend/app/core/auth.py`:
  - `get_current_user`: requires a valid Bearer token (`401` on missing/invalid/expired).
  - `get_optional_current_user`: returns `None` when no token is sent; returns `401` if a supplied token is invalid.

### Obtaining a Test Access Token & Testing `/api/v1/auth/me`

1. Sign in via Supabase Auth password grant (use a test user created in your Supabase Dashboard):

   ```bash
   curl -X POST "https://<your-project-ref>.supabase.co/auth/v1/token?grant_type=password" \
     -H "apikey: <your-anon-publishable-key>" \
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

Existing endpoints (`/api/v1/health`, `/api/v1/alerts`, `/api/v1/rainfall`, `/api/v1/places/search`) remain public.

