import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../../core/constants/app_colors.dart';
import '../../core/constants/pilot_constants.dart';
import '../../core/errors/app_exceptions.dart';
import '../../models/alert.dart';
import '../../models/hazard.dart';
import '../../models/risk_assessment.dart';
import '../../models/route.dart';
import '../../models/scenario.dart';
import '../../models/weather.dart';
import '../../services/auth/auth_service.dart';
import '../../services/hazards/hazard_service.dart';
import '../../services/location/location_service.dart';
import '../../services/routing/hazard_proximity.dart';
import '../../services/routing/osrm_service.dart';
import '../../services/routing/route_community_hazards.dart';
import '../../services/routing/route_risk_scoring.dart';
import '../../services/weather/weather_service.dart';
import '../hazards/hazard_details_sheet.dart';
import '../hazards/hazard_report_sheet.dart';
import '../routing/polyline_hit_tester.dart';
import '../routing/route_planner_sheet.dart';
import '../settings/settings_sheet.dart';
import '../shell/about_sheet.dart';
import '../shell/persistent_disclaimer.dart';
import '../weather/weather_alerts_sheet.dart';
import 'community_hazard_markers_layer.dart';
import 'endpoint_markers_layer.dart';
import 'floating_search_panel.dart';
import 'hazard_context_card.dart';
import 'hazard_markers_layer.dart';
import 'map_interaction_state.dart';
import 'map_legend.dart';
import 'route_bubbles_bar.dart';
import 'route_callout_badges_layer.dart';
import 'route_polyline_layer.dart';

class MapScreen extends StatefulWidget {
  final WeatherService? weatherService;
  final OsrmService? osrmService;
  final AuthService? authService;
  final HazardService? hazardService;
  final LocationService? locationService;
  final bool showBottomDisclaimer;
  final bool autoFetch;
  final bool autoFetchHazards;
  final void Function(int initialTab)? onNavigateToWeather;
  final RainfallResponse? initialRainfall;
  final AlertListResponse? initialAlerts;
  final void Function(RainfallResponse rain, AlertListResponse alerts)?
  onDataRefreshed;

  const MapScreen({
    super.key,
    this.weatherService,
    this.osrmService,
    this.authService,
    this.hazardService,
    this.locationService,
    this.showBottomDisclaimer = true,
    this.autoFetch = true,
    this.autoFetchHazards = true,
    this.onNavigateToWeather,
    this.initialRainfall,
    this.initialAlerts,
    this.onDataRefreshed,
  });

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> {
  final MapController _mapController = MapController();
  final DraggableScrollableController _sheetController =
      DraggableScrollableController();

  late final OsrmService _osrmService;
  late final WeatherService _weatherService;
  late final AuthService _authService;
  late final HazardService _hazardService;
  late final LocationService _locationService;

  // Community Hazards State
  List<CommunityHazardReport> _communityHazards = [];
  bool _isLoadingHazards = false;
  bool _isPickingHazardLocation = false;
  HazardReportDraft? _hazardReportDraft;
  LatLng? _lastHazardFetchCenter;
  Timer? _hazardFetchDebounce;
  int _hazardFetchGeneration = 0;
  LatLng? _pendingHazardCenter;
  bool _pendingHazardUserInitiated = false;

  // Endpoint & Selection State
  SelectedLocation? _origin;
  SelectedLocation? _destination;
  RouteEndpointType _activeTarget = RouteEndpointType.origin;
  bool _isPickOnMapActive = false;
  bool _isSearchingDestination = false;
  HazardLocation? _inspectedHazard;

  MapInteractionState get interactionState {
    if (_isPickOnMapActive) return MapInteractionState.pickingOnMap;
    if (_inspectedHazard != null) return MapInteractionState.hazardInspection;
    if (_routeStatus == RouteStatus.loading) {
      return MapInteractionState.routesLoading;
    }
    if (_routes.isNotEmpty) {
      return _isPlannerExpanded
          ? MapInteractionState.expandedDetails
          : MapInteractionState.routesCalculated;
    }
    if (_origin != null && _destination != null) {
      return MapInteractionState.endpointsReady;
    }
    if (_destination != null && _origin == null) {
      return MapInteractionState.searchingOrigin;
    }
    if (_isSearchingDestination) {
      return MapInteractionState.searchingDestination;
    }
    return MapInteractionState.initial;
  }

  // Scenario State
  DemoScenarioId _selectedScenarioId = DemoScenarioId.baseline;

  // Routing State
  List<RoadRoute> _routes = [];
  String? _selectedRouteId;
  RouteStatus _routeStatus = RouteStatus.idle;
  String? _routeError;
  Map<String, RouteRiskAssessment> _riskAssessments = {};

  static const String _invalidRouteGeometryError =
      'Route geometry contains invalid coordinates; active reports could not be checked.';

  // Route-scoped Community Hazard Warning State (kept separate from map-pan hazards)
  Map<String, RouteCommunityExposure> _routeCommunityExposures = const {};
  List<RouteCommunityHazardWarning> _routeHazardWarnings = const [];
  RouteCommunityHazardStatus _routeHazardStatus =
      RouteCommunityHazardStatus.idle;
  String? _routeHazardError;
  bool _routeHazardsTruncated = false;
  bool _routeHazardsRadiusCapped = false;
  bool _routeHazardsLoaded = false;
  bool _routeHazardsStale = false;
  bool _userManuallySelectedRoute = false;
  String? _autoPreferredRouteId;
  int _routeHazardFetchGeneration = 0;

  // Status Strip Data
  String _rainSummary = '0.0 mm · Clear';
  int _alertCount = 0;
  RainfallResponse? _rainfallData;
  AlertListResponse? _alertsData;

  int get _effectiveAlertCount {
    if (_alertsData != null && _alertsData!.provider.status == 'unavailable') {
      return 0;
    }
    return _alertCount;
  }

  // Bottom Planner Expansion State
  bool _isPlannerExpanded = false;
  final double _collapsedFraction = 0.12;
  final double _expandedFraction = 0.65;

  @override
  void initState() {
    super.initState();
    _osrmService = widget.osrmService ?? OsrmService();
    _weatherService = widget.weatherService ?? WeatherService();
    _authService = widget.authService ?? AuthService.shared;
    _hazardService = widget.hazardService ?? HazardService.shared;
    _locationService = widget.locationService ?? LocationService();
    _sheetController.addListener(_onSheetSizeChanged);

    if (widget.initialRainfall != null || widget.initialAlerts != null) {
      if (widget.initialRainfall != null) {
        _rainfallData = widget.initialRainfall;
        _updateRainSummary(widget.initialRainfall!);
      }
      if (widget.initialAlerts != null) {
        _alertsData = widget.initialAlerts;
        _alertCount = widget.initialAlerts!.total;
      }
    } else if (widget.autoFetch) {
      _loadStatusData();
    }
    if (widget.autoFetchHazards) {
      _loadNearbyHazards(PilotConstants.naviMumbaiCenter, force: true);
    }
  }

  @override
  void didUpdateWidget(MapScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialRainfall != oldWidget.initialRainfall &&
        widget.initialRainfall != null) {
      _rainfallData = widget.initialRainfall;
      _updateRainSummary(widget.initialRainfall!);
    }
    if (widget.initialAlerts != oldWidget.initialAlerts &&
        widget.initialAlerts != null) {
      _alertsData = widget.initialAlerts;
      _alertCount = widget.initialAlerts!.total;
    }
  }

