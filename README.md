# VARSHA (Flutter)

VARSHA is a monsoon mobility and flood hazard-awareness application for the **Navi Mumbai pilot region**. It pairs a Flutter mobile client with a FastAPI backend, Supabase PostgreSQL + PostGIS, Supabase Auth, OpenStreetMap tiles, OSRM driving routes, numerical weather prediction (NWP) rainfall forecasts, and official NDMA SACHET disaster alerts.

> **Important Prototype Notice:** VARSHA is a student/pilot project and is **not** an emergency navigation system. Rainfall values are model-derived NWP forecasts (not direct rain-gauge observations), simulated risk scores reflect illustrative scenario fixtures, and routes with no active community hazard reports are **not** guaranteed to be hazard-free.

---

## A. Project Overview

- **Problem:** Commuters during heavy monsoons lack a single mobile view combining driving route alternatives, crowdsourced road-hazard reports, upcoming NWP rainfall forecasts, and official disaster alerts.
- **Intended Users:** Urban commuters in Navi Mumbai (pilot region: `lat 18.85..19.30`, `lon 72.80..73.25`) and project evaluators/developers.
- **Primary Objectives:**
  - Display driving route options alongside active community-reported hazards near each route.
  - Keep **simulated prototype risk scores** strictly separate from **active community hazard reports**.
  - Surface model-derived rainfall forecasts and official government alerts with clear provenance, staleness, and failure states.
  - Synchronize community hazard reports, votes, and status transitions across devices through PostgreSQL + PostGIS.

---

## B. Key Features

### Implemented & Verified
- **Interactive Map & Navigation Shell:** Full-screen OpenStreetMap map (`flutter_map`) with persistent bottom navigation switching between **Map** and **Weather & Alerts** while preserving screen state.
- **Place Search & Endpoint Selection:** Autocomplete search backed by FastAPI `/api/v1/places/search` (Geoapify proxy) with fallback to 20 curated Navi Mumbai landmarks, plus explicit **Pick on Map** mode and origin/destination swap/clear.
- **OSRM Route Calculation & Alternatives:** Queries OSRM driving API (`overview=full&geometries=geojson&steps=false&alternatives=3`) with endpoint validation (`500 m` tolerance), sampled-geometry distinctness filtering (`isRouteDistinct`), two static Navi Mumbai corridor fallbacks (with unique fallback ID `osrm-route-fallback`), safe malformed-payload handling, and debug-only diagnostics (`OsrmDiagnostics`, reset on each new request, distinguishing parse, endpoint, and duplicate rejections).
- **Community Hazard Reporting & Lifecycle:** Authenticated users can submit reports (`waterlogging`, `flooded_underpass`, `submerged_road`, `traffic_obstruction`) with severity (`low`, `medium`, `high`), optional description, map-picked location, or one-shot GPS coordinate (`LocationService.getCurrentLocation()`). Reports persist in PostGIS and sync across devices on refresh/pan.
- **Community Voting & Ownership Actions:** Authenticated `confirm`/`clear` voting (upserted per user), server-backed ownership checks (`is_owner`), owner `resolve`/`dismiss` actions with optional reason, and chronological status history (`hazard_status_history`).
- **Route-Scoped Community Hazard Warnings (Phase 1 / 1.1 / 1.2):** Fetches active non-expired reports enclosing all valid route alternatives (up to `50 km` radius, `200` report limit), detects hazards within `100 m` of each route, shows a compact warning banner and expanded list (type, severity, approximate distance, tap to inspect `HazardDetailsSheet`), preserves warnings marked **stale** on failed refresh, and discloses 200-report truncation and 50 km radius-cap limits.
- **Community Hazard Exposure Ranking & UI (Phase 2A / 2A.1 / 2B / 2C):** Independently scores every valid route alternative using unrounded perpendicular distance, severity weights (`low=10`, `medium=20`, `high=35`), and stepped proximity multipliers (`0–25 m: 1.0`, `25–50 m: 0.75`, `50–100 m: 0.5`). Automatically prefers a strictly lower-exposure evaluated route on initial fresh load without overriding manual user selection, clearly labels **Simulated** vs **Community exposure** states, and shows a neutral explanation only when auto-preference occurred.
- **Simulated Scenario Risk Scoring (Independent):** Baseline + 4 demo scenarios with explainable `0–100` prototype risk scores (`RouteRiskCard`), kept completely separate from community hazard reports.
- **Supabase Authentication & Deep Linking:** Email/password sign-up, sign-in, sign-out, session persistence, `com.varsha.app://login-callback` email-confirmation deep link (Android), and local backend JWT verification using Supabase JWKS (`ES256`, no service-role key).
- **Rainfall Forecast (Open-Meteo):** Hourly NWP rainfall forecasts (up to 72 hours), next-6-hour future-filtered carousel in IST, null-safe (`Unavailable`, never fabricated as `0.0 mm`), Redis snapshot caching, PostgreSQL snapshot archival (`weather_observations`), global HTTP 429 cooldown handling, and stale-cache indicators.
- **Official Disaster Alerts (NDMA SACHET):** Normalized CAP 1.2 / RSS alerts with severity/urgency badges, IST effective/expiry timestamps, affected areas, expandable instructions, and stale/unavailable banners.
- **Backend Environment Switching & Health Check:** In-app Settings sheet supports switching between Hosted (Render) and Local FastAPI URLs persisted via `SharedPreferences`, with `/api/v1/health` connectivity testing.
- **Narrow-Width Responsive Layouts:** Compact `PlaceSearchField` (`320 px` screen / `230 px` field width) and collapsed `RoutePlannerSheet` summary row (`360 px`) constrain and wrap cleanly without `RenderFlex` overflow.

