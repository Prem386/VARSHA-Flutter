import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Selectable FastAPI backend environments.
enum BackendEnvironment {
  hosted,
  local,
}

/// Central configuration for API and routing endpoints.
///
/// Supports:
/// 1. One-tap switching between Hosted (Render) and Local/System backend
/// 2. Compile-time environment flags (--dart-define=API_BASE_URL=..., --dart-define=HOSTED_API_BASE_URL=...)
/// 3. Platform-aware auto-discovery (10.0.2.2 for Android emulator, 127.0.0.1 for desktop/iOS)
/// 4. Persistent runtime override via SharedPreferences (accessible in Settings)
class AppConfig {
  static const String _prefKeyApiBaseUrl = 'varsha_custom_api_base_url';
  static const String _prefKeyOsrmUrl = 'varsha_custom_osrm_url';
  static const String _prefKeyBackendEnv = 'varsha_backend_env';
  static const String _prefKeyHostedApiBaseUrl = 'varsha_hosted_api_base_url';
  static const String _prefKeyLocalApiBaseUrl = 'varsha_local_api_base_url';

  /// Default Local/System backend URL for physical Android device testing.
  static const String defaultLocalBackendUrl = 'http://192.168.31.31:8000';

  // Default values from environment or platform detection.
  // No hosted URL is hardcoded; supply via --dart-define=HOSTED_API_BASE_URL=... or Settings.
  static const String _envApiBaseUrl = String.fromEnvironment('API_BASE_URL');
  static const String _envHostedApiBaseUrl = String.fromEnvironment('HOSTED_API_BASE_URL');
  static const String _envOsrmUrl = String.fromEnvironment(
    'OSRM_ROUTER_URL',
    defaultValue: 'https://router.project-osrm.org',
  );

  static late SharedPreferences _prefs;
  static bool _initialized = false;

  static String _normalizeUrl(String url) =>
      url.trim().replaceAll(RegExp(r'/+$'), '');

  /// Initialize persistent configuration.
  static Future<void> initialize() async {
    if (_initialized) return;
    _prefs = await SharedPreferences.getInstance();
    _initialized = true;
  }

  /// Clears initialization flag so tests can simulate app restart.
  @visibleForTesting
  static void resetInitializationForTesting() {
    _initialized = false;
  }

  /// Currently selected backend environment (persisted in SharedPreferences).
  static BackendEnvironment get backendEnvironment {
    if (_initialized) {
      final raw = _prefs.getString(_prefKeyBackendEnv);
      if (raw == BackendEnvironment.hosted.name) {
        return BackendEnvironment.hosted;
      }
      if (raw == BackendEnvironment.local.name) {
        return BackendEnvironment.local;
      }
    }
    return BackendEnvironment.local;
  }

  /// Whether a hosted (production/Render) backend URL is configured.
  static bool get isHostedConfigured => hostedApiBaseUrl.isNotEmpty;

  /// Configured hosted (Render) backend URL. Empty if not yet provided.
  static String get hostedApiBaseUrl {
    if (_initialized) {
      final saved = _prefs.getString(_prefKeyHostedApiBaseUrl);
      if (saved != null && saved.trim().isNotEmpty) {
        return _normalizeUrl(saved);
      }
    }
    if (_envHostedApiBaseUrl.trim().isNotEmpty) {
      return _normalizeUrl(_envHostedApiBaseUrl);
    }
    return '';
  }

  /// Configured local/system backend URL (defaults to Wi-Fi IPv4 for physical devices).
  static String get localApiBaseUrl {
    if (_initialized) {
      final saved = _prefs.getString(_prefKeyLocalApiBaseUrl);
      if (saved != null && saved.trim().isNotEmpty) {
        return _normalizeUrl(saved);
      }
    }
    return defaultLocalBackendUrl;
  }

  /// Default API URL based on platform.
  static String get defaultPlatformBaseUrl {
    if (_envApiBaseUrl.isNotEmpty) {
      return _envApiBaseUrl;
    }
    if (kIsWeb) {
      return 'http://localhost:8000';
    }
    try {
      if (Platform.isAndroid) {
        // Android Emulator accesses host loopback via 10.0.2.2
        return 'http://10.0.2.2:8000';
      }
    } catch (_) {
      // Fallback
    }
    return 'http://127.0.0.1:8000';
  }

