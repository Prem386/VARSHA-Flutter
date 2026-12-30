import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:varsha_flutter/core/config/app_config.dart';
import 'package:varsha_flutter/core/errors/app_exceptions.dart';
import 'package:varsha_flutter/core/theme/app_theme.dart';
import 'package:varsha_flutter/features/hazards/hazard_details_sheet.dart';
import 'package:varsha_flutter/features/map/map_screen.dart';
import 'package:varsha_flutter/features/map/route_bubbles_bar.dart';
import 'package:varsha_flutter/features/routing/route_comparison_view.dart';
import 'package:varsha_flutter/features/routing/route_planner_sheet.dart';
import 'package:varsha_flutter/features/routing/route_risk_card.dart';
import 'package:varsha_flutter/models/alert.dart';
import 'package:varsha_flutter/models/hazard.dart';
import 'package:varsha_flutter/models/route.dart';
import 'package:varsha_flutter/models/scenario.dart';
import 'package:varsha_flutter/models/weather.dart';
import 'package:varsha_flutter/services/auth/auth_service.dart';
import 'package:varsha_flutter/services/hazards/hazard_service.dart';
import 'package:varsha_flutter/services/routing/osrm_service.dart';
import 'package:varsha_flutter/services/routing/route_community_hazards.dart';
import 'package:varsha_flutter/services/weather/weather_service.dart';

