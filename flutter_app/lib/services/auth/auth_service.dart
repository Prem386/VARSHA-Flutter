import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthApiException;

import '../../core/config/app_config.dart';
import '../../core/config/supabase_config.dart';
import '../../core/errors/app_exceptions.dart';
import '../../models/auth_user.dart';

/// Thin wrapper over Supabase Auth and FastAPI `GET /api/v1/auth/me`.
///
/// Never logs or exposes access tokens, refresh tokens, or session contents.
class AuthService {
  final GoTrueClient? _authClient;
  final http.Client _httpClient;

  /// Shared application-level instance.
  static final AuthService shared = AuthService();

  AuthService({this._authClient, http.Client? httpClient})
    : _httpClient = httpClient ?? http.Client();

  GoTrueClient? get _auth {
    if (_authClient != null) return _authClient;
    if (!SupabaseConfig.isConfigured) return null;
    try {
      return Supabase.instance.client.auth;
    } catch (_) {
      return null;
    }
  }

  GoTrueClient _requireAuth() {
    final auth = _auth;
    if (auth == null) {
      throw const AuthApiException('Authentication service is not configured.');
    }
    return auth;
  }

  Session? get currentSession => _auth?.currentSession;

  User? get currentUser => _auth?.currentUser;

  String? get accessToken {
    final token = currentSession?.accessToken;
    if (token == null || token.isEmpty) return null;
    return token;
  }

  bool get isAuthenticated => accessToken != null;

  Stream<AuthState> get authStateChanges =>
      _auth?.onAuthStateChange ?? const Stream<AuthState>.empty();

  Future<AuthResponse> signUp({
    required String email,
    required String password,
  }) async {
    final auth = _requireAuth();
    try {
      return await auth.signUp(
        email: email.trim(),
        password: password,
        emailRedirectTo: 'com.varsha.app://login-callback',
      );
    } on AuthException catch (e) {
      throw AuthApiException(
        _safeMessage(e.message, 'Unable to create account.'),
        int.tryParse(e.statusCode ?? ''),
      );
    } catch (_) {
      throw const AuthApiException('Unable to create account.');
    }
  }

  Future<AuthResponse> signIn({
    required String email,
    required String password,
  }) async {
    final auth = _requireAuth();
    try {
      return await auth.signInWithPassword(
        email: email.trim(),
        password: password,
      );
    } on AuthException catch (e) {
      throw AuthApiException(
        _safeMessage(e.message, 'Unable to sign in.'),
        int.tryParse(e.statusCode ?? ''),
      );
    } catch (_) {
      throw const AuthApiException('Unable to sign in.');
    }
  }

  Future<void> signOut() async {
    final auth = _requireAuth();
    try {
      await auth.signOut();
    } on AuthException catch (e) {
      throw AuthApiException(
        _safeMessage(e.message, 'Unable to sign out.'),
        int.tryParse(e.statusCode ?? ''),
      );
    } catch (_) {
      throw const AuthApiException('Unable to sign out.');
    }
  }

  /// Builds JSON headers with `Authorization: Bearer <token>` when signed in.
  Map<String, String> authHeaders() {
    final token = accessToken;
    return {
      'Accept': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
    };
  }

  /// Verifies the active Supabase session against FastAPI `GET /api/v1/auth/me`.
  Future<AuthenticatedUser> verifySessionWithBackend({
    String? customBaseUrl,
  }) async {
    final token = accessToken;
    if (token == null) {
      throw const AuthApiException('Authentication required.', 401);
    }

    final baseUrl = (customBaseUrl ?? AppConfig.apiBaseUrl).replaceAll(
      RegExp(r'/+$'),
      '',
    );
    final uri = Uri.parse('$baseUrl/api/v1/auth/me');

    http.Response response;
    try {
      response = await _httpClient
          .get(uri, headers: authHeaders())
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      throw const AuthApiException(
        'Unable to connect to authentication service.',
        0,
      );
    }

    if (response.statusCode == 401) {
      throw const AuthApiException(
        'Authentication failed or session expired.',
        401,
      );
    }
    if (response.statusCode == 503) {
      throw const AuthApiException('Authentication service unavailable.', 503);
    }
    if (response.statusCode != 200) {
      throw AuthApiException(
        'Authentication verification failed with status ${response.statusCode}.',
        response.statusCode,
      );
    }

    try {
      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected JSON object');
      }
      return AuthenticatedUser.fromJson(decoded);
    } catch (_) {
      throw const AuthApiException(
        'Unexpected authentication response format.',
      );
    }
  }

  String _safeMessage(String raw, String fallback) {
    final cleaned = raw.trim();
    if (cleaned.isEmpty) return fallback;
    final token = accessToken;
    if (token != null && cleaned.contains(token)) return fallback;
    return cleaned;
  }
}
