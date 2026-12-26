import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide AuthApiException;
import 'package:varsha_flutter/core/config/app_config.dart';
import 'package:varsha_flutter/core/errors/app_exceptions.dart';
import 'package:varsha_flutter/core/theme/app_theme.dart';
import 'package:varsha_flutter/features/auth/auth_screen.dart';
import 'package:varsha_flutter/features/settings/settings_sheet.dart';
import 'package:varsha_flutter/models/auth_user.dart';
import 'package:varsha_flutter/services/auth/auth_service.dart';

const _testUserId = '11111111-2222-3333-4444-555555555555';
const _testEmail = 'commuter@example.com';

User _makeUser({String email = _testEmail}) => User(
      id: _testUserId,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      email: email,
      createdAt: '2026-01-01T00:00:00Z',
    );

Session _makeSession({String email = _testEmail}) => Session(
      accessToken: 'fake-access-token',
      tokenType: 'bearer',
      user: _makeUser(email: email),
    );

class FakeAuthService extends AuthService {
  Session? _session;
  final StreamController<AuthState> _controller =
      StreamController<AuthState>.broadcast();

  Completer<AuthResponse>? pendingSignIn;
  AuthResponse? nextSignUpResponse;
  Object? signInError;
  Object? signUpError;
  Object? verifyError;
  AuthenticatedUser? verifyResult;

  FakeAuthService({Session? initialSession}) : _session = initialSession;

  @override
  Session? get currentSession => _session;

  @override
  User? get currentUser => _session?.user;

  @override
  String? get accessToken => _session?.accessToken;

  @override
  bool get isAuthenticated => _session != null;

  @override
  Stream<AuthState> get authStateChanges => _controller.stream;

  void emitSession(Session? session, AuthChangeEvent event) {
    _session = session;
    _controller.add(AuthState(event, session));
  }

  @override
  Future<AuthResponse> signIn({
    required String email,
    required String password,
  }) async {
    if (pendingSignIn != null) {
      return pendingSignIn!.future;
    }
    if (signInError != null) throw signInError!;
    final session = _makeSession(email: email);
    emitSession(session, AuthChangeEvent.signedIn);
    return AuthResponse(session: session, user: session.user);
  }

  @override
  Future<AuthResponse> signUp({
    required String email,
    required String password,
  }) async {
    if (signUpError != null) throw signUpError!;
    return nextSignUpResponse ?? AuthResponse(user: _makeUser(email: email));
  }

  @override
  Future<void> signOut() async {
    emitSession(null, AuthChangeEvent.signedOut);
  }

  @override
  Future<AuthenticatedUser> verifySessionWithBackend({
    String? customBaseUrl,
  }) async {
    if (verifyError != null) throw verifyError!;
    return verifyResult ??
        const AuthenticatedUser(
          userId: _testUserId,
          email: _testEmail,
          role: 'authenticated',
          audience: 'authenticated',
        );
  }

  void dispose() {
    _controller.close();
  }
}

