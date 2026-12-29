import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthApiException;
import 'package:varsha_flutter/core/config/app_config.dart';
import 'package:varsha_flutter/core/errors/app_exceptions.dart';
import 'package:varsha_flutter/features/hazards/hazard_details_sheet.dart';
import 'package:varsha_flutter/features/hazards/hazard_report_sheet.dart';
import 'package:varsha_flutter/features/map/community_hazard_markers_layer.dart';
import 'package:varsha_flutter/features/map/map_screen.dart';
import 'package:varsha_flutter/models/hazard.dart';
import 'package:varsha_flutter/services/auth/auth_service.dart';
import 'package:varsha_flutter/services/hazards/hazard_service.dart';
import 'package:varsha_flutter/services/location/location_service.dart';

const _testBaseUrl = 'https://api.example.test';
const _testToken = 'test-jwt-token-xyz';
const _testReportId = '550e8400-e29b-41d4-a716-446655440000';

class _FakeAuthService extends Fake implements AuthService {
  bool signedIn;
  String? userId;
  _FakeAuthService({this.signedIn = true, this.userId = 'user-a'});

  @override
  bool get isAuthenticated => signedIn;

  @override
  Stream<AuthState> get authStateChanges => const Stream<AuthState>.empty();

  @override
  String? get accessToken => signedIn ? _testToken : null;

  @override
  Map<String, String> authHeaders() => {
    'Accept': 'application/json',
    if (signedIn) 'Authorization': 'Bearer $_testToken',
  };

  @override
  User? get currentUser => (signedIn && userId != null)
      ? User(
          id: userId!,
          appMetadata: const {},
          userMetadata: const {},
          aud: 'authenticated',
          createdAt: '2026-01-01T00:00:00Z',
        )
      : null;
}

class _FakeHazardService extends Fake implements HazardService {
  final Future<List<CommunityHazardReport>> Function(double lat, double lon)
  onFetch;
  final Future<CommunityHazardReport> Function(HazardCreateRequest req)?
  onCreate;
  final ValueNotifier<Map<String, HazardVoteResponse>> _votes =
      ValueNotifier<Map<String, HazardVoteResponse>>(const {});

  _FakeHazardService({required this.onFetch, this.onCreate});

  @override
  ValueListenable<Map<String, HazardVoteResponse>> get voteStatesListenable =>
      _votes;

  @override
  HazardVoteResponse? getVoteState(String reportId, {String? customBaseUrl}) =>
      _votes.value[reportId];

  @override
  void clearVoteStates() {
    if (_votes.value.isNotEmpty) {
      _votes.value = const {};
    }
  }

  @override
  Future<List<CommunityHazardReport>> fetchNearbyHazards({
    required double latitude,
    required double longitude,
    double radiusMeters = 5000,
    int limit = 50,
    String? customBaseUrl,
  }) => onFetch(latitude, longitude);

  @override
  Future<CommunityHazardReport> createHazard(
    HazardCreateRequest request, {
    String? customBaseUrl,
  }) {
    if (onCreate != null) return onCreate!(request);
    throw UnimplementedError();
  }

  @override
  bool isLikelyOwned(String reportId) => false;
}

class _FakeLocationService extends Fake implements LocationService {
  LatLng location;
  _FakeLocationService(this.location);

  @override
  Future<LatLng> getCurrentLocation() async => location;
}

CommunityHazardReport _sampleReport({
  String id = _testReportId,
  HazardStatus status = HazardStatus.active,
  HazardSeverity severity = HazardSeverity.high,
}) {
  return CommunityHazardReport(
    id: id,
    hazardType: HazardType.floodedUnderpass,
    severity: severity,
    status: status,
    description: 'Water up to bumper height',
    coordinates: const LatLng(19.0771, 72.9986),
    createdAt: DateTime.parse('2026-07-15T08:30:00Z'),
  );
}

Map<String, dynamic> _sampleReportJson({
  String id = _testReportId,
  String status = 'active',
}) => {
  'id': id,
  'hazard_type': 'flooded_underpass',
  'severity': 'high',
  'status': status,
  'description': 'Water up to bumper height',
  'latitude': 19.0771,
  'longitude': 72.9986,
  'created_at': '2026-07-15T08:30:00Z',
  'expires_at': null,
};

