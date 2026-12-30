import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:varsha_flutter/core/errors/app_exceptions.dart';
import 'package:varsha_flutter/models/route.dart';
import 'package:varsha_flutter/services/routing/corridors.dart';
import 'package:varsha_flutter/services/routing/osrm_service.dart';

void main() {
  group('Corridors and Route Distinction', () {
    test('findMatchingCorridor identifies Vashi to Belapur arterial corridor', () {
      const vashi = LatLng(19.0645, 72.9983);
      const belapur = LatLng(19.0185, 73.0385);

      final corridor = findMatchingCorridor(vashi, belapur);
      expect(corridor, isNotNull);
      expect(corridor!.id, 'vashi-belapur-palm-beach');
      expect(corridor.primaryLabel, 'via Sion-Panvel Hwy');
      expect(corridor.alternativeLabel, 'via Palm Beach Rd');

      // Reverse direction: Belapur to Vashi
      final reverseCorridor = findMatchingCorridor(belapur, vashi);
      expect(reverseCorridor, isNotNull);
      expect(reverseCorridor!.id, 'vashi-belapur-palm-beach');
    });

    test('findMatchingCorridor identifies Airoli to Vashi trans-harbour corridor', () {
      const airoli = LatLng(19.1553, 72.9986);
      const vashi = LatLng(19.0645, 72.9983);

      final corridor = findMatchingCorridor(airoli, vashi);
      expect(corridor, isNotNull);
      expect(corridor!.id, 'airoli-vashi-west-bypass');
      expect(corridor.primaryLabel, 'via Thane-Belapur Rd');
      expect(corridor.alternativeLabel, 'via West Bypass');
    });

    test('validateRouteEndpoints checks start and end point tolerance', () {
      final route = RoadRoute(
        id: 'r1',
        coordinates: const [
          LatLng(19.0640, 72.9980),
          LatLng(19.0400, 73.0100),
          LatLng(19.0180, 73.0380),
        ],
        distanceMeters: 8000,
        durationSeconds: 900,
        engineEstimateNotice: 'Test',
      );

      // Close endpoints (< 500m)
      expect(
        validateRouteEndpoints(route, const LatLng(19.0645, 72.9983), const LatLng(19.0185, 73.0385)),
        true,
      );

      // Far endpoint (> 500m)
      expect(
        validateRouteEndpoints(route, const LatLng(19.1000, 72.9983), const LatLng(19.0185, 73.0385)),
        false,
      );
    });

    test('isRouteDistinct distinguishes routes with distance/duration differences', () {
      final routeA = RoadRoute(
        id: 'rA',
        coordinates: const [
          LatLng(19.06, 73.00),
          LatLng(19.04, 73.01),
          LatLng(19.02, 73.03),
        ],
        distanceMeters: 8000,
        durationSeconds: 900,
        engineEstimateNotice: 'Test',
      );

      final routeB = RoadRoute(
        id: 'rB',
        coordinates: const [
          LatLng(19.06, 73.00),
          LatLng(19.03, 73.02),
          LatLng(19.02, 73.03),
        ],
        distanceMeters: 8400, // > 250m diff
        durationSeconds: 960,
        engineEstimateNotice: 'Test',
      );

      expect(isRouteDistinct(routeA, routeB), true);
    });

    test('isRouteDistinct detects local detour near start with shared midpoint', () {
      final primary = RoadRoute(
        id: 'primary',
        coordinates: const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0600, 73.0050),
          LatLng(19.0600, 73.0100), // shared midpoint
          LatLng(19.0600, 73.0150),
          LatLng(19.0600, 73.0200),
        ],
        distanceMeters: 2200,
        durationSeconds: 300,
        engineEstimateNotice: 'Test',
      );
      final startDetour = RoadRoute(
        id: 'start-detour',
        coordinates: const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0612, 73.0050), // ~133m lateral shift near start
          LatLng(19.0600, 73.0100), // shared midpoint
          LatLng(19.0600, 73.0150),
          LatLng(19.0600, 73.0200),
        ],
        distanceMeters: 2300, // <= 250m diff
        durationSeconds: 320, // <= 45s diff
        engineEstimateNotice: 'Test',
      );

      expect(isRouteDistinct(primary, startDetour), true);
    });

    test('isRouteDistinct detects local detour near end with shared midpoint', () {
      final primary = RoadRoute(
        id: 'primary',
        coordinates: const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0600, 73.0050),
          LatLng(19.0600, 73.0100), // shared midpoint
          LatLng(19.0600, 73.0150),
          LatLng(19.0600, 73.0200),
        ],
        distanceMeters: 2200,
        durationSeconds: 300,
        engineEstimateNotice: 'Test',
      );
      final endDetour = RoadRoute(
        id: 'end-detour',
        coordinates: const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0600, 73.0050),
          LatLng(19.0600, 73.0100), // shared midpoint
          LatLng(19.0588, 73.0150), // ~133m lateral shift near end
          LatLng(19.0600, 73.0200),
        ],
        distanceMeters: 2300,
        durationSeconds: 320,
        engineEstimateNotice: 'Test',
      );

      expect(isRouteDistinct(primary, endDetour), true);
    });

    test('isRouteDistinct rejects identical and near-identical (<75m) routes', () {
      final base = RoadRoute(
        id: 'base',
        coordinates: const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0600, 73.0100),
          LatLng(19.0600, 73.0200),
        ],
        distanceMeters: 2200,
        durationSeconds: 300,
        engineEstimateNotice: 'Test',
      );
      final identical = RoadRoute(
        id: 'same',
        coordinates: base.coordinates,
        distanceMeters: 2200,
        durationSeconds: 300,
        engineEstimateNotice: 'Test',
      );
      final shifted45m = RoadRoute(
        id: 'near',
        coordinates: const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0604, 73.0100), // ~44.5m (< 75m)
          LatLng(19.0600, 73.0200),
        ],
        distanceMeters: 2220,
        durationSeconds: 310,
        engineEstimateNotice: 'Test',
      );

      expect(isRouteDistinct(base, identical), false);
      expect(isRouteDistinct(base, shifted45m), false);
    });

    test('isRouteDistinct compares routes with different coordinate counts', () {
      final sparse = RoadRoute(
        id: 'sparse',
        coordinates: const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0600, 73.0200),
        ],
        distanceMeters: 2200,
        durationSeconds: 300,
        engineEstimateNotice: 'Test',
      );
      final denseDetour = RoadRoute(
        id: 'dense',
        coordinates: const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0615, 73.0020), // ~167m detour vertex missing from sparse
          LatLng(19.0600, 73.0050),
          LatLng(19.0600, 73.0100),
          LatLng(19.0600, 73.0200),
        ],
        distanceMeters: 2300,
        durationSeconds: 310,
        engineEstimateNotice: 'Test',
      );

      expect(isRouteDistinct(sparse, denseDetour), true);
      expect(isRouteDistinct(denseDetour, sparse), true);
    });

    test('OsrmService records diagnostics for rejected, retained, and fallback routes', () async {
      const origin = LatLng(19.0645, 72.9983); // Vashi
      const dest = LatLng(19.0185, 73.0385); // Belapur (matches corridor)

      Map<String, dynamic> routeJson(
        List<List<double>> coords, {
        double distance = 8000,
        double duration = 900,
      }) => {
        'distance': distance,
        'duration': duration,
        'geometry': {'type': 'LineString', 'coordinates': coords},
      };

      int call = 0;
      final client = MockClient((request) async {
        call++;
        if (call == 1) {
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'routes': [
                // Valid primary route
                routeJson([
                  [72.9983, 19.0645],
                  [73.0180, 19.0420],
                  [73.0385, 19.0185],
                ]),
                // Duplicate of primary
                routeJson([
                  [72.9983, 19.0645],
                  [73.0180, 19.0420],
                  [73.0385, 19.0185],
                ]),
                // Rejected by endpoint tolerance (>500m from destination)
                routeJson([
                  [72.9983, 19.0645],
                  [73.0385, 19.0500],
                ]),
              ],
            }),
            200,
          );
        }
        // Fallback corridor query returns distinct alternative
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'routes': [
              routeJson(
                [
                  [72.9983, 19.0645],
                  [73.0135, 19.0410],
                  [73.0385, 19.0185],
                ],
                distance: 8450,
                duration: 980,
              ),
            ],
          }),
          200,
        );
      });

      final service = OsrmService(client: client);
      final routes = await service.fetchRoadRoutes(
        origin,
        dest,
        customBaseUrl: 'https://osrm.example.test',
      );
      final diag = service.lastDiagnostics!;

      expect(routes.length, 2);
      expect(diag.rawRoutesReceived, 3);
      expect(diag.rejectedByDistinctness, 1);
      expect(diag.rejectedByEndpoints, 1);
      expect(diag.validNativeRoutesRetained, 1);
      expect(diag.fallbackAttempted, true);
      expect(diag.fallbackRoutesAccepted, 1);
      expect(diag.fallbackError, isNull);
    });

    test('OsrmService records fallbackError and preserves primary route on HTTP failure', () async {
      const origin = LatLng(19.0645, 72.9983);
      const dest = LatLng(19.0185, 73.0385);

      int call = 0;
      final client = MockClient((request) async {
        call++;
        if (call == 1) {
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'routes': [
                {
                  'distance': 8000,
                  'duration': 900,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [72.9983, 19.0645],
                      [73.0385, 19.0185],
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }
        return http.Response('Service Unavailable', 503);
      });

      final service = OsrmService(client: client);
      final routes = await service.fetchRoadRoutes(
        origin,
        dest,
        customBaseUrl: 'https://osrm.example.test',
      );
      final diag = service.lastDiagnostics!;

      expect(routes.length, 1);
      expect(diag.fallbackAttempted, true);
      expect(diag.fallbackRoutesAccepted, 0);
      expect(diag.fallbackError, 'HTTP 503');
    });

    test('OsrmService keeps route IDs unique when first native route is rejected and fallback succeeds', () async {
      const origin = LatLng(19.0645, 72.9983); // Vashi
      const dest = LatLng(19.0185, 73.0385); // Belapur (matches corridor)

      int call = 0;
      final client = MockClient((request) async {
        call++;
        if (call == 1) {
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'routes': [
                // First native route rejected by endpoint tolerance
                {
                  'distance': 8000,
                  'duration': 900,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [72.9983, 19.0645],
                      [73.0385, 19.0500],
                    ],
                  },
                },
                // Second native route valid -> retained as osrm-route-2
                {
                  'distance': 8100,
                  'duration': 910,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [72.9983, 19.0645],
                      [73.0180, 19.0420],
                      [73.0385, 19.0185],
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'routes': [
              {
                'distance': 8500,
                'duration': 990,
                'geometry': {
                  'type': 'LineString',
                  'coordinates': [
                    [72.9983, 19.0645],
                    [73.0135, 19.0410],
                    [73.0385, 19.0185],
                  ],
                },
              },
            ],
          }),
          200,
        );
      });

      final service = OsrmService(client: client);
      final routes = await service.fetchRoadRoutes(
        origin,
        dest,
        customBaseUrl: 'https://osrm.example.test',
      );
      final diag = service.lastDiagnostics!;

      expect(routes.length, 2);
      expect(routes.map((r) => r.id).toSet(), {'osrm-route-2', 'osrm-route-fallback'});
      expect(diag.rawRoutesReceived, 2);
      expect(diag.rejectedByParse, 0);
      expect(diag.rejectedByEndpoints, 1);
      expect(diag.validNativeRoutesRetained, 1);
      expect(diag.fallbackAttempted, true);
      expect(diag.fallbackRoutesAccepted, 1);
    });

    test('OsrmService clears lastDiagnostics when a subsequent primary request fails', () async {
      const origin = LatLng(19.0645, 72.9983);
      const dest = LatLng(19.0185, 73.0385);

      int call = 0;
      final client = MockClient((request) async {
        call++;
        if (call == 1) {
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'routes': [
                {
                  'distance': 8000,
                  'duration': 900,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [72.9983, 19.0645],
                      [73.0385, 19.0185],
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }
        if (call == 2) {
          return http.Response('Service Unavailable', 503);
        }
        return http.Response(
          jsonEncode({'code': 'NoRoute', 'message': 'No route found'}),
          200,
        );
      });

      final service = OsrmService(client: client);
      await service.fetchRoadRoutes(
        origin,
        dest,
        customBaseUrl: 'https://osrm.example.test',
      );
      expect(service.lastDiagnostics, isNotNull);

      await expectLater(
        service.fetchRoadRoutes(
          origin,
          dest,
          customBaseUrl: 'https://osrm.example.test',
        ),
        throwsA(isA<RoutingException>()),
      );
      expect(service.lastDiagnostics, isNull);
    });

    test('OsrmService separates malformed parse rejections from endpoint rejections', () async {
      const origin = LatLng(19.0645, 72.9983);
      const dest = LatLng(19.0185, 73.0385);

      int call = 0;
      final client = MockClient((request) async {
        call++;
        if (call == 1) {
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'routes': [
                // Non-map malformed entry
                'invalid-route-entry',
                // Negative distance (parse failure)
                {
                  'distance': -100,
                  'duration': 900,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [72.9983, 19.0645],
                      [73.0385, 19.0185],
                    ],
                  },
                },
                // Valid geometry but far destination (endpoint failure)
                {
                  'distance': 8000,
                  'duration': 900,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [72.9983, 19.0645],
                      [73.0385, 19.0500],
                    ],
                  },
                },
                // Valid primary route
                {
                  'distance': 8000,
                  'duration': 900,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [72.9983, 19.0645],
                      [73.0180, 19.0420],
                      [73.0385, 19.0185],
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }
        // Fallback rejected as malformed (missing coordinates)
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'routes': [
              {'distance': 8400, 'duration': 950, 'geometry': {'type': 'LineString'}},
            ],
          }),
          200,
        );
      });

      final service = OsrmService(client: client);
      final routes = await service.fetchRoadRoutes(
        origin,
        dest,
        customBaseUrl: 'https://osrm.example.test',
      );
      final diag = service.lastDiagnostics!;

      expect(routes.length, 1);
      expect(diag.rawRoutesReceived, 4);
      expect(diag.rejectedByParse, 2);
      expect(diag.rejectedByEndpoints, 1);
      expect(diag.rejectedByDistinctness, 0);
      expect(diag.validNativeRoutesRetained, 1);
      expect(diag.fallbackAttempted, true);
      expect(diag.fallbackRoutesAccepted, 0);
      expect(diag.fallbackError, 'Malformed fallback route');
      expect(diag.toString(), contains('rejectedParse=2'));
    });

    test('OsrmService reports fallback endpoint mismatch separately from parse failure', () async {
      const origin = LatLng(19.0645, 72.9983);
      const dest = LatLng(19.0185, 73.0385);

      int call = 0;
      final client = MockClient((request) async {
        call++;
        if (call == 1) {
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'routes': [
                {
                  'distance': 8000,
                  'duration': 900,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [72.9983, 19.0645],
                      [73.0180, 19.0420],
                      [73.0385, 19.0185],
                    ],
                  },
                },
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'routes': [
              {
                'distance': 8500,
                'duration': 990,
                'geometry': {
                  'type': 'LineString',
                  'coordinates': [
                    [72.9983, 19.0645],
                    [73.0385, 19.0500],
                  ],
                },
              },
            ],
          }),
          200,
        );
      });

      final service = OsrmService(client: client);
      final routes = await service.fetchRoadRoutes(
        origin,
        dest,
        customBaseUrl: 'https://osrm.example.test',
      );
      final diag = service.lastDiagnostics!;

      expect(routes.length, 1);
      expect(diag.fallbackAttempted, true);
      expect(diag.fallbackRoutesAccepted, 0);
      expect(diag.fallbackError, 'Rejected by endpoint validation');
    });

    test('formatDistance and formatDuration format metrics cleanly', () {
      expect(formatDistance(450), '450 m');
      expect(formatDistance(1250), '1.3 km');
      expect(formatDistance(10000), '10.0 km');

      expect(formatDuration(45), '1 min');
      expect(formatDuration(120), '2 mins');
      expect(formatDuration(3600), '1 hr');
      expect(formatDuration(3900), '1 hr 5 min');
    });
  });
}