### Partially Implemented / Limited
- **Alternative-route generation:** Public OSRM frequently returns only `1` route (`raw=1`) even with `alternatives=3`; hardcoded corridor fallbacks cover only 2 Navi Mumbai bounding-box pairs.
- **Device GPS:** One-shot GPS lookup works when reporting a hazard; continuous GPS tracking, map re-center button, and approaching-hazard alerts are **not** implemented.
- **Weather/Alert background sync:** Backend runs scheduled ingestion into Redis + PostgreSQL, but Flutter refreshes on screen load / user action (no live polling or push notifications).

---

## C. Application Architecture

```mermaid
flowchart LR
    Flutter["Flutter Mobile App (Dart)"]
    OSM["OpenStreetMap Tiles"]
    OSRM["OSRM Public Router"]
    SupaAuth["Supabase Auth (JWT ES256)"]
    FastAPI["FastAPI Backend (Python)"]
    Redis["Redis Cache & Locks"]
    PG["Supabase PostgreSQL + PostGIS"]
    OpenMeteo["Open-Meteo NWP API"]
    SACHET["NDMA SACHET Feed"]
    Geoapify["Geoapify Geocoding API"]

    Flutter -->|"Map tiles"| OSM
    Flutter -->|"Driving routes (alternatives=3)"| OSRM
    Flutter -->|"Sign up / sign in / sessions"| SupaAuth
    Flutter -->|"REST API + Bearer JWT"| FastAPI

    FastAPI -->|"Verify JWKS"| SupaAuth
    FastAPI -->|"Hazards & weather snapshots"| PG
    FastAPI -->|"Weather cache, cooldown & scheduler lock"| Redis
    FastAPI -->|"Rainfall forecasts"| OpenMeteo
    FastAPI -->|"Disaster alerts"| SACHET
    FastAPI -->|"Place autocomplete proxy"| Geoapify
```

Key design principles:
- **Direct client routing & mapping:** Flutter talks directly to OpenStreetMap tiles and OSRM; FastAPI has no routing proxy endpoint.
- **Zero service-role key on backend:** FastAPI verifies Supabase JWTs locally using cached JWKS public keys (`ES256`).
- **Confidential third-party keys:** `GEOAPIFY_API_KEY` stays strictly on the backend.
- **Explicit data separation:** Simulated demo scenario hazards (`HazardLocation`, `isSimulated: true`) and community reports (`CommunityHazardReport`, `isSimulated: false`) remain isolated in state, scoring, and UI labels.

---

## D. Technology Stack

