import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';

import '../../core/constants/app_colors.dart';
import '../../models/hazard.dart';

/// Map layer rendering live community hazard reports from `/api/v1/hazards`.
///
/// Uses rounded-square pins with warning icons so live reports are visually
/// distinct from the circular simulated scenario markers.
class CommunityHazardMarkersLayer extends StatelessWidget {
  final List<CommunityHazardReport> hazards;
  final ValueChanged<CommunityHazardReport> onSelectHazard;

  const CommunityHazardMarkersLayer({
    super.key,
    required this.hazards,
    required this.onSelectHazard,
  });

  Color _severityColor(HazardSeverity severity) {
    switch (severity) {
      case HazardSeverity.high:
        return AppColors.riskHigh;
      case HazardSeverity.medium:
        return AppColors.riskModerate;
      case HazardSeverity.low:
        return AppColors.riskLow;
    }
  }

  @override
  Widget build(BuildContext context) {
    return MarkerLayer(
      markers: hazards.map((hazard) {
        final color = _severityColor(hazard.severity);
        return Marker(
          point: hazard.coordinates,
          width: 48,
          height: 48,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => onSelectHazard(hazard),
            child: Center(
              child: Container(
                width: 30,
                height: 30,
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: Colors.white, width: 2),
                  boxShadow: const [
                    BoxShadow(
                      color: AppColors.shadowDark,
                      blurRadius: 5,
                      offset: Offset(0, 2),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.warning_amber_rounded,
                  size: 17,
                  color: Colors.white,
                ),
              ),
            ),
          ),
        );
      }).toList(),
    );
  }
}
