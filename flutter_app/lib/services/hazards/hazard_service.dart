import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../core/config/app_config.dart';
import '../../core/errors/app_exceptions.dart';
import '../../models/hazard.dart';
import '../auth/auth_service.dart';

/// Client for FastAPI `/api/v1/hazards` endpoints.
///
/// Reuses [AppConfig.apiBaseUrl] and [AuthService.authHeaders].
class HazardService {
  final http.Client _httpClient;
  final AuthService _authService;
  final Duration timeout;

  // ponytail: tracks reports created in this session because GET /api/v1/hazards
  // omits reporter_user_id; backend still enforces real ownership on PATCH /status.
  final Set<String> _ownedReportIds = <String>{};
  String? _trackedOwnerUserId;

  // ponytail: caches server-confirmed vote responses in memory per user+backend
  // because GET /api/v1/hazards omits vote counts and current_user_vote.
  final ValueNotifier<Map<String, HazardVoteResponse>> _voteStatesNotifier =
      ValueNotifier<Map<String, HazardVoteResponse>>(const {});
  final Map<String, int> _voteRequestSeq = <String, int>{};
  String? _trackedVoteUserId;
  String? _trackedVoteBaseUrl;

  ValueListenable<Map<String, HazardVoteResponse>> get voteStatesListenable =>
      _voteStatesNotifier;

  static final HazardService shared = HazardService();

  HazardService({
    http.Client? httpClient,
    AuthService? authService,
    this.timeout = const Duration(seconds: 10),
  }) : _httpClient = httpClient ?? http.Client(),
       _authService = authService ?? AuthService.shared;

  String _baseUrl(String? customBaseUrl) =>
      (customBaseUrl ?? AppConfig.apiBaseUrl).replaceAll(RegExp(r'/+$'), '');

  void _syncOwnerIdentity() {
    final currentUserId = _authService.currentUser?.id;
    if (currentUserId == null || !_authService.isAuthenticated) {
      _ownedReportIds.clear();
      _trackedOwnerUserId = null;
      return;
    }
    if (_trackedOwnerUserId != null && _trackedOwnerUserId != currentUserId) {
      _ownedReportIds.clear();
    }
    _trackedOwnerUserId = currentUserId;
  }

  bool isLikelyOwned(String reportId) {
    _syncOwnerIdentity();
    return _ownedReportIds.contains(reportId);
  }

  void _syncVoteScope(String baseUrl) {
    final currentUserId = _authService.isAuthenticated
        ? _authService.currentUser?.id
        : null;
    if (_trackedVoteUserId != currentUserId || _trackedVoteBaseUrl != baseUrl) {
      if (_voteStatesNotifier.value.isNotEmpty) {
        _voteStatesNotifier.value = const {};
      }
      _voteRequestSeq.clear();
      _trackedVoteUserId = currentUserId;
      _trackedVoteBaseUrl = baseUrl;
    }
  }

  HazardVoteResponse? getVoteState(String reportId, {String? customBaseUrl}) {
    _syncVoteScope(_baseUrl(customBaseUrl));
    return _voteStatesNotifier.value[reportId];
  }

  void clearVoteStates() {
    if (_voteStatesNotifier.value.isNotEmpty) {
      _voteStatesNotifier.value = const {};
    }
    _voteRequestSeq.clear();
  }

  Map<String, String> _jsonAuthHeaders() {
    return {
      ..._authService.authHeaders(),
      'Content-Type': 'application/json',
    };
  }