### Flutter Client (`flutter_app/pubspec.yaml`)
- **Language / SDK:** Dart `^3.13.7`, Flutter (Material 3)
- **Packages:** `flutter_map ^8.3.2`, `latlong2 ^0.10.1`, `http ^1.6.0`, `geolocator ^14.1.2`, `shared_preferences ^2.5.6`, `supabase_flutter ^2.18.6`, `cupertino_icons ^1.0.8`
- **Dev / Test:** `flutter_test`, `flutter_lints ^6.0.0`

### Backend (`backend/requirements.txt`)
- **Framework:** FastAPI `>=0.115.0`, Uvicorn `[standard] >=0.34.0`, Pydantic Settings `>=2.7.0`
- **HTTP & Auth:** `httpx >=0.28.0`, `PyJWT[crypto] >=2.10.0`
- **Storage & Caching:** `asyncpg >=0.30.0`, `redis >=5.0.0`
- **Testing:** `pytest >=8.0.0`

### External Services & Infrastructure
- **Database:** Supabase PostgreSQL + PostGIS (`GEOGRAPHY(Point, 4326)`, GiST index)
- **Auth:** Supabase Auth (email/password, ES256 JWKS)
- **Hosting / Cache:** Render (FastAPI web service + optional managed Redis / Key Value)
- **Mapping & Routing:** OpenStreetMap tile servers, public OSRM (`https://router.project-osrm.org`)
- **Environmental & Geocoding APIs:** Open-Meteo (NWP rainfall), NDMA SACHET (CAP 1.2 / RSS alerts), Geoapify (place autocomplete)

---

## E. Project Structure

```text
VARSHA-Flutter/
├── README.md                                  # Root project overview & handover guide
├── docs/
│   ├── README.md                              # Documentation index & backend auth notes
│   ├── migration_audit_and_feature_inventory.md  # Historical React-to-Flutter migration record
│   └── react_flutter_feature_parity_audit.md     # Historical parity audit snapshot
├── backend/
│   ├── .env.example                           # Environment variable template (no secrets)
│   ├── requirements.txt                       # Python dependencies
│   ├── app/
│   │   ├── main.py                            # FastAPI app, CORS, lifespan (Redis/DB/scheduler)
│   │   ├── api/routes/                        # health, alerts, rainfall, places, auth, hazards
│   │   ├── core/                              # config.py, auth.py (JWKS JWT verifier)
│   │   ├── db/
│   │   │   ├── client.py                      # asyncpg connection pool wrapper
│   │   │   ├── migrate.py                     # Idempotent SQL migration runner (advisory lock)
│   │   │   └── migrations/                    # 001..004 SQL schema migrations
│   │   ├── schemas/                           # Pydantic v2 request/response DTOs
│   │   └── services/
│   │       ├── alerts/sachet.py               # NDMA SACHET parser, cache & stale fallback
│   │       ├── places/geoapify.py             # Geoapify geocoding proxy & cache
│   │       └── weather/                       # grid.py, open_meteo.py, redis_client.py, scheduler.py
│   └── tests/                                 # 22 pytest modules (293 passed baseline)
└── flutter_app/
    ├── pubspec.yaml                           # Flutter/Dart dependencies
    ├── run_hosted.ps1                         # Local helper: flutter run with .env.local dart-defines
    ├── build_release.ps1                      # Local helper: release APK build with .env.local dart-defines
    ├── lib/
    │   ├── main.dart                          # Initializes SharedPreferences, AppConfig, Supabase
    │   ├── app/app.dart                       # VarshaApp (MaterialApp + MainNavigationShell)
    │   ├── core/                              # config/, constants/, errors/, theme/
    │   ├── models/                            # alert, auth_user, hazard, place, risk_assessment, route, scenario, weather
    │   ├── services/                          # auth/, hazards/, location/, places/, routing/, weather/
    │   └── features/
    │       ├── auth/                          # AuthScreen (sign in / sign up / account)
    │       ├── hazards/                       # HazardReportSheet, HazardDetailsSheet
    │       ├── map/                           # MapScreen, search panel, markers, bubbles, polylines, legend
    │       ├── routing/                       # RoutePlannerSheet, RouteComparisonView, RouteRiskCard, hit tester
    │       ├── scenarios/                     # Demo ScenarioSelector
    │       ├── settings/                      # Backend environment & health check sheet
    │       ├── shell/                         # MainNavigationShell, TopStatusStrip, AboutSheet, PersistentDisclaimer
    │       └── weather/                       # WeatherAlertsScreen, WeatherAlertsSheet, forecast & alerts views
    └── test/                                  # 17 Dart test files (209 passed)
```