  /// Current active FastAPI backend base URL.
  static String get apiBaseUrl {
    if (_initialized) {
      final custom = _prefs.getString(_prefKeyApiBaseUrl);
      if (custom != null && custom.trim().isNotEmpty) {
        return _normalizeUrl(custom);
      }
      final savedEnv = _prefs.getString(_prefKeyBackendEnv);
      if (savedEnv == BackendEnvironment.hosted.name) {
        return hostedApiBaseUrl;
      }
      if (savedEnv == BackendEnvironment.local.name) {
        return localApiBaseUrl;
      }
    }
    return _normalizeUrl(defaultPlatformBaseUrl);
  }

  /// Switches the active backend environment and immediately updates apiBaseUrl.
  static Future<void> setBackendEnvironment(BackendEnvironment env) async {
    if (!_initialized) return;
    await _prefs.setString(_prefKeyBackendEnv, env.name);
    final target = env == BackendEnvironment.hosted ? hostedApiBaseUrl : localApiBaseUrl;
    if (target.isEmpty) {
      await _prefs.remove(_prefKeyApiBaseUrl);
    } else {
      await _prefs.setString(_prefKeyApiBaseUrl, _normalizeUrl(target));
    }
  }

  /// Updates the saved hosted (Render) backend URL.
  static Future<void> setHostedApiBaseUrl(String? url) async {
    if (!_initialized) return;
    if (url == null || url.trim().isEmpty) {
      await _prefs.remove(_prefKeyHostedApiBaseUrl);
    } else {
      await _prefs.setString(_prefKeyHostedApiBaseUrl, _normalizeUrl(url));
    }
  }

  /// Updates the saved local/system backend URL.
  static Future<void> setLocalApiBaseUrl(String? url) async {
    if (!_initialized) return;
    if (url == null || url.trim().isEmpty) {
      await _prefs.remove(_prefKeyLocalApiBaseUrl);
    } else {
      await _prefs.setString(_prefKeyLocalApiBaseUrl, _normalizeUrl(url));
    }
  }

  /// Updates the active backend base URL in SharedPreferences.
  /// Also remembers the URL for the currently selected environment slot.
  static Future<void> setApiBaseUrl(String? url) async {
    if (!_initialized) return;
    if (url == null || url.trim().isEmpty) {
      await _prefs.remove(_prefKeyApiBaseUrl);
      return;
    }
    final normalized = _normalizeUrl(url);
    await _prefs.setString(_prefKeyApiBaseUrl, normalized);
    final savedEnv = _prefs.getString(_prefKeyBackendEnv);
    if (savedEnv == BackendEnvironment.hosted.name) {
      await _prefs.setString(_prefKeyHostedApiBaseUrl, normalized);
    } else if (savedEnv == BackendEnvironment.local.name) {
      await _prefs.setString(_prefKeyLocalApiBaseUrl, normalized);
    }
  }

  /// Current active OSRM router URL.
  static String get osrmRouterUrl {
    if (_initialized) {
      final custom = _prefs.getString(_prefKeyOsrmUrl);
      if (custom != null && custom.trim().isNotEmpty) {
        return _normalizeUrl(custom);
      }
    }
    return _normalizeUrl(_envOsrmUrl);
  }

  /// Updates the active OSRM router URL in SharedPreferences.
  static Future<void> setOsrmRouterUrl(String? url) async {
    if (!_initialized) return;
    if (url == null || url.trim().isEmpty) {
      await _prefs.remove(_prefKeyOsrmUrl);
    } else {
      await _prefs.setString(_prefKeyOsrmUrl, _normalizeUrl(url));
    }
  }

  /// Reset all endpoint overrides and environment selections to default.
  static Future<void> resetToDefaults() async {
    if (!_initialized) return;
    await _prefs.remove(_prefKeyApiBaseUrl);
    await _prefs.remove(_prefKeyOsrmUrl);
    await _prefs.remove(_prefKeyBackendEnv);
    await _prefs.remove(_prefKeyHostedApiBaseUrl);
    await _prefs.remove(_prefKeyLocalApiBaseUrl);
  }
}
