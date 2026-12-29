import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/constants/app_colors.dart';
import '../../core/errors/app_exceptions.dart';
import '../../models/hazard.dart';
import '../../services/auth/auth_service.dart';
import '../../services/hazards/hazard_service.dart';
import '../auth/auth_screen.dart';

/// Modal bottom sheet displaying live community hazard details, voting,
/// owner status actions, and chronological status history.
class HazardDetailsSheet extends StatefulWidget {
  final CommunityHazardReport report;
  final HazardService hazardService;
  final AuthService authService;
  final VoidCallback? onReportUpdated;

  const HazardDetailsSheet({
    super.key,
    required this.report,
    required this.hazardService,
    required this.authService,
    this.onReportUpdated,
  });

  static Future<void> show(
    BuildContext context, {
    required CommunityHazardReport report,
    required HazardService hazardService,
    required AuthService authService,
    VoidCallback? onReportUpdated,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => HazardDetailsSheet(
        report: report,
        hazardService: hazardService,
        authService: authService,
        onReportUpdated: onReportUpdated,
      ),
    );
  }

  @override
  State<HazardDetailsSheet> createState() => _HazardDetailsSheetState();
}

class _HazardDetailsSheetState extends State<HazardDetailsSheet> {
  late CommunityHazardReport _report;
  HazardVoteResponse? _voteState;
  bool _isVoting = false;
  bool _isRefreshingVotes = false;
  bool _votingDisabled = false;
  bool _isUpdatingStatus = false;
  bool _showHistory = false;
  bool _isLoadingHistory = false;
  int _voteRefreshRequestId = 0;
  List<HazardStatusHistoryItem>? _history;
  String? _historyError;
  String? _voteRefreshError;
  String? _actionMessage;
  String? _actionError;

  @override
  void initState() {
    super.initState();
    _report = widget.report;
    _voteState = widget.hazardService.getVoteState(_report.id);
    widget.hazardService.voteStatesListenable.addListener(_onVoteStatesChanged);
    unawaited(_refreshVotes(initialLoad: true));
  }

