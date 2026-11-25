import 'package:even_companion/services/app_settings_store.dart';
import 'package:even_companion/services/office_hub_config.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final secureValues = <String, String>{};

  setUp(() async {
    secureValues.clear();
    SharedPreferences.setMockInitialValues(<String, Object>{
      'assistant.base_url': 'https://api.openai.com/v1',
      'assistant.transcription_base_url': 'http://deepthought:56478/v1',
      'assistant.chat_model': 'gpt-4.1-mini',
      'assistant.transcription_model': 'deepdml/faster-whisper-large-v3-turbo-ct2',
    });
    secureValues['assistant.api_key'] = 'sk-stale-key';
    secureValues['assistant.hermes_api_key'] = 'hermes-stale-key';

    const channel =
        MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
      switch (call.method) {
        case 'read':
          return secureValues[args['key'] as String];
        case 'write':
          secureValues[args['key'] as String] = args['value'] as String;
          return null;
        case 'delete':
          secureValues.remove(args['key'] as String);
          return null;
        case 'readAll':
          return Map<String, String>.from(secureValues);
        case 'containsKey':
          return secureValues.containsKey(args['key'] as String);
        default:
          return null;
      }
    });

    await AppSettingsStore.get.saveOfficeHubSettings(
      baseUrl: '',
      speakReplies: false,
      voice: '',
    );
  });

  test('defaults to tailnet Office hub URL with spoken replies off (text only)', () {
    final config = OfficeHubConfig.resolve();
    expect(config.baseUrl, 'https://deepthought.tail082c0b.ts.net:9448');
    expect(config.isConfigured, isTrue);
    expect(config.usingRuntimeBaseUrl, isFalse);
    expect(config.speakReplies, isFalse);
    expect(config.preferredVoice, isEmpty);
  });

  test('runtime override normalises trailing slashes and updates preferences',
      () async {
    await AppSettingsStore.get.saveOfficeHubSettings(
      baseUrl: 'https://hub.example.ts.net:9448///',
      speakReplies: true,
      voice: 'Samantha',
    );
    final config = OfficeHubConfig.resolve();
    expect(config.baseUrl, 'https://hub.example.ts.net:9448');
    expect(config.usingRuntimeBaseUrl, isTrue);
    expect(config.speakReplies, isTrue);
    expect(config.preferredVoice, 'Samantha');
  });

  test('normaliseBaseUrl strips trailing slashes and whitespace', () {
    expect(
      OfficeHubConfig.normaliseBaseUrl('  https://deepthought.tail082c0b.ts.net:9448/  '),
      'https://deepthought.tail082c0b.ts.net:9448',
    );
  });

  test('rejects invalid URL schemes', () {
    const bad = OfficeHubConfig(
      baseUrl: 'ftp://deepthought:9448',
      usingRuntimeBaseUrl: true,
      speakReplies: true,
      preferredVoice: '',
    );
    expect(bad.isConfigured, isFalse);
  });
}