---

## F. Application Workflow

1. **Launch:** `MainNavigationShell` opens on the **Map** tab and loads initial rainfall and alert summaries from FastAPI while `MapScreen` loads nearby active community hazards (`radius_m=5000`, `limit=50`).
2. **Select Endpoints:** User searches via Geoapify autocomplete (falling back to 20 curated Navi Mumbai landmarks) or uses explicit **Pick on Map** mode for Origin (A) and Destination (B).
3. **Calculate Routes:** `OsrmService.fetchRoadRoutes()` requests driving routes from OSRM (`alternatives=3`), validates endpoints (`500 m`), filters duplicates via sampled geometry, and checks the 2 Navi Mumbai fallback corridors when OSRM returns a single route.
4. **Check Community Hazards & Rank Alternatives:** `MapScreen` fetches active non-expired community reports across the union bounds of all valid route alternatives (radius clamped `1–50 km`, limit `200`). `evaluateAllRoutesCommunityExposure()` scores each route independently; on initial fresh load, `rankRoutesByCommunityExposure()` auto-prefers a strictly lower-exposure route unless the user manually selected one.
5. **Inspect Warnings & Compare Routes:** A compact banner surfaces active warnings on the selected route. Expanding `RoutePlannerSheet` displays:
   - **Community Reports Near Route** (with type, severity, approximate distance, tap-to-inspect details, truncation/50 km-cap notes, and stale-refresh indicators).
   - **Route Comparison Cards** with separate **Community exposure** and **Simulated risk** (`RouteRiskCard`) sections, plus the neutral auto-preference note when applicable.
6. **Report / Vote / Resolve Hazards:** Signed-in users can report hazards (map tap or one-shot GPS), vote `confirm`/`clear`, resolve or dismiss their own reports, and view status history. Updates refresh both map markers and route warnings.
7. **Weather & Disaster Alerts:** Switching to the **Weather & Alerts** tab (or tapping header telemetry chips) shows the upcoming 6-hour NWP rainfall forecast (IST), 24-hour summary, and NDMA SACHET alerts with stale/unavailable indicators.

---

## G. Database (Supabase PostgreSQL + PostGIS)

Migrations live in `backend/app/db/migrations/` and are applied idempotently by `python -m app.db.migrate` under a PostgreSQL advisory lock (`schema_migrations` tracks applied versions).

| Migration | Purpose |
|---|---|
| `001_initial_community_hazards.sql` | Enables `postgis` and `pgcrypto`; creates `hazard_reports`, `hazard_votes`, `hazard_status_history`, `weather_observations`, and GiST/B-tree indexes. |
| `002_add_hazard_reporter_user_id.sql` | Adds nullable `reporter_user_id UUID` + partial index on `hazard_reports` for Supabase Auth ownership. |
| `003_add_hazard_voter_user_id.sql` | Adds nullable `voter_user_id UUID`, drops `NOT NULL` on `voter_fingerprint`, adds `chk_hazard_votes_voter_identity` check and partial unique index `(report_id, voter_user_id)`. |
| `004_add_hazard_status_history_changed_by.sql` | Adds nullable `changed_by UUID` on `hazard_status_history`. |

