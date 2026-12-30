# VARSHA Mobile (Flutter + Dart)

Flutter client for the VARSHA Navi Mumbai monsoon mobility and hazard-awareness pilot. See the [root README](../README.md) for full project architecture, backend API, database schema, deployment, limitations, and future roadmap.

---

## 1. Key Directory Structure

```text
flutter_app/lib/
├── main.dart                                  # Initializes SharedPreferences, AppConfig, and Supabase
├── app/
│   └── app.dart                               # VarshaApp MaterialApp & MainNavigationShell
├── core/
│   ├── config/
│   │   ├── app_config.dart                    # Hosted/Local API base URL & OSRM URL persistence
│   │   └── supabase_config.dart               # Compile-time Supabase URL & publishable key
│   ├── constants/                             # app_colors.dart, pilot_constants.dart
│   ├── errors/app_exceptions.dart             # Typed domain exceptions
│   └── theme/app_theme.dart                   # Material 3 theme
├── models/                                    # alert, auth_user, hazard, place, risk_assessment, route, scenario, weather
├── services/
│   ├── auth/auth_service.dart                 # Supabase Auth + GET /api/v1/auth/me
│   ├── hazards/hazard_service.dart            # /api/v1/hazards CRUD, votes, status, history
│   ├── location/location_service.dart         # One-shot Geolocator GPS wrapper (used in hazard reporting)
│   ├── places/places_service.dart             # /api/v1/places/search + 20 curated landmarks fallback
│   ├── routing/
│   │   ├── corridors.dart                     # 2 Navi Mumbai corridors & sampled-geometry isRouteDistinct
│   │   ├── hazard_proximity.dart              # Metric equirectangular point-to-segment distance engine
│   │   ├── osrm_service.dart                  # OSRM driving engine (alternatives=3) & OsrmDiagnostics
│   │   ├── route_community_hazards.dart       # Route bounds, community exposure scoring & ranking
│   │   └── route_risk_scoring.dart            # Independent 0–100 simulated prototype risk engine
│   └── weather/weather_service.dart           # /api/v1/rainfall, /api/v1/alerts & /api/v1/health checks
└── features/
    ├── auth/auth_screen.dart                  # Sign in / sign up / account view
    ├── hazards/                               # HazardReportSheet, HazardDetailsSheet
    ├── map/                                   # MapScreen, floating search, simulated & community markers,
    │                                          # route bubbles, callout badges, solid amber/slate polylines, legend
    ├── routing/                               # RoutePlannerSheet, RouteComparisonView, RouteRiskCard,
    │                                          # PlaceSearchField, PolylineHitTester
    ├── scenarios/scenario_selector.dart       # Demo scenario choice chips
    ├── settings/settings_sheet.dart           # Hosted/Local backend switcher & /api/v1/health check
    ├── shell/                                 # MainNavigationShell, TopStatusStrip, AboutSheet, PersistentDisclaimer
    └── weather/                               # WeatherAlertsScreen, WeatherAlertsSheet, forecast & alert views
```

---

## 2. React to Flutter Component Mapping

