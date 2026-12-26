import 'package:flutter_test/flutter_test.dart';
import 'package:varsha_flutter/core/config/supabase_config.dart';
import 'package:varsha_flutter/core/errors/app_exceptions.dart';
import 'package:varsha_flutter/main.dart';

void main() {
  group('SupabaseConfig', () {
    test('defaults to unconfigured when dart-define values are absent', () {
      expect(SupabaseConfig.url, isEmpty);
      expect(SupabaseConfig.publishableKey, isEmpty);
      expect(SupabaseConfig.isConfigured, isFalse);
    });

    test('accepts valid HTTPS URL with non-empty publishable key', () {
      expect(
        SupabaseConfig.isValidConfig(
          url: 'https://stlbduzdxqhkddtzltkn.supabase.co',
          publishableKey: 'sb_publishable_test_key',
        ),
        isTrue,
      );
      expect(
        SupabaseConfig.normalizeUrl('  https://example.supabase.co///  '),
        'https://example.supabase.co',
      );
    });

    test('rejects missing URL or publishable key', () {
      expect(
        SupabaseConfig.isValidConfig(
          url: '',
          publishableKey: 'sb_publishable_test_key',
        ),
        isFalse,
      );
      expect(
        SupabaseConfig.isValidConfig(
          url: '   ',
          publishableKey: 'sb_publishable_test_key',
        ),
        isFalse,
      );
      expect(
        SupabaseConfig.isValidConfig(
          url: 'https://example.supabase.co',
          publishableKey: '',
        ),
        isFalse,
      );
      expect(
        SupabaseConfig.isValidConfig(
          url: 'https://example.supabase.co',
          publishableKey: '   ',
        ),
        isFalse,
      );
    });

    test('rejects invalid or non-HTTPS URLs', () {
      const invalidUrls = [
        'http://example.supabase.co',
        'https://',
        'ftp://example.supabase.co',
        'not-a-url',
        'https://user:pass@example.supabase.co',
        'https://example.supabase.co?foo=bar',
        'https://example.supabase.co#section',
      ];
      for (final url in invalidUrls) {
        expect(
          SupabaseConfig.isValidUrl(url),
          isFalse,
          reason: 'Expected invalid URL: $url',
        );
      }
    });

    test('initializeSupabaseIfConfigured is a safe no-op when unconfigured', () async {
      await initializeSupabaseIfConfigured();
      await initializeSupabaseIfConfigured();
    });
  });

  group('AuthApiException', () {
    test('preserves message and statusCode as AppException', () {
      const err = AuthApiException('Authentication required.', 401);
      expect(err, isA<AppException>());
      expect(err.message, 'Authentication required.');
      expect(err.statusCode, 401);
      expect(err.toString(), 'Authentication required.');
    });

    test('supports optional statusCode', () {
      const err = AuthApiException('Unable to verify session.');
      expect(err.statusCode, isNull);
      expect(err.toString(), 'Unable to verify session.');
    });
  });
}