  @override
  void didUpdateWidget(HazardDetailsSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.hazardService != widget.hazardService) {
      oldWidget.hazardService.voteStatesListenable.removeListener(
        _onVoteStatesChanged,
      );
      widget.hazardService.voteStatesListenable.addListener(
        _onVoteStatesChanged,
      );
    }
    if (oldWidget.report.id != widget.report.id ||
        oldWidget.report.status != widget.report.status ||
        oldWidget.hazardService != widget.hazardService) {
      final reportChanged =
          oldWidget.report.id != widget.report.id ||
          oldWidget.hazardService != widget.hazardService;
      _report = widget.report;
      _voteState = widget.hazardService.getVoteState(_report.id);
      if (reportChanged) {
        _voteRefreshError = null;
        _isRefreshingVotes = false;
        _voteRefreshRequestId++;
        unawaited(_refreshVotes(initialLoad: true));
      }
    }
  }

  @override
  void dispose() {
    widget.hazardService.voteStatesListenable.removeListener(
      _onVoteStatesChanged,
    );
    super.dispose();
  }

  bool _sameVoteState(HazardVoteResponse? a, HazardVoteResponse? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.reportId == b.reportId &&
        a.currentUserVote == b.currentUserVote &&
        a.confirmationCount == b.confirmationCount &&
        a.clearingCount == b.clearingCount &&
        a.status == b.status &&
        a.isOwner == b.isOwner;
  }

  void _onVoteStatesChanged() {
    if (!mounted) return;
    final latest = widget.hazardService.voteStatesListenable.value[_report.id];
    if (_sameVoteState(latest, _voteState)) return;
    setState(() {
      _voteState = latest;
      if (latest != null) {
        _report = _report.copyWith(status: latest.status);
      }
    });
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

  Color _statusColor(HazardStatus status) {
    switch (status) {
      case HazardStatus.active:
        return AppColors.riskModerate;
      case HazardStatus.resolved:
        return AppColors.riskNone;
      case HazardStatus.dismissed:
      case HazardStatus.expired:
        return AppColors.textMuted;
    }
  }

  String _formatTimestamp(DateTime dt) {
    final local = dt.toLocal();
    final month = local.month.toString().padLeft(2, '0');
    final day = local.day.toString().padLeft(2, '0');
    final hour = local.hour.toString().padLeft(2, '0');
    final minute = local.minute.toString().padLeft(2, '0');
    return '${local.year}-$month-$day $hour:$minute';
  }

  Future<bool> _ensureSignedIn() async {
    if (widget.authService.isAuthenticated) return true;
    final signedIn = await AuthScreen.show(
      context,
      authService: widget.authService,
    );
    return mounted && signedIn == true && widget.authService.isAuthenticated;
  }

  Future<void> _refreshVotes({bool initialLoad = false}) async {
    if (_isRefreshingVotes) return;
    final targetReportId = _report.id;
    final previousStatus = _report.status;
    final reqId = ++_voteRefreshRequestId;

    if (initialLoad) {
      _isRefreshingVotes = true;
      _voteRefreshError = null;
    } else {
      setState(() {
        _isRefreshingVotes = true;
        _voteRefreshError = null;
      });
    }

    try {
      final latest = await widget.hazardService.fetchHazardVotes(
        targetReportId,
      );
      if (!mounted ||
          _report.id != targetReportId ||
          reqId != _voteRefreshRequestId) {
        return;
      }
      setState(() {
        _voteState = latest;
        _report = _report.copyWith(status: latest.status);
        _isRefreshingVotes = false;
        _voteRefreshError = null;
      });
      if (latest.status != previousStatus) {
        widget.onReportUpdated?.call();
      }
    } on HazardApiException catch (e) {
      if (!mounted ||
          _report.id != targetReportId ||
          reqId != _voteRefreshRequestId) {
        return;
      }
      setState(() {
        _isRefreshingVotes = false;
        _voteRefreshError = e.message;
      });
    } catch (_) {
      if (!mounted ||
          _report.id != targetReportId ||
          reqId != _voteRefreshRequestId) {
        return;
      }
      setState(() {
        _isRefreshingVotes = false;
        _voteRefreshError = 'Unable to refresh vote counts.';
      });
    }
  }

  Future<void> _submitVote(HazardVoteType vote) async {
    if (_isVoting || _isUpdatingStatus) return;
    if (!await _ensureSignedIn()) return;

    setState(() {
      _isVoting = true;
      _actionError = null;
      _actionMessage = null;
      _voteRefreshError = null;
    });

    try {
      final previousStatus = _report.status;
      final result = await widget.hazardService.voteHazard(
        reportId: _report.id,
        vote: vote,
      );
      if (!mounted) return;
      setState(() {
        _voteState = result;
        _report = _report.copyWith(status: result.status);
        _isVoting = false;
        _actionMessage = vote == HazardVoteType.confirm
            ? 'Confirmed hazard is still present.'
            : 'Voted that hazard has cleared.';
      });
      if (result.status != previousStatus) {
        widget.onReportUpdated?.call();
      }
    } on HazardApiException catch (e) {
      if (!mounted) return;
      if (e.statusCode == 409) {
        setState(() {
          _votingDisabled = true;
          _isVoting = false;
          _actionError = e.message.isNotEmpty
              ? e.message
              : 'This report is no longer active and cannot accept votes.';
        });
        widget.onReportUpdated?.call();
        await _refreshStatusFromHistory();
        return;
      }
      setState(() {
        _actionError = e.message;
        _isVoting = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _actionError = 'Failed to submit vote.';
        _isVoting = false;
      });
    }
  }

  Future<void> _confirmAndUpdateStatus(HazardStatus target) async {
    if (_isUpdatingStatus || _isVoting) return;
    if (!await _ensureSignedIn()) return;
    if (!mounted) return;

    final label = target == HazardStatus.resolved ? 'Resolve' : 'Dismiss';
    final resultDialog = await showDialog<({bool confirmed, String reason})>(
      context: context,
      builder: (_) => _StatusConfirmDialog(
        label: label,
        statusDisplayName: target.displayName.toLowerCase(),
      ),
    );
    if (resultDialog == null || !resultDialog.confirmed || !mounted) return;
    final reason = resultDialog.reason;

    setState(() {
      _isUpdatingStatus = true;
      _actionError = null;
      _actionMessage = null;
    });

    try {
      final result = await widget.hazardService.updateHazardStatus(
        reportId: _report.id,
        status: target,
        reason: reason.isEmpty ? null : reason,
      );
      if (!mounted) return;
      setState(() {
        _report = _report.copyWith(status: result.status);
        _isUpdatingStatus = false;
        _actionMessage = 'Report marked as ${result.status.displayName}.';
      });
      widget.onReportUpdated?.call();
      if (_showHistory) {
        await _loadHistory();
      }
    } on HazardApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _actionError = e.message;
        _isUpdatingStatus = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _actionError = 'Failed to update report status.';
        _isUpdatingStatus = false;
      });
    }
  }

  Future<void> _refreshStatusFromHistory() async {
    try {
      final res = await widget.hazardService.fetchHazardHistory(_report.id);
      if (!mounted || res.history.isEmpty) return;
      final latestStatus = res.history.last.toStatus;
      setState(() {
        _report = _report.copyWith(status: latestStatus);
        if (_showHistory) {
          _history = res.history;
          _historyError = null;
        }
      });
    } catch (_) {
      // Safe fallback: voting remains disabled with the 409 explanation shown.
    }
  }

  Future<void> _toggleHistory() async {
    if (_showHistory) {
      setState(() => _showHistory = false);
      return;
    }
    setState(() => _showHistory = true);
    await _loadHistory();
  }

  Future<void> _loadHistory() async {
    setState(() {
      _isLoadingHistory = true;
      _historyError = null;
    });
    try {
      final res = await widget.hazardService.fetchHazardHistory(_report.id);
      if (!mounted) return;
      setState(() {
        _history = res.history;
        _isLoadingHistory = false;
      });
    } on HazardApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _historyError = e.message;
        _isLoadingHistory = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _historyError = 'Unable to load status history.';
        _isLoadingHistory = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final sevColor = _severityColor(_report.severity);
    final stColor = _statusColor(_report.status);
    final isActive = _report.status == HazardStatus.active;
    final canVote = isActive && !_votingDisabled;
    final isOwner =
        _voteState?.isOwner ?? widget.hazardService.isLikelyOwned(_report.id);
    final canManage = isActive && !_votingDisabled && isOwner;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Wrap(
                    spacing: 6,
                    children: [
                      _Badge(
                        label: '${_report.severity.displayName.toUpperCase()} SEVERITY',
                        color: sevColor,
                      ),
                      _Badge(
                        label: _report.status.displayName.toUpperCase(),
                        color: stColor,
                      ),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        key: const Key('refresh_votes_button'),
                        onPressed:
                            (_isRefreshingVotes ||
                                _isVoting ||
                                _isUpdatingStatus)
                            ? null
                            : () => _refreshVotes(),
                        icon: _isRefreshingVotes
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(
                                Icons.refresh,
                                color: AppColors.textMuted,
                              ),
                        tooltip: 'Refresh votes',
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(
                          Icons.close,
                          color: AppColors.textMuted,
                        ),
                        tooltip: 'Close',
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                _report.hazardType.displayName,
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: AppColors.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Reported ${_formatTimestamp(_report.createdAt)} • '
                '${_report.coordinates.latitude.toStringAsFixed(4)}° N, '
                '${_report.coordinates.longitude.toStringAsFixed(4)}° E',
                style: const TextStyle(
                  fontSize: 11,
                  color: AppColors.textSecondary,
                ),
              ),
              if (_report.description != null &&
                  _report.description!.isNotEmpty) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.background,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    _report.description!,
                    style: const TextStyle(
                      fontSize: 13,
                      color: AppColors.textPrimary,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: (_isVoting || _isUpdatingStatus || !canVote)
                          ? null
                          : () => _submitVote(HazardVoteType.confirm),
                      icon: const Icon(Icons.thumb_up_outlined, size: 16),
                      label: Text(
                        _voteState != null
                            ? 'Confirm (${_voteState!.confirmationCount})'
                            : 'Confirm',
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor:
                            _voteState?.currentUserVote ==
                                HazardVoteType.confirm
                            ? AppColors.riskModerate
                            : AppColors.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: (_isVoting || _isUpdatingStatus || !canVote)
                          ? null
                          : () => _submitVote(HazardVoteType.clear),
                      icon: const Icon(Icons.check_circle_outline, size: 16),
                      label: Text(
                        _voteState != null
                            ? 'Clear (${_voteState!.clearingCount})'
                            : 'Clear',
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor:
                            _voteState?.currentUserVote == HazardVoteType.clear
                            ? AppColors.riskNone
                            : AppColors.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              if (_isVoting || _isUpdatingStatus || _isRefreshingVotes) ...[
                const SizedBox(height: 8),
                const LinearProgressIndicator(minHeight: 2),
                if (_isRefreshingVotes && _voteState != null) ...[
                  const SizedBox(height: 4),
                  const Text(
                    'Updating vote counts...',
                    style: TextStyle(
                      fontSize: 11,
                      color: AppColors.textMuted,
                    ),
                  ),
                ],
              ],
              if (_voteRefreshError != null) ...[
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _voteRefreshError!,
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.riskHigh,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const Key('retry_refresh_votes_button'),
                      onPressed: _isRefreshingVotes
                          ? null
                          : () => _refreshVotes(),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: const Text(
                        'Retry',
                        style: TextStyle(fontSize: 11),
                      ),
                    ),
                  ],
                ),
              ],
              if (_actionMessage != null) ...[
                const SizedBox(height: 8),
                Text(
                  _actionMessage!,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.riskNone,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              if (_actionError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _actionError!,
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.riskHigh,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              if (canManage) ...[
                const SizedBox(height: 12),
                const Divider(),
                const SizedBox(height: 6),
                const Text(
                  'Owner Actions',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textSecondary,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        onPressed: (_isUpdatingStatus || _isVoting)
                            ? null
                            : () =>
                                  _confirmAndUpdateStatus(HazardStatus.resolved),
                        icon: const Icon(Icons.done_all, size: 16),
                        label: const Text('Resolve'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.riskNone,
                          foregroundColor: Colors.white,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: (_isUpdatingStatus || _isVoting)
                            ? null
                            : () => _confirmAndUpdateStatus(
                                HazardStatus.dismissed,
                              ),
                        icon: const Icon(Icons.cancel_outlined, size: 16),
                        label: const Text('Dismiss'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: 10),
              TextButton.icon(
                onPressed: _toggleHistory,
                icon: Icon(
                  _showHistory ? Icons.expand_less : Icons.history,
                  size: 16,
                ),
                label: Text(
                  _showHistory ? 'Hide Status History' : 'View Status History',
                ),
              ),
              if (_showHistory) _buildHistorySection(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHistorySection() {
    if (_isLoadingHistory) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }
    if (_historyError != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Text(
          _historyError!,
          style: const TextStyle(fontSize: 12, color: AppColors.riskHigh),
        ),
      );
    }
    final items = _history ?? const [];
    if (items.isEmpty) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: Text(
          'No status changes recorded yet.',
          style: TextStyle(fontSize: 12, color: AppColors.textMuted),
        ),
      );
    }
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: AppColors.background,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: items.map((entry) {
          final transition = entry.fromStatus != null
              ? '${entry.fromStatus!.displayName} to ${entry.toStatus.displayName}'
              : entry.toStatus.displayName;
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$transition • ${_formatTimestamp(entry.changedAt)}',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textPrimary,
                  ),
                ),
                if (entry.reason != null && entry.reason!.isNotEmpty)
                  Text(
                    entry.reason!,
                    style: const TextStyle(
                      fontSize: 11,
                      color: AppColors.textSecondary,
                    ),
                  ),
              ],
            ),
          );
        }).toList(),
      ),
    );
  }
}

class _StatusConfirmDialog extends StatefulWidget {
  final String label;
  final String statusDisplayName;

  const _StatusConfirmDialog({
    required this.label,
    required this.statusDisplayName,
  });

  @override
  State<_StatusConfirmDialog> createState() => _StatusConfirmDialogState();
}

class _StatusConfirmDialogState extends State<_StatusConfirmDialog> {
  final _reasonController = TextEditingController();

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('${widget.label} report?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'This will mark the report as ${widget.statusDisplayName}. '
            'Manual transitions cannot be undone.',
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _reasonController,
            maxLength: 300,
            maxLines: 2,
            decoration: const InputDecoration(
              labelText: 'Reason (optional)',
              hintText: 'Add brief context for this update',
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.of(context).pop((
            confirmed: true,
            reason: _reasonController.text.trim(),
          )),
          child: Text(widget.label),
        ),
      ],
    );
  }
}

class _Badge extends StatelessWidget {
  final String label;
  final Color color;

  const _Badge({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withAlpha(26),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w800,
          color: color,
        ),
      ),
    );
  }
}