| Original React Component | Flutter Component (`flutter_app/lib/`) | Purpose |
| :--- | :--- | :--- |
| `components/StatusStrip.tsx` | `features/shell/top_status_strip.dart` | Header bar: brand wordmark, rain summary, alert badge, actions |
| `components/PersistentDisclaimer.tsx` | `features/shell/persistent_disclaimer.dart` | Persistent advisory bar anchored at bottom |
| `components/AboutDrawer.tsx` | `features/shell/about_sheet.dart` | Pilot scope, simulation, and methodology sheet |
| `components/WeatherModal.tsx` | `features/weather/weather_alerts_sheet.dart` & `weather_alerts_screen.dart` | 6-hr NWP rain forecast (IST) and NDMA SACHET alerts |
| `components/ScenarioControls.tsx` | `features/scenarios/scenario_selector.dart` | Choice chips switching simulated hazard sets |
| `components/RoutePlanner.tsx` | `features/routing/route_planner_sheet.dart` | Route planner, presets, community reports section |
| `components/RouteCard.tsx` | `features/routing/route_comparison_view.dart` | Route comparison cards (community exposure + simulated risk) |
| `components/RiskScoreGauge.tsx` | `features/routing/route_risk_card.dart` | 0–100 simulated risk score meter |
| `components/Map.tsx` | `features/map/map_screen.dart` | Interactive `FlutterMap` coordinating layers and sheets |
| `components/HazardMarkers.tsx` | `features/map/hazard_markers_layer.dart` | Simulated hazard markers (+ new `community_hazard_markers_layer.dart`) |
| `components/RoutePolyline.tsx` | `features/map/route_polyline_layer.dart` | Solid amber selected route & solid slate alternatives |
| `components/MapLegend.tsx` | `features/map/map_legend.dart` | Floating legend for hazards and routes |
| `services/routing/hazardProximity.ts` | `services/routing/hazard_proximity.dart` | Metric distance calculation engine |
| `services/routing/routeRiskScoring.ts` | `services/routing/route_risk_scoring.dart` | Stepped proximity weighting (`1.0`, `0.75`, `0.5`) |
| `services/routing/corridors.ts` | `services/routing/corridors.dart` | Vashi–Belapur & Airoli–Vashi fallback corridors |
| `services/routing/osrmService.ts` | `services/routing/osrm_service.dart` | OSRM driving API caller with fallback & diagnostics |
| `services/api/placesService.ts` | `services/places/places_service.dart` | Geocoding service with curated fallback |
| `services/api/weatherService.ts` | `services/weather/weather_service.dart` | Client for `/api/v1/rainfall`, `/api/v1/alerts`, `/api/v1/health` |

---

## 3. Configuration & Compile-Time Flags

Actual `--dart-define` keys read by `AppConfig` and `SupabaseConfig`:
- `SUPABASE_URL` — HTTPS Supabase project URL (required for Auth)
- `SUPABASE_PUBLISHABLE_KEY` — Supabase publishable/anon key (required for Auth; never pass a service-role key)
- `HOSTED_API_BASE_URL` — Hosted FastAPI backend URL (e.g., Render)
- `API_BASE_URL` — Optional override for default platform backend URL (`http://10.0.2.2:8000` on Android emulator, `http://127.0.0.1:8000` on desktop)
- `OSRM_ROUTER_URL` — Optional override for OSRM URL (default `https://router.project-osrm.org`)

Local backend default for physical Android testing is `http://192.168.31.31:8000` (`AppConfig.defaultLocalBackendUrl`). Users can switch between Hosted and Local URLs at runtime via the in-app **Settings** sheet (`SharedPreferences`).

---

## 4. Running & Testing

### Prerequisites
- Dart SDK `^3.13.7` (see `pubspec.yaml`) and matching Flutter SDK
- Android Studio / Android SDK for Android device/emulator builds

### Commands
```powershell
cd flutter_app
flutter pub get
flutter analyze --no-pub
flutter test --no-pub

# Run against hosted backend using gitignored .env.local:
.\run_hosted.ps1

# Build release APK using gitignored .env.local:
.\build_release.ps1
```

*(Or pass `--dart-define=...` flags directly to `flutter run`.)*

---

## 5. Guide for Java Developers Learning Flutter & Dart

- **Classes & Null Safety:** Dart classes use `extends` / `implements` (every class implicitly defines an interface). Non-nullable by default; append `?` for nullable types. Constructors assign fields concisely (`MyClass({required this.name, this.age = 0});`).
- **Async (`Future` vs `CompletableFuture`):** Use `async`/`await` with `Future<T>` rather than callback chains.
- **Declarative UI:** `UI = f(State)`. Call `setState(() { ... })` to trigger a rebuild rather than mutating view objects imperatively.
- **`StatelessWidget` vs `StatefulWidget`:** Immutable argument-driven widgets (e.g., `RouteRiskCard`) vs widgets owning mutable state (e.g., `MapScreen`).
- **`BuildContext`:** Locates themes, `MediaQuery`, and navigation routes in the widget tree (similar to Android `Context`).