class _FakeWeatherService extends WeatherService {
  @override
  Future<RainfallResponse> fetchRainfallForecast({
    double latitude = 19.0330,
    double longitude = 73.0297,
    int forecastHours = 24,
    String? customBaseUrl,
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<AlertListResponse> fetchOfficialAlerts({
    bool activeOnly = true,
    String? customBaseUrl,
  }) async {
    throw UnimplementedError();
  }
}

class _FakeOsrmService extends OsrmService {
  List<RoadRoute> mockRoutes;
  bool shouldThrow = false;
  _FakeOsrmService(this.mockRoutes);

  @override
  Future<List<RoadRoute>> fetchRoadRoutes(
    LatLng origin,
    LatLng destination, {
    String? customBaseUrl,
  }) async {
    if (shouldThrow) {
      throw const RoutingException('OSRM down');
    }
    return mockRoutes;
  }
}

class _FakeHazardService extends Fake implements HazardService {
  final Future<List<CommunityHazardReport>> Function(
    double latitude,
    double longitude,
    double radiusMeters,
    int limit,
  )
  onFetch;

  final ValueNotifier<Map<String, HazardVoteResponse>> _votes = ValueNotifier(
    const {},
  );

  int fetchCount = 0;

  _FakeHazardService({required this.onFetch});

  @override
  ValueListenable<Map<String, HazardVoteResponse>> get voteStatesListenable =>
      _votes;

  @override
  HazardVoteResponse? getVoteState(String reportId, {String? customBaseUrl}) =>
      _votes.value[reportId];

  @override
  void clearVoteStates() {
    _votes.value = const {};
  }

  @override
  bool isLikelyOwned(String reportId) => false;

  @override
  Future<List<CommunityHazardReport>> fetchNearbyHazards({
    required double latitude,
    required double longitude,
    double radiusMeters = 5000,
    int limit = 50,
    String? customBaseUrl,
  }) {
    fetchCount++;
    return onFetch(latitude, longitude, radiusMeters, limit);
  }

  @override
  Future<HazardVoteResponse> fetchHazardVotes(
    String reportId, {
    String? customBaseUrl,
  }) async {
    return HazardVoteResponse(
      reportId: reportId,
      confirmationCount: 2,
      clearingCount: 0,
      status: HazardStatus.active,
      isOwner: false,
    );
  }
}

class _FakeAuthService extends Fake implements AuthService {
  @override
  bool get isAuthenticated => false;

  @override
  User? get currentUser => null;

  @override
  Stream<AuthState> get authStateChanges => const Stream.empty();

  @override
  Map<String, String> authHeaders() => const {};
}

RoadRoute _sampleRouteA() => RoadRoute(
  id: 'route-a',
  label: 'Route 1 (Highway)',
  coordinates: const [LatLng(19.0600, 73.0000), LatLng(19.0600, 73.0200)],
  distanceMeters: 2200,
  durationSeconds: 1200, // 20 mins
  engineEstimateNotice: 'Estimate',
);

RoadRoute _sampleRouteB() => RoadRoute(
  id: 'route-b',
  label: 'Route 2 (Bypass)',
  coordinates: const [LatLng(19.0400, 73.0000), LatLng(19.0400, 73.0200)],
  distanceMeters: 2600,
  durationSeconds: 1440, // 24 mins
  engineEstimateNotice: 'Estimate',
);

CommunityHazardReport _sampleHazard({
  required String id,
  required LatLng coordinates,
  HazardType type = HazardType.waterlogging,
  HazardSeverity severity = HazardSeverity.high,
  String? description = 'Deep water near junction',
}) => CommunityHazardReport(
  id: id,
  hazardType: type,
  severity: severity,
  status: HazardStatus.active,
  coordinates: coordinates,
  description: description,
  createdAt: DateTime(2026, 12, 30, 12, 0),
);

Future<void> _tapRouteBubble(
  WidgetTester tester,
  String text, {
  double delta = 180,
}) async {
  final finder = find.text(text);
  final scrollable = find.descendant(
    of: find.byType(RouteBubblesBar),
    matching: find.byType(Scrollable),
  );
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(finder, delta, scrollable: scrollable);
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
  await tester.tap(finder.first);
}

Future<void> _planSampleRoute(WidgetTester tester) async {
  await tester.tap(find.text('Where to?'));
  await tester.pumpAndSettle();

  await tester.enterText(find.byType(TextField).first, 'Belapur');
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpAndSettle();
  await tester.tap(find.text('CBD Belapur Railway Station').first);
  await tester.pumpAndSettle();

  await tester.enterText(find.byType(TextField).first, 'Vashi');
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Vashi Railway Station').first);
  await tester.pumpAndSettle();

  await tester.tap(find.widgetWithText(ElevatedButton, 'Plan Route'));
  await tester.pumpAndSettle();
}

void main() {
  group('RoutePlannerSheet community reports section', () {
    testWidgets('shows empty honest state without claiming route is safe', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: Scaffold(
            body: RoutePlannerSheet(
              origin: const SelectedLocation(
                label: 'Vashi',
                coordinates: LatLng(19.06, 73.0),
              ),
              destination: const SelectedLocation(
                label: 'Belapur',
                coordinates: LatLng(19.02, 73.04),
              ),
              isIdentical: false,
              routes: [_sampleRouteA()],
              selectedRouteId: 'route-a',
              onSelectRoute: (_) {},
              routeStatus: RouteStatus.success,
              routeError: null,
              onPlanRoute: () {},
              onClearRoute: () {},
              selectedScenarioId: DemoScenarioId.baseline,
              onSelectScenario: (_) {},
              onSelectOrigin: (_) {},
              onSelectDestination: (_) {},
              isExpanded: true,
              communityHazardStatus: RouteCommunityHazardStatus.loaded,
              communityHazardWarnings: const [],
            ),
          ),
        ),
      );

      expect(find.text('Community Reports Near Route'), findsOneWidget);
      expect(find.text('Active Reports'), findsOneWidget);
      expect(find.textContaining('does not guarantee hazard-free'), findsOneWidget);
    });

    testWidgets('shows truncation and 50 km radius-cap notices', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: Scaffold(
            body: RoutePlannerSheet(
              origin: const SelectedLocation(
                label: 'Vashi',
                coordinates: LatLng(19.06, 73.0),
              ),
              destination: const SelectedLocation(
                label: 'Belapur',
                coordinates: LatLng(19.02, 73.04),
              ),
              isIdentical: false,
              routes: [_sampleRouteA()],
              selectedRouteId: 'route-a',
              onSelectRoute: (_) {},
              routeStatus: RouteStatus.success,
              routeError: null,
              onPlanRoute: () {},
              onClearRoute: () {},
              selectedScenarioId: DemoScenarioId.baseline,
              onSelectScenario: (_) {},
              onSelectOrigin: (_) {},
              onSelectDestination: (_) {},
              isExpanded: true,
              communityHazardStatus: RouteCommunityHazardStatus.loaded,
              communityHazardWarnings: const [],
              communityHazardsTruncated: true,
              communityHazardsRadiusCapped: true,
            ),
          ),
        ),
      );

