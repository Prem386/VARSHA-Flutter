import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import '../../core/constants/app_colors.dart';
import '../../core/constants/pilot_constants.dart';
import '../../core/errors/app_exceptions.dart';
import '../../models/hazard.dart';
import '../../services/auth/auth_service.dart';
import '../../services/hazards/hazard_service.dart';
import '../../services/location/location_service.dart';
import '../auth/auth_screen.dart';

/// Preserved form values while leaving the sheet to pick a map location.
class HazardReportDraft {
  final HazardType hazardType;
  final HazardSeverity severity;
  final String description;

  const HazardReportDraft({
    this.hazardType = HazardType.waterlogging,
    this.severity = HazardSeverity.medium,
    this.description = '',
  });
}

/// Modal sheet for submitting a new community hazard report.
class HazardReportSheet extends StatefulWidget {
  final HazardService hazardService;
  final AuthService authService;
  final LocationService locationService;
  final LatLng initialLocation;
  final HazardReportDraft? initialDraft;
  final ValueChanged<HazardReportDraft>? onPickOnMap;

  const HazardReportSheet({
    super.key,
    required this.hazardService,
    required this.authService,
    required this.locationService,
    required this.initialLocation,
    this.initialDraft,
    this.onPickOnMap,
  });

  static Future<CommunityHazardReport?> show(
    BuildContext context, {
    required HazardService hazardService,
    required AuthService authService,
    required LocationService locationService,
    required LatLng initialLocation,
    HazardReportDraft? initialDraft,
    ValueChanged<HazardReportDraft>? onPickOnMap,
  }) {
    return showModalBottomSheet<CommunityHazardReport>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => HazardReportSheet(
        hazardService: hazardService,
        authService: authService,
        locationService: locationService,
        initialLocation: initialLocation,
        initialDraft: initialDraft,
        onPickOnMap: onPickOnMap,
      ),
    );
  }

  /// Validates coordinates against WGS84 and Navi Mumbai pilot bounds.
  static String? validateCoordinates(LatLng coords) {
    final lat = coords.latitude;
    final lon = coords.longitude;
    if (!lat.isFinite || !lon.isFinite || lat < -90 || lat > 90 || lon < -180 || lon > 180) {
      return 'Invalid geographic coordinates.';
    }
    if (lat < PilotConstants.minLat ||
        lat > PilotConstants.maxLat ||
        lon < PilotConstants.minLon ||
        lon > PilotConstants.maxLon) {
      return 'Location must be within the Navi Mumbai pilot area.';
    }
    return null;
  }

  @override
  State<HazardReportSheet> createState() => _HazardReportSheetState();
}

class _HazardReportSheetState extends State<HazardReportSheet> {
  static const int _maxDescriptionLength = 500;

