import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthApiException;
import 'package:varsha_flutter/core/config/app_config.dart';
import 'package:varsha_flutter/core/errors/app_exceptions.dart';
import 'package:varsha_flutter/models/auth_user.dart';
import 'package:varsha_flutter/services/auth/auth_service.dart';

const _testToken = 'secret-test-access-token-123';
const _testUserId = '11111111-2222-3333-4444-555555555555';

User _makeUser({String email = 'user@example.com'}) => User(
      id: _testUserId,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      email: email,
      createdAt: '2026-01-01T00:00:00Z',
    );

Session _makeSession({String token = _testToken, User? user}) => Session(
      accessToken: token,
      tokenType: 'bearer',
      user: user ?? _makeUser(),
    );

class FakeGoTrueClient extends Fake implements GoTrueClient {
  Session? session;
  final StreamController<AuthState> controller =
      StreamController<AuthState>.broadcast();

  AuthResponse? nextSignUpResponse;
  AuthResponse? nextSignInResponse;
  Object? signUpError;
  Object? signInError;
  Object? signOutError;
  String? lastEmail;
  String? lastPassword;
  bool signOutCalled = false;

  @override
  Session? get currentSession => session;

  @override
  User? get currentUser => session?.user;

  @override
  Stream<AuthState> get onAuthStateChange => controller.stream;

  @override
  Future<AuthResponse> signUp({
    String? email,
    String? phone,
    required String password,
    String? emailRedirectTo,
    Map<String, dynamic>? data,
    String? captchaToken,
    OtpChannel channel = OtpChannel.sms,
  }) async {
    lastEmail = email;
    lastPassword = password;
    if (signUpError != null) throw signUpError!;
    return nextSignUpResponse ?? AuthResponse(user: _makeUser());
  }

