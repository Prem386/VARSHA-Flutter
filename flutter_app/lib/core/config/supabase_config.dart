/// Compile-time Supabase configuration loaded via `--dart-define`.
///
/// Kept separate from [AppConfig], which manages FastAPI and OSRM endpoints.
/// Never hardcode keys, never pass a service-role key, and never log values.
class SupabaseConfig {
  SupabaseConfig._();

  static const String _rawUrl = String.fromEnvironment('SUPABASE_URL');
  static const String _rawPublishableKey = String.fromEnvironment(
    'SUPABASE_PUBLISHABLE_KEY',
  );

  /// Normalized Supabase project URL (trimmed, no trailing slashes).
  static String get url => normalizeUrl(_rawUrl);

  /// Trimmed Supabase publishable key.
  static String get publishableKey => _rawPublishableKey.trim();

  /// True only when both URL and publishable key are present and valid.
  static bool get isConfigured =>
      isValidConfig(url: _rawUrl, publishableKey: _rawPublishableKey);

  /// Strips whitespace and trailing slashes from a URL string.
  static String normalizeUrl(String rawUrl) =>
      rawUrl.trim().replaceAll(RegExp(r'/+$'), '');

  /// Validates that [url] is an HTTPS URL without credentials, query, or
  /// fragment, and that [publishableKey] is non-empty.
  static bool isValidUrl(String rawUrl) {
    final cleaned = normalizeUrl(rawUrl);
    if (cleaned.isEmpty) return false;

    final uri = Uri.tryParse(cleaned);
    if (uri == null) return false;

    return uri.scheme == 'https' &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment;
  }

  /// Validates both required Supabase configuration values together.
  static bool isValidConfig({
    required String url,
    required String publishableKey,
  }) {
    return isValidUrl(url) && publishableKey.trim().isNotEmpty;
  }
}