  final _descriptionController = TextEditingController();
  HazardType _selectedType = HazardType.waterlogging;
  HazardSeverity _selectedSeverity = HazardSeverity.medium;
  late LatLng _selectedLocation;
  bool _isLocating = false;
  bool _isSubmitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _selectedLocation = widget.initialLocation;
    final draft = widget.initialDraft;
    if (draft != null) {
      _selectedType = draft.hazardType;
      _selectedSeverity = draft.severity;
      _descriptionController.text = draft.description;
    }
  }

  @override
  void dispose() {
    _descriptionController.dispose();
    super.dispose();
  }

  Future<void> _useCurrentLocation() async {
    if (_isLocating || _isSubmitting) return;
    setState(() {
      _isLocating = true;
      _error = null;
    });
    try {
      final pos = await widget.locationService.getCurrentLocation();
      if (!mounted) return;
      setState(() {
        _selectedLocation = pos;
        _isLocating = false;
      });
    } on LocationException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _isLocating = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = 'Unable to get current location.';
        _isLocating = false;
      });
    }
  }

  Future<void> _submit() async {
    if (_isSubmitting) return;

    if (!widget.authService.isAuthenticated) {
      final signedIn = await AuthScreen.show(
        context,
        authService: widget.authService,
      );
      if (!mounted || signedIn != true || !widget.authService.isAuthenticated) {
        return;
      }
    }

    final coordError = HazardReportSheet.validateCoordinates(_selectedLocation);
    if (coordError != null) {
      setState(() => _error = coordError);
      return;
    }

    final desc = _descriptionController.text.trim();
    if (desc.length > _maxDescriptionLength) {
      setState(
        () => _error =
            'Description must be $_maxDescriptionLength characters or fewer.',
      );
      return;
    }

    setState(() {
      _isSubmitting = true;
      _error = null;
    });

    try {
      final created = await widget.hazardService.createHazard(
        HazardCreateRequest(
          hazardType: _selectedType,
          severity: _selectedSeverity,
          latitude: _selectedLocation.latitude,
          longitude: _selectedLocation.longitude,
          description: desc.isEmpty ? null : desc,
        ),
      );
      if (!mounted) return;
      Navigator.of(context).pop(created);
    } on HazardApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.message;
        _isSubmitting = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _error = 'Failed to submit hazard report.';
        _isSubmitting = false;
      });
    }
  }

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
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + bottomInset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Report Hazard',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: AppColors.textPrimary,
                  ),
                ),
                IconButton(
                  onPressed: _isSubmitting
                      ? null
                      : () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close, color: AppColors.textMuted),
                  tooltip: 'Close',
                ),
              ],
            ),
            const SizedBox(height: 12),
            const Text(
              'Hazard Type',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 6),
            DropdownButtonFormField<HazardType>(
              initialValue: _selectedType,
              decoration: InputDecoration(
                filled: true,
                fillColor: AppColors.surfaceElevated,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: AppColors.borderSubtle),
                ),
              ),
              items: HazardType.values
                  .map(
                    (type) => DropdownMenuItem(
                      value: type,
                      child: Text(type.displayName),
                    ),
                  )
                  .toList(),
              onChanged: _isSubmitting
                  ? null
                  : (value) {
                      if (value != null) setState(() => _selectedType = value);
                    },
            ),
            const SizedBox(height: 14),
            const Text(
              'Severity',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              children: HazardSeverity.values.map((sev) {
                final selected = _selectedSeverity == sev;
                final color = _severityColor(sev);
                return Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: ChoiceChip(
                      label: Text(sev.displayName),
                      selected: selected,
                      selectedColor: color.withAlpha(38),
                      labelStyle: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: selected ? color : AppColors.textSecondary,
                      ),
                      side: BorderSide(
                        color: selected ? color : AppColors.borderSubtle,
                      ),
                      onSelected: _isSubmitting
                          ? null
                          : (_) => setState(() => _selectedSeverity = sev),
                    ),
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 14),
            const Text(
              'Description (optional)',
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _descriptionController,
              enabled: !_isSubmitting,
              maxLines: 3,
              maxLength: _maxDescriptionLength,
              decoration: InputDecoration(
                hintText: 'Describe depth, lane blockage, or landmarks...',
                filled: true,
                fillColor: AppColors.surfaceElevated,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(12),
                  borderSide: const BorderSide(color: AppColors.borderSubtle),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.background,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Location: ${_selectedLocation.latitude.toStringAsFixed(4)}° N, ${_selectedLocation.longitude.toStringAsFixed(4)}° E',
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      OutlinedButton.icon(
                        onPressed: (_isLocating || _isSubmitting)
                            ? null
                            : _useCurrentLocation,
                        icon: _isLocating
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.my_location, size: 16),
                        label: const Text('Use GPS'),
                      ),
                      if (widget.onPickOnMap != null)
                        OutlinedButton.icon(
                          onPressed: _isSubmitting
                              ? null
                              : () {
                                  final draft = HazardReportDraft(
                                    hazardType: _selectedType,
                                    severity: _selectedSeverity,
                                    description: _descriptionController.text,
                                  );
                                  Navigator.of(context).pop();
                                  widget.onPickOnMap!(draft);
                                },
                          icon: const Icon(Icons.pin_drop_outlined, size: 16),
                          label: const Text('Pick on Map'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(
                _error!,
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.riskHigh,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: _isSubmitting ? null : _submit,
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.amber,
                foregroundColor: AppColors.textPrimary,
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              child: _isSubmitting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(
                      widget.authService.isAuthenticated
                          ? 'Submit Hazard Report'
                          : 'Sign In & Submit',
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
