import 'package:latlong2/latlong.dart';

enum HazardSeverity {
  low,
  medium,
  high;

  static HazardSeverity fromString(String val) {
    switch (val.toLowerCase()) {
      case 'high':
        return HazardSeverity.high;
      case 'medium':
      case 'moderate':
        return HazardSeverity.medium;
      case 'low':
      default:
        return HazardSeverity.low;
    }
  }

  String get displayName {
    switch (this) {
      case HazardSeverity.high:
        return 'High';
      case HazardSeverity.medium:
        return 'Medium';
      case HazardSeverity.low:
        return 'Low';
    }
  }
}

enum HazardType {
  waterlogging,
  floodedUnderpass,
  submergedRoad,
  trafficObstruction;

  static HazardType fromString(String val) {
    switch (val.toLowerCase()) {
      case 'flooded_underpass':
      case 'floodedunderpass':
        return HazardType.floodedUnderpass;
      case 'submerged_road':
      case 'submergedroad':
        return HazardType.submergedRoad;
      case 'traffic_obstruction':
      case 'trafficobstruction':
        return HazardType.trafficObstruction;
      case 'waterlogging':
      default:
        return HazardType.waterlogging;
    }
  }

  String get displayName {
    switch (this) {
      case HazardType.waterlogging:
        return 'Waterlogging';
      case HazardType.floodedUnderpass:
        return 'Flooded Underpass';
      case HazardType.submergedRoad:
        return 'Submerged Road';
      case HazardType.trafficObstruction:
        return 'Traffic Obstruction';
    }
  }

  String get apiValue {
    switch (this) {
      case HazardType.waterlogging:
        return 'waterlogging';
      case HazardType.floodedUnderpass:
        return 'flooded_underpass';
      case HazardType.submergedRoad:
        return 'submerged_road';
      case HazardType.trafficObstruction:
        return 'traffic_obstruction';
    }
  }
}

enum HazardStatus {
  active,
  resolved,
  dismissed,
  expired;

  static HazardStatus fromString(String val) {
    switch (val.toLowerCase()) {
      case 'resolved':
        return HazardStatus.resolved;
      case 'dismissed':
        return HazardStatus.dismissed;
      case 'expired':
        return HazardStatus.expired;
      case 'active':
      default:
        return HazardStatus.active;
    }
  }

  String get displayName {
    switch (this) {
      case HazardStatus.active:
        return 'Active';
      case HazardStatus.resolved:
        return 'Resolved';
      case HazardStatus.dismissed:
        return 'Dismissed';
      case HazardStatus.expired:
        return 'Expired';
    }
  }
}

enum HazardVoteType {
  confirm,
  clear;

  static HazardVoteType fromString(String val) {
    return val.toLowerCase() == 'clear'
        ? HazardVoteType.clear
        : HazardVoteType.confirm;
  }
}

/// Community-submitted hazard report returned by FastAPI `/api/v1/hazards`.
class CommunityHazardReport {
  final String id;
  final HazardType hazardType;
  final HazardSeverity severity;
  final HazardStatus status;
  final String? description;
  final LatLng coordinates;
  final DateTime createdAt;
  final DateTime? expiresAt;

  const CommunityHazardReport({
    required this.id,
    required this.hazardType,
    required this.severity,
    required this.status,
    required this.coordinates,
    required this.createdAt,
    this.description,
    this.expiresAt,
  });

  factory CommunityHazardReport.fromJson(Map<String, dynamic> json) {
    return CommunityHazardReport(
      id: json['id'] as String,
      hazardType: HazardType.fromString(json['hazard_type'] as String),
      severity: HazardSeverity.fromString(json['severity'] as String),
      status: HazardStatus.fromString(json['status'] as String),
      description: json['description'] as String?,
      coordinates: LatLng(
        (json['latitude'] as num).toDouble(),
        (json['longitude'] as num).toDouble(),
      ),
      createdAt: DateTime.parse(json['created_at'] as String),
      expiresAt: json['expires_at'] != null
          ? DateTime.parse(json['expires_at'] as String)
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'hazard_type': hazardType.apiValue,
    'severity': severity.name,
    'status': status.name,
    'description': description,
    'latitude': coordinates.latitude,
    'longitude': coordinates.longitude,
    'created_at': createdAt.toIso8601String(),
    'expires_at': expiresAt?.toIso8601String(),
  };

  CommunityHazardReport copyWith({HazardStatus? status}) {
    return CommunityHazardReport(
      id: id,
      hazardType: hazardType,
      severity: severity,
      status: status ?? this.status,
      description: description,
      coordinates: coordinates,
      createdAt: createdAt,
      expiresAt: expiresAt,
    );
  }
}

/// Request payload for `POST /api/v1/hazards`.
class HazardCreateRequest {
  final HazardType hazardType;
  final HazardSeverity severity;
  final double latitude;
  final double longitude;
  final String? description;