void main() {
  group('Hazard models', () {
    test('CommunityHazardReport round-trips JSON cleanly', () {
      final report = CommunityHazardReport.fromJson(_sampleReportJson());
      expect(report.id, _testReportId);
      expect(report.hazardType, HazardType.floodedUnderpass);
      expect(report.severity, HazardSeverity.high);
      expect(report.status, HazardStatus.active);
      expect(report.coordinates.latitude, 19.0771);
      expect(report.coordinates.longitude, 72.9986);

      final json = report.toJson();
      expect(json['hazard_type'], 'flooded_underpass');
      expect(json['severity'], 'high');
      expect(json['status'], 'active');
    });

    test('HazardCreateRequest trims description and uses snake_case type', () {
      const req = HazardCreateRequest(
        hazardType: HazardType.trafficObstruction,
        severity: HazardSeverity.low,
        latitude: 19.0330,
        longitude: 73.0297,
        description: '  Fallen branch  ',
      );
      expect(req.toJson(), {
        'hazard_type': 'traffic_obstruction',
        'severity': 'low',
        'latitude': 19.0330,
        'longitude': 73.0297,
        'description': 'Fallen branch',
      });
    });

    test('Vote, status, and history responses parse backend payloads', () {
      final vote = HazardVoteResponse.fromJson({
        'report_id': _testReportId,
        'current_user_vote': 'confirm',
        'confirmation_count': 3,
        'clearing_count': 1,
        'status': 'active',
      });
      expect(vote.currentUserVote, HazardVoteType.confirm);
      expect(vote.confirmationCount, 3);
      expect(vote.clearingCount, 1);

      final status = HazardStatusUpdateResponse.fromJson({
        'report_id': _testReportId,
        'previous_status': 'active',
        'status': 'resolved',
        'updated_at': '2026-07-15T10:00:00Z',
      });
      expect(status.previousStatus, HazardStatus.active);
      expect(status.status, HazardStatus.resolved);

      final history = HazardStatusHistoryResponse.fromJson({
        'report_id': _testReportId,
        'total': 1,
        'history': [
          {
            'id': 'hist-1',
            'from_status': 'active',
            'to_status': 'resolved',
            'changed_by': 'user-1',
            'reason': 'Cleared',
            'changed_at': '2026-07-15T10:00:00Z',
          },
        ],
      });
      expect(history.total, 1);
      expect(history.history.first.reason, 'Cleared');
    });
  });

  group('HazardService', () {
    test('fetchNearbyHazards sends expected query parameters', () async {
      late Uri capturedUri;
      final client = MockClient((req) async {
        capturedUri = req.url;
        return http.Response(
          jsonEncode({'total': 1, 'hazards': [_sampleReportJson()]}),
          200,
        );
      });
      final service = HazardService(
        httpClient: client,
        authService: _FakeAuthService(signedIn: false),
      );

      final reports = await service.fetchNearbyHazards(
        latitude: 19.0330,
        longitude: 73.0297,
        radiusMeters: 3000,
        limit: 25,
        customBaseUrl: _testBaseUrl,
      );

      expect(capturedUri.path, '/api/v1/hazards');
      expect(capturedUri.queryParameters['lat'], '19.033');
      expect(capturedUri.queryParameters['lon'], '73.0297');
      expect(capturedUri.queryParameters['radius_m'], '3000.0');
      expect(capturedUri.queryParameters['limit'], '25');
      expect(capturedUri.queryParameters['status'], 'active');
      expect(capturedUri.queryParameters['include_expired'], 'false');
      expect(reports, hasLength(1));
      expect(reports.first.id, _testReportId);
    });

    test('createHazard attaches Bearer header and marks report owned', () async {
      String? authHeader;
      final client = MockClient((req) async {
        authHeader = req.headers['Authorization'];
        expect(req.method, 'POST');
        return http.Response(jsonEncode(_sampleReportJson()), 201);
      });
      final service = HazardService(
        httpClient: client,
        authService: _FakeAuthService(signedIn: true),
      );

      final created = await service.createHazard(
        const HazardCreateRequest(
          hazardType: HazardType.waterlogging,
          severity: HazardSeverity.medium,
          latitude: 19.0771,
          longitude: 72.9986,
        ),
        customBaseUrl: _testBaseUrl,
      );

      expect(authHeader, 'Bearer $_testToken');
      expect(service.isLikelyOwned(created.id), isTrue);
    });

    test('authenticated methods throw 401 when signed out', () async {
      final service = HazardService(
        httpClient: MockClient((_) async => http.Response('', 500)),
        authService: _FakeAuthService(signedIn: false),
      );

      await expectLater(
        service.createHazard(
          const HazardCreateRequest(
            hazardType: HazardType.waterlogging,
            severity: HazardSeverity.low,
            latitude: 19.0330,
            longitude: 73.0297,
          ),
          customBaseUrl: _testBaseUrl,
        ),
        throwsA(isA<HazardApiException>().having((e) => e.statusCode, 'statusCode', 401)),
      );
      await expectLater(
        service.voteHazard(
          reportId: _testReportId,
          vote: HazardVoteType.confirm,
          customBaseUrl: _testBaseUrl,
        ),
        throwsA(isA<HazardApiException>().having((e) => e.statusCode, 'statusCode', 401)),
      );
      await expectLater(
        service.updateHazardStatus(
          reportId: _testReportId,
          status: HazardStatus.resolved,
          customBaseUrl: _testBaseUrl,
        ),
        throwsA(isA<HazardApiException>().having((e) => e.statusCode, 'statusCode', 401)),
      );
    });

    test('parses backend detail and sanitizes leaked tokens', () async {
      final client = MockClient((req) async {
        return http.Response(
          jsonEncode({'detail': 'Conflict: report is not active.'}),
          409,
        );
      });
      final service = HazardService(
        httpClient: client,
        authService: _FakeAuthService(signedIn: true),
      );
      await expectLater(
        service.voteHazard(
          reportId: _testReportId,
          vote: HazardVoteType.clear,
          customBaseUrl: _testBaseUrl,
        ),
        throwsA(
          isA<HazardApiException>()
              .having((e) => e.statusCode, 'statusCode', 409)
              .having((e) => e.message, 'message', 'Conflict: report is not active.'),
        ),
      );

      final leakyClient = MockClient(
        (_) async => http.Response(
          jsonEncode({'detail': 'bad token $_testToken'}),
          401,
        ),
      );
      final leakyService = HazardService(
        httpClient: leakyClient,
        authService: _FakeAuthService(signedIn: true),
      );
      await expectLater(
        leakyService.voteHazard(
          reportId: _testReportId,
          vote: HazardVoteType.confirm,
          customBaseUrl: _testBaseUrl,
        ),
        throwsA(
          isA<HazardApiException>().having(
            (e) => e.message,
            'message',
            isNot(contains(_testToken)),
          ),
        ),
      );
    });

    test('fetchHazardHistory handles empty history response', () async {
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({'report_id': _testReportId, 'total': 0, 'history': []}),
          200,
        ),
      );
      final service = HazardService(
        httpClient: client,
        authService: _FakeAuthService(signedIn: false),
      );
      final res = await service.fetchHazardHistory(
        _testReportId,
        customBaseUrl: _testBaseUrl,
      );
      expect(res.total, 0);
      expect(res.history, isEmpty);
    });
  });

  group('Hazard widgets', () {
    test('HazardReportSheet validates pilot bounds', () {
      expect(
        HazardReportSheet.validateCoordinates(const LatLng(19.0330, 73.0297)),
        isNull,
      );
      expect(
        HazardReportSheet.validateCoordinates(const LatLng(28.6139, 77.2090)),
        isNotNull,
      );
      expect(
        HazardReportSheet.validateCoordinates(const LatLng(95.0, 73.0297)),
        isNotNull,
      );
    });

    testWidgets('HazardReportSheet blocks submit outside pilot bounds', (tester) async {
      final auth = _FakeAuthService(signedIn: true);
      final service = HazardService(
        httpClient: MockClient((_) async => http.Response('', 500)),
        authService: auth,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardReportSheet(
              hazardService: service,
              authService: auth,
              locationService: _FakeLocationService(const LatLng(19.0330, 73.0297)),
              initialLocation: const LatLng(28.6139, 77.2090),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Submit Hazard Report'));
      await tester.pumpAndSettle();

      expect(
        find.text('Location must be within the Navi Mumbai pilot area.'),
        findsOneWidget,
      );
    });

    testWidgets('HazardDetailsSheet votes, resolves owned report, and loads history', (tester) async {
      final auth = _FakeAuthService(signedIn: true);
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/hazards' && req.method == 'POST') {
          return http.Response(jsonEncode(_sampleReportJson()), 201);
        }
        if (req.url.path.endsWith('/vote')) {
          return http.Response(
            jsonEncode({
              'report_id': _testReportId,
              'current_user_vote': 'confirm',
              'confirmation_count': 2,
              'clearing_count': 0,
              'status': 'active',
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/status')) {
          return http.Response(
            jsonEncode({
              'report_id': _testReportId,
              'previous_status': 'active',
              'status': 'resolved',
              'updated_at': '2026-07-15T10:00:00Z',
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/history')) {
          return http.Response(
            jsonEncode({
              'report_id': _testReportId,
              'total': 1,
              'history': [
                {
                  'id': 'h1',
                  'from_status': 'active',
                  'to_status': 'resolved',
                  'reason': 'Water receded',
                  'changed_by': 'u1',
                  'changed_at': '2026-07-15T10:00:00Z',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('', 404);
      });
      final service = HazardService(httpClient: client, authService: auth);
      // Mark report as owned by creating it in this session.
      final report = await service.createHazard(
        const HazardCreateRequest(
          hazardType: HazardType.floodedUnderpass,
          severity: HazardSeverity.high,
          latitude: 19.0771,
          longitude: 72.9986,
        ),
        customBaseUrl: _testBaseUrl,
      );

      var refreshed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: report,
              hazardService: service,
              authService: auth,
              onReportUpdated: () => refreshed = true,
            ),
          ),
        ),
      );

      // Vote confirm shows returned counts
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('Confirm (2)'), findsOneWidget);
      expect(find.text('Clear (0)'), findsOneWidget);

      // Owner actions visible -> Resolve with confirmation dialog
      expect(find.text('Resolve'), findsOneWidget);
      expect(find.text('Dismiss'), findsOneWidget);
      await tester.tap(find.text('Resolve'));
      await tester.pumpAndSettle();
      expect(find.text('Resolve report?'), findsOneWidget);
      await tester.tap(find.widgetWithText(ElevatedButton, 'Resolve').last);
      await tester.pumpAndSettle();
      expect(refreshed, isTrue);
      expect(find.text('RESOLVED'), findsOneWidget);

      // View history displays recorded transition
      await tester.tap(find.text('View Status History'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Active to Resolved'), findsOneWidget);
      expect(find.text('Water receded'), findsOneWidget);
    });

    testWidgets('HazardDetailsSheet shows empty history state', (tester) async {
      final auth = _FakeAuthService(signedIn: false);
      final service = HazardService(
        httpClient: MockClient(
          (_) async => http.Response(
            jsonEncode({'report_id': _testReportId, 'total': 0, 'history': []}),
            200,
          ),
        ),
        authService: auth,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: _sampleReport(),
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );

      // Owner actions hidden for non-owner
      expect(find.text('Owner Actions'), findsNothing);

      await tester.tap(find.text('View Status History'));
      await tester.pumpAndSettle();
      expect(find.text('No status changes recorded yet.'), findsOneWidget);
    });

    testWidgets('CommunityHazardMarkersLayer renders marker and handles tap', (tester) async {
      CommunityHazardReport? tapped;
      final report = _sampleReport();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FlutterMap(
              options: const MapOptions(
                initialCenter: LatLng(19.0771, 72.9986),
                initialZoom: 13,
              ),
              children: [
                CommunityHazardMarkersLayer(
                  hazards: [report],
                  onSelectHazard: (r) => tapped = r,
                ),
              ],
            ),
          ),
        ),
      );

      await tester.tap(find.byIcon(Icons.warning_amber_rounded));
      await tester.pump();
      expect(tapped?.id, _testReportId);
    });
  });

  group('Phase 4.1 regressions', () {
    test('createHazard does not transfer ownership when user switches while request is in flight', () async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      final responseCompleter = Completer<http.Response>();
      final service = HazardService(
        httpClient: MockClient((_) => responseCompleter.future),
        authService: auth,
      );

      final createFuture = service.createHazard(
        const HazardCreateRequest(
          hazardType: HazardType.waterlogging,
          severity: HazardSeverity.medium,
          latitude: 19.0330,
          longitude: 73.0297,
        ),
        customBaseUrl: _testBaseUrl,
      );

      // User A signs out and User B signs in before POST completes
      auth.signedIn = false;
      auth.userId = null;
      auth.signedIn = true;
      auth.userId = 'user-b';

      responseCompleter.complete(
        http.Response(jsonEncode(_sampleReportJson(id: 'report-by-a')), 201),
      );
      final created = await createFuture;
      expect(created.id, 'report-by-a');
      expect(service.isLikelyOwned('report-by-a'), isFalse);

      // Even if User A signs back in later, stale unowned report is not attributed
      auth.userId = 'user-a';
      expect(service.isLikelyOwned('report-by-a'), isFalse);
    });

    test('ownership tracking resets on sign-out and user switch but survives same-user refresh', () async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      final service = HazardService(
        httpClient: MockClient(
          (_) async => http.Response(jsonEncode(_sampleReportJson()), 201),
        ),
        authService: auth,
      );

      final created = await service.createHazard(
        const HazardCreateRequest(
          hazardType: HazardType.waterlogging,
          severity: HazardSeverity.low,
          latitude: 19.0330,
          longitude: 73.0297,
        ),
        customBaseUrl: _testBaseUrl,
      );
      expect(service.isLikelyOwned(created.id), isTrue);

      // Same user session refresh keeps ownership
      auth.signedIn = true;
      auth.userId = 'user-a';
      expect(service.isLikelyOwned(created.id), isTrue);

      // User switches to user-b -> ownership cleared
      auth.userId = 'user-b';
      expect(service.isLikelyOwned(created.id), isFalse);

      // Switching back to user-a does NOT resurrect stale ownership
      auth.userId = 'user-a';
      expect(service.isLikelyOwned(created.id), isFalse);

      // Re-create then sign out -> cleared
      await service.createHazard(
        const HazardCreateRequest(
          hazardType: HazardType.waterlogging,
          severity: HazardSeverity.low,
          latitude: 19.0330,
          longitude: 73.0297,
        ),
        customBaseUrl: _testBaseUrl,
      );
      expect(service.isLikelyOwned(created.id), isTrue);
      auth.signedIn = false;
      expect(service.isLikelyOwned(created.id), isFalse);
    });

    testWidgets('MapScreen auto-loads hazards even when autoFetch is false', (tester) async {
      int fetchCount = 0;
      final hazardService = _FakeHazardService(
        onFetch: (lat, lon) async {
          fetchCount++;
          return [_sampleReport()];
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MapScreen(
            autoFetch: false,
            hazardService: hazardService,
            authService: _FakeAuthService(signedIn: false),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(fetchCount, 1);
      expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget);
    });

    testWidgets('Manual refresh shows error SnackBar when request fails', (tester) async {
      int calls = 0;
      final hazardService = _FakeHazardService(
        onFetch: (lat, lon) async {
          calls++;
          if (calls == 1) return const [];
          throw const HazardApiException('Backend unreachable', 503);
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MapScreen(
            autoFetch: false,
            hazardService: hazardService,
            authService: _FakeAuthService(signedIn: false),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byTooltip('Refresh hazards'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Backend unreachable'), findsOneWidget);
    });

    testWidgets('Forced refresh during in-flight fetch queues follow-up and renders newer report ID', (tester) async {
      final firstCompleter = Completer<List<CommunityHazardReport>>();
      final secondCompleter = Completer<List<CommunityHazardReport>>();
      int calls = 0;

      final hazardService = _FakeHazardService(
        onFetch: (lat, lon) {
          calls++;
          if (calls == 1) return firstCompleter.future;
          if (calls == 2) return secondCompleter.future;
          return Future.value(const []);
        },
        onCreate: (req) async => _sampleReport(id: 'new-report-1'),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MapScreen(
            autoFetch: false,
            hazardService: hazardService,
            authService: _FakeAuthService(signedIn: true),
          ),
        ),
      );
      await tester.pump();
      expect(calls, 1);

      // Submit a new hazard while the initial fetch is still in flight (queues forced refresh)
      await tester.tap(find.byTooltip('Report hazard'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Submit Hazard Report'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Complete first (older) fetch — triggers queued second (newer) fetch
      firstCompleter.complete([_sampleReport(id: 'stale-report')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(calls, 2);

      // Complete second (newer) fetch — must replace stale-report with new-report-1
      secondCompleter.complete([_sampleReport(id: 'new-report-1')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final layer = tester.widget<CommunityHazardMarkersLayer>(
        find.byType(CommunityHazardMarkersLayer),
      );
      expect(layer.hazards.map((h) => h.id).toList(), ['new-report-1']);
      expect(layer.hazards.any((h) => h.id == 'stale-report'), isFalse);
    });

    testWidgets('HazardDetailsSheet sends optional reason and disables voting on 409 conflict', (tester) async {
      String? capturedReason;
      int refreshedCount = 0;
      final auth = _FakeAuthService(signedIn: true);
      final client = MockClient((req) async {
        if (req.url.path == '/api/v1/hazards' && req.method == 'POST') {
          return http.Response(jsonEncode(_sampleReportJson()), 201);
        }
        if (req.url.path.endsWith('/vote')) {
          return http.Response(
            jsonEncode({'detail': 'Only active hazard reports accept votes.'}),
            409,
          );
        }
        if (req.url.path.endsWith('/history')) {
          return http.Response(
            jsonEncode({
              'report_id': _testReportId,
              'total': 1,
              'history': [
                {
                  'id': 'h1',
                  'from_status': 'active',
                  'to_status': 'resolved',
                  'reason': 'Cleared earlier',
                  'changed_at': '2026-07-15T10:00:00Z',
                },
              ],
            }),
            200,
          );
        }
        if (req.url.path.endsWith('/status')) {
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          capturedReason = body['reason'] as String?;
          return http.Response(
            jsonEncode({
              'report_id': _testReportId,
              'previous_status': 'active',
              'status': 'resolved',
              'updated_at': '2026-07-15T10:00:00Z',
            }),
            200,
          );
        }
        return http.Response('', 404);
      });
      final service = HazardService(httpClient: client, authService: auth);
      final report = await service.createHazard(
        const HazardCreateRequest(
          hazardType: HazardType.floodedUnderpass,
          severity: HazardSeverity.high,
          latitude: 19.0771,
          longitude: 72.9986,
        ),
        customBaseUrl: _testBaseUrl,
      );

      // Part 1: 409 vote conflict disables voting and updates status badge from history
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: report,
              hazardService: service,
              authService: auth,
              onReportUpdated: () => refreshedCount++,
            ),
          ),
        ),
      );

      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(refreshedCount, 1);
      expect(find.text('Only active hazard reports accept votes.'), findsOneWidget);
      expect(find.text('RESOLVED'), findsOneWidget);
      final confirmBtn = tester.widget<OutlinedButton>(
        find.widgetWithText(OutlinedButton, 'Confirm'),
      );
      expect(confirmBtn.onPressed, isNull);

      // Part 2: fresh sheet sends optional reason on Resolve
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              key: const ValueKey('fresh-sheet'),
              report: report,
              hazardService: service,
              authService: auth,
              onReportUpdated: () => refreshedCount++,
            ),
          ),
        ),
      );
      await tester.tap(find.text('Resolve'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Cleared by NMC crew');
      await tester.tap(find.widgetWithText(ElevatedButton, 'Resolve').last);
      await tester.pumpAndSettle();
      expect(capturedReason, 'Cleared by NMC crew');
      expect(refreshedCount, 2);
    });

    testWidgets('HazardReportSheet preserves draft values when Pick on Map pressed', (tester) async {
      HazardReportDraft? capturedDraft;
      final auth = _FakeAuthService(signedIn: true);
      final service = HazardService(
        httpClient: MockClient((_) async => http.Response('', 500)),
        authService: auth,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () {
                  HazardReportSheet.show(
                    context,
                    hazardService: service,
                    authService: auth,
                    locationService: _FakeLocationService(
                      const LatLng(19.0330, 73.0297),
                    ),
                    initialLocation: const LatLng(19.0330, 73.0297),
                    onPickOnMap: (draft) => capturedDraft = draft,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('High'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'Waist-deep water');
      await tester.tap(find.text('Pick on Map'));
      await tester.pumpAndSettle();

      expect(capturedDraft?.severity, HazardSeverity.high);
      expect(capturedDraft?.description, 'Waist-deep water');
    });

    testWidgets('Route picking exits hazard picking mode', (tester) async {
      final hazardService = _FakeHazardService(onFetch: (_, _) async => const []);
      await tester.pumpWidget(
        MaterialApp(
          home: MapScreen(
            autoFetch: false,
            hazardService: hazardService,
            authService: _FakeAuthService(signedIn: true),
          ),
        ),
      );
      await tester.pump();

      // Enter hazard pick mode
      await tester.tap(find.byTooltip('Report hazard'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pick on Map'));
      await tester.pumpAndSettle();
      expect(find.text('Tap map to choose hazard location'), findsOneWidget);

      // Start route search -> pick on map for destination
      await tester.tap(find.text('Where to?'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Pick on Map'));
      await tester.pumpAndSettle();

      expect(find.text('Tap map to choose hazard location'), findsNothing);
      expect(find.textContaining('Tap map to set'), findsOneWidget);
    });

    testWidgets('Backend environment switch clears old hazards, uses new URL, and ignores stale in-flight response', (tester) async {
      SharedPreferences.setMockInitialValues({});
      AppConfig.resetInitializationForTesting();
      await AppConfig.initialize();
      await AppConfig.setLocalApiBaseUrl('https://local.example.test');
      await AppConfig.setHostedApiBaseUrl('https://hosted.example.test');
      await AppConfig.setBackendEnvironment(BackendEnvironment.local);

      final capturedBaseUrls = <String>[];
      final oldRefreshCompleter = Completer<List<CommunityHazardReport>>();
      final newEnvCompleter = Completer<List<CommunityHazardReport>>();
      int calls = 0;

      final hazardService = _FakeHazardService(
        onFetch: (lat, lon) {
          capturedBaseUrls.add(AppConfig.apiBaseUrl);
          calls++;
          if (calls == 1) {
            return Future.value([_sampleReport(id: 'local-report')]);
          }
          if (calls == 2) {
            return oldRefreshCompleter.future;
          }
          return newEnvCompleter.future;
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MapScreen(
            autoFetch: false,
            hazardService: hazardService,
            authService: _FakeAuthService(signedIn: false),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(calls, 1);
      expect(capturedBaseUrls.first, 'https://local.example.test');
      expect(
        tester
            .widget<CommunityHazardMarkersLayer>(
              find.byType(CommunityHazardMarkersLayer),
            )
            .hazards
            .map((h) => h.id)
            .toList(),
        ['local-report'],
      );

      // Start a refresh against the old backend that remains in flight
      await tester.tap(find.byTooltip('Refresh hazards'));
      await tester.pump();
      expect(calls, 2);

      // Switch to Hosted backend while old refresh is still in flight
      await tester.tap(find.byTooltip('Settings'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('env_option_hosted')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      // Old marker cleared immediately before new backend finishes
      expect(find.byType(CommunityHazardMarkersLayer), findsNothing);
      expect(calls, 3);
      expect(capturedBaseUrls.last, 'https://hosted.example.test');

      // New backend completes with hosted-report
      newEnvCompleter.complete([
        _sampleReport(id: 'hosted-report', severity: HazardSeverity.low),
      ]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Old in-flight request completes AFTER new backend — must be ignored
      oldRefreshCompleter.complete([_sampleReport(id: 'stale-local-report')]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      final layer = tester.widget<CommunityHazardMarkersLayer>(
        find.byType(CommunityHazardMarkersLayer),
      );
      expect(layer.hazards.map((h) => h.id).toList(), ['hosted-report']);
      expect(layer.hazards.any((h) => h.id == 'stale-local-report'), isFalse);
      expect(layer.hazards.any((h) => h.id == 'local-report'), isFalse);
    });

    testWidgets('Map movement triggers debounced hazard refresh after 500 ms', (tester) async {
      int calls = 0;
      final hazardService = _FakeHazardService(
        onFetch: (lat, lon) async {
          calls++;
          return const [];
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          home: MapScreen(
            autoFetch: false,
            hazardService: hazardService,
            authService: _FakeAuthService(signedIn: false),
          ),
        ),
      );
      await tester.pump();
      expect(calls, 1);

      // Pan the map far enough (>1.5 km) to trigger debounced refresh
      await tester.drag(find.byType(FlutterMap), const Offset(-250, -250));
      await tester.pump(const Duration(milliseconds: 100));
      expect(calls, 1); // still debouncing
      await tester.pump(const Duration(milliseconds: 600));
      expect(calls, 2);
    });
  });

  group('Voting state sync', () {
    testWidgets('updates immediately on confirm, change to clear, repeat vote, and persists on reopen', (tester) async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      int confirmCount = 0;
      int clearCount = 0;
      String? currentVote;

      final service = HazardService(
        httpClient: MockClient((req) async {
          if (req.url.path.endsWith('/vote')) {
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            final next = body['vote'] as String;
            if (currentVote == 'confirm' && next == 'clear') {
              confirmCount--;
              clearCount++;
            } else if (currentVote == 'clear' && next == 'confirm') {
              clearCount--;
              confirmCount++;
            } else if (currentVote == null) {
              if (next == 'confirm') {
                confirmCount++;
              } else {
                clearCount++;
              }
            }
            currentVote = next;
            return http.Response(
              jsonEncode({
                'report_id': _testReportId,
                'current_user_vote': next,
                'confirmation_count': confirmCount,
                'clearing_count': clearCount,
                'status': 'active',
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
        authService: auth,
      );

      final report = _sampleReport();

      // Open sheet #1
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              key: const ValueKey('sheet-1'),
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );

      // Confirm vote updates immediately
      await tester.tap(find.text('Confirm'));
      await tester.pumpAndSettle();
      expect(find.text('Confirm (1)'), findsOneWidget);
      expect(find.text('Clear (0)'), findsOneWidget);

      // Repeat Confirm does not double-increment
      await tester.tap(find.text('Confirm (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Confirm (1)'), findsOneWidget);
      expect(find.text('Clear (0)'), findsOneWidget);

      // Change Confirm -> Clear updates counts immediately
      await tester.tap(find.text('Clear (0)'));
      await tester.pumpAndSettle();
      expect(find.text('Confirm (0)'), findsOneWidget);
      expect(find.text('Clear (1)'), findsOneWidget);

      // Close and reopen sheet #2 — latest server-confirmed state visible immediately
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              key: const ValueKey('sheet-2'),
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Confirm (0)'), findsOneWidget);
      expect(find.text('Clear (1)'), findsOneWidget);
    });

    testWidgets('failed vote preserves previous counts and propagates successful vote to sibling sheets', (tester) async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      bool shouldFail = false;

      final service = HazardService(
        httpClient: MockClient((req) async {
          if (req.url.path.endsWith('/vote')) {
            if (shouldFail) {
              return http.Response(
                jsonEncode({'detail': 'Temporary database error.'}),
                503,
              );
            }
            return http.Response(
              jsonEncode({
                'report_id': _testReportId,
                'current_user_vote': 'confirm',
                'confirmation_count': 4,
                'clearing_count': 1,
                'status': 'active',
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
        authService: auth,
      );

      final report = _sampleReport();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                Expanded(
                  child: HazardDetailsSheet(
                    key: const ValueKey('primary'),
                    report: report,
                    hazardService: service,
                    authService: auth,
                  ),
                ),
                Expanded(
                  child: HazardDetailsSheet(
                    key: const ValueKey('secondary'),
                    report: report,
                    hazardService: service,
                    authService: auth,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      // Vote on primary sheet propagates to secondary immediately
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('primary')),
          matching: find.text('Confirm'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Confirm (4)'), findsNWidgets(2));
      expect(find.text('Clear (1)'), findsNWidgets(2));

      // Failing vote attempt preserves previous counts on both sheets
      shouldFail = true;
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('primary')),
          matching: find.text('Clear (1)'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Confirm (4)'), findsNWidgets(2));
      expect(find.text('Clear (1)'), findsNWidgets(2));
      expect(find.text('Temporary database error.'), findsOneWidget);
    });

    test('vote cache clears on user switch and ignores stale out-of-order responses', () async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      final firstCompleter = Completer<http.Response>();
      final secondCompleter = Completer<http.Response>();
      int call = 0;

      final service = HazardService(
        httpClient: MockClient((_) {
          call++;
          return call == 1 ? firstCompleter.future : secondCompleter.future;
        }),
        authService: auth,
      );

      final firstFuture = service.voteHazard(
        reportId: _testReportId,
        vote: HazardVoteType.confirm,
        customBaseUrl: _testBaseUrl,
      );
      final secondFuture = service.voteHazard(
        reportId: _testReportId,
        vote: HazardVoteType.clear,
        customBaseUrl: _testBaseUrl,
      );

      // Newer response finishes first
      secondCompleter.complete(
        http.Response(
          jsonEncode({
            'report_id': _testReportId,
            'current_user_vote': 'clear',
            'confirmation_count': 0,
            'clearing_count': 2,
            'status': 'active',
          }),
          200,
        ),
      );
      await secondFuture;

      // Older response finishes later — must NOT overwrite cached state
      firstCompleter.complete(
        http.Response(
          jsonEncode({
            'report_id': _testReportId,
            'current_user_vote': 'confirm',
            'confirmation_count': 9,
            'clearing_count': 0,
            'status': 'active',
          }),
          200,
        ),
      );
      await firstFuture;

      final cached = service.getVoteState(
        _testReportId,
        customBaseUrl: _testBaseUrl,
      );
      expect(cached?.currentUserVote, HazardVoteType.clear);
      expect(cached?.confirmationCount, 0);
      expect(cached?.clearingCount, 2);

      // Switching user clears cached vote state
      auth.userId = 'user-b';
      expect(
        service.getVoteState(_testReportId, customBaseUrl: _testBaseUrl),
        isNull,
      );
    });

    testWidgets('opening and reopening a report always fetches fresh vote data and shows cross-device updates', (tester) async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      int getVotesCalls = 0;
      int serverConfirm = 1;
      int serverClear = 0;
      String? serverUserVote;

      final service = HazardService(
        httpClient: MockClient((req) async {
          if (req.method == 'GET' && req.url.path.endsWith('/votes')) {
            getVotesCalls++;
            return http.Response(
              jsonEncode({
                'report_id': _testReportId,
                'current_user_vote': serverUserVote,
                'confirmation_count': serverConfirm,
                'clearing_count': serverClear,
                'status': 'active',
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
        authService: auth,
      );

      final report = _sampleReport();

      // Open #1 fetches fresh vote counts
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              key: const ValueKey('open-1'),
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(getVotesCalls, 1);
      expect(find.text('Confirm (1)'), findsOneWidget);
      expect(find.text('Clear (0)'), findsOneWidget);

      // Device B votes in the meantime
      serverConfirm = 3;
      serverClear = 2;
      serverUserVote = 'clear';

      // Reopen #2 shows cached briefly then updates with fresh server data
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              key: const ValueKey('open-2'),
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(getVotesCalls, 2);
      expect(find.text('Confirm (3)'), findsOneWidget);
      expect(find.text('Clear (2)'), findsOneWidget);
    });

    testWidgets('manual refresh updates counts, prevents duplicate requests, and preserves cache on failure', (tester) async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      int getVotesCalls = 0;
      bool shouldFail = false;
      Completer<http.Response>? holdCompleter;

      final service = HazardService(
        httpClient: MockClient((req) async {
          if (req.method == 'GET' && req.url.path.endsWith('/votes')) {
            getVotesCalls++;
            if (holdCompleter != null) {
              return holdCompleter.future;
            }
            if (shouldFail) {
              return http.Response(
                jsonEncode({'detail': 'Vote refresh unavailable.'}),
                503,
              );
            }
            return http.Response(
              jsonEncode({
                'report_id': _testReportId,
                'current_user_vote': getVotesCalls == 1 ? null : 'confirm',
                'confirmation_count': getVotesCalls == 1 ? 1 : 5,
                'clearing_count': getVotesCalls == 1 ? 0 : 2,
                'status': 'active',
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
        authService: auth,
      );

      final report = _sampleReport();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(getVotesCalls, 1);
      expect(find.text('Confirm (1)'), findsOneWidget);
      expect(find.text('Clear (0)'), findsOneWidget);

      // Hold next manual refresh to verify duplicate simultaneous tap is blocked
      holdCompleter = Completer<http.Response>();
      await tester.tap(find.byKey(const Key('refresh_votes_button')));
      await tester.pump();
      expect(getVotesCalls, 2);
      expect(
        tester.widget<IconButton>(find.byKey(const Key('refresh_votes_button'))).onPressed,
        isNull,
      );

      // Release in-flight refresh -> updates counts and user vote
      holdCompleter.complete(
        http.Response(
          jsonEncode({
            'report_id': _testReportId,
            'current_user_vote': 'confirm',
            'confirmation_count': 5,
            'clearing_count': 2,
            'status': 'active',
          }),
          200,
        ),
      );
      holdCompleter = null;
      await tester.pumpAndSettle();
      expect(find.text('Confirm (5)'), findsOneWidget);
      expect(find.text('Clear (2)'), findsOneWidget);

      // Failed manual refresh keeps last valid counts and shows error + Retry
      shouldFail = true;
      await tester.tap(find.byKey(const Key('refresh_votes_button')));
      await tester.pumpAndSettle();
      expect(find.text('Confirm (5)'), findsOneWidget);
      expect(find.text('Clear (2)'), findsOneWidget);
      expect(find.text('Vote refresh unavailable.'), findsOneWidget);
      expect(find.byKey(const Key('retry_refresh_votes_button')), findsOneWidget);
    });

    testWidgets('switching reports during in-flight vote refresh ignores stale response for previous report', (tester) async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      final reportACompleter = Completer<http.Response>();
      final reportBCompleter = Completer<http.Response>();

      final service = HazardService(
        httpClient: MockClient((req) {
          if (req.url.path.contains('/report-a/votes')) {
            return reportACompleter.future;
          }
          if (req.url.path.contains('/report-b/votes')) {
            return reportBCompleter.future;
          }
          return Future.value(http.Response('', 404));
        }),
        authService: auth,
      );

      final reportA = _sampleReport(id: 'report-a');
      final reportB = _sampleReport(id: 'report-b');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: reportA,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pump();

      // Switch to report B before report A's request completes
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: reportB,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pump();

      // Report B responds first
      reportBCompleter.complete(
        http.Response(
          jsonEncode({
            'report_id': 'report-b',
            'current_user_vote': 'clear',
            'confirmation_count': 2,
            'clearing_count': 7,
            'status': 'active',
          }),
          200,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Confirm (2)'), findsOneWidget);
      expect(find.text('Clear (7)'), findsOneWidget);

      // Report A responds late — must NOT overwrite report B's displayed counts
      reportACompleter.complete(
        http.Response(
          jsonEncode({
            'report_id': 'report-a',
            'current_user_vote': 'confirm',
            'confirmation_count': 99,
            'clearing_count': 0,
            'status': 'active',
          }),
          200,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Confirm (2)'), findsOneWidget);
      expect(find.text('Clear (7)'), findsOneWidget);
      expect(find.text('Confirm (99)'), findsNothing);
    });
  });

  group('Server-backed ownership detection', () {
    testWidgets('shows owner actions when server returns is_owner true even without local ownership, persists on reopen, and survives POST vote', (tester) async {
      final auth = _FakeAuthService(signedIn: true, userId: 'owner-user');
      final service = HazardService(
        httpClient: MockClient((req) async {
          if (req.method == 'GET' && req.url.path.endsWith('/votes')) {
            return http.Response(
              jsonEncode({
                'report_id': _testReportId,
                'current_user_vote': null,
                'confirmation_count': 1,
                'clearing_count': 0,
                'status': 'active',
                'is_owner': true,
              }),
              200,
            );
          }
          if (req.method == 'POST' && req.url.path.endsWith('/vote')) {
            // POST /vote omits is_owner; client must keep cached isOwner: true
            return http.Response(
              jsonEncode({
                'report_id': _testReportId,
                'current_user_vote': 'confirm',
                'confirmation_count': 2,
                'clearing_count': 0,
                'status': 'active',
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
        authService: auth,
      );

      final report = _sampleReport();
      expect(service.isLikelyOwned(report.id), isFalse);

      // Open #1 (simulates restart / report created on another device)
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              key: const ValueKey('owner-open-1'),
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owner Actions'), findsOneWidget);
      expect(find.text('Resolve'), findsOneWidget);
      expect(find.text('Dismiss'), findsOneWidget);

      // Voting (POST response omits is_owner) keeps owner actions visible
      await tester.tap(find.text('Confirm (1)'));
      await tester.pumpAndSettle();
      expect(find.text('Confirm (2)'), findsOneWidget);
      expect(find.text('Owner Actions'), findsOneWidget);

      // Reopen #2 keeps owner actions visible
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              key: const ValueKey('owner-open-2'),
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owner Actions'), findsOneWidget);
    });

    testWidgets('hides owner actions when server returns is_owner false even if local fallback is true', (tester) async {
      final auth = _FakeAuthService(signedIn: true, userId: 'user-a');
      final service = HazardService(
        httpClient: MockClient((req) async {
          if (req.method == 'POST' && req.url.path == '/api/v1/hazards') {
            return http.Response(jsonEncode(_sampleReportJson()), 201);
          }
          if (req.method == 'GET' && req.url.path.endsWith('/votes')) {
            return http.Response(
              jsonEncode({
                'report_id': _testReportId,
                'current_user_vote': null,
                'confirmation_count': 0,
                'clearing_count': 0,
                'status': 'active',
                'is_owner': false,
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
        authService: auth,
      );

      final report = await service.createHazard(
        const HazardCreateRequest(
          hazardType: HazardType.floodedUnderpass,
          severity: HazardSeverity.high,
          latitude: 19.0771,
          longitude: 72.9986,
        ),
        customBaseUrl: _testBaseUrl,
      );
      expect(service.isLikelyOwned(report.id), isTrue);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owner Actions'), findsNothing);
      expect(find.text('Resolve'), findsNothing);
      expect(find.text('Dismiss'), findsNothing);
    });

    testWidgets('anonymous caller sees no owner actions and failed refresh preserves prior ownership state', (tester) async {
      final auth = _FakeAuthService(signedIn: false, userId: null);
      bool shouldFail = false;
      bool serverIsOwner = false;

      final service = HazardService(
        httpClient: MockClient((req) async {
          if (req.method == 'GET' && req.url.path.endsWith('/votes')) {
            if (shouldFail) {
              return http.Response(
                jsonEncode({'detail': 'Temporary outage'}),
                503,
              );
            }
            return http.Response(
              jsonEncode({
                'report_id': _testReportId,
                'current_user_vote': null,
                'confirmation_count': 2,
                'clearing_count': 1,
                'status': 'active',
                'is_owner': serverIsOwner,
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
        authService: auth,
      );

      final report = _sampleReport();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              key: const ValueKey('anon-sheet'),
              report: report,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owner Actions'), findsNothing);

      // Sign in as owner -> refresh reveals owner actions
      auth.signedIn = true;
      auth.userId = 'owner-user';
      serverIsOwner = true;
      await tester.tap(find.byKey(const Key('refresh_votes_button')));
      await tester.pumpAndSettle();
      expect(find.text('Owner Actions'), findsOneWidget);

      // Failed refresh preserves prior owner state
      shouldFail = true;
      await tester.tap(find.byKey(const Key('refresh_votes_button')));
      await tester.pumpAndSettle();
      expect(find.text('Owner Actions'), findsOneWidget);
      expect(find.text('Temporary outage'), findsOneWidget);
    });

    testWidgets('switching account clears cached ownership state and switching report does not leak ownership', (tester) async {
      final auth = _FakeAuthService(signedIn: true, userId: 'owner-user');
      final service = HazardService(
        httpClient: MockClient((req) async {
          if (req.url.path.contains('/report-owned/votes')) {
            return http.Response(
              jsonEncode({
                'report_id': 'report-owned',
                'current_user_vote': null,
                'confirmation_count': 1,
                'clearing_count': 0,
                'status': 'active',
                'is_owner': auth.userId == 'owner-user',
              }),
              200,
            );
          }
          if (req.url.path.contains('/report-other/votes')) {
            return http.Response(
              jsonEncode({
                'report_id': 'report-other',
                'current_user_vote': null,
                'confirmation_count': 0,
                'clearing_count': 0,
                'status': 'active',
                'is_owner': false,
              }),
              200,
            );
          }
          return http.Response('', 404);
        }),
        authService: auth,
      );

      final ownedReport = _sampleReport(id: 'report-owned');
      final otherReport = _sampleReport(id: 'report-other');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: ownedReport,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owner Actions'), findsOneWidget);

      // Switching to another report hides owner actions
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: HazardDetailsSheet(
              report: otherReport,
              hazardService: service,
              authService: auth,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Owner Actions'), findsNothing);

      // Switching account clears cached ownership state for report-owned
      auth.userId = 'different-user';
      expect(
        service.getVoteState('report-owned', customBaseUrl: _testBaseUrl),
        isNull,
      );
    });
  });
}