  @override
  Future<AuthResponse> signInWithPassword({
    String? email,
    String? phone,
    required String password,
    String? captchaToken,
  }) async {
    lastEmail = email;
    lastPassword = password;
    if (signInError != null) throw signInError!;
    final response =
        nextSignInResponse ?? AuthResponse(session: _makeSession(), user: _makeUser());
    session = response.session;
    return response;
  }

  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) async {
    signOutCalled = true;
    if (signOutError != null) throw signOutError!;
    session = null;
  }

  @override
  void dispose() {
    controller.close();
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppConfig.initialize();
  });

  group('AuthenticatedUser', () {
    test('parses complete /api/v1/auth/me payload', () {
      final user = AuthenticatedUser.fromJson({
        'user_id': _testUserId,
        'email': 'user@example.com',
        'role': 'authenticated',
        'audience': 'authenticated',
      });

      expect(user.userId, _testUserId);
      expect(user.email, 'user@example.com');
      expect(user.role, 'authenticated');
      expect(user.audience, 'authenticated');
    });

    test('handles nullable email, role, and audience', () {
      final user = AuthenticatedUser.fromJson({
        'user_id': _testUserId,
        'email': null,
        'role': null,
        'audience': null,
      });

      expect(user.userId, _testUserId);
      expect(user.email, isNull);
      expect(user.role, isNull);
      expect(user.audience, isNull);
    });

    test('rejects missing or invalid user_id', () {
      expect(() => AuthenticatedUser.fromJson({}), throwsFormatException);
      expect(
        () => AuthenticatedUser.fromJson({'user_id': '   '}),
        throwsFormatException,
      );
      expect(
        () => AuthenticatedUser.fromJson({'user_id': 123}),
        throwsFormatException,
      );
    });
  });

  group('AuthService', () {
    test('returns signed-out state and empty stream when unconfigured', () async {
      final service = AuthService();
      expect(service.currentSession, isNull);
      expect(service.currentUser, isNull);
      expect(service.accessToken, isNull);
      expect(service.isAuthenticated, isFalse);
      expect(service.authHeaders(), {'Accept': 'application/json'});
      expect(await service.authStateChanges.isEmpty, isTrue);

      await expectLater(
        service.signIn(email: 'a@b.com', password: 'secret'),
        throwsA(isA<AuthApiException>()),
      );
    });

    test('exposes current session, user, token, and Bearer headers', () {
      final fakeAuth = FakeGoTrueClient()..session = _makeSession();
      addTearDown(fakeAuth.dispose);
      final service = AuthService(authClient: fakeAuth);

      expect(service.currentSession?.accessToken, _testToken);
      expect(service.currentUser?.id, _testUserId);
      expect(service.accessToken, _testToken);
      expect(service.isAuthenticated, isTrue);
      expect(service.authHeaders(), {
        'Accept': 'application/json',
        'Authorization': 'Bearer $_testToken',
      });
    });

    test('supports signUp, signIn, and signOut flows', () async {
      final fakeAuth = FakeGoTrueClient();
      addTearDown(fakeAuth.dispose);
      final service = AuthService(authClient: fakeAuth);

      final signUpRes = await service.signUp(
        email: '  new@example.com  ',
        password: 'password123',
      );
      expect(fakeAuth.lastEmail, 'new@example.com');
      expect(signUpRes.user?.id, _testUserId);

      final signInRes = await service.signIn(
        email: '  user@example.com  ',
        password: 'password123',
      );
      expect(fakeAuth.lastEmail, 'user@example.com');
      expect(signInRes.session?.accessToken, _testToken);
      expect(service.isAuthenticated, isTrue);

      await service.signOut();
      expect(fakeAuth.signOutCalled, isTrue);
      expect(service.isAuthenticated, isFalse);
    });

    test('maps AuthException safely without exposing access token', () async {
      final fakeAuth = FakeGoTrueClient()
        ..session = _makeSession()
        ..signInError = AuthException('Error mentioning $_testToken', statusCode: '400');
      addTearDown(fakeAuth.dispose);
      final service = AuthService(authClient: fakeAuth);

      await expectLater(
        service.signIn(email: 'user@example.com', password: 'wrong'),
        throwsA(
          isA<AuthApiException>()
              .having((e) => e.statusCode, 'statusCode', 400)
              .having((e) => e.message, 'message', isNot(contains(_testToken))),
        ),
      );
    });

    test('forwards authStateChanges stream', () async {
      final fakeAuth = FakeGoTrueClient();
      addTearDown(fakeAuth.dispose);
      final service = AuthService(authClient: fakeAuth);

      final session = _makeSession();
      final eventFuture = service.authStateChanges.first;
      fakeAuth.controller.add(AuthState(AuthChangeEvent.signedIn, session));

      final event = await eventFuture;
      expect(event.event, AuthChangeEvent.signedIn);
      expect(event.session?.accessToken, _testToken);
    });

    test('verifySessionWithBackend sends Bearer token and parses user', () async {
      final fakeAuth = FakeGoTrueClient()..session = _makeSession();
      addTearDown(fakeAuth.dispose);

      http.Request? captured;
      final client = MockClient((request) async {
        captured = request;
        return http.Response(
          jsonEncode({
            'user_id': _testUserId,
            'email': 'user@example.com',
            'role': 'authenticated',
            'audience': 'authenticated',
          }),
          200,
        );
      });

      final service = AuthService(authClient: fakeAuth, httpClient: client);
      final user = await service.verifySessionWithBackend(
        customBaseUrl: 'http://127.0.0.1:8000///',
      );

      expect(captured?.url.toString(), 'http://127.0.0.1:8000/api/v1/auth/me');
      expect(captured?.headers['Accept'], 'application/json');
      expect(captured?.headers['Authorization'], 'Bearer $_testToken');
      expect(user.userId, _testUserId);
      expect(user.email, 'user@example.com');
    });

    test('verifySessionWithBackend rejects unauthenticated caller without HTTP call', () async {
      final fakeAuth = FakeGoTrueClient();
      addTearDown(fakeAuth.dispose);
      var called = false;
      final client = MockClient((_) async {
        called = true;
        return http.Response('', 200);
      });

      final service = AuthService(authClient: fakeAuth, httpClient: client);
      await expectLater(
        service.verifySessionWithBackend(customBaseUrl: 'http://127.0.0.1:8000'),
        throwsA(isA<AuthApiException>().having((e) => e.statusCode, 'statusCode', 401)),
      );
      expect(called, isFalse);
    });

    test('verifySessionWithBackend maps 401, 503, 500, and network errors safely', () async {
      final fakeAuth = FakeGoTrueClient()..session = _makeSession();
      addTearDown(fakeAuth.dispose);

      final cases = <({Future<http.Response> Function(http.Request) handler, int status})>[
        (
          handler: (_) async => http.Response('{"detail":"$_testToken"}', 401),
          status: 401,
        ),
        (
          handler: (_) async => http.Response('{"detail":"unavailable"}', 503),
          status: 503,
        ),
        (
          handler: (_) async => http.Response('error', 500),
          status: 500,
        ),
        (
          handler: (_) async => throw Exception('boom $_testToken'),
          status: 0,
        ),
      ];

      for (final c in cases) {
        final service = AuthService(
          authClient: fakeAuth,
          httpClient: MockClient(c.handler),
        );
        await expectLater(
          service.verifySessionWithBackend(customBaseUrl: 'http://127.0.0.1:8000'),
          throwsA(
            isA<AuthApiException>()
                .having((e) => e.statusCode, 'statusCode', c.status)
                .having((e) => e.message, 'message', isNot(contains(_testToken))),
          ),
        );
      }
    });

    test('verifySessionWithBackend handles malformed backend responses', () async {
      final fakeAuth = FakeGoTrueClient()..session = _makeSession();
      addTearDown(fakeAuth.dispose);

      final payloads = [
        'not-json $_testToken',
        '[]',
        '{"email":"user@example.com"}',
      ];

      for (final body in payloads) {
        final service = AuthService(
          authClient: fakeAuth,
          httpClient: MockClient((_) async => http.Response(body, 200)),
        );
        await expectLater(
          service.verifySessionWithBackend(customBaseUrl: 'http://127.0.0.1:8000'),
          throwsA(
            isA<AuthApiException>()
                .having((e) => e.message, 'message', isNot(contains(_testToken))),
          ),
        );
      }
    });
  });
}