  const HazardCreateRequest({
    required this.hazardType,
    required this.severity,
    required this.latitude,
    required this.longitude,
    this.description,
  });

  Map<String, dynamic> toJson() {
    final cleaned = description?.trim();
    return {
      'hazard_type': hazardType.apiValue,
      'severity': severity.name,
      'latitude': latitude,
      'longitude': longitude,
      if (cleaned != null && cleaned.isNotEmpty) 'description': cleaned,
    };
  }
}

/// Response payload for `POST /api/v1/hazards/{report_id}/vote`
/// and `GET /api/v1/hazards/{report_id}/votes`.
class HazardVoteResponse {
  final String reportId;
  final HazardVoteType? currentUserVote;
  final int confirmationCount;
  final int clearingCount;
  final HazardStatus status;
  final bool? isOwner;

  const HazardVoteResponse({
    required this.reportId,
    this.currentUserVote,
    required this.confirmationCount,
    required this.clearingCount,
    required this.status,
    this.isOwner,
  });

  factory HazardVoteResponse.fromJson(Map<String, dynamic> json) {
    final rawVote = json['current_user_vote'];
    final rawIsOwner = json['is_owner'];
    return HazardVoteResponse(
      reportId: json['report_id'] as String,
      currentUserVote: rawVote is String && rawVote.isNotEmpty
          ? HazardVoteType.fromString(rawVote)
          : null,
      confirmationCount: (json['confirmation_count'] as num).toInt(),
      clearingCount: (json['clearing_count'] as num).toInt(),
      status: HazardStatus.fromString(json['status'] as String),
      isOwner: rawIsOwner is bool ? rawIsOwner : null,
    );
  }
}

/// Response payload for `PATCH /api/v1/hazards/{report_id}/status`.
class HazardStatusUpdateResponse {
  final String reportId;
  final HazardStatus previousStatus;
  final HazardStatus status;
  final DateTime updatedAt;

  const HazardStatusUpdateResponse({
    required this.reportId,
    required this.previousStatus,
    required this.status,
    required this.updatedAt,
  });

  factory HazardStatusUpdateResponse.fromJson(Map<String, dynamic> json) {
    return HazardStatusUpdateResponse(
      reportId: json['report_id'] as String,
      previousStatus: HazardStatus.fromString(
        json['previous_status'] as String,
      ),
      status: HazardStatus.fromString(json['status'] as String),
      updatedAt: DateTime.parse(json['updated_at'] as String),
    );
  }
}

/// Single entry from `GET /api/v1/hazards/{report_id}/history`.
class HazardStatusHistoryItem {
  final String id;
  final HazardStatus? fromStatus;
  final HazardStatus toStatus;
  final String? changedBy;
  final String? reason;
  final DateTime changedAt;

  const HazardStatusHistoryItem({
    required this.id,
    this.fromStatus,
    required this.toStatus,
    this.changedBy,
    this.reason,
    required this.changedAt,
  });

  factory HazardStatusHistoryItem.fromJson(Map<String, dynamic> json) {
    return HazardStatusHistoryItem(
      id: json['id'] as String,
      fromStatus: json['from_status'] != null
          ? HazardStatus.fromString(json['from_status'] as String)
          : null,
      toStatus: HazardStatus.fromString(json['to_status'] as String),
      changedBy: json['changed_by'] as String?,
      reason: json['reason'] as String?,
      changedAt: DateTime.parse(json['changed_at'] as String),
    );
  }
}

/// Response payload for `GET /api/v1/hazards/{report_id}/history`.
class HazardStatusHistoryResponse {
  final String reportId;
  final int total;
  final List<HazardStatusHistoryItem> history;