      expect(find.textContaining('200 most recent active reports'), findsOneWidget);
      expect(find.textContaining('50 km query radius cap'), findsOneWidget);
    });

    testWidgets('collapsed sheet shows compact status suffixes without changing layout', (
      tester,
    ) async {
      Widget buildSheet({
        required RouteCommunityHazardStatus status,
        bool truncated = false,
        bool radiusCapped = false,
        bool stale = false,
        List<RouteCommunityHazardWarning> warnings = const [],
      }) {
        return MaterialApp(
          theme: AppTheme.lightTheme,
          home: Scaffold(
            body: RoutePlannerSheet(
              origin: const SelectedLocation(
                label: 'Vashi',
                coordinates: LatLng(19.06, 73.0),
              ),
              destination: const SelectedLocation(
                label: 'Belapur',
                coordinates: LatLng(19.02, 73.04),
              ),
              isIdentical: false,
              routes: [_sampleRouteA()],
              selectedRouteId: 'route-a',
              onSelectRoute: (_) {},
              routeStatus: RouteStatus.success,
              routeError: null,
              onPlanRoute: () {},
              onClearRoute: () {},
              selectedScenarioId: DemoScenarioId.baseline,
              onSelectScenario: (_) {},
              onSelectOrigin: (_) {},
              onSelectDestination: (_) {},
              isExpanded: false,
              communityHazardStatus: status,
              communityHazardsTruncated: truncated,
              communityHazardsRadiusCapped: radiusCapped,
              communityHazardsStale: stale,
              communityHazardWarnings: warnings,
            ),
          ),
        );
      }

      await tester.pumpWidget(
        buildSheet(status: RouteCommunityHazardStatus.loading),
      );
      expect(find.textContaining('Checking reports'), findsOneWidget);

      await tester.pumpWidget(
        buildSheet(status: RouteCommunityHazardStatus.error),
      );
      expect(find.textContaining('Report check failed'), findsOneWidget);

      await tester.pumpWidget(
        buildSheet(
          status: RouteCommunityHazardStatus.error,
          stale: true,
          warnings: [
            RouteCommunityHazardWarning(
              report: _sampleHazard(
                id: 's1',
                coordinates: const LatLng(19.0601, 73.0100),
              ),
              distanceMeters: 11,
            ),
          ],
        ),
      );
      expect(find.textContaining('Reports may be outdated'), findsOneWidget);

      await tester.pumpWidget(
        buildSheet(
          status: RouteCommunityHazardStatus.loaded,
          truncated: true,
          radiusCapped: true,
        ),
      );
      expect(find.textContaining('200-report / 50 km cap'), findsOneWidget);
    });
  });

  group('MapScreen static route proximity warnings', () {
    testWidgets(
      'shows banner, opens HazardDetailsSheet, and updates on route switch',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final hazardOnA = _sampleHazard(
          id: 'haz-route-a',
          coordinates: const LatLng(19.0602, 73.0100), // ~22m from Route A
          type: HazardType.floodedUnderpass,
          severity: HazardSeverity.high,
        );

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async {
            expect(limit, maxRouteHazardQueryLimit);
            return [hazardOnA];
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([
                _sampleRouteA(),
                _sampleRouteB(),
              ]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);

        // Phase 2B: auto-selects Route B (24 mins, exposure 0) over Route A (20 mins, exposure 35)
        expect(find.textContaining('Flooded Underpass (High)'), findsNothing);
        expect(find.textContaining('Route 2 (Bypass)'), findsOneWidget);

        // User can manually switch back to Route A and inspect its warning details
        await tester.tap(find.text('20 mins').first);
        await tester.pumpAndSettle();

        // Banner shows warning for Route A
        expect(find.textContaining('Flooded Underpass (High)'), findsOneWidget);
        expect(find.text('Details'), findsOneWidget);

        // Tap banner to open existing HazardDetailsSheet
        await tester.tap(find.text('Details'));
        await tester.pumpAndSettle();
        expect(find.byType(HazardDetailsSheet), findsOneWidget);

        // Dismiss sheet
        Navigator.of(tester.element(find.byType(HazardDetailsSheet))).pop();
        await tester.pumpAndSettle();

        // Switch back to Route B (far from hazard)
        await _tapRouteBubble(tester, '24 mins');
        await tester.pumpAndSettle();
        expect(find.textContaining('Flooded Underpass (High)'), findsNothing);
      },
    );

    testWidgets('shows non-blocking error in sheet and retries successfully', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1080, 2200);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      bool failNext = true;
      final hazardOnA = _sampleHazard(
        id: 'haz-retry',
        coordinates: const LatLng(19.0601, 73.0100),
        type: HazardType.waterlogging,
        severity: HazardSeverity.medium,
      );

      final fakeHazardService = _FakeHazardService(
        onFetch: (lat, lon, radius, limit) async {
          if (failNext) {
            failNext = false;
            throw const HazardApiException('Network down', 0);
          }
          return [hazardOnA];
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.lightTheme,
          home: MapScreen(
            weatherService: _FakeWeatherService(),
            osrmService: _FakeOsrmService([_sampleRouteA()]),
            hazardService: fakeHazardService,
            authService: _FakeAuthService(),
            autoFetch: false,
            autoFetchHazards: false,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await _planSampleRoute(tester);

      // Expand planner sheet to see inline error and Retry button
      await tester.tap(find.byTooltip('Expand route details'));
      await tester.pumpAndSettle();

      expect(find.text('Network down'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(find.textContaining('Waterlogging (Medium)'), findsOneWidget);
      expect(fakeHazardService.fetchCount, 2);
    });

    testWidgets(
      'rapid route switching during fetch computes warnings for newly selected route',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final completer = Completer<List<CommunityHazardReport>>();
        final hazardOnA = _sampleHazard(
          id: 'haz-a',
          coordinates: const LatLng(19.0601, 73.0100),
          type: HazardType.waterlogging,
          severity: HazardSeverity.low,
        );
        final hazardOnB = _sampleHazard(
          id: 'haz-b',
          coordinates: const LatLng(19.0401, 73.0100),
          type: HazardType.submergedRoad,
          severity: HazardSeverity.high,
        );

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) => completer.future,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA(), _sampleRouteB()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);

        // Switch to Route B while hazard fetch is still in flight
        await _tapRouteBubble(tester, '24 mins');
        await tester.pump();

        // Complete fetch now; banner must reflect Route B's hazard, not Route A's
        completer.complete([hazardOnA, hazardOnB]);
        await tester.pumpAndSettle();

        expect(find.textContaining('Submerged Road (High)'), findsOneWidget);
        expect(find.textContaining('Waterlogging (Low)'), findsNothing);
      },
    );

    testWidgets(
      'clearing route during in-flight fetch discards stale response',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final completer = Completer<List<CommunityHazardReport>>();
        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) => completer.future,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);

        // Clear route via expanded sheet Clear button (use finite pumps while spinner is active)
        await tester.tap(find.byTooltip('Expand route details'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('Clear Line'));
        await tester.pumpAndSettle();

        // Complete stale fetch after route was cleared
        completer.complete([
          _sampleHazard(
            id: 'stale-haz',
            coordinates: const LatLng(19.0601, 73.0100),
            type: HazardType.floodedUnderpass,
            severity: HazardSeverity.high,
          ),
        ]);
        await tester.pumpAndSettle();

        expect(find.textContaining('Flooded Underpass (High)'), findsNothing);
      },
    );

    testWidgets(
      'backend environment switch invalidates in-flight route hazard fetch',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        AppConfig.resetInitializationForTesting();
        await AppConfig.initialize();
        await AppConfig.setLocalApiBaseUrl('https://local.example.test');
        await AppConfig.setHostedApiBaseUrl('https://hosted.example.test');
        await AppConfig.setBackendEnvironment(BackendEnvironment.local);

        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final oldCompleter = Completer<List<CommunityHazardReport>>();
        final newCompleter = Completer<List<CommunityHazardReport>>();
        int routeFetchCall = 0;

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) {
            if (limit == maxRouteHazardQueryLimit) {
              routeFetchCall++;
              return routeFetchCall == 1
                  ? oldCompleter.future
                  : newCompleter.future;
            }
            return Future.value(const []);
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);
        expect(routeFetchCall, 1);

        // Clear route & endpoints to access Settings while old route fetch is in flight
        await tester.tap(find.byTooltip('Clear route'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Clear all'));
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('Settings'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('env_option_hosted')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        Navigator.of(
          tester.element(find.byKey(const Key('env_option_hosted'))),
        ).pop();
        await tester.pumpAndSettle();

        // Stale response from old backend must be ignored
        oldCompleter.complete([
          _sampleHazard(
            id: 'old-env-haz',
            coordinates: const LatLng(19.0601, 73.0100),
            type: HazardType.floodedUnderpass,
            severity: HazardSeverity.high,
          ),
        ]);
        await tester.pumpAndSettle();
        expect(find.textContaining('Flooded Underpass (High)'), findsNothing);

        // Re-plan route on hosted backend; new fetch applies cleanly
        await _planSampleRoute(tester);
        expect(routeFetchCall, 2);
        newCompleter.complete([
          _sampleHazard(
            id: 'new-env-haz',
            coordinates: const LatLng(19.0601, 73.0100),
            type: HazardType.trafficObstruction,
            severity: HazardSeverity.low,
          ),
        ]);
        await tester.pumpAndSettle();
        expect(find.textContaining('Traffic Obstruction (Low)'), findsOneWidget);
      },
    );

    testWidgets(
      'replanning failure clears prior warnings and keeps UI clean',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final fakeOsrm = _FakeOsrmService([_sampleRouteA()]);
        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async => [
            _sampleHazard(
              id: 'old-haz',
              coordinates: const LatLng(19.0601, 73.0100),
              type: HazardType.waterlogging,
              severity: HazardSeverity.high,
            ),
          ],
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: fakeOsrm,
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);
        expect(find.textContaining('Waterlogging (High)'), findsOneWidget);

        // Expand sheet, make next OSRM call fail, and recalculate
        await tester.tap(find.byTooltip('Expand route details'));
        await tester.pumpAndSettle();
        fakeOsrm.shouldThrow = true;
        final recalcBtn = find.widgetWithText(
          ElevatedButton,
          'Recalculate Routes',
        );
        await tester.scrollUntilVisible(
          recalcBtn,
          250,
          scrollable: find.descendant(
            of: find.byType(RoutePlannerSheet),
            matching: find.byType(Scrollable),
          ).first,
        );
        await tester.tap(recalcBtn);
        await tester.pumpAndSettle();

        expect(find.textContaining('Waterlogging (High)'), findsNothing);
      },
    );

    testWidgets(
      'failed refresh after warnings loaded preserves warnings marked stale',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        bool failRefresh = false;
        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async {
            if (failRefresh) {
              throw const HazardApiException('Server timeout', 0);
            }
            return [
              _sampleHazard(
                id: 'keep-haz',
                coordinates: const LatLng(19.0601, 73.0100),
                type: HazardType.waterlogging,
                severity: HazardSeverity.high,
              ),
            ];
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);
        expect(find.textContaining('Waterlogging (High)'), findsOneWidget);
        expect(find.textContaining('(stale)'), findsNothing);

        // Expand sheet and trigger manual refresh that fails
        await tester.tap(find.byTooltip('Expand route details'));
        await tester.pumpAndSettle();
        failRefresh = true;
        await tester.tap(find.byTooltip('Refresh community reports'));
        await tester.pumpAndSettle();

        // Warning preserved and clearly marked stale
        expect(find.text('Stale Reports'), findsOneWidget);
        expect(find.textContaining('(stale)'), findsOneWidget);
        expect(find.textContaining('Showing previous reports'), findsOneWidget);
      },
    );

    testWidgets(
      'multiple warnings show highest severity and narrow width keeps distance visible',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async => [
            _sampleHazard(
              id: 'm1',
              coordinates: const LatLng(19.0601, 73.0100),
              type: HazardType.trafficObstruction,
              severity: HazardSeverity.low,
            ),
            _sampleHazard(
              id: 'm2',
              coordinates: const LatLng(19.0603, 73.0120),
              type: HazardType.floodedUnderpass,
              severity: HazardSeverity.high,
            ),
          ],
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);

        expect(find.textContaining('2 active reports within 100 m'), findsOneWidget);
        expect(find.textContaining('Highest severity: High'), findsOneWidget);
        expect(find.text('View'), findsOneWidget);

        // Simulated risk score card remains independent (still score 0 with baseline hazards far away)
        await tester.tap(find.text('View'));
        await tester.pumpAndSettle();
        expect(find.byType(RouteRiskCard), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(RouteRiskCard),
            matching: find.text('0'),
          ),
          findsOneWidget,
        );
        expect(find.textContaining('~11 m from route'), findsOneWidget);
      },
    );

    testWidgets(
      'switching from invalid route alternative to valid route restores loaded state without refetch',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final invalidRouteA = RoadRoute(
          id: 'route-invalid',
          label: 'Route 1 (Invalid)',
          coordinates: const [
            LatLng(19.0600, 73.0000),
            LatLng(95.0000, 73.0200), // invalid latitude
          ],
          distanceMeters: 2200,
          durationSeconds: 1200, // 20 mins
          engineEstimateNotice: 'Estimate',
        );
        final validRouteB = _sampleRouteB(); // 24 mins
        final hazardOnB = _sampleHazard(
          id: 'haz-on-b',
          coordinates: const LatLng(19.0401, 73.0100),
          type: HazardType.submergedRoad,
          severity: HazardSeverity.high,
        );

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async => [hazardOnB],
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([invalidRouteA, validRouteB]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);
        expect(fakeHazardService.fetchCount, 1);

        // Invalid Route A shows error status in collapsed sheet suffix
        expect(find.textContaining('Report check failed'), findsOneWidget);

        // Switch to valid Route B — must clear invalid-geometry error without refetching
        await _tapRouteBubble(tester, '24 mins');
        await tester.pumpAndSettle();

        expect(fakeHazardService.fetchCount, 1);
        expect(find.textContaining('Report check failed'), findsNothing);
        expect(find.textContaining('Submerged Road (High)'), findsOneWidget);

        // Switching back to invalid Route A shows error again
        await _tapRouteBubble(tester, '20 mins', delta: -180);
        await tester.pumpAndSettle();
        expect(find.textContaining('Report check failed'), findsOneWidget);
        expect(find.textContaining('Submerged Road (High)'), findsNothing);
      },
    );

    testWidgets(
      'retaining stale flag while retry refresh is in flight with Completer',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final retryCompleter = Completer<List<CommunityHazardReport>>();
        int call = 0;
        final initialHazard = _sampleHazard(
          id: 'stale-keep',
          coordinates: const LatLng(19.0601, 73.0100),
          type: HazardType.waterlogging,
          severity: HazardSeverity.high,
        );

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) {
            call++;
            if (call == 1) return Future.value([initialHazard]);
            if (call == 2) {
              return Future.error(const HazardApiException('Offline', 0));
            }
            return retryCompleter.future;
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);
        expect(find.textContaining('Waterlogging (High)'), findsOneWidget);

        // Expand sheet and trigger failing refresh -> stale
        await tester.tap(find.byTooltip('Expand route details'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Refresh community reports'));
        await tester.pumpAndSettle();
        expect(find.text('Stale Reports'), findsOneWidget);
        expect(find.textContaining('(stale)'), findsOneWidget);

        // Trigger Retry that stays in flight -> must remain marked stale!
        await tester.tap(find.text('Retry'));
        await tester.pump();
        expect(find.text('Stale Reports'), findsOneWidget);
        expect(find.textContaining('(stale)'), findsOneWidget);

        // Once Retry succeeds, stale tag clears
        retryCompleter.complete([initialHazard]);
        await tester.pumpAndSettle();
        expect(find.text('Active Reports'), findsOneWidget);
        expect(find.textContaining('(stale)'), findsNothing);
      },
    );

    testWidgets(
      'onReportUpdated triggers route hazard refresh preserving existing warnings on failure',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final hazard = _sampleHazard(
          id: 'upd-haz',
          coordinates: const LatLng(19.0601, 73.0100),
          type: HazardType.waterlogging,
          severity: HazardSeverity.high,
        );
        bool failRouteRefresh = false;

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async {
            if (failRouteRefresh && limit == maxRouteHazardQueryLimit) {
              throw const HazardApiException('Refresh failed', 0);
            }
            return [hazard];
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);
        expect(find.text('Details'), findsOneWidget);

        // Open HazardDetailsSheet from banner
        await tester.tap(find.text('Details'));
        await tester.pumpAndSettle();

        final sheet = tester.widget<HazardDetailsSheet>(
          find.byType(HazardDetailsSheet),
        );
        failRouteRefresh = true;
        sheet.onReportUpdated?.call();
        await tester.pumpAndSettle();

        // Dismiss sheet; warning must remain visible and marked stale
        Navigator.of(tester.element(find.byType(HazardDetailsSheet))).pop();
        await tester.pumpAndSettle();
        expect(find.textContaining('(stale)'), findsOneWidget);
      },
    );

    testWidgets(
      'manual selection before initial fetch completes prevents auto-switching',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final completer = Completer<List<CommunityHazardReport>>();
        final hazardOnA = _sampleHazard(
          id: 'haz-on-a-manual',
          coordinates: const LatLng(19.0601, 73.0100),
          type: HazardType.waterlogging,
          severity: HazardSeverity.high,
        );

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) => completer.future,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA(), _sampleRouteB()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);

        // Explicitly tap already-selected Route A while fetch is still in flight
        await tester.tap(find.text('20 mins').first);
        await tester.pump();

        // Complete fetch with high hazard on A and clear B; must STAY on A
        completer.complete([hazardOnA]);
        await tester.pumpAndSettle();

        expect(find.textContaining('Waterlogging (High)'), findsOneWidget);
        expect(find.textContaining('Route 1 (Highway)'), findsOneWidget);
      },
    );

    testWidgets(
      'equal non-zero exposure scores preserve OSRM default',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async => [
            _sampleHazard(
              id: 'tie-a',
              coordinates: const LatLng(19.0601, 73.0100),
              severity: HazardSeverity.high,
            ),
            _sampleHazard(
              id: 'tie-b',
              coordinates: const LatLng(19.0401, 73.0100),
              severity: HazardSeverity.high,
            ),
          ],
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA(), _sampleRouteB()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);

        // Both routes tie at 35.0 -> keep OSRM default Route 1 (Highway)
        expect(find.textContaining('Route 1 (Highway)'), findsOneWidget);
        expect(find.textContaining('Waterlogging (High)'), findsOneWidget);
      },
    );

    testWidgets(
      'refresh does not auto-switch away from selected route after manual choice',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        int call = 0;
        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async {
            call++;
            if (call == 1) {
              return [
                _sampleHazard(
                  id: 'init-haz-a',
                  coordinates: const LatLng(19.0601, 73.0100),
                  severity: HazardSeverity.medium,
                ),
              ];
            }
            // Refresh reports even higher hazard on Route A, still clear on Route B
            return [
              _sampleHazard(
                id: 'new-haz-a',
                coordinates: const LatLng(19.0601, 73.0100),
                severity: HazardSeverity.high,
              ),
            ];
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA(), _sampleRouteB()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);
        // Auto-selected Route B initially
        expect(find.textContaining('Route 2 (Bypass)'), findsOneWidget);

        // User manually switches back to Route A
        await tester.tap(find.text('20 mins').first);
        await tester.pumpAndSettle();
        expect(find.textContaining('Waterlogging (Medium)'), findsOneWidget);

        // Trigger manual refresh; must stay on Route A and update warning to High
        await tester.tap(find.byTooltip('Expand route details'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Refresh community reports'));
        await tester.pumpAndSettle();

        expect(find.textContaining('Waterlogging (High)'), findsOneWidget);
      },
    );

    testWidgets(
      'successful empty report response evaluates both routes with zero exposure and preserves OSRM default',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async => const [],
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA(), _sampleRouteB()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);
        expect(find.textContaining('Route 1 (Highway)'), findsOneWidget);

        await tester.tap(find.byTooltip('Expand route details'));
        await tester.pumpAndSettle();
        expect(find.text('No community reports detected'), findsNWidgets(2));
        expect(
          find.text('Preferred due to lower reported community-hazard exposure.'),
          findsNothing,
        );
      },
    );

    testWidgets(
      'comparison card shows single, multiple, direct-hit, unevaluated exposure, and clear sim labels',
      (tester) async {
        final routeA = _sampleRouteA();
        final routeB = _sampleRouteB();
        final directReport = _sampleHazard(
          id: 'r-direct',
          coordinates: const LatLng(19.0601, 73.0100), // ~11m
          severity: HazardSeverity.high,
        );
        final secondReport = _sampleHazard(
          id: 'r-second',
          coordinates: const LatLng(19.0605, 73.0120), // ~55m
          severity: HazardSeverity.medium,
        );

        final exposures = {
          'route-a': RouteCommunityExposure(
            routeId: 'route-a',
            isEvaluated: true,
            warnings: [
              RouteCommunityHazardWarning(
                report: directReport,
                distanceMeters: 11.1,
              ),
              RouteCommunityHazardWarning(
                report: secondReport,
                distanceMeters: 55.6,
              ),
            ],
            exposureScore: 45.0,
            directHitCount: 1,
            highSeverityCount: 1,
          ),
          'route-b': const RouteCommunityExposure(
            routeId: 'route-b',
            isEvaluated: false,
            warnings: [],
            exposureScore: 0.0,
            directHitCount: 0,
            highSeverityCount: 0,
          ),
        };

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    RouteBubblesBar(
                      routes: [routeA, routeB],
                      selectedRouteId: 'route-a',
                      onSelectRoute: (_) {},
                      communityExposures: exposures,
                    ),
                    RouteComparisonView(
                      routes: [routeA, routeB],
                      selectedRouteId: 'route-a',
                      onSelectRoute: (_) {},
                      onClearRoute: () {},
                      communityExposures: exposures,
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        expect(find.text('2 community reports nearby'), findsOneWidget);
        expect(find.text('1 report on or very close to route (within 25 m)'), findsOneWidget);
        expect(find.text('1 high severity'), findsOneWidget);
        expect(find.text('Nearest: ~11 m'), findsOneWidget);
        expect(find.text('Community exposure unavailable'), findsOneWidget);
        expect(find.text('2 rep'), findsOneWidget);

        // Single report case
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: Scaffold(
              body: SingleChildScrollView(
                child: RouteComparisonView(
                  routes: [routeA],
                  selectedRouteId: 'route-a',
                  onSelectRoute: (_) {},
                  onClearRoute: () {},
                  communityExposures: {
                    'route-a': RouteCommunityExposure(
                      routeId: 'route-a',
                      isEvaluated: true,
                      warnings: [
                        RouteCommunityHazardWarning(
                          report: secondReport,
                          distanceMeters: 55.6,
                        ),
                      ],
                      exposureScore: 10.0,
                      directHitCount: 0,
                      highSeverityCount: 0,
                    ),
                  },
                ),
              ),
            ),
          ),
        );
        expect(find.text('1 community report nearby'), findsOneWidget);
      },
    );

    testWidgets(
      'auto-preferred explanation appears after automatic switch and disappears after manual selection',
      (tester) async {
        tester.view.physicalSize = const Size(1080, 2200);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final fakeHazardService = _FakeHazardService(
          onFetch: (lat, lon, radius, limit) async => [
            _sampleHazard(
              id: 'haz-auto-a',
              coordinates: const LatLng(19.0601, 73.0100),
              severity: HazardSeverity.high,
            ),
          ],
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.lightTheme,
            home: MapScreen(
              weatherService: _FakeWeatherService(),
              osrmService: _FakeOsrmService([_sampleRouteA(), _sampleRouteB()]),
              hazardService: fakeHazardService,
              authService: _FakeAuthService(),
              autoFetch: false,
              autoFetchHazards: false,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _planSampleRoute(tester);

        // Expand sheet -> explanation visible on auto-preferred Route B
        await tester.tap(find.byTooltip('Expand route details'));
        await tester.pumpAndSettle();
        expect(
          find.text('Preferred due to lower reported community-hazard exposure.'),
          findsOneWidget,
        );
        expect(find.text('Sim: Clear'), findsWidgets);

        // Manually tap Route A bubble -> explanation must disappear
        await tester.tap(find.text('20 mins').first);
        await tester.pumpAndSettle();
        expect(
          find.text('Preferred due to lower reported community-hazard exposure.'),
          findsNothing,
        );
      },
    );
  });
}
