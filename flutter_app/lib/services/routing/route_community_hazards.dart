import 'dart:math' as math;

import 'package:latlong2/latlong.dart';

import '../../models/hazard.dart';
import '../../models/route.dart';
import 'hazard_proximity.dart';
import 'route_risk_scoring.dart';

const double minRouteHazardQueryRadiusMeters = 1000.0;
const double maxRouteHazardQueryRadiusMeters = 50000.0;
const int maxRouteHazardQueryLimit = 200;
const double directHitDistanceMeters = 25.0;

enum RouteCommunityHazardStatus { idle, loading, loaded, error }

class RouteHazardQueryBounds {
  final LatLng center;
  final double radiusMeters;
  final bool wasRadiusCapped;

  const RouteHazardQueryBounds({
    required this.center,
    required this.radiusMeters,
    required this.wasRadiusCapped,
  });
}

class RouteCommunityHazardWarning {
  final CommunityHazardReport report;
  final double distanceMeters;

  const RouteCommunityHazardWarning({
    required this.report,
    required this.distanceMeters,
  });
}

class RouteCommunityExposure {
  final String routeId;
  final bool isEvaluated;
  final List<RouteCommunityHazardWarning> warnings;
  final double exposureScore;
  final int directHitCount;
  final int highSeverityCount;

  const RouteCommunityExposure({
    required this.routeId,
    required this.isEvaluated,
    required this.warnings,
    required this.exposureScore,
    required this.directHitCount,
    required this.highSeverityCount,
  });

  bool get hasCommunityReports => warnings.isNotEmpty;
}

/// Returns true when [route] has at least one coordinate and every coordinate
/// is finite and within valid geographic bounds (`[-90, 90]`, `[-180, 180]`).
bool hasValidRouteCoordinates(RoadRoute route) {
  if (route.coordinates.isEmpty) return false;
  return route.coordinates.every(isValidCoordinate);
}

/// Computes a single center and clamped radius enclosing all coordinates across
/// valid routes in [routes], respecting the backend 50 km maximum query radius.
///
/// Returns `null` if no route has completely valid geometry.
RouteHazardQueryBounds? computeRouteHazardQueryBounds(
  List<RoadRoute> routes, {
  double paddingMeters = defaultProximityThresholdMeters,
}) {
  double? minLat;
  double? maxLat;
  double? minLon;
  double? maxLon;

  for (final route in routes) {
    if (!hasValidRouteCoordinates(route)) continue;
    for (final pt in route.coordinates) {
      minLat = minLat == null ? pt.latitude : math.min(minLat, pt.latitude);
      maxLat = maxLat == null ? pt.latitude : math.max(maxLat, pt.latitude);
      minLon = minLon == null ? pt.longitude : math.min(minLon, pt.longitude);
      maxLon = maxLon == null ? pt.longitude : math.max(maxLon, pt.longitude);
    }
  }

  if (minLat == null || maxLat == null || minLon == null || maxLon == null) {
    return null;
  }

  final center = LatLng((minLat + maxLat) / 2.0, (minLon + maxLon) / 2.0);
  final corners = [
    LatLng(minLat, minLon),
    LatLng(minLat, maxLon),
    LatLng(maxLat, minLon),
    LatLng(maxLat, maxLon),
  ];

  double maxCornerDist = 0.0;
  for (final corner in corners) {
    final dist = calculatePointToPointDistanceMeters(center, corner);
    if (dist.isFinite && dist > maxCornerDist) {
      maxCornerDist = dist;
    }
  }

  final safePadding = paddingMeters.isFinite && paddingMeters > 0
      ? paddingMeters
      : 0.0;
  final rawRadius = maxCornerDist + safePadding;
  final wasRadiusCapped = rawRadius > maxRouteHazardQueryRadiusMeters;
  final clampedRadius = math.max(
    minRouteHazardQueryRadiusMeters,
    math.min(maxRouteHazardQueryRadiusMeters, rawRadius),
  );

  return RouteHazardQueryBounds(
    center: center,
    radiusMeters: clampedRadius,
    wasRadiusCapped: wasRadiusCapped,
  );
}

/// Converts a community [CommunityHazardReport] into a [HazardLocation] for
/// reuse with the existing route-proximity utilities.
HazardLocation communityReportToHazardLocation(CommunityHazardReport report) {
  return HazardLocation(
    id: report.id,
    name: report.hazardType.displayName,
    area: '',
    coordinates: report.coordinates,
    hazardType: report.hazardType,
    severity: report.severity,
    description: report.description ?? '',
    isSimulated: false,
  );
}

/// Returns active, non-expired community hazard reports.
List<CommunityHazardReport> filterActiveCommunityHazards(
  List<CommunityHazardReport> reports, {
  DateTime? now,
}) {
  final referenceTime = now ?? DateTime.now();
  return reports.where((report) {
    if (report.status != HazardStatus.active) return false;
    final expiresAt = report.expiresAt;
    if (expiresAt != null && !expiresAt.isAfter(referenceTime)) {
      return false;
    }
    return true;
  }).toList();
}

