import 'package:even_companion/services/device_status_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppSettingsStore extends ChangeNotifier {
  AppSettingsStore._();

  static AppSettingsStore? _instance;
  static AppSettingsStore get get => _instance ??= AppSettingsStore._();

  static const _secureStorage = FlutterSecureStorage();

  // Office Companion hub settings (shared assistant backend).
  static const _officeHubBaseUrlPrefKey = 'office_hub.base_url';
  static const _officeHubSpeakRepliesPrefKey = 'office_hub.speak_replies';
  static const _officeHubVoicePrefKey = 'office_hub.voice';

  /// SharedPreferences keys written by retired backends (Hermes, direct
  /// OpenAI, direct Speaches). Purged idempotently on [init] so stale
  /// endpoints never linger on upgraded devices.
  static const _retiredPrefKeys = <String>[
    'assistant.backend',
    'assistant.hermes_fallback',
    'assistant.hermes_base_url',
    'assistant.hermes_chat_model',
    'assistant.hermes_timeout_seconds',
    'assistant.base_url',
    'assistant.chat_model',
    'assistant.transcription_model',
    'assistant.transcription_base_url',
  ];

  /// Secure-storage keys that held retired bearer tokens (Hermes, OpenAI).
  /// Purged on [init] so unused credentials do not linger in the keystore.
  static const _retiredSecureKeys = <String>[
    'assistant.hermes_api_key',
    'assistant.api_key',
  ];

  static const _headUpModePrefKey = 'firmware.head_up_mode';
  static const _doubleTapActionPrefKey = 'firmware.double_tap_action';
  static const _brightnessLevelPrefKey = 'firmware.brightness_level';
  static const _autoBrightnessPrefKey = 'firmware.auto_brightness';
  static const _lastChannelNumberPrefKey = 'ble.last_channel_number';
  static const _lastWearStatePrefKey = 'ble.last_wear_state';

  bool _initialized = false;
  bool _initializing = false;

  String _officeHubBaseUrl = '';
  bool _officeHubSpeakReplies = false;
  String _officeHubVoice = '';
  HeadUpMode _headUpMode = HeadUpMode.unknown;
  DoubleTapAction _doubleTapAction = DoubleTapAction.unknown;
  int? _brightnessLevel;
  bool _autoBrightness = false;
  String _lastChannelNumber = '';
  String _lastWearState = '';

  bool get isInitialized => _initialized;

  /// Runtime override for the Office Companion hub base URL (empty = build
  /// default `https://deepthought.tail082c0b.ts.net:9448`).
  String get officeHubBaseUrl => _officeHubBaseUrl;

  /// Whether assistant replies should be spoken aloud via `/v1/voice/speak`
  /// WAV playback on the phone speaker/earbuds.
  bool get officeHubSpeakReplies => _officeHubSpeakReplies;

  /// Optional voice name selected from `GET /v1/voice/voices`. Empty uses the
  /// hub's configured default (currently `Samantha` on the M1 Mac).
  String get officeHubVoice => _officeHubVoice;

  /// Last head-up mode the user picked from the Settings screen, or
  /// [HeadUpMode.unknown] if they have never picked. Persisted across
  /// app restarts.
  HeadUpMode get headUpMode => _headUpMode;

  /// Last double-tap action the user picked. Persistence behaviour
  /// matches [headUpMode].
  DoubleTapAction get doubleTapAction => _doubleTapAction;

  /// Last brightness level the user sent to the glasses via the home screen
  /// slider, or null if the user has never interacted with it. Persisted
  /// across app restarts. Range 0..42.
  int? get brightnessLevel => _brightnessLevel;

  /// Whether auto brightness was last sent as enabled. Persisted across
  /// app restarts; defaults to false.
  bool get autoBrightness => _autoBrightness;

  /// Last BLE channel number the app successfully connected to, or empty
  /// string if the app has never connected. Persisted across app restarts.
  String get lastChannelNumber => _lastChannelNumber;

  /// Name of the [WearState] enum value last observed from the glasses, or
  /// empty string if no wear event has been received yet. Persisted across
  /// app restarts so auto-reconnect can skip a cradle-docked glasses pair.
  String get lastWearState => _lastWearState;

  Future<void> init() async {
    if (_initialized || _initializing) {
      return;
    }
    _initializing = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _officeHubBaseUrl =
          (prefs.getString(_officeHubBaseUrlPrefKey) ?? '').trim();
      _officeHubSpeakReplies =
          prefs.getBool(_officeHubSpeakRepliesPrefKey) ?? false;
      _officeHubVoice = (prefs.getString(_officeHubVoicePrefKey) ?? '').trim();
      await _purgeRetiredAssistantSettings(prefs);
      _headUpMode = _readHeadUpMode(prefs);
      _doubleTapAction = _readDoubleTapAction(prefs);
      _brightnessLevel = prefs.containsKey(_brightnessLevelPrefKey)
          ? prefs.getInt(_brightnessLevelPrefKey)
          : null;
      _autoBrightness = prefs.getBool(_autoBrightnessPrefKey) ?? false;
      _lastChannelNumber =
          (prefs.getString(_lastChannelNumberPrefKey) ?? '').trim();
      _lastWearState = (prefs.getString(_lastWearStatePrefKey) ?? '').trim();
      _initialized = true;
    } finally {
      _initializing = false;
    }
  }

  /// Removes stored values left behind by retired direct-OpenAI / Speaches /
  /// Hermes builds. Idempotent and safe to run on every [init].
  Future<void> _purgeRetiredAssistantSettings(SharedPreferences prefs) async {
    for (final key in _retiredPrefKeys) {
      if (prefs.containsKey(key)) {
        await prefs.remove(key);
      }
    }
    for (final key in _retiredSecureKeys) {
      try {
        if (await _secureStorage.containsKey(key: key)) {
          await _secureStorage.delete(key: key);
        }
      } catch (_) {}
    }
  }

  HeadUpMode _readHeadUpMode(SharedPreferences prefs) {
    final raw = prefs.getString(_headUpModePrefKey);
    if (raw == null || raw.isEmpty) {
      return HeadUpMode.unknown;
    }
    for (final mode in HeadUpMode.values) {
      if (mode.name == raw) {
        return mode;
      }
    }
    return HeadUpMode.unknown;
  }

  DoubleTapAction _readDoubleTapAction(SharedPreferences prefs) {
    final raw = prefs.getString(_doubleTapActionPrefKey);
    if (raw == null || raw.isEmpty) {
      return DoubleTapAction.unknown;
    }
    for (final action in DoubleTapAction.values) {
      if (action.name == raw) {
        return action;
      }
    }
    return DoubleTapAction.unknown;
  }

  Future<void> saveOfficeHubSettings({
    required String baseUrl,
    required bool speakReplies,
    required String voice,
  }) async {
    await init();
    final normalizedBaseUrl = baseUrl.trim();
    final normalizedVoice = voice.trim();
    final prefs = await SharedPreferences.getInstance();

    await _writeOptionalPref(
      prefs: prefs,
      key: _officeHubBaseUrlPrefKey,
      value: normalizedBaseUrl,
    );
    await prefs.setBool(_officeHubSpeakRepliesPrefKey, speakReplies);
    await _writeOptionalPref(
      prefs: prefs,
      key: _officeHubVoicePrefKey,
      value: normalizedVoice,
    );

    _officeHubBaseUrl = normalizedBaseUrl;
    _officeHubSpeakReplies = speakReplies;
    _officeHubVoice = normalizedVoice;
    notifyListeners();
  }

  Future<void> setOfficeHubSpeakReplies(bool speakReplies) async {
    await init();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_officeHubSpeakRepliesPrefKey, speakReplies);
    if (_officeHubSpeakReplies != speakReplies) {
      _officeHubSpeakReplies = speakReplies;
      notifyListeners();
    }
  }

  Future<void> setOfficeHubVoice(String voice) async {
    await init();
    final normalized = voice.trim();
    final prefs = await SharedPreferences.getInstance();
    await _writeOptionalPref(
      prefs: prefs,
      key: _officeHubVoicePrefKey,
      value: normalized,
    );
    if (_officeHubVoice != normalized) {
      _officeHubVoice = normalized;
      notifyListeners();
    }
  }

  /// Persist the user's head-up choice across app restarts.
  Future<void> setHeadUpMode(HeadUpMode mode) async {
    await init();
    final prefs = await SharedPreferences.getInstance();
    if (mode == HeadUpMode.unknown) {
      await prefs.remove(_headUpModePrefKey);
    } else {
      await prefs.setString(_headUpModePrefKey, mode.name);
    }
    if (_headUpMode != mode) {
      _headUpMode = mode;
      notifyListeners();
    }
  }

  /// Persist the user's double-tap choice across app restarts.
  Future<void> setDoubleTapAction(DoubleTapAction action) async {
    await init();
    final prefs = await SharedPreferences.getInstance();
    if (action == DoubleTapAction.unknown) {
      await prefs.remove(_doubleTapActionPrefKey);
    } else {
      await prefs.setString(_doubleTapActionPrefKey, action.name);
    }
    if (_doubleTapAction != action) {
      _doubleTapAction = action;
      notifyListeners();
    }
  }

  /// Persist the brightness level the user last sent to the glasses.
  Future<void> setBrightnessLevel(int? level) async {
    await init();
    final prefs = await SharedPreferences.getInstance();
    if (level == null) {
      await prefs.remove(_brightnessLevelPrefKey);
    } else {
      await prefs.setInt(_brightnessLevelPrefKey, level);
    }
    if (_brightnessLevel != level) {
      _brightnessLevel = level;
      notifyListeners();
    }
  }

  /// Persist the auto-brightness flag the user last sent to the glasses.
  Future<void> setAutoBrightness(bool auto) async {
    await init();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoBrightnessPrefKey, auto);
    if (_autoBrightness != auto) {
      _autoBrightness = auto;
      notifyListeners();
    }
  }

  Future<void> setLastChannelNumber(String channel) async {
    await init();
    final prefs = await SharedPreferences.getInstance();
    final trimmed = channel.trim();
    if (trimmed.isEmpty) {
      await prefs.remove(_lastChannelNumberPrefKey);
    } else {
      await prefs.setString(_lastChannelNumberPrefKey, trimmed);
    }
    if (_lastChannelNumber != trimmed) {
      _lastChannelNumber = trimmed;
      notifyListeners();
    }
  }

  Future<void> setLastWearState(String stateName) async {
    await init();
    final prefs = await SharedPreferences.getInstance();
    final trimmed = stateName.trim();
    if (trimmed.isEmpty) {
      await prefs.remove(_lastWearStatePrefKey);
    } else {
      await prefs.setString(_lastWearStatePrefKey, trimmed);
    }
    if (_lastWearState != trimmed) {
      _lastWearState = trimmed;
      notifyListeners();
    }
  }

  Future<void> _writeOptionalPref({
    required SharedPreferences prefs,
    required String key,
    required String value,
  }) async {
    if (value.isEmpty) {
      await prefs.remove(key);
      return;
    }
    await prefs.setString(key, value);
  }
}