  void _updateRainSummary(RainfallResponse rain) {
    final mm = rain.current?.precipitationMm ?? 0.0;
    final desc = mm > 15
        ? 'Heavy rain'
        : mm > 5
        ? 'Moderate rain'
        : mm > 0.5
        ? 'Light rain'
        : 'Clear';
    _rainSummary = '${mm.toStringAsFixed(1)} mm (15m) · $desc';
  }

  @override
  void dispose() {
    _hazardFetchDebounce?.cancel();
    _sheetController.removeListener(_onSheetSizeChanged);
    _mapController.dispose();
    _sheetController.dispose();
    super.dispose();
  }

  Future<void> _loadNearbyHazards(
    LatLng center, {
    bool force = false,
    bool userInitiated = false,
  }) async {
    if (!force && !userInitiated && _lastHazardFetchCenter != null) {
      final movedMeters = const Distance().as(
        LengthUnit.Meter,
        _lastHazardFetchCenter!,
        center,
      );
      if (movedMeters < 1500) return;
    }

    if (_isLoadingHazards) {
      if (force || userInitiated) {
        _pendingHazardCenter = center;
        _pendingHazardUserInitiated =
            _pendingHazardUserInitiated || userInitiated;
      }
      return;
    }

    final generation = ++_hazardFetchGeneration;
    setState(() => _isLoadingHazards = true);
    try {
      final reports = await _hazardService.fetchNearbyHazards(
        latitude: center.latitude,
        longitude: center.longitude,
      );
      if (!mounted || generation != _hazardFetchGeneration) return;
      setState(() {
        _communityHazards = reports;
        _lastHazardFetchCenter = center;
      });
    } catch (err) {
      if (!mounted || generation != _hazardFetchGeneration) return;
      if (userInitiated) {
        final message = err is HazardApiException
            ? err.message
            : 'Unable to refresh hazard reports.';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(message)));
      }
    } finally {
      if (mounted && generation == _hazardFetchGeneration) {
        final nextCenter = _pendingHazardCenter;
        final nextUserInitiated = _pendingHazardUserInitiated;
        _pendingHazardCenter = null;
        _pendingHazardUserInitiated = false;
        setState(() => _isLoadingHazards = false);
        if (nextCenter != null) {
          unawaited(
            _loadNearbyHazards(
              nextCenter,
              force: true,
              userInitiated: nextUserInitiated,
            ),
          );
        }
      }
    }
  }

  void _resetRouteCommunityHazardsState() {
    _routeHazardFetchGeneration++;
    _routeCommunityExposures = const {};
    _routeHazardWarnings = const [];
    _routeHazardStatus = RouteCommunityHazardStatus.idle;
    _routeHazardError = null;
    _routeHazardsTruncated = false;
    _routeHazardsRadiusCapped = false;
    _routeHazardsLoaded = false;
    _routeHazardsStale = false;
    _userManuallySelectedRoute = false;
    _autoPreferredRouteId = null;
  }

  void _refreshHazardsAfterConfigChange() {
    _hazardFetchDebounce?.cancel();
    _hazardFetchGeneration++;
    _pendingHazardCenter = null;
    _pendingHazardUserInitiated = false;
    _hazardService.clearVoteStates();
    setState(() {
      _communityHazards = [];
      _lastHazardFetchCenter = null;
      _isLoadingHazards = false;
      _resetRouteCommunityHazardsState();
    });
    _loadNearbyHazards(_currentMapCenter(), force: true);
  }

  void _onMapPositionChanged(MapCamera camera, bool hasGesture) {
    if (!widget.autoFetchHazards || !hasGesture) return;
    _hazardFetchDebounce?.cancel();
    _hazardFetchDebounce = Timer(const Duration(milliseconds: 500), () {
      if (mounted) {
        _loadNearbyHazards(camera.center);
      }
    });
  }

  LatLng _currentMapCenter() {
    try {
      return _mapController.camera.center;
    } catch (_) {
      return PilotConstants.naviMumbaiCenter;
    }
  }

  Future<void> _openReportHazardSheet({LatLng? initialLocation}) async {
    final created = await HazardReportSheet.show(
      context,
      hazardService: _hazardService,
      authService: _authService,
      locationService: _locationService,
      initialLocation: initialLocation ?? _currentMapCenter(),
      initialDraft: _hazardReportDraft,
      onPickOnMap: (draft) {
        if (mounted) {
          setState(() {
            _hazardReportDraft = draft;
            _isPickOnMapActive = false;
            _isPickingHazardLocation = true;
          });
        }
      },
    );
    if (created != null && mounted) {
      _hazardReportDraft = null;
      await _loadNearbyHazards(created.coordinates, force: true);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Hazard report submitted.')),
      );
    } else if (!_isPickingHazardLocation) {
      _hazardReportDraft = null;
    }
  }

  void _openCommunityHazardDetails(CommunityHazardReport report) {
    HazardDetailsSheet.show(
      context,
      report: report,
      hazardService: _hazardService,
      authService: _authService,
      onReportUpdated: () {
        _loadNearbyHazards(
          _lastHazardFetchCenter ?? _currentMapCenter(),
          force: true,
        );
        if (_routes.isNotEmpty) {
          unawaited(_loadHazardsForRoutes(_routes, preserveExisting: true));
        }
      },
    );
  }

  bool _isAnimatingSheet = false;

  void _onSheetSizeChanged() {
    if (!mounted || !_sheetController.isAttached || _isAnimatingSheet) return;
    final isExpanded = _sheetController.size > (_collapsedFraction + 0.05);
    if (isExpanded != _isPlannerExpanded) {
      setState(() => _isPlannerExpanded = isExpanded);
    }
  }

  void _expandPlanner() {
    setState(() => _isPlannerExpanded = true);
    if (_sheetController.isAttached) {
      _isAnimatingSheet = true;
      _sheetController.animateTo(
        _expandedFraction,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      ).whenComplete(() {
        _isAnimatingSheet = false;
      });
    }
  }

  void _collapsePlanner() {
    if (_sheetController.isAttached) {
      _isAnimatingSheet = true;
      _sheetController.animateTo(
        _collapsedFraction,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOut,
      ).whenComplete(() {
        _isAnimatingSheet = false;
        if (mounted) {
          setState(() => _isPlannerExpanded = false);
        }
      });
    } else {
      setState(() => _isPlannerExpanded = false);
    }
  }

  bool get _isIdentical {
    if (_origin == null || _destination == null) return false;
    final o = _origin!.coordinates;
    final d = _destination!.coordinates;
    return (o.latitude - d.latitude).abs() < 0.0001 &&
        (o.longitude - d.longitude).abs() < 0.0001;
  }

  void _clearExistingRoute() {
    setState(() {
      _routes = [];
      _selectedRouteId = null;
      _routeStatus = RouteStatus.idle;
      _routeError = null;
      _riskAssessments = {};
      _resetRouteCommunityHazardsState();
    });
  }

  void _selectRoute(String routeId, {bool fromUser = true}) {
    if (fromUser) {
      _userManuallySelectedRoute = true;
      _autoPreferredRouteId = null;
    }
    if (routeId == _selectedRouteId) return;
    setState(() {
      _selectedRouteId = routeId;
      _recomputeRouteCommunityWarnings();
    });
  }

  void _recomputeRouteCommunityWarnings() {
    if (_routes.isEmpty) {
      _routeHazardWarnings = const [];
      return;
    }
    final activeRoute = _routes.firstWhere(
      (r) => r.id == _selectedRouteId,
      orElse: () => _routes.first,
    );
    if (!hasValidRouteCoordinates(activeRoute)) {
      _routeHazardWarnings = const [];
      _routeHazardsStale = false;
      _routeHazardStatus = RouteCommunityHazardStatus.error;
      _routeHazardError = _invalidRouteGeometryError;
      return;
    }
    if (_routeHazardStatus == RouteCommunityHazardStatus.error &&
        _routeHazardError == _invalidRouteGeometryError &&
        _routeHazardsLoaded) {
      _routeHazardStatus = RouteCommunityHazardStatus.loaded;
      _routeHazardError = null;
    }
    _routeHazardWarnings =
        _routeCommunityExposures[activeRoute.id]?.warnings ?? const [];
  }

  Future<void> _loadHazardsForRoutes(
    List<RoadRoute> routes, {
    bool preserveExisting = false,
  }) async {
    final bounds = computeRouteHazardQueryBounds(routes);
    final generation = ++_routeHazardFetchGeneration;
    if (bounds == null) {
      if (!mounted || generation != _routeHazardFetchGeneration) return;
      setState(() {
        _routeCommunityExposures = const {};
        _routeHazardWarnings = const [];
        _routeHazardStatus = RouteCommunityHazardStatus.error;
        _routeHazardError = _invalidRouteGeometryError;
        _routeHazardsTruncated = false;
        _routeHazardsRadiusCapped = false;
        _routeHazardsLoaded = false;
        _routeHazardsStale = false;
      });
      return;
    }

    setState(() {
      if (!preserveExisting) {
        _routeCommunityExposures = const {};
        _routeHazardWarnings = const [];
        _routeHazardsTruncated = false;
        _routeHazardsRadiusCapped = false;
        _routeHazardsLoaded = false;
        _routeHazardsStale = false;
      }
      _routeHazardStatus = RouteCommunityHazardStatus.loading;
      _routeHazardError = null;
    });

    try {
      final reports = await _hazardService.fetchNearbyHazards(
        latitude: bounds.center.latitude,
        longitude: bounds.center.longitude,
        radiusMeters: bounds.radiusMeters,
        limit: maxRouteHazardQueryLimit,
      );
      if (!mounted ||
          generation != _routeHazardFetchGeneration ||
          _routes.isEmpty) {
        return;
      }
      final exposures = evaluateAllRoutesCommunityExposure(_routes, reports);
      setState(() {
        _routeCommunityExposures = exposures;
        _routeHazardsTruncated = reports.length >= maxRouteHazardQueryLimit;
        _routeHazardsRadiusCapped = bounds.wasRadiusCapped;
        _routeHazardsLoaded = true;
        _routeHazardStatus = RouteCommunityHazardStatus.loaded;
        _routeHazardError = null;
        _routeHazardsStale = false;

        // Auto-prefer strictly lower-exposure evaluated route on initial fresh load only
        if (!preserveExisting &&
            !_userManuallySelectedRoute &&
            _routes.length > 1) {
          final ranked = rankRoutesByCommunityExposure(_routes, exposures);
          final best = ranked.first;
          final bestExposure = exposures[best.id];
          final currentExposure = exposures[_selectedRouteId];
          if (best.id != _selectedRouteId &&
              bestExposure != null &&
              bestExposure.isEvaluated &&
              currentExposure != null &&
              currentExposure.isEvaluated &&
              bestExposure.exposureScore < currentExposure.exposureScore) {
            _selectedRouteId = best.id;
            _autoPreferredRouteId = best.id;
          }
        }

        _recomputeRouteCommunityWarnings();
      });
    } catch (err) {
      if (!mounted ||
          generation != _routeHazardFetchGeneration ||
          _routes.isEmpty) {
        return;
      }
      final message = err is HazardApiException
          ? err.message
          : 'Unable to check active community reports for this route.';
      setState(() {
        _routeHazardStatus = RouteCommunityHazardStatus.error;
        _routeHazardError = message;
        if (preserveExisting && _routeHazardWarnings.isNotEmpty) {
          _routeHazardsStale = true;
        } else {
          _routeHazardWarnings = const [];
          _routeHazardsStale = false;
        }
      });
    }
  }

  void _updateRiskAssessments() {
    final activeScenario = getDemoScenario(_selectedScenarioId);
    setState(() {
      _riskAssessments = assessRoutesRisk(_routes, activeScenario.hazards);
    });
  }

  Future<void> _loadStatusData() async {
    try {
      final rain = await _safeFetchRainfall();
      final alerts = await _safeFetchAlerts();

      if (mounted) {
        setState(() {
          if (rain != null) {
            _rainfallData = rain;
            final mm = rain.current?.precipitationMm ?? 0.0;
            final desc = mm > 15
                ? 'Heavy rain'
                : mm > 5
                ? 'Moderate rain'
                : mm > 0.5
                ? 'Light rain'
                : 'Clear';
            _rainSummary = '${mm.toStringAsFixed(1)} mm (15m) · $desc';
          }
          if (alerts != null) {
            _alertsData = alerts;
            _alertCount = alerts.total;
          }
        });
        if (_rainfallData != null && _alertsData != null) {
          widget.onDataRefreshed?.call(_rainfallData!, _alertsData!);
        }
      }
    } finally {}
  }

  Future<RainfallResponse?> _safeFetchRainfall() async {
    try {
      return await _weatherService.fetchRainfallForecast();
    } catch (_) {
      return null;
    }
  }

  Future<AlertListResponse?> _safeFetchAlerts() async {
    try {
      return await _weatherService.fetchOfficialAlerts();
    } catch (_) {
      return null;
    }
  }

  void _handleMapTap(TapPosition tapPosition, LatLng latLng) {
    FocusManager.instance.primaryFocus?.unfocus();

    if (_isPickingHazardLocation) {
      setState(() => _isPickingHazardLocation = false);
      _openReportHazardSheet(initialLocation: latLng);
      return;
    }

    // 1. If hazard context card is displayed, tapping map dismisses it
    if (_inspectedHazard != null) {
      setState(() => _inspectedHazard = null);
      return;
    }

    // 2. If actively picking on map, assign point to active endpoint
    if (_isPickOnMapActive) {
      final formattedLat = double.parse(latLng.latitude.toStringAsFixed(6));
      final formattedLng = double.parse(latLng.longitude.toStringAsFixed(6));
      final loc = SelectedLocation(
        label:
            'Pinned location (${formattedLat.toStringAsFixed(4)}, ${formattedLng.toStringAsFixed(4)})',
        coordinates: LatLng(formattedLat, formattedLng),
        source: 'map',
      );

      _clearExistingRoute();

      setState(() {
        if (_activeTarget == RouteEndpointType.origin) {
          _origin = loc;
          if (_destination == null) {
            _activeTarget = RouteEndpointType.destination;
          }
        } else {
          _destination = loc;
          if (_origin == null) {
            _activeTarget = RouteEndpointType.origin;
          }
        }
        _isPickOnMapActive = false;
        _collapsePlanner();
      });
      return;
    }

    // 3. If routes are visible on map, hit-test for route selection (non-destructive)
    if (_routes.isNotEmpty) {
      final tapOffset = tapPosition.relative ?? tapPosition.global;
      final tappedRouteId = PolylineHitTester.findTappedRouteId(
        tapPoint: tapOffset,
        routes: _routes,
        selectedRouteId: _selectedRouteId,
        camera: _mapController.camera,
      );
      if (tappedRouteId != null && tappedRouteId != _selectedRouteId) {
        _selectRoute(tappedRouteId);
      }
      return; // Non-destructive tap: NEVER clear existing routes on accidental map taps!
    }

    // 4. If destination search overlay is open, tapping map dismisses search mode
    if (_isSearchingDestination) {
      setState(() => _isSearchingDestination = false);
    }

    // Random map taps do NOT set origin or destination.
    // Endpoints can only be selected via search or explicitly choosing "Pick on Map".
  }

  void _handleSelectTarget(RouteEndpointType target) {
    setState(() {
      _activeTarget = target;
      _isPickOnMapActive = true;
      _isPickingHazardLocation = false;
      _isSearchingDestination = false;
    });
    _collapsePlanner();
  }

  void _handleCancelPickOnMap() {
    setState(() => _isPickOnMapActive = false);
    _collapsePlanner();
  }

  void _handleSwap() {
    _clearExistingRoute();
    setState(() {
      final prevO = _origin;
      _origin = _destination;
      _destination = prevO;
    });
  }

  void _handleClear(RouteEndpointType target) {
    _clearExistingRoute();
    setState(() {
      if (target == RouteEndpointType.origin) {
        _origin = null;
        _activeTarget = RouteEndpointType.origin;
      } else {
        _destination = null;
        _activeTarget = RouteEndpointType.destination;
        _isSearchingDestination = false;
      }
    });
  }

  Future<void> _handlePlanRoute() async {
    if (_origin == null || _destination == null || _isIdentical) return;

    setState(() {
      _routeStatus = RouteStatus.loading;
      _routeError = null;
    });

    try {
      final results = await _osrmService.fetchRoadRoutes(
        _origin!.coordinates,
        _destination!.coordinates,
      );

      if (mounted) {
        setState(() {
          _routes = results;
          _selectedRouteId = results.first.id;
          _routeStatus = RouteStatus.success;
          _userManuallySelectedRoute = false;
          _autoPreferredRouteId = null;
        });
        _updateRiskAssessments();

        // Fit map bounds to encompass the new route coordinates
        if (hasValidRouteCoordinates(results.first)) {
          final bounds = LatLngBounds.fromPoints(results.first.coordinates);
          _mapController.fitCamera(
            CameraFit.bounds(
              bounds: bounds,
              padding: const EdgeInsets.only(
                top: 130,
                bottom: 110,
                left: 40,
                right: 40,
              ),
            ),
          );
        }

        // Collapse to show compact route summary card over map
        _collapsePlanner();

        // Fetch active community reports covering planned routes (non-blocking)
        unawaited(_loadHazardsForRoutes(results));
      }
    } catch (err) {
      if (mounted) {
        setState(() {
          _routes = [];
          _selectedRouteId = null;
          _routeStatus = RouteStatus.error;
          _routeError = err.toString();
          _resetRouteCommunityHazardsState();
        });
      }
    }
  }

  void _showWeatherSheet() {
    WeatherAlertsSheet.show(
      context,
      weatherService: _weatherService,
      initialRainfall: _rainfallData,
      initialAlerts: _alertsData,
      onDataRefreshed: (rain, alerts) {
        setState(() {
          _rainfallData = rain;
          _alertsData = alerts;
          _updateRainSummary(rain);
          _alertCount = alerts.total;
        });
        widget.onDataRefreshed?.call(rain, alerts);
      },
    );
  }

  HazardSeverity _highestWarningSeverity() {
    if (_routeHazardWarnings.any(
      (w) => w.report.severity == HazardSeverity.high,
    )) {
      return HazardSeverity.high;
    }
    if (_routeHazardWarnings.any(
      (w) => w.report.severity == HazardSeverity.medium,
    )) {
      return HazardSeverity.medium;
    }
    return HazardSeverity.low;
  }

  Color _warningBannerColor(HazardSeverity severity) {
    switch (severity) {
      case HazardSeverity.high:
        return AppColors.riskHigh;
      case HazardSeverity.medium:
        return AppColors.riskModerate;
      case HazardSeverity.low:
        return AppColors.riskLow;
    }
  }

  Widget _buildRouteCommunityHazardBanner() {
    if (_routeHazardWarnings.isEmpty ||
        _routeHazardStatus == RouteCommunityHazardStatus.idle) {
      return const SizedBox.shrink();
    }

    final highest = _highestWarningSeverity();
    final color = _routeHazardsStale
        ? AppColors.amberText
        : _warningBannerColor(highest);
    final isSingle = _routeHazardWarnings.length == 1;
    final first = _routeHazardWarnings.first;
    final thresholdText = formatDistance(defaultProximityThresholdMeters);
    final staleTag = _routeHazardsStale ? ' (stale)' : '';
    final primaryText = isSingle
        ? '${first.report.hazardType.displayName} (${first.report.severity.displayName})$staleTag'
        : '${_routeHazardWarnings.length} active reports within $thresholdText$staleTag';
    final secondaryText = isSingle
        ? '~${formatDistance(first.distanceMeters)} from route'
        : 'Highest severity: ${highest.displayName}';

    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () {
            if (isSingle) {
              _openCommunityHazardDetails(first.report);
            } else {
              _expandPlanner();
            }
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: color),
              boxShadow: const [
                BoxShadow(
                  color: AppColors.shadowDark,
                  blurRadius: 6,
                  offset: Offset(0, 2),
                ),
              ],
            ),
            child: Row(
              children: [
                Icon(Icons.warning_amber_rounded, size: 16, color: color),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        primaryText,
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: AppColors.textPrimary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        secondaryText,
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textSecondary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  isSingle ? 'Details' : 'View',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: color,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPickOnMapBanner() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        boxShadow: const [
          BoxShadow(
            color: AppColors.shadowDark,
            blurRadius: 8,
            offset: Offset(0, 2),
          ),
        ],
        border: Border.all(color: AppColors.amber),
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: const BoxDecoration(
              color: AppColors.amber,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Tap map to set ${_activeTarget == RouteEndpointType.origin ? "Origin (A)" : "Destination (B)"}',
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: AppColors.textPrimary,
              ),
            ),
          ),
          TextButton(
            onPressed: _handleCancelPickOnMap,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text(
              'Cancel',
              style: TextStyle(fontSize: 12, color: AppColors.textMuted),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeScenario = getDemoScenario(_selectedScenarioId);
    final currentHazards = activeScenario.hazards;
    final topInset = MediaQuery.of(context).padding.top;
    final renderableRoutes = _routes.where(hasValidRouteCoordinates).toList();

    return Scaffold(
      extendBodyBehindAppBar: true,
      body: Stack(
        children: [
          // 1. Base Map Layer (fills full physical display)
          FlutterMap(
            mapController: _mapController,
            options: MapOptions(
              initialCenter: PilotConstants.naviMumbaiCenter,
              initialZoom: PilotConstants.defaultZoom,
              minZoom: 9.0,
              maxZoom: 18.0,
              onTap: _handleMapTap,
              onPositionChanged: _onMapPositionChanged,
            ),
            children: [
              TileLayer(
                urlTemplate: PilotConstants.osmTileUrl,
                userAgentPackageName: PilotConstants.osmUserAgent,
              ),

              // Route Polylines
              RoutePolylineLayer(
                routes: renderableRoutes,
                selectedRouteId: _selectedRouteId,
              ),

              // Route Duration Callout Badges (on-map pills)
              if (renderableRoutes.length > 1)
                RouteCalloutBadgesLayer(
                  routes: renderableRoutes,
                  selectedRouteId: _selectedRouteId,
                  onSelectRoute: _selectRoute,
                  riskAssessments: _riskAssessments,
                ),

              // Simulated Hazards
              HazardMarkersLayer(
                hazards: currentHazards,
                onSelectHazard: (h) => setState(() => _inspectedHazard = h),
              ),

              // Live Community Hazards
              if (_communityHazards.isNotEmpty)
                CommunityHazardMarkersLayer(
                  hazards: _communityHazards,
                  onSelectHazard: _openCommunityHazardDetails,
                ),

              // Origin & Destination Pins
              EndpointMarkersLayer(origin: _origin, destination: _destination),
            ],
          ),

          // 2. Coordinated Top Interface (Search, Bubbles, and Map-Picking)
          Positioned(
            top: topInset > 0 ? topInset + 6.0 : 10.0,
            left: 12,
            right: 12,
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 540),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    FloatingSearchPanel(
                      origin: _origin,
                      destination: _destination,
                      activeTarget: _activeTarget,
                      isPickOnMapActive: _isPickOnMapActive,
                      isIdentical: _isIdentical,
                      isSearchingDestination: _isSearchingDestination,
                      routes: _routes,
                      rainSummary: _rainSummary,
                      alertCount: _effectiveAlertCount,
                      onOpenWeather: () {
                        if (widget.onNavigateToWeather != null) {
                          widget.onNavigateToWeather!(0);
                        } else {
                          _showWeatherSheet();
                        }
                      },
                      onOpenAlerts: () {
                        if (widget.onNavigateToWeather != null) {
                          widget.onNavigateToWeather!(1);
                        } else {
                          _showWeatherSheet();
                        }
                      },
                      onOpenSettings: () {
                        SettingsSheet.show(
                          context,
                          authService: widget.authService,
                          weatherService: _weatherService,
                          onConfigChanged: () {
                            _loadStatusData();
                            if (_origin != null && _destination != null) {
                              _handlePlanRoute();
                            }
                            _refreshHazardsAfterConfigChange();
                          },
                        );
                      },
                      onStartSearchDestination: () {
                        setState(() {
                          _isSearchingDestination = true;
                          _activeTarget = RouteEndpointType.destination;
                        });
                      },
                      onCancelSearch: () {
                        setState(() {
                          _isSearchingDestination = false;
                        });
                      },
                      onSelectTarget: _handleSelectTarget,
                      onSelectOrigin: (loc) {
                        _clearExistingRoute();
                        setState(() {
                          _origin = loc;
                        });
                      },
                      onSelectDestination: (loc) {
                        _clearExistingRoute();
                        setState(() {
                          _destination = loc;
                          _isSearchingDestination = false;
                          if (_origin == null) {
                            _activeTarget = RouteEndpointType.origin;
                          }
                        });
                      },
                      onSwap: _handleSwap,
                      onClear: _handleClear,
                      onPlanRoute: _handlePlanRoute,
                      onClearRoute: _clearExistingRoute,
                    ),

                    // Coordinated Route Bubbles (only when routes exist!)
                    if (_routes.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      RouteBubblesBar(
                        routes: _routes,
                        selectedRouteId: _selectedRouteId,
                        onSelectRoute: _selectRoute,
                        riskAssessments: _riskAssessments,
                        communityExposures: _routeCommunityExposures,
                      ),
                      _buildRouteCommunityHazardBanner(),
                    ],

                    // Coordinated Map-picking banner
                    if (_isPickOnMapActive) ...[
                      const SizedBox(height: 6),
                      _buildPickOnMapBanner(),
                    ],

                    if (_isPickingHazardLocation) ...[
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.surface,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: AppColors.amber),
                        ),
                        child: Row(
                          children: [
                            const Expanded(
                              child: Text(
                                'Tap map to choose hazard location',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: AppColors.textPrimary,
                                ),
                              ),
                            ),
                            TextButton(
                              onPressed: () => setState(
                                () => _isPickingHazardLocation = false,
                              ),
                              child: const Text('Cancel'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),

          // 3. Floating Map Legend (Bottom-Right, non-colliding)
          Positioned(
            right: 12,
            bottom: _routes.isNotEmpty ? 100 : 16,
            child: MapLegend(hasAlternativeRoutes: _routes.length > 1),
          ),

          // 3b. Community Hazard Actions (Bottom-Left)
          if (_routes.isEmpty &&
              !_isPickOnMapActive &&
              !_isPickingHazardLocation &&
              _inspectedHazard == null)
            Positioned(
              left: 12,
              bottom: 16,
              child: Row(
                children: [
                  FloatingActionButton.small(
                    heroTag: 'report_hazard_fab',
                    tooltip: 'Report hazard',
                    backgroundColor: AppColors.amber,
                    foregroundColor: AppColors.textPrimary,
                    onPressed: _openReportHazardSheet,
                    child: const Icon(Icons.add_alert_outlined),
                  ),
                  const SizedBox(width: 8),
                  FloatingActionButton.small(
                    heroTag: 'refresh_hazards_fab',
                    tooltip: 'Refresh hazards',
                    backgroundColor: AppColors.surface,
                    foregroundColor: AppColors.textPrimary,
                    onPressed: _isLoadingHazards
                        ? null
                        : () => _loadNearbyHazards(
                              _currentMapCenter(),
                              force: true,
                              userInitiated: true,
                            ),
                    child: _isLoadingHazards
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh),
                  ),
                ],
              ),
            ),

          // 4. Contextual Hazard Details Card (Non-destructive overlay)
          if (_inspectedHazard != null)
            Positioned(
              bottom: _routes.isNotEmpty ? 100 : 20,
              left: 12,
              right: 12,
              child: Align(
                alignment: Alignment.bottomCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 540),
                  child: HazardContextCard(
                    hazard: _inspectedHazard!,
                    onClose: () => setState(() => _inspectedHazard = null),
                  ),
                ),
              ),
            ),

          // 5. Draggable Route Information Bottom Sheet (ONLY when routes exist!)
          if (_routes.isNotEmpty)
            DraggableScrollableSheet(
              controller: _sheetController,
              initialChildSize: _collapsedFraction,
              minChildSize: _collapsedFraction,
              maxChildSize: 0.85,
              snap: true,
              snapSizes: const [0.12, 0.40, 0.65, 0.85],
              builder: (context, scrollController) {
                return Container(
                  decoration: const BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
                    boxShadow: [
                      BoxShadow(
                        color: AppColors.shadowDark,
                        blurRadius: 16,
                        offset: Offset(0, -4),
                      ),
                    ],
                  ),
                  child: Column(
                    children: [
                      // Sheet Handle Area
                      Center(
                        child: Container(
                          width: 44,
                          height: 5,
                          margin: const EdgeInsets.only(top: 10, bottom: 6),
                          decoration: BoxDecoration(
                            color: AppColors.textMuted.withAlpha(80),
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                      ),

                      // Scrollable Route Summary / Details
                      Expanded(
                        child: Material(
                          color: Colors.transparent,
                          child: RoutePlannerSheet(
                            scrollController: scrollController,
                            isExpanded: _isPlannerExpanded,
                            onToggleExpand: () {
                              if (_isPlannerExpanded) {
                                _collapsePlanner();
                              } else {
                                _expandPlanner();
                              }
                            },
                            origin: _origin,
                            destination: _destination,
                            isIdentical: _isIdentical,
                            routes: _routes,
                            selectedRouteId: _selectedRouteId,
                            onSelectRoute: _selectRoute,
                            routeStatus: _routeStatus,
                            routeError: _routeError,
                            onPlanRoute: _handlePlanRoute,
                            onClearRoute: _clearExistingRoute,
                            riskAssessments: _riskAssessments,
                            communityExposures: _routeCommunityExposures,
                            autoPreferredRouteId: _autoPreferredRouteId,
                            communityHazardWarnings: _routeHazardWarnings,
                            communityHazardStatus: _routeHazardStatus,
                            communityHazardsTruncated: _routeHazardsTruncated,
                            communityHazardsRadiusCapped:
                                _routeHazardsRadiusCapped,
                            communityHazardsStale: _routeHazardsStale,
                            communityHazardError: _routeHazardError,
                            onSelectCommunityHazard:
                                _openCommunityHazardDetails,
                            onRetryCommunityHazards: () => unawaited(
                              _loadHazardsForRoutes(
                                _routes,
                                preserveExisting: _routeHazardWarnings.isNotEmpty,
                              ),
                            ),
                            selectedScenarioId: _selectedScenarioId,
                            onSelectScenario: (scenarioId) {
                              setState(() => _selectedScenarioId = scenarioId);
                              _updateRiskAssessments();
                            },
                            onSelectOrigin: (loc) {
                              _clearExistingRoute();
                              setState(() => _origin = loc);
                            },
                            onSelectDestination: (loc) {
                              _clearExistingRoute();
                              setState(() => _destination = loc);
                            },
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
        ],
      ),
      bottomNavigationBar: widget.showBottomDisclaimer
          ? PersistentDisclaimer(onLearnMore: () => AboutSheet.show(context))
          : null,
    );
  }
}
