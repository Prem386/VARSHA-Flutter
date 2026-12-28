import 'dart:async';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthApiException;
import '../../core/config/app_config.dart';
import '../../core/constants/app_colors.dart';
import '../../core/errors/app_exceptions.dart';
import '../../services/auth/auth_service.dart';
import '../../services/weather/weather_service.dart';
import '../auth/auth_screen.dart';

class SettingsSheet extends StatefulWidget {
  final VoidCallback onConfigChanged;
  final AuthService? authService;
  final WeatherService? weatherService;

  const SettingsSheet({
    super.key,
    required this.onConfigChanged,
    this.authService,
    this.weatherService,
  });

  static void show(
    BuildContext context, {
    required VoidCallback onConfigChanged,
    AuthService? authService,
    WeatherService? weatherService,
  }) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SettingsSheet(
        onConfigChanged: onConfigChanged,
        authService: authService,
        weatherService: weatherService,
      ),
    );
  }

  @override
  State<SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<SettingsSheet> {
  late final TextEditingController _apiController;
  late final TextEditingController _osrmController;
  late final AuthService _authService;
  late final WeatherService _weatherService;
  StreamSubscription<AuthState>? _authSubscription;

  late BackendEnvironment _selectedEnvironment;
  bool _isCheckingHealth = false;
  String? _healthStatus;
  bool _isHealthOk = false;

  bool _isVerifyingSession = false;
  bool _isSigningOut = false;
  String? _verifyStatus;
  bool _isVerifyOk = false;

  @override
  void initState() {
    super.initState();
    _selectedEnvironment = AppConfig.backendEnvironment;
    _apiController = TextEditingController(text: AppConfig.apiBaseUrl);
    _osrmController = TextEditingController(text: AppConfig.osrmRouterUrl);
    _authService = widget.authService ?? AuthService.shared;
    _weatherService = widget.weatherService ?? WeatherService.shared;
    _authSubscription = _authService.authStateChanges.listen((_) {
      if (!mounted) return;
      setState(() {
        _verifyStatus = null;
        _isVerifyOk = false;
      });
    });
    _checkHealth();
  }

  @override
  void dispose() {
    _authSubscription?.cancel();
    _apiController.dispose();
    _osrmController.dispose();
    super.dispose();
  }

  Future<void> _openAuthScreen() async {
    await AuthScreen.show(context, authService: _authService);
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _verifyBackendSession() async {
    setState(() {
      _isVerifyingSession = true;
      _verifyStatus = null;
    });
    try {
      final user = await _authService.verifySessionWithBackend(
        customBaseUrl: _apiController.text,
      );
      if (!mounted) return;
      setState(() {
        _isVerifyingSession = false;
        _isVerifyOk = true;
        _verifyStatus =
            'Verified (/api/v1/auth/me): ${user.email ?? user.userId}';
      });
    } on AuthApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _isVerifyingSession = false;
        _isVerifyOk = false;
        _verifyStatus = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isVerifyingSession = false;
        _isVerifyOk = false;
        _verifyStatus = 'Unable to verify backend session.';
      });
    }
  }

  Future<void> _signOut() async {
    setState(() {
      _isSigningOut = true;
      _verifyStatus = null;
    });
    try {
      await _authService.signOut();
      if (!mounted) return;
      setState(() {
        _isSigningOut = false;
        _isVerifyOk = false;
      });
    } on AuthApiException catch (e) {
      if (!mounted) return;
      setState(() {
        _isSigningOut = false;
        _isVerifyOk = false;
        _verifyStatus = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isSigningOut = false;
        _isVerifyOk = false;
        _verifyStatus = 'Unable to sign out.';
      });
    }
  }

  Widget _buildAccountSection() {
    final isSignedIn = _authService.isAuthenticated;
    final email = _authService.currentUser?.email;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.background,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                isSignedIn ? Icons.verified_user_outlined : Icons.person_outline,
                size: 18,
                color: isSignedIn ? AppColors.riskNone : AppColors.textSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Account',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    Text(
                      isSignedIn ? (email ?? 'Signed in') : 'Not signed in',
                      style: const TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (_verifyStatus != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: (_isVerifyOk ? AppColors.riskNone : AppColors.riskHigh)
                    .withAlpha(26),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: (_isVerifyOk ? AppColors.riskNone : AppColors.riskHigh)
                      .withAlpha(77),
                ),
              ),
              child: Text(
                _verifyStatus!,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: _isVerifyOk ? AppColors.riskNone : AppColors.riskHigh,
                ),
              ),
            ),
          ],
          const SizedBox(height: 10),
          if (!isSignedIn)
            OutlinedButton(
              key: const Key('settings_open_auth_button'),
              onPressed: _openAuthScreen,
              child: const Text('Sign In / Create Account'),
            )
          else
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const Key('settings_verify_session_button'),
                    onPressed: _isVerifyingSession ? null : _verifyBackendSession,
                    child: _isVerifyingSession
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text(
                            'Verify Session',
                            style: TextStyle(fontSize: 12),
                          ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton(
                    key: const Key('settings_sign_out_button'),
                    onPressed: _isSigningOut ? null : _signOut,
                    child: _isSigningOut
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text(
                            'Sign Out',
                            style: TextStyle(fontSize: 12),
                          ),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Future<void> _selectEnvironment(BackendEnvironment env) async {
    await AppConfig.setBackendEnvironment(env);
    final updatedUrl = AppConfig.apiBaseUrl;
    if (!mounted) return;
    setState(() {
      _selectedEnvironment = env;
      _apiController.text = updatedUrl;
    });
    widget.onConfigChanged();
    await _checkHealth();
  }

  Future<void> _checkHealth() async {
    setState(() {
      _isCheckingHealth = true;
      _healthStatus = null;
    });

    final result = await _weatherService.checkBackendHealthDetailed(
      customBaseUrl: _apiController.text,
      isHosted: _selectedEnvironment == BackendEnvironment.hosted,
    );

    if (mounted) {
      setState(() {
        _isCheckingHealth = false;
        _isHealthOk = result.isOk;
        _healthStatus = result.message;
      });
    }
  }

  Future<void> _save() async {
    await AppConfig.setApiBaseUrl(_apiController.text);
    await AppConfig.setOsrmRouterUrl(_osrmController.text);
    widget.onConfigChanged();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Endpoint configuration saved.')),
      );
      Navigator.of(context).pop();
    }
  }

  Future<void> _reset() async {
    await AppConfig.resetToDefaults();
    setState(() {
      _selectedEnvironment = AppConfig.backendEnvironment;
      _apiController.text = AppConfig.apiBaseUrl;
      _osrmController.text = AppConfig.osrmRouterUrl;
    });
    _checkHealth();
    widget.onConfigChanged();
  }

  Widget _buildEnvironmentOption({
    required Key key,
    required BackendEnvironment environment,
    required String title,
    required String subtitle,
    required IconData icon,
  }) {
    final isSelected = _selectedEnvironment == environment;
    return Expanded(
      child: InkWell(
        key: key,
        onTap: () => _selectEnvironment(environment),
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          decoration: BoxDecoration(
            color: isSelected
                ? AppColors.amberLight.withAlpha(64)
                : AppColors.background,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: isSelected ? AppColors.amber : AppColors.borderSubtle,
              width: isSelected ? 1.5 : 1,
            ),
          ),
          child: Row(
            children: [
              Icon(
                icon,
                size: 18,
                color: isSelected ? AppColors.amberText : AppColors.textSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: isSelected
                            ? AppColors.textPrimary
                            : AppColors.textSecondary,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        color: isSelected
                            ? AppColors.amberText
                            : AppColors.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
              if (isSelected)
                const Icon(
                  Icons.check_circle,
                  size: 16,
                  color: AppColors.amber,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBackendEnvironmentSection() {
    final activeUrl = _apiController.text.trim();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Backend Environment',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: AppColors.textPrimary,
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            _buildEnvironmentOption(
              key: const Key('env_option_hosted'),
              environment: BackendEnvironment.hosted,
              title: 'Hosted Backend',
              subtitle: AppConfig.isHostedConfigured ? 'Render' : 'URL required',
              icon: Icons.cloud_outlined,
            ),
            const SizedBox(width: 8),
            _buildEnvironmentOption(
              key: const Key('env_option_local'),
              environment: BackendEnvironment.local,
              title: 'Local/System Backend',
              subtitle: 'Local Wi-Fi',
              icon: Icons.lan_outlined,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: AppColors.background,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.borderSubtle),
          ),
          child: Text(
            activeUrl.isNotEmpty
                ? 'Active URL: $activeUrl'
                : 'Active URL: Not configured (enter Render URL below)',
            key: const Key('active_backend_url_text'),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: activeUrl.isNotEmpty
                  ? AppColors.textSecondary
                  : AppColors.riskHigh,
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.only(
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
        top: 16,
        left: 20,
        right: 20,
      ),
      decoration: const BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // Handle
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: AppColors.textMuted.withAlpha(77),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),

            // Header
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'API & Network Settings',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      Text(
                        'Configure FastAPI backend and routing services',
                        style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),

            const SizedBox(height: 16),

            _buildAccountSection(),

            const SizedBox(height: 16),

            _buildBackendEnvironmentSection(),

            const SizedBox(height: 12),

            // Health Status Banner
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: _isHealthOk ? AppColors.riskNone.withAlpha(26) : AppColors.riskHigh.withAlpha(26),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: _isHealthOk ? AppColors.riskNone.withAlpha(77) : AppColors.riskHigh.withAlpha(77),
                ),
              ),
              child: Row(
                children: [
                  _isCheckingHealth
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          _isHealthOk ? Icons.check_circle_outline : Icons.error_outline,
                          size: 18,
                          color: _isHealthOk ? AppColors.riskNone : AppColors.riskHigh,
                        ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _healthStatus ?? 'Checking backend connectivity...',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: _isHealthOk ? AppColors.riskNone : AppColors.riskHigh,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: _isCheckingHealth ? null : _checkHealth,
                    icon: const Icon(Icons.refresh, size: 16),
                    tooltip: 'Recheck Health',
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                    padding: EdgeInsets.zero,
                  ),
                ],
              ),
            ),

            const SizedBox(height: 16),

            // Backend API Base URL
            const Text(
              'FastAPI Backend Base URL',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.textPrimary),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _apiController,
              decoration: const InputDecoration(
                hintText: 'e.g. http://192.168.31.31:8000 or https://your-service.onrender.com',
              ),
              style: const TextStyle(fontSize: 13),
              onChanged: (_) {
                setState(() {});
                _checkHealth();
              },
            ),

            const SizedBox(height: 8),

            // Network Quick Presets
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                ActionChip(
                  label: const Text('Android Emulator (10.0.2.2:8000)', style: TextStyle(fontSize: 11)),
                  onPressed: () {
                    setState(() => _apiController.text = 'http://10.0.2.2:8000');
                    _checkHealth();
                  },
                ),
                ActionChip(
                  label: const Text('Localhost (127.0.0.1:8000)', style: TextStyle(fontSize: 11)),
                  onPressed: () {
                    setState(() => _apiController.text = 'http://127.0.0.1:8000');
                    _checkHealth();
                  },
                ),
              ],
            ),

            const SizedBox(height: 16),

            // OSRM Router URL
            const Text(
              'OSRM Driving Router URL',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppColors.textPrimary),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _osrmController,
              decoration: const InputDecoration(
                hintText: 'e.g. https://router.project-osrm.org',
              ),
              style: const TextStyle(fontSize: 13),
            ),

            const SizedBox(height: 24),

            // Action Buttons
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: _reset,
                    child: const Text('Reset Defaults'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton(
                    onPressed: _save,
                    child: const Text('Save & Apply'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