/// Evaluates active, non-expired community hazards within [thresholdMeters] of
/// [route] and returns warnings sorted nearest-first.
List<RouteCommunityHazardWarning> evaluateRouteCommunityHazards(
  RoadRoute route,
  List<CommunityHazardReport> reports, {
  double thresholdMeters = defaultProximityThresholdMeters,
  DateTime? now,
}) {
  if (!hasValidRouteCoordinates(route) || reports.isEmpty) return const [];

  final activeReports = filterActiveCommunityHazards(reports, now: now);
  if (activeReports.isEmpty) return const [];

  final reportsById = <String, CommunityHazardReport>{};
  for (final report in activeReports) {
    reportsById[report.id] = report;
  }

  final locations = reportsById.values
      .map(communityReportToHazardLocation)
      .toList();

  final summary = evaluateRouteHazardProximity(
    route,
    locations,
    thresholdMeters: thresholdMeters,
  );

  return summary.nearbyHazards
      .map(
        (result) => RouteCommunityHazardWarning(
          report: reportsById[result.hazardId]!,
          distanceMeters: result.distanceMeters,
        ),
      )
      .toList();
}

/// Evaluates community hazard exposure independently for every route in [routes]
/// using the same active, non-expired, deduplicated report list.
///
/// Reuses [defaultSeverityBaseWeights] and [calculateProximityMultiplier] from
/// `route_risk_scoring.dart` without altering simulated risk scoring.
Map<String, RouteCommunityExposure> evaluateAllRoutesCommunityExposure(
  List<RoadRoute> routes,
  List<CommunityHazardReport> reports, {
  double thresholdMeters = defaultProximityThresholdMeters,
  DateTime? now,
}) {
  if (!thresholdMeters.isFinite || thresholdMeters < 0) {
    throw RangeError(
      'Proximity threshold must be a non-negative finite number of meters. Received: $thresholdMeters',
    );
  }

  final referenceTime = now ?? DateTime.now();
  final activeReports = filterActiveCommunityHazards(
    reports,
    now: referenceTime,
  );
  final uniqueActiveReports = <String, CommunityHazardReport>{};
  for (final report in activeReports) {
    uniqueActiveReports[report.id] = report;
  }
  final dedupedReports = uniqueActiveReports.values.toList(growable: false);

  final exposures = <String, RouteCommunityExposure>{};
  for (final route in routes) {
    if (!hasValidRouteCoordinates(route)) {
      exposures[route.id] = RouteCommunityExposure(
        routeId: route.id,
        isEvaluated: false,
        warnings: const [],
        exposureScore: 0.0,
        directHitCount: 0,
        highSeverityCount: 0,
      );
      continue;
    }

    final warnings = evaluateRouteCommunityHazards(
      route,
      dedupedReports,
      thresholdMeters: thresholdMeters,
      now: referenceTime,
    );

    double rawScore = 0.0;
    int directHits = 0;
    int highCount = 0;
    for (final warning in warnings) {
      final rawDist = calculateHazardRouteDistanceMeters(
        warning.report.coordinates,
        route.coordinates,
      );
      final weight = defaultSeverityBaseWeights[warning.report.severity]!;
      final multiplier = calculateProximityMultiplier(
        rawDist,
        thresholdMeters,
      );
      rawScore += weight * multiplier;
      if (rawDist <= (directHitDistanceMeters + 1e-6)) {
        directHits++;
      }
      if (warning.report.severity == HazardSeverity.high) {
        highCount++;
      }
    }

    exposures[route.id] = RouteCommunityExposure(
      routeId: route.id,
      isEvaluated: true,
      warnings: warnings,
      exposureScore: rawScore,
      directHitCount: directHits,
      highSeverityCount: highCount,
    );
  }

  return exposures;
}

/// Returns a new list of [routes] ranked by community hazard exposure without
/// mutating the input list.
///
/// Ranking order:
/// 1. Evaluated routes before unevaluated routes.
/// 2. Lowest [RouteCommunityExposure.exposureScore].
/// 3. Lowest [RouteCommunityExposure.directHitCount].
/// 4. Lowest [RouteCommunityExposure.highSeverityCount].
/// 5. Shortest [RoadRoute.durationSeconds].
/// 6. Original input order (stable tie-breaker).
List<RoadRoute> rankRoutesByCommunityExposure(
  List<RoadRoute> routes,
  Map<String, RouteCommunityExposure> exposures,
) {
  final indexed = routes.asMap().entries.toList();
  indexed.sort((a, b) {
    final expA = exposures[a.value.id];
    final expB = exposures[b.value.id];
    final evalA = expA?.isEvaluated ?? false;
    final evalB = expB?.isEvaluated ?? false;
    if (evalA != evalB) return evalA ? -1 : 1;

    if (evalA && evalB) {
      final scoreCmp = expA!.exposureScore.compareTo(expB!.exposureScore);
      if (scoreCmp != 0) return scoreCmp;

      final directCmp = expA.directHitCount.compareTo(expB.directHitCount);
      if (directCmp != 0) return directCmp;

      final highCmp = expA.highSeverityCount.compareTo(expB.highSeverityCount);
      if (highCmp != 0) return highCmp;
    }

    final durCmp = a.value.durationSeconds.compareTo(b.value.durationSeconds);
    if (durCmp != 0) return durCmp;

    return a.key.compareTo(b.key);
  });

  return indexed.map((entry) => entry.value).toList();
}
