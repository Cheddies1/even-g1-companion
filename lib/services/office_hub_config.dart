import 'package:even_companion/services/app_settings_store.dart';

/// Runtime + build-time configuration for the shared Office Companion hub.
///
/// The hub runs on DeepThought and authenticates the phone through Tailscale
/// Serve's per-device allow-list (`GET /v1/whoami`), so this client carries no
/// API keys or bearer tokens.
class OfficeHubConfig {
  const OfficeHubConfig({
    required this.baseUrl,
    required this.usingRuntimeBaseUrl,
    required this.speakReplies,
    required this.preferredVoice,
  });

  static const String defaultBaseUrl = String.fromEnvironment(
    'OFFICE_HUB_BASE_URL',
    defaultValue: 'https://deepthought.tail082c0b.ts.net:9448',
  );

  /// Connect timeout: short so an off-tailnet or unreachable hub fails fast.
  static const Duration connectTimeout = Duration(seconds: 8);

  /// Turn timeout: hub bounds turns at 45 s; allow modest framing headroom.
  static const Duration turnReceiveTimeout = Duration(seconds: 55);

  /// Mac voice queue budget: up to 8 s waiting for the single Mac slot + 30 s
  /// worker inference + bounded transfer/status grace.
  static const Duration voiceReceiveTimeout = Duration(seconds: 55);

  /// Short control-plane calls (`/healthz`, `/v1/whoami`, `/v1/converse/cancel`,
  /// `DELETE /v1/sessions/{id}`, `/v1/voice/voices`, `/v1/warm`).
  static const Duration controlTimeout = Duration(seconds: 8);

  final String baseUrl;
  final bool usingRuntimeBaseUrl;
  final bool speakReplies;
  final String preferredVoice;

  bool get isConfigured {
    final uri = Uri.tryParse(baseUrl);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return false;
    }
    return uri.scheme == 'https' || uri.scheme == 'http';
  }

  /// Normalises a URL by trimming whitespace and stripping trailing slashes.
  static String normaliseBaseUrl(String raw) {
    var trimmed = raw.trim();
    while (trimmed.endsWith('/')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  static OfficeHubConfig resolve() {
    final settings = AppSettingsStore.get;
    final runtimeUrl = normaliseBaseUrl(settings.officeHubBaseUrl);
    final resolvedUrl = runtimeUrl.isNotEmpty
        ? runtimeUrl
        : normaliseBaseUrl(defaultBaseUrl);
    return OfficeHubConfig(
      baseUrl: resolvedUrl,
      usingRuntimeBaseUrl: runtimeUrl.isNotEmpty,
      speakReplies: settings.officeHubSpeakReplies,
      preferredVoice: settings.officeHubVoice.trim(),
    );
  }
}
