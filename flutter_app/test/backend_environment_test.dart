import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:varsha_flutter/core/config/app_config.dart';
import 'package:varsha_flutter/core/theme/app_theme.dart';
import 'package:varsha_flutter/features/settings/settings_sheet.dart';
import 'package:varsha_flutter/services/places/places_service.dart';
import 'package:varsha_flutter/services/weather/weather_service.dart';

Widget _wrap(Widget child) => MaterialApp(
      theme: AppTheme.lightTheme,
      home: Scaffold(body: child),
    );

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AppConfig.resetInitializationForTesting();
    await AppConfig.initialize();
  });

  group('AppConfig BackendEnvironment', () {
    test('defaults to local physical-device IPv4 when switched to local', () async {
      await AppConfig.setBackendEnvironment(BackendEnvironment.local);

      expect(AppConfig.backendEnvironment, BackendEnvironment.local);
      expect(AppConfig.apiBaseUrl, 'http://192.168.31.31:8000');
      expect(AppConfig.localApiBaseUrl, 'http://192.168.31.31:8000');
    });

    test('hosted environment reports empty URL when not configured', () async {
      await AppConfig.setBackendEnvironment(BackendEnvironment.hosted);

      expect(AppConfig.backendEnvironment, BackendEnvironment.hosted);
      expect(AppConfig.isHostedConfigured, isFalse);
      expect(AppConfig.apiBaseUrl, isEmpty);
    });

    test('hosted environment uses configured URL and remembers both slots', () async {
      await AppConfig.setHostedApiBaseUrl('https://varsha-api.example.onrender.com/');
      await AppConfig.setBackendEnvironment(BackendEnvironment.hosted);

      expect(AppConfig.isHostedConfigured, isTrue);
      expect(AppConfig.apiBaseUrl, 'https://varsha-api.example.onrender.com');

      await AppConfig.setBackendEnvironment(BackendEnvironment.local);
      expect(AppConfig.apiBaseUrl, 'http://192.168.31.31:8000');

      await AppConfig.setApiBaseUrl('http://192.168.1.42:8000/');
      expect(AppConfig.localApiBaseUrl, 'http://192.168.1.42:8000');

      await AppConfig.setBackendEnvironment(BackendEnvironment.hosted);
      expect(AppConfig.apiBaseUrl, 'https://varsha-api.example.onrender.com');

      await AppConfig.setBackendEnvironment(BackendEnvironment.local);
      expect(AppConfig.apiBaseUrl, 'http://192.168.1.42:8000');
    });

    test('persists selected environment and URL across app restart', () async {
      await AppConfig.setHostedApiBaseUrl('https://varsha-api.example.onrender.com');
      await AppConfig.setBackendEnvironment(BackendEnvironment.hosted);

      // Simulate restart
      AppConfig.resetInitializationForTesting();
      await AppConfig.initialize();

      expect(AppConfig.backendEnvironment, BackendEnvironment.hosted);
      expect(AppConfig.apiBaseUrl, 'https://varsha-api.example.onrender.com');
    });
  });

  group('API clients use updated AppConfig.apiBaseUrl', () {
    test('WeatherService and PlacesService switch request host immediately', () async {
      final requestedUrls = <String>[];
      final mockClient = MockClient((request) async {
        requestedUrls.add(request.url.toString());
        if (request.url.path == '/api/v1/health') {
          return http.Response('{"status":"ok"}', 200);
        }
        return http.Response('{"query":"vashi","total":0,"results":[],"source":"geoapify","cached":false}', 200);
      });

      final weatherService = WeatherService(client: mockClient);
      final placesService = PlacesService(client: mockClient);

      await AppConfig.setBackendEnvironment(BackendEnvironment.local);
      expect(await weatherService.checkBackendHealth(), isTrue);
      await placesService.searchPlaces('vashi');

      await AppConfig.setHostedApiBaseUrl('https://varsha-api.example.onrender.com');
      await AppConfig.setBackendEnvironment(BackendEnvironment.hosted);
      expect(await weatherService.checkBackendHealth(), isTrue);
      await placesService.searchPlaces('vashi');

      expect(requestedUrls[0], 'http://192.168.31.31:8000/api/v1/health');
      expect(requestedUrls[1], startsWith('http://192.168.31.31:8000/api/v1/places/search'));
      expect(requestedUrls[2], 'https://varsha-api.example.onrender.com/api/v1/health');
      expect(requestedUrls[3], startsWith('https://varsha-api.example.onrender.com/api/v1/places/search'));
    });

    test('checkBackendHealthDetailed handles empty, timeout, socket, and HTTP errors', () async {
      final timeoutClient = MockClient((_) async => throw TimeoutException('timeout'));
      final socketClient = MockClient((_) async => throw const SocketException('refused'));
      final errorClient = MockClient((_) async => http.Response('down', 503));

      final emptyResult = await WeatherService(client: timeoutClient)
          .checkBackendHealthDetailed(customBaseUrl: '', isHosted: true);
      expect(emptyResult.isOk, isFalse);
      expect(emptyResult.message, contains('Hosted backend URL is not configured'));

      final timeoutResult = await WeatherService(client: timeoutClient)
          .checkBackendHealthDetailed(customBaseUrl: 'http://192.168.31.31:8000', isHosted: false);
      expect(timeoutResult.isOk, isFalse);
      expect(timeoutResult.message, contains('timed out'));

      final socketResult = await WeatherService(client: socketClient)
          .checkBackendHealthDetailed(customBaseUrl: 'http://192.168.31.31:8000', isHosted: false);
      expect(socketResult.isOk, isFalse);
      expect(socketResult.message, contains('unreachable'));

      final httpResult = await WeatherService(client: errorClient)
          .checkBackendHealthDetailed(customBaseUrl: 'https://hosted.example.com', isHosted: true);
      expect(httpResult.isOk, isFalse);
      expect(httpResult.message, contains('HTTP 503'));
    });
  });

  group('SettingsSheet Backend Environment UI', () {
    testWidgets('switches environments, updates URL, and stays selected on health failure', (tester) async {
      var configChangedCount = 0;
      final mockClient = MockClient((request) async {
        if (request.url.host == '192.168.31.31') {
          return http.Response('{"status":"ok"}', 200);
        }
        throw const SocketException('unreachable');
      });
      final weatherService = WeatherService(client: mockClient);

      await AppConfig.setHostedApiBaseUrl('https://hosted.example.com');
      await AppConfig.setBackendEnvironment(BackendEnvironment.local);

      await tester.pumpWidget(
        _wrap(
          SettingsSheet(
            weatherService: weatherService,
            onConfigChanged: () => configChangedCount++,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Backend Environment'), findsOneWidget);
      expect(find.text('Hosted Backend'), findsOneWidget);
      expect(find.text('Local/System Backend'), findsOneWidget);
      expect(find.text('Active URL: http://192.168.31.31:8000'), findsOneWidget);
      expect(find.text('Backend connected (/api/v1/health OK)'), findsOneWidget);

      // Switch to Hosted Backend (fails health check, must NOT silently revert to local)
      await tester.tap(find.byKey(const Key('env_option_hosted')));
      await tester.pumpAndSettle();

      expect(AppConfig.backendEnvironment, BackendEnvironment.hosted);
      expect(AppConfig.apiBaseUrl, 'https://hosted.example.com');
      expect(find.text('Active URL: https://hosted.example.com'), findsOneWidget);
      expect(find.textContaining('Unable to reach hosted backend'), findsOneWidget);
      expect(configChangedCount, 1);

      // Switch back to Local/System Backend
      await tester.tap(find.byKey(const Key('env_option_local')));
      await tester.pumpAndSettle();

      expect(AppConfig.backendEnvironment, BackendEnvironment.local);
      expect(AppConfig.apiBaseUrl, 'http://192.168.31.31:8000');
      expect(find.text('Backend connected (/api/v1/health OK)'), findsOneWidget);
      expect(configChangedCount, 2);

      // Manual URL editing continues to work
      await tester.enterText(find.byType(TextField).first, 'http://192.168.31.99:8000');
      await tester.pumpAndSettle();
      expect(find.text('Active URL: http://192.168.31.99:8000'), findsOneWidget);
    });
  });
}