### Core Tables
- **`hazard_reports`:** `id` (UUID PK), `hazard_type` (`waterlogging` | `flooded_underpass` | `submerged_road` | `traffic_obstruction`), `severity` (`low` | `medium` | `high`), `status` (`active` | `resolved` | `expired` | `dismissed`), `title`, `area`, `description`, `location` (`GEOGRAPHY(Point, 4326)`, GiST-indexed for `ST_DWithin`), `reporter_fingerprint`, `reporter_user_id`, `upvotes`, `downvotes`, `source`, `expires_at`, `resolved_at`, `created_at`, `updated_at`.
- **`hazard_votes`:** `id` (UUID PK), `report_id` (FK -> `hazard_reports` `ON DELETE CASCADE`), `voter_fingerprint`, `voter_user_id`, `vote` (`-1` clear | `1` confirm), `created_at`, `updated_at`.
- **`hazard_status_history`:** `id` (UUID PK), `report_id` (FK -> `hazard_reports` `ON DELETE CASCADE`), `from_status`, `to_status`, `reason`, `changed_by`, `changed_at`.
- **`weather_observations`:** `id` (BIGSERIAL PK), `cell_id`, `observed_at`, `precipitation_mm`, `rain_mm`, `precipitation_probability`, `source` (scheduler writes `open_meteo_forecast`), `payload` (`JSONB`), `created_at`; `UNIQUE (cell_id, observed_at, source)`.

---

## H. Backend API

All endpoints are mounted under `API_V1_STR` (default `/api/v1`). Interactive OpenAPI docs are available at `/docs` and `/redoc`.

| Method | Path | Auth | Description |
|---|---|---|---|
| `GET` | `/api/v1/health` | Public | Process liveness check (`status`, `service`, `version`, `environment`, `timestamp`). Does not probe external providers. |
| `GET` | `/api/v1/alerts` | Public | NDMA SACHET disaster alerts (`bbox`, `active_only`). Includes `provider.status` and `is_stale`. |
| `GET` | `/api/v1/rainfall` | Public | Open-Meteo NWP rainfall forecast (`latitude`, `longitude`, `forecast_hours`). Distinguishes `0.0 mm` from `null`/unavailable; returns stale/degraded state on fallback. |
| `GET` | `/api/v1/places/search` | Public | Geoapify autocomplete proxy (`q`, `limit`) biased toward Navi Mumbai. |
| `GET` | `/api/v1/auth/me` | Required | Verifies Supabase `ES256` Bearer JWT and returns `user_id`, `email`, `role`, `audience`. |
| `POST` | `/api/v1/hazards` | Required | Creates an active community hazard report within Navi Mumbai pilot bounds. |
| `GET` | `/api/v1/hazards` | Public | Radius query via PostGIS `ST_DWithin` (`lat`, `lon`, `radius_m` max `50000`, `limit` max `200`, `status` default `active`, `include_expired` default `false`). |
| `GET` | `/api/v1/hazards/{report_id}/votes` | Optional | Returns confirmation/clearing counts, status, caller vote, and `is_owner` when authenticated. |
| `POST` | `/api/v1/hazards/{report_id}/vote` | Required | Submits/updates `confirm` or `clear` vote on an active report (`409` if not active). |
| `PATCH` | `/api/v1/hazards/{report_id}/status` | Required (owner) | Transitions `active` -> `resolved` or `dismissed` and writes `hazard_status_history` atomically. |
| `GET` | `/api/v1/hazards/{report_id}/history` | Public | Returns chronological status transition history. |

---

## I. Installation & Setup

### Prerequisites
- Flutter & Dart SDK matching `flutter_app/pubspec.yaml` (`sdk: ^3.13.7`)
- Python 3.11+
- Supabase project (with PostGIS enabled) for auth and community hazard storage
- Optional: Geoapify API key (place search) and Redis instance (weather snapshot caching / multi-worker lock)

### 1. Backend Setup
```powershell
cd backend
python -m venv .venv
.venv\Scripts\Activate.ps1
pip install -r requirements.txt
copy .env.example .env
```
Fill in `backend/.env` with your own values (never commit real secrets). Key settings:
- `DATABASE_URL` (`postgresql://` or `postgres://`, **not** `postgresql+asyncpg://`)
- `SUPABASE_URL` (project URL only — no service-role key)
- `GEOAPIFY_API_KEY` (optional; backend-only)
- `REDIS_URL` (optional; scheduler runs single-process fallback when unset)

Apply database migrations:
```powershell
python -m app.db.migrate
```