  /// Public nearby active hazard lookup (`GET /api/v1/hazards`).
  Future<List<CommunityHazardReport>> fetchNearbyHazards({
    required double latitude,
    required double longitude,
    double radiusMeters = 5000,
    int limit = 50,
    String? customBaseUrl,
  }) async {
    final uri = Uri.parse('${_baseUrl(customBaseUrl)}/api/v1/hazards').replace(
      queryParameters: {
        'lat': latitude.toString(),
        'lon': longitude.toString(),
        'radius_m': radiusMeters.toString(),
        'limit': limit.toString(),
        'status': 'active',
        'include_expired': 'false',
      },
    );

    final response = await _send(
      () => _httpClient.get(uri, headers: const {'Accept': 'application/json'}),
      'Unable to connect to hazard service.',
    );
    _throwIfNotOk(response, const {200}, 'Failed to load hazard reports.');

    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected object');
      }
      final raw = decoded['hazards'] as List<dynamic>? ?? const [];
      return raw
          .map(
            (item) =>
                CommunityHazardReport.fromJson(item as Map<String, dynamic>),
          )
          .toList();
    } catch (_) {
      throw const HazardApiException('Unexpected hazard list response format.');
    }
  }

  /// Creates an active community hazard report (`POST /api/v1/hazards`).
  Future<CommunityHazardReport> createHazard(
    HazardCreateRequest request, {
    String? customBaseUrl,
  }) async {
    _requireAuth();
    _syncOwnerIdentity();
    final submittingUserId = _authService.currentUser?.id;
    final uri = Uri.parse('${_baseUrl(customBaseUrl)}/api/v1/hazards');
    final response = await _send(
      () => _httpClient.post(
        uri,
        headers: _jsonAuthHeaders(),
        body: jsonEncode(request.toJson()),
      ),
      'Unable to submit hazard report.',
    );
    _throwIfNotOk(response, const {201}, 'Failed to submit hazard report.');

    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected object');
      }
      final report = CommunityHazardReport.fromJson(decoded);
      _syncOwnerIdentity();
      if (submittingUserId != null &&
          _authService.isAuthenticated &&
          _authService.currentUser?.id == submittingUserId) {
        _ownedReportIds.add(report.id);
      }
      return report;
    } catch (_) {
      throw const HazardApiException('Unexpected hazard response format.');
    }
  }

  /// Fetches aggregate vote counts and optional caller vote
  /// (`GET /api/v1/hazards/{id}/votes`).
  Future<HazardVoteResponse> fetchHazardVotes(
    String reportId, {
    String? customBaseUrl,
  }) async {
    final resolvedBaseUrl = _baseUrl(customBaseUrl);
    _syncVoteScope(resolvedBaseUrl);
    final requestingUserId = _authService.isAuthenticated
        ? _authService.currentUser?.id
        : null;
    final seq = (_voteRequestSeq[reportId] ?? 0) + 1;
    _voteRequestSeq[reportId] = seq;

    final uri = Uri.parse(
      '$resolvedBaseUrl/api/v1/hazards/$reportId/votes',
    );
    final response = await _send(
      () => _httpClient.get(uri, headers: _authService.authHeaders()),
      'Unable to refresh vote counts.',
    );
    _throwIfNotOk(response, const {200}, 'Failed to load vote counts.');

    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected object');
      }
      final result = HazardVoteResponse.fromJson(decoded);
      final currentBaseUrl = _baseUrl(customBaseUrl);
      _syncVoteScope(currentBaseUrl);
      final activeUserId = _authService.isAuthenticated
          ? _authService.currentUser?.id
          : null;
      if (currentBaseUrl == resolvedBaseUrl &&
          activeUserId == requestingUserId &&
          _voteRequestSeq[reportId] == seq) {
        _voteStatesNotifier.value = {
          ..._voteStatesNotifier.value,
          reportId: result,
        };
      }
      return result;
    } catch (_) {
      throw const HazardApiException('Unexpected vote summary response format.');
    }
  }

  /// Submits or updates the user's vote (`POST /api/v1/hazards/{id}/vote`).
  Future<HazardVoteResponse> voteHazard({
    required String reportId,
    required HazardVoteType vote,
    String? customBaseUrl,
  }) async {
    _requireAuth();
    final resolvedBaseUrl = _baseUrl(customBaseUrl);
    _syncVoteScope(resolvedBaseUrl);
    final submittingUserId = _authService.currentUser?.id;
    final seq = (_voteRequestSeq[reportId] ?? 0) + 1;
    _voteRequestSeq[reportId] = seq;

    final uri = Uri.parse(
      '$resolvedBaseUrl/api/v1/hazards/$reportId/vote',
    );
    final response = await _send(
      () => _httpClient.post(
        uri,
        headers: _jsonAuthHeaders(),
        body: jsonEncode({'vote': vote.name}),
      ),
      'Unable to submit vote.',
    );
    _throwIfNotOk(response, const {200}, 'Failed to submit vote.');

    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected object');
      }
      final result = HazardVoteResponse.fromJson(decoded);
      final currentBaseUrl = _baseUrl(customBaseUrl);
      _syncVoteScope(currentBaseUrl);
      final activeUserId = _authService.isAuthenticated
          ? _authService.currentUser?.id
          : null;
      if (currentBaseUrl == resolvedBaseUrl &&
          activeUserId == submittingUserId &&
          _voteRequestSeq[reportId] == seq) {
        final previous = _voteStatesNotifier.value[reportId];
        final merged = (result.isOwner == null && previous?.isOwner != null)
            ? HazardVoteResponse(
                reportId: result.reportId,
                currentUserVote: result.currentUserVote,
                confirmationCount: result.confirmationCount,
                clearingCount: result.clearingCount,
                status: result.status,
                isOwner: previous!.isOwner,
              )
            : result;
        _voteStatesNotifier.value = {
          ..._voteStatesNotifier.value,
          reportId: merged,
        };
        return merged;
      }
      return result;
    } catch (_) {
      throw const HazardApiException('Unexpected vote response format.');
    }
  }

  /// Updates an owned report's status (`PATCH /api/v1/hazards/{id}/status`).
  Future<HazardStatusUpdateResponse> updateHazardStatus({
    required String reportId,
    required HazardStatus status,
    String? reason,
    String? customBaseUrl,
  }) async {
    _requireAuth();
    final uri = Uri.parse(
      '${_baseUrl(customBaseUrl)}/api/v1/hazards/$reportId/status',
    );
    final cleanedReason = reason?.trim();
    final body = {
      'status': status.name,
      if (cleanedReason != null && cleanedReason.isNotEmpty)
        'reason': cleanedReason,
    };
    final response = await _send(
      () => _httpClient.patch(
        uri,
        headers: _jsonAuthHeaders(),
        body: jsonEncode(body),
      ),
      'Unable to update hazard status.',
    );
    _throwIfNotOk(response, const {200}, 'Failed to update hazard status.');

    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected object');
      }
      return HazardStatusUpdateResponse.fromJson(decoded);
    } catch (_) {
      throw const HazardApiException('Unexpected status response format.');
    }
  }

  /// Fetches chronological status history (`GET /api/v1/hazards/{id}/history`).
  Future<HazardStatusHistoryResponse> fetchHazardHistory(
    String reportId, {
    String? customBaseUrl,
  }) async {
    final uri = Uri.parse(
      '${_baseUrl(customBaseUrl)}/api/v1/hazards/$reportId/history',
    );
    final response = await _send(
      () => _httpClient.get(uri, headers: const {'Accept': 'application/json'}),
      'Unable to load hazard history.',
    );
    _throwIfNotOk(response, const {200}, 'Failed to load hazard history.');

    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected object');
      }
      return HazardStatusHistoryResponse.fromJson(decoded);
    } catch (_) {
      throw const HazardApiException('Unexpected history response format.');
    }
  }

  void _requireAuth() {
    if (!_authService.isAuthenticated) {
      throw const HazardApiException(
        'Please sign in to perform this action.',
        401,
      );
    }
  }

  Future<http.Response> _send(
    Future<http.Response> Function() request,
    String networkErrorMessage,
  ) async {
    try {
      return await request().timeout(timeout);
    } catch (_) {
      throw HazardApiException(networkErrorMessage, 0);
    }
  }

  void _throwIfNotOk(
    http.Response response,
    Set<int> okStatuses,
    String fallback,
  ) {
    if (okStatuses.contains(response.statusCode)) return;
    final detail = _extractErrorDetail(response.body);
    final message = detail.isNotEmpty ? detail : fallback;
    throw HazardApiException(_sanitize(message), response.statusCode);
  }

  String _extractErrorDetail(String body) {
    if (body.trim().isEmpty) return '';
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final detail = decoded['detail'];
        if (detail is String) return detail.trim();
        if (detail is List && detail.isNotEmpty) {
          final first = detail.first;
          if (first is Map<String, dynamic> && first['msg'] is String) {
            return (first['msg'] as String).trim();
          }
        }
      }
    } catch (_) {}
    return '';
  }

  String _sanitize(String message) {
    final token = _authService.accessToken;
    if (token != null && message.contains(token)) {
      return 'Request failed.';
    }
    return message;
  }
}
