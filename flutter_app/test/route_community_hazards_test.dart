import 'dart:math' as math;
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:varsha_flutter/models/hazard.dart';
import 'package:varsha_flutter/models/route.dart';
import 'package:varsha_flutter/services/routing/route_community_hazards.dart';

RoadRoute _route(
  String id,
  List<LatLng> coords, {
  double durationSeconds = 120,
}) {
  return RoadRoute(
    id: id,
    label: 'Route $id',
    coordinates: coords,
    distanceMeters: 1000,
    durationSeconds: durationSeconds,
    engineEstimateNotice: 'Estimate',
  );
}

CommunityHazardReport _report({
  required String id,
  required LatLng coordinates,
  HazardType type = HazardType.waterlogging,
  HazardSeverity severity = HazardSeverity.medium,
  HazardStatus status = HazardStatus.active,
  String? description = 'Standing water on left lane',
  DateTime? expiresAt,
}) {
  return CommunityHazardReport(
    id: id,
    hazardType: type,
    severity: severity,
    status: status,
    description: description,
    coordinates: coordinates,
    createdAt: DateTime(2026, 12, 30, 10, 0),
    expiresAt: expiresAt,
  );
}

void main() {
  group('computeRouteHazardQueryBounds', () {
    test('returns null for empty routes or invalid coordinates', () {
      expect(computeRouteHazardQueryBounds(const []), isNull);
      expect(
        computeRouteHazardQueryBounds([
          _route('bad', const [LatLng(double.nan, 73.0), LatLng(95.0, 73.0)]),
        ]),
        isNull,
      );
    });

    test('clamps short route radius to minimum 1000m', () {
      final bounds = computeRouteHazardQueryBounds([
        _route('short', const [
          LatLng(19.0600, 73.0000),
          LatLng(19.0610, 73.0005),
        ]),
      ]);

      expect(bounds, isNotNull);
      expect(bounds!.radiusMeters, 1000.0);
      expect(bounds.wasRadiusCapped, isFalse);
      expect(bounds.center.latitude, closeTo(19.0605, 1e-6));
      expect(bounds.center.longitude, closeTo(73.00025, 1e-6));
    });

    test('encloses union of multiple route alternatives', () {
      final bounds = computeRouteHazardQueryBounds([
        _route('r1', const [
          LatLng(19.0600, 72.9900),
          LatLng(19.0800, 72.9900),
        ]),
        _route('r2', const [
          LatLng(19.0600, 72.9900),
          LatLng(19.0200, 73.0500),
        ]),
      ]);

      expect(bounds, isNotNull);
      expect(bounds!.center.latitude, closeTo(19.0500, 1e-6));
      expect(bounds.center.longitude, closeTo(73.0200, 1e-6));
      expect(bounds.radiusMeters, greaterThan(4500.0));
      expect(bounds.wasRadiusCapped, isFalse);
    });

    test('caps huge route radius at 50000m and flags wasRadiusCapped', () {
      final bounds = computeRouteHazardQueryBounds([
        _route('huge', const [
          LatLng(18.5000, 72.5000),
          LatLng(19.8000, 73.8000),
        ]),
      ]);

      expect(bounds, isNotNull);
      expect(bounds!.radiusMeters, maxRouteHazardQueryRadiusMeters);
      expect(bounds.wasRadiusCapped, isTrue);
    });

    test('rejects invalid and mixed-validity route geometry consistently', () {
      final invalidRoute = _route('invalid', const [
        LatLng(19.0600, 73.0000),
        LatLng(95.0000, 73.0100), // out of latitude range
      ]);
      final validRoute = _route('valid', const [
        LatLng(19.0600, 73.0000),
        LatLng(19.0610, 73.0010),
      ]);

      expect(hasValidRouteCoordinates(invalidRoute), isFalse);
      expect(hasValidRouteCoordinates(validRoute), isTrue);
      expect(computeRouteHazardQueryBounds([invalidRoute]), isNull);

      final mixedBounds = computeRouteHazardQueryBounds([
        invalidRoute,
        validRoute,
      ]);
      expect(mixedBounds, isNotNull);
      expect(mixedBounds!.center.latitude, closeTo(19.0605, 1e-6));

      final onInvalid = _report(
        id: 'on-invalid',
        coordinates: const LatLng(19.0600, 73.0000),
      );
      expect(evaluateRouteCommunityHazards(invalidRoute, [onInvalid]), isEmpty);
    });
  });

  group('communityReportToHazardLocation', () {
    test('maps fields and sets isSimulated to false', () {
      final report = _report(
        id: 'rep-1',
        coordinates: const LatLng(19.05, 73.01),
        type: HazardType.floodedUnderpass,
        severity: HazardSeverity.high,
        description: null,
      );

      final location = communityReportToHazardLocation(report);

      expect(location.id, 'rep-1');
      expect(location.name, 'Flooded Underpass');
      expect(location.coordinates, report.coordinates);
      expect(location.hazardType, HazardType.floodedUnderpass);
      expect(location.severity, HazardSeverity.high);
      expect(location.description, '');
      expect(location.isSimulated, isFalse);
    });
  });

  group('filterActiveCommunityHazards & evaluateRouteCommunityHazards', () {
    final now = DateTime(2026, 12, 30, 12, 0);
    final route = _route('r1', const [
      LatLng(19.0500, 73.0000),
      LatLng(19.0500, 73.0200),
    ]);

    test('excludes resolved, dismissed, expired, and past expiresAt reports', () {
      final reports = [
        _report(id: 'active-ok', coordinates: const LatLng(19.0500, 73.0100)),
        _report(
          id: 'future-expiry',
          coordinates: const LatLng(19.0501, 73.0100),
          expiresAt: now.add(const Duration(minutes: 1)),
        ),
        _report(
          id: 'past-expiry',
          coordinates: const LatLng(19.0500, 73.0100),
          expiresAt: now.subtract(const Duration(seconds: 1)),
        ),
        _report(
          id: 'exact-expiry',
          coordinates: const LatLng(19.0500, 73.0100),
          expiresAt: now,
        ),
        _report(
          id: 'resolved',
          coordinates: const LatLng(19.0500, 73.0100),
          status: HazardStatus.resolved,
        ),
        _report(
          id: 'dismissed',
          coordinates: const LatLng(19.0500, 73.0100),
          status: HazardStatus.dismissed,
        ),
        _report(
          id: 'expired-status',
          coordinates: const LatLng(19.0500, 73.0100),
          status: HazardStatus.expired,
        ),
      ];

      final warnings = evaluateRouteCommunityHazards(route, reports, now: now);

      expect(warnings.map((w) => w.report.id).toList(), [
        'active-ok',
        'future-expiry',
      ]);
    });

    test('returns nearest-first warnings within 100m and preserves report reference', () {
      final far = _report(
        id: 'far',
        coordinates: const LatLng(19.0520, 73.0100), // ~222m
      );
      final outer = _report(
        id: 'outer',
        coordinates: const LatLng(19.0506, 73.0100), // ~66.7m
        severity: HazardSeverity.high,
      );
      final near = _report(
        id: 'near',
        coordinates: const LatLng(19.0501, 73.0100), // ~11.1m
        severity: HazardSeverity.low,
      );

      final warnings = evaluateRouteCommunityHazards(
        route,
        [far, outer, near],
        now: now,
      );

      expect(warnings.length, 2);
      expect(identical(warnings[0].report, near), isTrue);
      expect(identical(warnings[1].report, outer), isTrue);
      expect(warnings[0].distanceMeters, lessThan(warnings[1].distanceMeters));
    });

    test('deduplicates repeated report IDs safely', () {
      final r1 = _report(id: 'dup', coordinates: const LatLng(19.0501, 73.0100));
      final r2 = _report(id: 'dup', coordinates: const LatLng(19.0501, 73.0100));

      final warnings = evaluateRouteCommunityHazards(route, [r1, r2], now: now);

      expect(warnings.length, 1);
    });

    test('includes exact 100m boundary and excludes just beyond 100m', () {
      const latMid = 19.0500;
      const degToRad = math.pi / 180.0;
      final deltaLatExact = 100.0 / (6371000.0 * degToRad);
      final deltaLatOutside = 100.5 / (6371000.0 * degToRad);

      final atBoundary = _report(
        id: 'exact-100m',
        coordinates: LatLng(latMid + deltaLatExact, 73.0100),
      );
      final outside = _report(
        id: 'outside-100m',
        coordinates: LatLng(latMid + deltaLatOutside, 73.0100),
      );

      final warnings = evaluateRouteCommunityHazards(
        route,
        [atBoundary, outside],
        now: now,
      );

      expect(warnings.map((w) => w.report.id).toList(), ['exact-100m']);
      expect(warnings.first.distanceMeters.round(), 100);
    });
  });

  group('evaluateAllRoutesCommunityExposure & rankRoutesByCommunityExposure', () {
    final now = DateTime(2026, 12, 30, 12, 0);
    const degToRad = math.pi / 180.0;
    LatLng offsetNorth(double baseLat, double lon, double meters) =>
        LatLng(baseLat + (meters / (6371000.0 * degToRad)), lon);

    test('valid route with empty successful report list is evaluated with zero exposure', () {
      final route = _route('r1', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0200),
      ]);

      final exposures = evaluateAllRoutesCommunityExposure(
        [route],
        const [],
        now: now,
      );
      final exp = exposures['r1']!;

      expect(exp.routeId, 'r1');
      expect(exp.isEvaluated, isTrue);
      expect(exp.warnings, isEmpty);
      expect(exp.exposureScore, 0.0);
      expect(exp.directHitCount, 0);
      expect(exp.highSeverityCount, 0);
      expect(exp.hasCommunityReports, isFalse);
    });

    test('ranks unaffected route before affected route without mutating input', () {
      final affected = _route(
        'affected',
        const [LatLng(19.0600, 73.0000), LatLng(19.0600, 73.0200)],
        durationSeconds: 600,
      );
      final unaffected = _route(
        'unaffected',
        const [LatLng(19.0400, 73.0000), LatLng(19.0400, 73.0200)],
        durationSeconds: 900,
      );
      final input = [affected, unaffected];
      final reports = [
        _report(
          id: 'h1',
          coordinates: offsetNorth(19.0600, 73.0100, 10),
          severity: HazardSeverity.high,
        ),
      ];

      final exposures = evaluateAllRoutesCommunityExposure(
        input,
        reports,
        now: now,
      );
      final ranked = rankRoutesByCommunityExposure(input, exposures);

      expect(ranked.map((r) => r.id).toList(), ['unaffected', 'affected']);
      expect(input.map((r) => r.id).toList(), ['affected', 'unaffected']);
    });

    test('calculates exact uncapped weights and stepped distance multipliers', () {
      final route = _route('r1', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0400),
      ]);
      final reports = [
        _report(
          id: 'h-direct',
          coordinates: offsetNorth(19.0500, 73.0050, 20), // 35 * 1.0 = 35
          severity: HazardSeverity.high,
        ),
        _report(
          id: 'm-close',
          coordinates: offsetNorth(19.0500, 73.0100, 35), // 20 * 0.75 = 15
          severity: HazardSeverity.medium,
        ),
        _report(
          id: 'l-nearby',
          coordinates: offsetNorth(19.0500, 73.0150, 75), // 10 * 0.5 = 5
          severity: HazardSeverity.low,
        ),
        _report(
          id: 'h-outside',
          coordinates: offsetNorth(19.0500, 73.0200, 120), // 0
          severity: HazardSeverity.high,
        ),
        // Three extra direct high hazards to confirm score is uncapped (> 100)
        _report(
          id: 'h-2',
          coordinates: offsetNorth(19.0500, 73.0250, 5), // 35
          severity: HazardSeverity.high,
        ),
        _report(
          id: 'h-3',
          coordinates: offsetNorth(19.0500, 73.0300, 10), // 35
          severity: HazardSeverity.high,
        ),
      ];

      final exp = evaluateAllRoutesCommunityExposure(
        [route],
        reports,
        now: now,
      )['r1']!;

      expect(exp.exposureScore, 125.0);
      expect(exp.directHitCount, 3);
      expect(exp.highSeverityCount, 3);
      expect(exp.hasCommunityReports, isTrue);
      expect(exp.warnings.length, 5);
    });

    test('all routes affected ranks lowest exposure score first', () {
      final worse = _route('worse', const [
        LatLng(19.0600, 73.0000),
        LatLng(19.0600, 73.0200),
      ]);
      final better = _route('better', const [
        LatLng(19.0400, 73.0000),
        LatLng(19.0400, 73.0200),
      ]);
      final reports = [
        _report(
          id: 'h-worse',
          coordinates: offsetNorth(19.0600, 73.0100, 10), // 35
          severity: HazardSeverity.high,
        ),
        _report(
          id: 'l-better',
          coordinates: offsetNorth(19.0400, 73.0100, 70), // 5
          severity: HazardSeverity.low,
        ),
      ];

      final exposures = evaluateAllRoutesCommunityExposure(
        [worse, better],
        reports,
        now: now,
      );
      final ranked = rankRoutesByCommunityExposure([worse, better], exposures);

      expect(ranked.map((r) => r.id).toList(), ['better', 'worse']);
    });

    test('breaks exposure score ties by directHitCount then highSeverityCount', () {
      // Score 30 each: rDirect has 2 direct hits, rClose has 0 direct hits
      final rDirect = _route('direct', const [
        LatLng(19.0600, 73.0000),
        LatLng(19.0600, 73.0200),
      ]);
      final rClose = _route('close', const [
        LatLng(19.0400, 73.0000),
        LatLng(19.0400, 73.0200),
      ]);
      final directReports = [
        _report(
          id: 'd-m',
          coordinates: offsetNorth(19.0600, 73.0050, 10), // 20
          severity: HazardSeverity.medium,
        ),
        _report(
          id: 'd-l',
          coordinates: offsetNorth(19.0600, 73.0150, 10), // 10
          severity: HazardSeverity.low,
        ),
        _report(
          id: 'c-m1',
          coordinates: offsetNorth(19.0400, 73.0050, 35), // 15
          severity: HazardSeverity.medium,
        ),
        _report(
          id: 'c-m2',
          coordinates: offsetNorth(19.0400, 73.0150, 35), // 15
          severity: HazardSeverity.medium,
        ),
      ];
      final directExp = evaluateAllRoutesCommunityExposure(
        [rDirect, rClose],
        directReports,
        now: now,
      );
      expect(directExp['direct']!.exposureScore, 30.0);
      expect(directExp['close']!.exposureScore, 30.0);
      expect(
        rankRoutesByCommunityExposure([rDirect, rClose], directExp)
            .map((r) => r.id)
            .toList(),
        ['close', 'direct'],
      );

      // Score 35 each, directHitCount 1 each: rHigh has 1 high, rMed has 0 high
      final rHigh = _route('high', const [
        LatLng(19.0700, 73.0000),
        LatLng(19.0700, 73.0200),
      ]);
      final rMed = _route('med', const [
        LatLng(19.0300, 73.0000),
        LatLng(19.0300, 73.0200),
      ]);
      final highReports = [
        _report(
          id: 'hi',
          coordinates: offsetNorth(19.0700, 73.0100, 10), // 35
          severity: HazardSeverity.high,
        ),
        _report(
          id: 'me-1',
          coordinates: offsetNorth(19.0300, 73.0050, 10), // 20
          severity: HazardSeverity.medium,
        ),
        _report(
          id: 'me-2',
          coordinates: offsetNorth(19.0300, 73.0150, 35), // 15
          severity: HazardSeverity.medium,
        ),
      ];
      final highExp = evaluateAllRoutesCommunityExposure(
        [rHigh, rMed],
        highReports,
        now: now,
      );
      expect(highExp['high']!.exposureScore, 35.0);
      expect(highExp['med']!.exposureScore, 35.0);
      expect(highExp['high']!.directHitCount, 1);
      expect(highExp['med']!.directHitCount, 1);
      expect(
        rankRoutesByCommunityExposure([rHigh, rMed], highExp)
            .map((r) => r.id)
            .toList(),
        ['med', 'high'],
      );
    });

    test('counts duplicate IDs and multi-segment proximity reports only once', () {
      // L-shaped route where a single hazard at the corner is close to both segments
      final route = _route('corner', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0100),
        LatLng(19.0600, 73.0100),
      ]);
      final cornerHazard = _report(
        id: 'corner-dup',
        coordinates: offsetNorth(19.0500, 73.0100, 10),
        severity: HazardSeverity.high,
      );

      final exp = evaluateAllRoutesCommunityExposure(
        [route],
        [cornerHazard, cornerHazard],
        now: now,
      )['corner']!;

      expect(exp.warnings.length, 1);
      expect(exp.exposureScore, 35.0);
      expect(exp.directHitCount, 1);
      expect(exp.highSeverityCount, 1);
    });

    test('excludes inactive and expired reports from exposure score', () {
      final route = _route('r1', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0200),
      ]);
      final reports = [
        _report(
          id: 'resolved',
          coordinates: offsetNorth(19.0500, 73.0100, 5),
          severity: HazardSeverity.high,
          status: HazardStatus.resolved,
        ),
        _report(
          id: 'expired',
          coordinates: offsetNorth(19.0500, 73.0100, 5),
          severity: HazardSeverity.high,
          expiresAt: now.subtract(const Duration(seconds: 1)),
        ),
      ];

      final exp = evaluateAllRoutesCommunityExposure(
        [route],
        reports,
        now: now,
      )['r1']!;

      expect(exp.isEvaluated, isTrue);
      expect(exp.exposureScore, 0.0);
      expect(exp.warnings, isEmpty);
    });

    test('marks invalid route unevaluated and ranks it after valid routes', () {
      final invalid = _route('invalid', const [
        LatLng(19.0500, 73.0000),
        LatLng(95.0000, 73.0200),
      ], durationSeconds: 100);
      final validAffected = _route('valid', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0200),
      ], durationSeconds: 600);
      final reports = [
        _report(
          id: 'h1',
          coordinates: offsetNorth(19.0500, 73.0100, 5),
          severity: HazardSeverity.high,
        ),
      ];

      final exposures = evaluateAllRoutesCommunityExposure(
        [invalid, validAffected],
        reports,
        now: now,
      );
      final ranked = rankRoutesByCommunityExposure(
        [invalid, validAffected],
        exposures,
      );

      expect(exposures['invalid']!.isEvaluated, isFalse);
      expect(exposures['valid']!.isEvaluated, isTrue);
      expect(ranked.map((r) => r.id).toList(), ['valid', 'invalid']);
    });

    test('equal exposure prefers shorter duration and preserves input order on full tie', () {
      final slow = _route(
        'slow',
        const [LatLng(19.0500, 73.0000), LatLng(19.0500, 73.0100)],
        durationSeconds: 900,
      );
      final fast = _route(
        'fast',
        const [LatLng(19.0400, 73.0000), LatLng(19.0400, 73.0100)],
        durationSeconds: 600,
      );
      final tieA = _route(
        'tieA',
        const [LatLng(19.0300, 73.0000), LatLng(19.0300, 73.0100)],
        durationSeconds: 600,
      );

      final exposures = evaluateAllRoutesCommunityExposure(
        [slow, fast, tieA],
        const [],
        now: now,
      );
      final ranked = rankRoutesByCommunityExposure(
        [slow, fast, tieA],
        exposures,
      );

      expect(ranked.map((r) => r.id).toList(), ['fast', 'tieA', 'slow']);
    });

    test('uses unrounded distance around 25m and 50m multiplier boundaries', () {
      final route = _route('bounds', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0400),
      ]);
      // 24.96m -> rounds to 25.0m, multiplier 1.0, directHit = true
      // 25.04m -> rounds to 25.0m, multiplier 0.75, directHit = false
      // 49.96m -> rounds to 50.0m, multiplier 0.75
      // 50.04m -> rounds to 50.0m, multiplier 0.5
      final reports = [
        _report(
          id: 'd-24-96',
          coordinates: offsetNorth(19.0500, 73.0050, 24.96),
          severity: HazardSeverity.medium, // 20 * 1.0 = 20.0
        ),
        _report(
          id: 'd-25-04',
          coordinates: offsetNorth(19.0500, 73.0150, 25.04),
          severity: HazardSeverity.medium, // 20 * 0.75 = 15.0
        ),
        _report(
          id: 'd-49-96',
          coordinates: offsetNorth(19.0500, 73.0250, 49.96),
          severity: HazardSeverity.medium, // 20 * 0.75 = 15.0
        ),
        _report(
          id: 'd-50-04',
          coordinates: offsetNorth(19.0500, 73.0350, 50.04),
          severity: HazardSeverity.medium, // 20 * 0.5 = 10.0
        ),
      ];

      final exp = evaluateAllRoutesCommunityExposure(
        [route],
        reports,
        now: now,
      )['bounds']!;

      // Display distances round to 25.0 / 50.0, while exposure uses rawDist
      expect(exp.warnings.map((w) => w.distanceMeters).toList(), [
        25.0,
        25.0,
        50.0,
        50.0,
      ]);
      expect(exp.directHitCount, 1);
      expect(exp.exposureScore, 60.0);
    });

    test('uses unrounded distance at non-integer threshold boundary (99.96m)', () {
      final route = _route('thresh', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0200),
      ]);
      final report = _report(
        id: 'at-99-96',
        coordinates: offsetNorth(19.0500, 73.0100, 99.96),
        severity: HazardSeverity.high, // 35 * 0.5 = 17.5
      );

      final exp = evaluateAllRoutesCommunityExposure(
        [route],
        [report],
        thresholdMeters: 99.96,
        now: now,
      )['thresh']!;

      expect(exp.warnings.length, 1);
      expect(exp.warnings.first.distanceMeters, 100.0);
      expect(exp.highSeverityCount, 1);
      expect(exp.exposureScore, 17.5);
    });

    test('applies single reference timestamp consistently across all routes', () {
      final r1 = _route('r1', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0200),
      ]);
      final r2 = _route('r2', const [
        LatLng(19.0500, 73.0000),
        LatLng(19.0500, 73.0200),
      ]);
      final expiringSoon = _report(
        id: 'exp-soon',
        coordinates: offsetNorth(19.0500, 73.0100, 10),
        severity: HazardSeverity.high,
        expiresAt: now.add(const Duration(milliseconds: 50)),
      );

      final exposures = evaluateAllRoutesCommunityExposure(
        [r1, r2],
        [expiringSoon],
        now: now,
      );

      expect(exposures['r1']!.exposureScore, 35.0);
      expect(exposures['r2']!.exposureScore, 35.0);
      expect(exposures['r1']!.warnings.length, 1);
      expect(exposures['r2']!.warnings.length, 1);
    });
  });
}