Run the backend locally (use `--host 0.0.0.0` so physical Android devices on the same Wi-Fi can reach it):
```powershell
.\.venv\Scripts\python.exe -m uvicorn app.main:app --host 0.0.0.0 --port 8000 --reload
```

### 2. Supabase Auth Configuration (Email Confirmation Deep Link)
Android registers the redirect URI `com.varsha.app://login-callback` in `flutter_app/android/app/src/main/AndroidManifest.xml`. Add `com.varsha.app://login-callback` to **Authentication -> URL Configuration -> Redirect URLs** in your Supabase Dashboard.

### 3. Flutter Setup & Running
```powershell
cd flutter_app
flutter pub get
```

Run with explicit `--dart-define` values:
```powershell
flutter run `
  --dart-define=SUPABASE_URL=https://<your-project-ref>.supabase.co `
  --dart-define=SUPABASE_PUBLISHABLE_KEY=<your-publishable-key> `
  --dart-define=HOSTED_API_BASE_URL=https://<your-render-service>.onrender.com
```
Optional compile-time flags in `AppConfig`:
- `API_BASE_URL`: overrides platform default API base URL (`10.0.2.2:8000` Android emulator, `127.0.0.1:8000` desktop).
- `OSRM_ROUTER_URL`: overrides default `https://router.project-osrm.org`.

### 4. Local PowerShell Helpers (Optional)
If you create `flutter_app/.env.local` (gitignored) containing `SUPABASE_URL`, `SUPABASE_PUBLISHABLE_KEY`, and `HOSTED_API_BASE_URL`:
```powershell
cd flutter_app
.\run_hosted.ps1         # Runs flutter run with dart-defines loaded from .env.local
.\build_release.ps1      # Builds release APK with dart-defines loaded from .env.local
```
*(Note: You can also switch between Hosted and Local backend URLs at runtime via the in-app Settings sheet.)*

---

## J. Deployment (Render + Supabase)

No `render.yaml`, `Procfile`, or `Dockerfile` is checked into this repository; configure the Render Web Service directly:
- **Root Directory:** `backend`
- **Build Command:** `pip install -r requirements.txt`
- **Start Command:** `uvicorn app.main:app --host 0.0.0.0 --port $PORT`
- **Required/Common Render Environment Variables (names only — never commit values):**
  - `ENVIRONMENT` (`production`), `API_V1_STR` (`/api/v1`), `CORS_ORIGINS`
  - `DATABASE_URL` (Supabase PostgreSQL DSN using `postgresql://` or `postgres://`)
  - `SUPABASE_URL`, `SUPABASE_JWT_AUDIENCE` (`authenticated`)
  - `REDIS_URL` (optional Render Key Value URL for shared cache, global 429 cooldown, and distributed scheduler lock)
  - `WEATHER_SCHEDULER_ENABLED` (`true`), `WEATHER_REFRESH_INTERVAL_MINUTES` (`30`)
  - `GEOAPIFY_API_KEY` (optional, confidential)
  - `SACHET_FEED_URL`, `OPEN_METEO_BASE_URL` (defaults provided in `backend/.env.example`)
- **Database:** Run `python -m app.db.migrate` against the target Supabase database before deploying schema-dependent changes.

---

## K. Testing

### Commands
```powershell
# Backend (from backend/)
pytest

# Flutter (from flutter_app/)
flutter analyze --no-pub
flutter test --no-pub
```

### Verified Counts

| Verification | Result | Notes |
|---|---:|---|
| Backend `pytest` | **293 passed** | Latest verified baseline (22 `test_*.py` files); not re-run during the latest routing/UI corrective phases |
| Complete Flutter suite (`flutter test --no-pub`) | **209 passed** | 17 `*_test.dart` files |
| Phase 3A focused routing tests | **15 passed** | Subset of complete Flutter suite (`corridors_and_osrm_test.dart`) |
| Responsive UI focused tests | **39 passed** | Subset of complete Flutter suite (`floating_search_and_map_layout_test.dart`, `bottom_sheet_expansion_test.dart`, `route_community_hazards_widget_test.dart`) |
| Flutter analyzer (`flutter analyze --no-pub`) | **No issues** | Static analysis clean |
| **Combined backend + Flutter tests** | **502 passed** | `293 + 209` (focused subsets are not counted twice) |