  const HazardStatusHistoryResponse({
    required this.reportId,
    required this.total,
    required this.history,
  });

  factory HazardStatusHistoryResponse.fromJson(Map<String, dynamic> json) {
    final raw = json['history'] as List<dynamic>? ?? const [];
    return HazardStatusHistoryResponse(
      reportId: json['report_id'] as String,
      total: (json['total'] as num?)?.toInt() ?? raw.length,
      history: raw
          .map(
            (item) =>
                HazardStatusHistoryItem.fromJson(item as Map<String, dynamic>),
          )
          .toList(),
    );
  }
}

/// Simulated hazard location model representing monitored monsoon chokepoints.
class HazardLocation {
  final String id;
  final String name;
  final String area;
  final LatLng coordinates;
  final HazardType hazardType;
  final HazardSeverity severity;
  final String description;
  final bool isSimulated;

  const HazardLocation({
    required this.id,
    required this.name,
    required this.area,
    required this.coordinates,
    required this.hazardType,
    required this.severity,
    required this.description,
    this.isSimulated = true,
  });

  factory HazardLocation.fromJson(Map<String, dynamic> json) {
    final coords = json['coordinates'] as List<dynamic>;
    return HazardLocation(
      id: json['id'] as String,
      name: json['name'] as String,
      area: json['area'] as String,
      coordinates: LatLng(
        (coords[0] as num).toDouble(),
        (coords[1] as num).toDouble(),
      ),
      hazardType: HazardType.fromString(json['hazardType'] as String),
      severity: HazardSeverity.fromString(json['severity'] as String),
      description: json['description'] as String,
      isSimulated: json['isSimulated'] as bool? ?? true,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'area': area,
    'coordinates': [coordinates.latitude, coordinates.longitude],
    'hazardType': hazardType.name,
    'severity': severity.name,
    'description': description,
    'isSimulated': isSimulated,
  };
}

/// Curated baseline simulated hazards across Navi Mumbai.
/// Matches the original React hazardData.ts dataset exactly.
const List<HazardLocation> simulatedHazards = [
  HazardLocation(
    id: 'sim-haz-01',
    name: 'Illustrative Waterlogging Point A',
    area: 'Vashi Sector 17 Vicinity (Illustrative)',
    coordinates: LatLng(19.0760, 72.9985),
    hazardType: HazardType.waterlogging,
    severity: HazardSeverity.medium,
    description:
        'Simulated stormwater accumulation along curb lanes causing vehicular slowdown.',
    isSimulated: true,
  ),
  HazardLocation(
    id: 'sim-haz-02',
    name: 'Illustrative Flooded Underpass Scenario B',
    area: 'Airoli Transit Link (Illustrative)',
    coordinates: LatLng(19.1550, 72.9990),
    hazardType: HazardType.floodedUnderpass,
    severity: HazardSeverity.high,
    description:
        'Simulated severe water ingress in low-lying railway underpass; modeled as impassable.',
    isSimulated: true,
  ),
  HazardLocation(
    id: 'sim-haz-03',
    name: 'Illustrative Traffic Obstruction Point C',
    area: 'Turbhe Naka Junction (Illustrative)',
    coordinates: LatLng(19.0620, 73.0180),
    hazardType: HazardType.trafficObstruction,
    severity: HazardSeverity.low,
    description:
        'Simulated temporary lane obstruction caused by drainage runoff management.',
    isSimulated: true,
  ),
  HazardLocation(
    id: 'sim-haz-04',
    name: 'Illustrative Waterlogging Point D',
    area: 'Nerul Palm Beach Vicinity (Illustrative)',
    coordinates: LatLng(19.0320, 73.0180),
    hazardType: HazardType.waterlogging,
    severity: HazardSeverity.high,
    description:
        'Simulated high-tide tidal backflow inundating outer lanes during heavy downpour.',
    isSimulated: true,
  ),
  HazardLocation(
    id: 'sim-haz-05',
    name: 'Illustrative Submerged Road Scenario E',
    area: 'CBD Belapur Creek Approach (Illustrative)',
    coordinates: LatLng(19.0180, 73.0420),
    hazardType: HazardType.submergedRoad,
    severity: HazardSeverity.medium,
    description:
        'Simulated standing water across carriageway with reduced traction.',
    isSimulated: true,
  ),
];