Widget _wrap(Widget child) => MaterialApp(
      theme: AppTheme.lightTheme,
      home: Scaffold(body: child),
    );

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AppConfig.initialize();
  });

  group('AuthScreen', () {
    testWidgets('toggles between login and register and validates inputs', (tester) async {
      final auth = FakeAuthService();
      addTearDown(auth.dispose);

      await tester.pumpWidget(_wrap(AuthScreen(authService: auth)));

      expect(find.text('Welcome back'), findsOneWidget);

      await tester.tap(find.byKey(const Key('auth_submit_button')));
      await tester.pump();
      expect(find.text('Enter your email address.'), findsOneWidget);
      expect(find.text('Enter your password.'), findsOneWidget);

      await tester.enterText(find.byKey(const Key('auth_email_field')), 'bad-email');
      await tester.enterText(find.byKey(const Key('auth_password_field')), '123');
      await tester.tap(find.byKey(const Key('auth_mode_toggle_button')));
      await tester.pump();

      expect(find.text('Join VARSHA'), findsOneWidget);

      await tester.tap(find.byKey(const Key('auth_submit_button')));
      await tester.pump();
      expect(find.text('Enter a valid email address.'), findsOneWidget);
      expect(find.text('Password must be at least 6 characters.'), findsOneWidget);

      // Toggle password visibility
      final toggle = find.byKey(const Key('auth_password_visibility_toggle'));
      await tester.tap(toggle);
      await tester.pump();
      expect(find.byIcon(Icons.visibility_off_outlined), findsOneWidget);
    });

    testWidgets('shows loading indicator while signing in and displays errors', (tester) async {
      final auth = FakeAuthService()
        ..pendingSignIn = Completer<AuthResponse>();
      addTearDown(auth.dispose);

      await tester.pumpWidget(_wrap(AuthScreen(authService: auth)));

      await tester.enterText(find.byKey(const Key('auth_email_field')), _testEmail);
      await tester.enterText(find.byKey(const Key('auth_password_field')), 'password123');
      await tester.tap(find.byKey(const Key('auth_submit_button')));
      await tester.pump();

      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      auth.pendingSignIn!.completeError(
        const AuthApiException('Invalid login credentials', 400),
      );
      await tester.pumpAndSettle();

      expect(find.text('Invalid login credentials'), findsOneWidget);
      expect(find.text('Sign In'), findsWidgets);
    });

    testWidgets('shows email confirmation message when signUp returns no session', (tester) async {
      final auth = FakeAuthService()
        ..nextSignUpResponse = AuthResponse(user: _makeUser());
      addTearDown(auth.dispose);

      await tester.pumpWidget(
        _wrap(AuthScreen(authService: auth, initialIsRegister: true)),
      );

      await tester.enterText(find.byKey(const Key('auth_email_field')), _testEmail);
      await tester.enterText(find.byKey(const Key('auth_password_field')), 'password123');
      await tester.tap(find.byKey(const Key('auth_submit_button')));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Check your email to verify your account'),
        findsOneWidget,
      );
      expect(auth.isAuthenticated, isFalse);
    });
  });

  group('SettingsSheet Account integration', () {
    testWidgets('shows signed-out state, signs in via AuthScreen, verifies backend, and signs out', (tester) async {
      final auth = FakeAuthService();
      addTearDown(auth.dispose);

      await tester.pumpWidget(
        _wrap(
          SettingsSheet(
            authService: auth,
            onConfigChanged: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Existing settings remain intact
      expect(find.text('API & Network Settings'), findsOneWidget);
      expect(find.text('FastAPI Backend Base URL'), findsOneWidget);
      expect(find.text('OSRM Driving Router URL'), findsOneWidget);

      // Signed-out account section
      expect(find.text('Account'), findsOneWidget);
      expect(find.text('Not signed in'), findsOneWidget);

      // Open AuthScreen and sign in
      await tester.tap(find.byKey(const Key('settings_open_auth_button')));
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const Key('auth_email_field')), _testEmail);
      await tester.enterText(find.byKey(const Key('auth_password_field')), 'password123');
      await tester.tap(find.byKey(const Key('auth_submit_button')));
      await tester.pumpAndSettle();

      // Updated to signed-in state
      expect(find.text(_testEmail), findsOneWidget);
      expect(find.byKey(const Key('settings_verify_session_button')), findsOneWidget);
      expect(find.byKey(const Key('settings_sign_out_button')), findsOneWidget);

      // Verify backend session success
      await tester.tap(find.byKey(const Key('settings_verify_session_button')));
      await tester.pumpAndSettle();
      expect(
        find.text('Verified (/api/v1/auth/me): $_testEmail'),
        findsOneWidget,
      );

      // Sign out returns to signed-out state
      await tester.tap(find.byKey(const Key('settings_sign_out_button')));
      await tester.pumpAndSettle();
      expect(find.text('Not signed in'), findsOneWidget);
    });

    testWidgets('displays backend verification error and reacts to auth stream updates', (tester) async {
      final auth = FakeAuthService(initialSession: _makeSession())
        ..verifyError = const AuthApiException(
          'Authentication failed or session expired.',
          401,
        );
      addTearDown(auth.dispose);

      await tester.pumpWidget(
        _wrap(
          SettingsSheet(
            authService: auth,
            onConfigChanged: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text(_testEmail), findsOneWidget);

      await tester.tap(find.byKey(const Key('settings_verify_session_button')));
      await tester.pumpAndSettle();
      expect(
        find.text('Authentication failed or session expired.'),
        findsOneWidget,
      );

      // External auth stream sign-out updates UI
      auth.emitSession(null, AuthChangeEvent.signedOut);
      await tester.pumpAndSettle();
      expect(find.text('Not signed in'), findsOneWidget);
    });
  });
}