---

## L. Known Limitations

- **Public OSRM alternative availability:** `router.project-osrm.org` frequently returns only `1` route (`raw=1`) even when `alternatives=3` is requested, especially for short urban trips or parallel side roads.
- **Narrow static fallback corridors:** `corridors.dart` covers only 2 fixed Navi Mumbai box pairs (`vashi-belapur-palm-beach`, `airoli-vashi-west-bypass`), leaving dead zones (e.g., Airoli–Belapur, Kopar Khairane/Ghansoli, Sanpada/Juinagar gap, local intra-node trips).
- **No dynamic hazard avoidance:** Phase 2 ranks/prefers among routes OSRM already returned; it does not yet generate waypoint detours around specific reported hazards.
- **Static route hazard checks:** Route community hazards are fetched when planning/replanning/refreshing or updating a report — there is no periodic polling, push notification, or approaching-hazard GPS alert.
- **Query caps:** Route community hazard queries are capped at `50 km` radius and the `200` most recent active reports (explicit disclosure notices are shown when hit).
- **Distance semantics:** Displayed distance (`~X m from route`) is the nearest perpendicular distance from the report to the route polyline, not driving distance ahead along the trip.
- **Weather data semantics:** Open-Meteo values are **NWP model-derived forecasts** accumulated over 15 min / 1 hr intervals — not rain-gauge observations and not confirmation of road flooding.
- **Upstream & hosting dependencies:** Relies on public OpenStreetMap tiles, public OSRM (no SLA, rate limits), Open-Meteo (HTTP 429 limits), NDMA SACHET feeds, Geoapify quotas, and Render free-tier cold starts.
- **Automatic hazard expiry:** `expires_at` is respected by queries and client filters, but no automated background expiry job or auto-threshold moderation rule is implemented yet.
- **Minor UI/layout gaps:**
  - Comparison cards show `"Community exposure unavailable"` briefly during initial route-hazard loading instead of a loading message.
  - Route bubble count pills (`"N rep"`) do not display a stale indicator when data is stale.
  - `_handlePlanRoute()` has no OSRM request generation guard (hazard fetches do have generation guards).

---

## M. Future Improvements (Proposed — Not Yet Implemented)

- **Routing:**
  - Hazard-aware detour generation using perpendicular OSRM via-waypoint requests when all returned alternatives intersect active hazards.
  - Expanded Navi Mumbai corridor coverage and improved alternative-route availability.
  - Self-hosted routing engine (e.g., Valhalla / GraphHopper) for true polygon/segment exclusion.
- **Live Safety:**
  - Foreground GPS-based alerts when approaching reported hazards along the selected route.
  - Optional background location monitoring and push notifications for nearby hazards.
  - Periodic/realtime hazard refresh during active journeys with alert deduplication.
- **Community Reporting:**
  - Automated expiry / archival of old hazard reports and relevance decay scoring.
  - Stronger report verification, duplicate-report merging, and moderation workflows.
- **Analytics:**
  - Historical hazard trend analysis using `hazard_reports` and `weather_observations`.
  - Identification of recurring waterlogging chokepoints.
  - Predictive flood-risk modeling once sufficient verified historical data is collected.
- **Reliability:**
  - Further hardening against Open-Meteo rate limits and upstream provider outages.
  - Improved SACHET feed parsing resilience and alert geometry matching.
  - Better offline/poor-network handling and retry UX.
- **Expansion:**
  - Geographic expansion beyond the Navi Mumbai pilot region.
  - Offline map tile caching support.
  - Additional environmental/traffic data providers.

---

## Attribution & Data Notices

- **Map tiles:** © OpenStreetMap contributors (`https://tile.openstreetmap.org/{z}/{x}/{y}.png`). Respect the OSM Tile Usage Policy for production traffic.
- **Weather forecasts:** Open-Meteo (CC BY 4.0 attribution required).
- **Official disaster alerts:** NDMA SACHET (CAP 1.2 / RSS public feed).
- **Geocoding:** Geoapify API (backend proxy).
- **Routing:** OSRM (`router.project-osrm.org`).
