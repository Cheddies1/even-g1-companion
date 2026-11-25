import 'dart:async';

import 'package:even_companion/ble_manager.dart';
import 'package:even_companion/services/app_log.dart';
import 'package:even_companion/services/app_settings_store.dart';
import 'package:even_companion/services/capture_service.dart';
import 'package:even_companion/services/chat_history_store.dart';
import 'package:even_companion/services/chat_service.dart';
import 'package:even_companion/services/glasses_answer_paginator.dart';
import 'package:even_companion/services/glance_assistant_service.dart';
import 'package:even_companion/services/hub_speech_player.dart';
import 'package:even_companion/services/office_conversation_session.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/office_hub_config.dart';
import 'package:even_companion/services/phone_capture_service.dart';
import 'package:even_companion/services/text_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One rendered turn in the phone Office Assistant UI.
class PhoneAssistantEntry {
  const PhoneAssistantEntry({
    required this.id,
    required this.createdAt,
    required this.userText,
    required this.mode,
    this.sentences = const <HubSentence>[],
    this.provenance = const <HubProvenance>[],
    this.grounding,
    this.routeKind,
    this.interrupted = false,
    this.inProgress = false,
    this.statusLabel,
    this.errorMessage,
    this.speechNotice,
  });

  final String id;
  final DateTime createdAt;
  final String userText;
  final String mode;
  final List<HubSentence> sentences;
  final List<HubProvenance> provenance;
  final String? grounding;
  final String? routeKind;
  final bool interrupted;
  final bool inProgress;
  final String? statusLabel;
  final String? errorMessage;
  final String? speechNotice;

  String get fullText =>
      sentences.map((s) => s.text).where((t) => t.trim().isNotEmpty).join(' ');

  List<String> get speakableLines => sentences
      .map((s) => s.speak.trim())
      .where((s) => s.isNotEmpty)
      .toList(growable: false);

  PhoneAssistantEntry copyWith({
    String? userText,
    List<HubSentence>? sentences,
    List<HubProvenance>? provenance,
    String? grounding,
    String? routeKind,
    bool? interrupted,
    bool? inProgress,
    String? statusLabel,
    bool clearStatusLabel = false,
    String? errorMessage,
    bool clearErrorMessage = false,
    String? speechNotice,
    bool clearSpeechNotice = false,
  }) {
    return PhoneAssistantEntry(
      id: id,
      createdAt: createdAt,
      userText: userText ?? this.userText,
      mode: mode,
      sentences: sentences ?? this.sentences,
      provenance: provenance ?? this.provenance,
      grounding: grounding ?? this.grounding,
      routeKind: routeKind ?? this.routeKind,
      interrupted: interrupted ?? this.interrupted,
      inProgress: inProgress ?? this.inProgress,
      statusLabel: clearStatusLabel ? null : (statusLabel ?? this.statusLabel),
      errorMessage:
          clearErrorMessage ? null : (errorMessage ?? this.errorMessage),
      speechNotice:
          clearSpeechNotice ? null : (speechNotice ?? this.speechNotice),
    );
  }
}

/// Interactive phone-side Office Assistant controller (typed `mode: "text"` and
/// phone-mic `mode: "voice"`), plus the debug `OFFICE_ASK` adb command bridge.
class PhoneAssistantService extends ChangeNotifier {
  PhoneAssistantService._({
    OfficeHubClient? client,
    OfficeConversationSession? session,
  })  : _client = client ?? OfficeHubClient.get,
        _session = session ??
            OfficeConversationSession(
              logTag: _tag,
              client: client,
            );

  static const _tag = 'PhoneAssistant';
  static const _debugChannel = MethodChannel('method.assistant_debug');

  static PhoneAssistantService? _instance;
  static PhoneAssistantService get get =>
      _instance ??= PhoneAssistantService._();

  final OfficeHubClient _client;
  final OfficeConversationSession _session;

  final List<PhoneAssistantEntry> _entries = <PhoneAssistantEntry>[];
  HubHealth? _health;
  HubIdentity? _identity;
  HubVoices? _voices;
  String? _statusError;
  bool _checkingStatus = false;
  bool _isListening = false;
  bool _mirrorToGlasses = true;
  bool _debugBridgeReady = false;

  String? _historySessionId;
  int _historySeq = 0;

  List<PhoneAssistantEntry> get entries =>
      List<PhoneAssistantEntry>.unmodifiable(_entries);
  HubHealth? get health => _health;
  HubIdentity? get identity => _identity;
  HubVoices? get voices => _voices;
  String? get statusError => _statusError;
  bool get checkingStatus => _checkingStatus;
  bool get isListening => _isListening;
  bool get isTurnInFlight => _session.isTurnInFlight;
  bool get isSpeaking => _session.isSpeaking;
  bool get isBusy => _isListening || _session.isBusy;
  String? get hubSessionId => _session.hubSessionId;
  bool get mirrorToGlasses => _mirrorToGlasses;

  void setMirrorToGlasses(bool value) {
    if (_mirrorToGlasses == value) return;
    _mirrorToGlasses = value;
    notifyListeners();
  }

  /// Global toggle controlling spoken WAV responses across Chat mode, Glance
  /// Quick Ask, and the phone Office Assistant. Turning it off immediately
  /// silences any audio currently playing on any assistant surface.
  Future<void> setSpokenResponsesEnabled(bool enabled) async {
    await AppSettingsStore.get.setOfficeHubSpeakReplies(enabled);
    if (!enabled) {
      await Future.wait<void>(<Future<void>>[
        _session.stopSpeaking(),
        ChatService.get.stopSpeaking(),
        GlanceAssistantService.get.stopSpeaking(),
      ]);
    }
    notifyListeners();
  }

  void initDebugBridge() {
    if (_debugBridgeReady) return;
    _debugBridgeReady = true;
    _debugChannel.setMethodCallHandler(_handleDebugCall);
  }

  /// Fetches `/healthz`, `/v1/whoami`, and `/v1/voice/voices` and warms the hub.
  Future<void> refreshHubStatus({bool warm = false}) async {
    _checkingStatus = true;
    _statusError = null;
    notifyListeners();
    try {
      final results = await Future.wait<dynamic>(<Future<dynamic>>[
        _client.healthz(),
        _client.whoami(),
      ]);
      _health = results[0] as HubHealth;
      _identity = results[1] as HubIdentity;
      if (_identity!.canConverse) {
        try {
          _voices = await _client.voices();
        } on HubException catch (e) {
          AppLog.info(
            '${DateTime.now()} voices unavailable during status refresh: code=${e.code}',
            tag: _tag,
          );
        }
        if (warm) {
          _session.warm();
        }
      }
    } on HubException catch (e) {
      _statusError = e.message;
      AppLog.error(
        '${DateTime.now()} hub status check failed: code=${e.code} http=${e.statusCode}',
        tag: _tag,
      );
    } catch (e) {
      _statusError = 'Could not reach the office hub.';
      AppLog.error('${DateTime.now()} hub status check error: $e', tag: _tag);
    } finally {
      _checkingStatus = false;
      notifyListeners();
    }
  }

  /// Sends a typed question (`mode: "text"` by default, allowing full lists and
  /// consequential Home Assistant scripts per `hub-contract.md` §4.5).
  Future<HubTurnResult?> sendText(
    String rawText, {
    String mode = 'text',
    bool? speakReplies,
    bool? mirrorGlasses,
  }) async {
    final text = rawText.trim();
    if (text.isEmpty || isBusy) {
      return null;
    }
    final entryId = 'turn-${DateTime.now().millisecondsSinceEpoch}';
    _entries.add(
      PhoneAssistantEntry(
        id: entryId,
        createdAt: DateTime.now(),
        userText: text,
        mode: mode,
        inProgress: true,
        statusLabel: 'Connecting...',
      ),
    );
    notifyListeners();

    final shouldMirror = (mirrorGlasses ?? _mirrorToGlasses) &&
        BleManager.get().isConnected;

    await _ensureHistorySession();
    await _persistMessage(role: 'user', text: text);

    try {
      final result = await _session.submitText(
        text,
        mode: mode,
        speakReplies: speakReplies,
        onStatus: (phase, source) async {
          final label = GlassesAnswerPaginator.formatStatus(phase, source: source);
          _updateEntry(entryId, (e) => e.copyWith(statusLabel: label));
          if (shouldMirror) {
            await TextService.get.startSendText(label);
          }
        },
        onSentence: (_, all) async {
          _updateEntry(
            entryId,
            (e) => e.copyWith(sentences: all, clearStatusLabel: true),
          );
          if (shouldMirror) {
            final pages = GlassesAnswerPaginator.paginate(all);
            if (pages.pageCount > 0) {
              await TextService.get.startSendText(
                pages.pages.first,
                tapSurface: false,
              );
            }
          }
        },
        onSpeechError: (err) {
          _updateEntry(
            entryId,
            (e) => e.copyWith(
              speechNotice: err.speakable ?? err.message,
            ),
          );
        },
      );

      if (result == null) {
        _updateEntry(
          entryId,
          (e) => e.copyWith(
            inProgress: false,
            interrupted: true,
            clearStatusLabel: true,
          ),
        );
        return null;
      }

      _updateEntry(
        entryId,
        (e) => e.copyWith(
          sentences: result.sentences,
          provenance: result.provenance,
          grounding: result.grounding,
          routeKind: result.routeKind,
          interrupted: result.interrupted,
          inProgress: false,
          clearStatusLabel: true,
        ),
      );
      final persisted = _formatForHistory(result);
      if (persisted.isNotEmpty) {
        await _persistMessage(role: 'assistant', text: persisted);
      }
      if (shouldMirror) {
        final pages = GlassesAnswerPaginator.paginate(result.sentences);
        if (pages.pageCount > 0) {
          await TextService.get.startSendText(
            pages.pages.first,
            tapSurface: false,
          );
        }
      }
      return result;
    } on HubException catch (e) {
      final msg = e.isCancelled
          ? 'Cancelled.'
          : (e.speakable ?? e.message);
      _updateEntry(
        entryId,
        (entry) => entry.copyWith(
          inProgress: false,
          interrupted: e.isCancelled,
          clearStatusLabel: true,
          errorMessage: msg,
        ),
      );
      if (shouldMirror && !e.isCancelled) {
        await TextService.get.startSendText(
          GlassesAnswerPaginator.formatError(e),
        );
      }
      return null;
    } catch (_) {
      _updateEntry(
        entryId,
        (entry) => entry.copyWith(
          inProgress: false,
          clearStatusLabel: true,
          errorMessage: 'Something went wrong. Please ask again.',
        ),
      );
      return null;
    }
  }

  /// Starts phone-mic capture to a temporary cache WAV (never touching saved
  /// recordings) while enforcing the single-mic rule.
  Future<String?> startPhoneVoice() async {
    if (_isListening) return null;
    if (_session.isTurnInFlight) {
      return 'Wait for the current turn or press Stop first.';
    }
    if (PhoneCaptureService.get.isRecording ||
        CaptureService.get.isRecording ||
        ChatService.get.isListening ||
        GlanceAssistantService.get.isListening) {
      return 'Microphone is busy with another recording.';
    }

    if (!await PhoneCaptureService.get.hasMicPermission()) {
      final granted = await PhoneCaptureService.get.requestMicPermission();
      if (!granted) {
        return 'Microphone permission is needed for voice questions.';
      }
    }

    await _session.stopSpeaking();
    _session.warm();

    final started =
        await BleManager.invokeMethod<bool>('startPhoneTempCapture');
    if (started != true) {
      return 'Could not start the phone microphone.';
    }
    _isListening = true;
    notifyListeners();
    AppLog.info('${DateTime.now()} phone voice listening started', tag: _tag);
    return null;
  }

  /// Stops phone-mic capture, transcribes on the hub (Mac voice queue), and
  /// streams the answer.
  Future<HubTurnResult?> stopPhoneVoiceAndSubmit({
    bool? speakReplies,
    bool? mirrorGlasses,
  }) async {
    if (!_isListening) return null;
    _isListening = false;
    notifyListeners();

    final raw = await BleManager.invokeMethod<Map<dynamic, dynamic>>(
      'stopPhoneTempCapture',
    );
    final filePath = (raw?['localPath'] as String?) ?? '';
    if (filePath.isEmpty) {
      return null;
    }

    return submitWavFile(
      filePath,
      mode: 'voice',
      speakReplies: speakReplies,
      mirrorGlasses: mirrorGlasses,
      deleteAfter: true,
    );
  }

  /// Runs a full WAV -> `/v1/voice/transcribe` -> `/v1/converse` -> optional
  /// `/v1/voice/speak` WAV playback round trip.
  Future<HubTurnResult?> submitWavFile(
    String wavPath, {
    String mode = 'voice',
    bool? speakReplies,
    bool? mirrorGlasses,
    bool deleteAfter = true,
  }) async {
    final entryId = 'voice-${DateTime.now().millisecondsSinceEpoch}';
    _entries.add(
      PhoneAssistantEntry(
        id: entryId,
        createdAt: DateTime.now(),
        userText: 'Listening transcribed...',
        mode: mode,
        inProgress: true,
        statusLabel: 'Transcribing on Mac...',
      ),
    );
    notifyListeners();

    final shouldMirror = (mirrorGlasses ?? _mirrorToGlasses) &&
        BleManager.get().isConnected;

    var sawTranscript = false;
    try {
      final result = await _session.submitWavFile(
        wavPath,
        mode: mode,
        speakReplies: speakReplies,
        deleteAfter: deleteAfter,
        onStatus: (phase, source) async {
          final label =
              GlassesAnswerPaginator.formatStatus(phase, source: source);
          _updateEntry(entryId, (e) => e.copyWith(statusLabel: label));
          if (shouldMirror) {
            await TextService.get.startSendText(label);
          }
        },
        onTranscript: (transcript) async {
          sawTranscript = true;
          _updateEntry(entryId, (e) => e.copyWith(userText: transcript));
          await _ensureHistorySession();
          await _persistMessage(role: 'user', text: transcript);
          if (shouldMirror) {
            await TextService.get.startSendText('You: $transcript');
          }
        },
        onEmptyTranscript: () async {
          _updateEntry(
            entryId,
            (e) => e.copyWith(
              userText: '(No speech detected)',
              inProgress: false,
              clearStatusLabel: true,
              errorMessage: "Didn't catch any speech. Please try again.",
            ),
          );
          if (shouldMirror) {
            await TextService.get.startSendText("Didn't catch that");
          }
        },
        onSentence: (_, all) async {
          _updateEntry(
            entryId,
            (e) => e.copyWith(sentences: all, clearStatusLabel: true),
          );
          if (shouldMirror) {
            final pages = GlassesAnswerPaginator.paginate(all);
            if (pages.pageCount > 0) {
              await TextService.get.startSendText(
                pages.pages.first,
                tapSurface: false,
              );
            }
          }
        },
        onSpeechError: (err) {
          _updateEntry(
            entryId,
            (e) => e.copyWith(speechNotice: err.speakable ?? err.message),
          );
        },
      );

      if (result == null) {
        if (sawTranscript) {
          _updateEntry(
            entryId,
            (e) => e.copyWith(
              inProgress: false,
              interrupted: true,
              clearStatusLabel: true,
            ),
          );
        }
        return null;
      }

      _updateEntry(
        entryId,
        (e) => e.copyWith(
          sentences: result.sentences,
          provenance: result.provenance,
          grounding: result.grounding,
          routeKind: result.routeKind,
          interrupted: result.interrupted,
          inProgress: false,
          clearStatusLabel: true,
        ),
      );
      final persisted = _formatForHistory(result);
      if (persisted.isNotEmpty) {
        await _persistMessage(role: 'assistant', text: persisted);
      }
      if (shouldMirror) {
        final pages = GlassesAnswerPaginator.paginate(result.sentences);
        if (pages.pageCount > 0) {
          await TextService.get.startSendText(
            pages.pages.first,
            tapSurface: false,
          );
        }
      }
      return result;
    } on HubException catch (e) {
      final msg = e.isCancelled ? 'Cancelled.' : (e.speakable ?? e.message);
      _updateEntry(
        entryId,
        (entry) => entry.copyWith(
          userText: sawTranscript ? entry.userText : '(Voice request)',
          inProgress: false,
          interrupted: e.isCancelled,
          clearStatusLabel: true,
          errorMessage: msg,
        ),
      );
      if (shouldMirror && !e.isCancelled) {
        await TextService.get.startSendText(
          GlassesAnswerPaginator.formatError(e, isVoice: !sawTranscript),
        );
      }
      return null;
    } catch (_) {
      _updateEntry(
        entryId,
        (entry) => entry.copyWith(
          inProgress: false,
          clearStatusLabel: true,
          errorMessage: 'Voice request failed. Please try again.',
        ),
      );
      return null;
    }
  }

  /// Cancels any active capture, transcription, hub turn, or audio playback.
  Future<bool> cancelActiveTurn() async {
    var cancelled = false;
    if (_isListening) {
      _isListening = false;
      cancelled = true;
      await BleManager.invokeMethod('cancelPhoneTempCapture');
    }
    final hubCancelled = await _session.cancelActiveTurn();
    notifyListeners();
    return cancelled || hubCancelled;
  }

  /// Speaks an existing entry's `speak` lines via `POST /v1/voice/speak`.
  Future<void> replayEntry(PhoneAssistantEntry entry) async {
    final lines = entry.speakableLines;
    if (lines.isEmpty) return;
    _updateEntry(entry.id, (e) => e.copyWith(clearSpeechNotice: true));
    final done = _session.speechPlayer.begin(
      onError: (err) {
        _updateEntry(
          entry.id,
          (e) => e.copyWith(speechNotice: err.speakable ?? err.message),
        );
      },
      onIdle: notifyListeners,
    );
    for (final line in lines) {
      _session.speechPlayer.enqueue(line);
    }
    _session.speechPlayer.finish();
    notifyListeners();
    await done;
  }

  /// Starts a fresh hub session (`DELETE /v1/sessions/{id}`) and clears the UI
  /// transcript.
  Future<void> resetConversation() async {
    if (_isListening) {
      _isListening = false;
      await BleManager.invokeMethod('cancelPhoneTempCapture');
    }
    await _session.resetSession();
    final oldHistory = _historySessionId;
    _historySessionId = null;
    _historySeq = 0;
    if (oldHistory != null) {
      unawaited(
        ChatHistoryStore.get.endSession(
          sessionId: oldHistory,
          endedAt: DateTime.now(),
        ),
      );
    }
    _entries.clear();
    notifyListeners();
  }

  void _updateEntry(
    String id,
    PhoneAssistantEntry Function(PhoneAssistantEntry) transform,
  ) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx == -1) return;
    _entries[idx] = transform(_entries[idx]);
    notifyListeners();
  }

  Future<void> _ensureHistorySession() async {
    if (_historySessionId != null) return;
    final id = 'hub-${DateTime.now().millisecondsSinceEpoch}';
    _historySessionId = id;
    _historySeq = 0;
    await ChatHistoryStore.get.startSession(
      id: id,
      startedAt: DateTime.now(),
    );
  }

  Future<void> _persistMessage({
    required String role,
    required String text,
  }) async {
    final id = _historySessionId;
    if (id == null) return;
    await ChatHistoryStore.get.appendMessage(
      sessionId: id,
      role: role,
      text: text,
      sequence: _historySeq,
      createdAt: DateTime.now(),
    );
    _historySeq++;
  }

  String _formatForHistory(HubTurnResult result) {
    final buffer = StringBuffer();
    if (result.text.trim().isNotEmpty) {
      buffer.write(result.text.trim());
    }
    for (final s in result.sentences) {
      if (s.hasDetail) {
        if (buffer.isNotEmpty) buffer.write('\n\n');
        final label = s.detailLabel ?? 'Detail';
        buffer.write('[$label]\n${s.detailText!.trim()}');
      }
    }
    return buffer.toString();
  }

  // -- Debug adb command bridge (`com.eddie.evencompanion.OFFICE_ASK`) -------

  Future<dynamic> _handleDebugCall(MethodCall call) async {
    if (call.method != 'command') {
      throw MissingPluginException('assistant_debug: ${call.method}');
    }
    final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
    final cmd = (args['cmd'] as String?) ?? '';
    final target = (args['target'] as String?) ?? 'phone';
    final mode = (args['mode'] as String?) ?? 'voice';
    final text = args['text'] as String?;
    final wav = args['wav'] as String?;
    final speak = args['speak'] as bool?;
    final glasses = args['glasses'] as bool?;

    try {
      switch (cmd) {
        case 'whoami':
          final who = await _client.whoami();
          return <String, dynamic>{
            'ok': true,
            'authenticated': who.authenticated,
            'device': who.device,
            'via': who.via,
            'scopes': who.scopes,
            'reason': who.reason,
          };
        case 'voices':
          final v = await _client.voices();
          return <String, dynamic>{
            'ok': true,
            'default': v.defaultVoice,
            'voices': v.voices,
          };
        case 'set_url':
          final url = (args['url'] as String?) ?? '';
          final settings = AppSettingsStore.get;
          await settings.saveOfficeHubSettings(
            baseUrl: url,
            speakReplies: settings.officeHubSpeakReplies,
            voice: settings.officeHubVoice,
          );
          return <String, dynamic>{
            'ok': true,
            'baseUrl': OfficeHubConfig.resolve().baseUrl,
          };
        case 'speak':
          final phrase = (text ?? '').trim();
          if (phrase.isEmpty) {
            return <String, dynamic>{'ok': false, 'error': 'missing text'};
          }
          final audio = await _client.speak(phrase);
          final played = await NativeAudioBytesPlayer().playBytes(
            audio.bytes,
            contentType: audio.contentType,
          );
          return <String, dynamic>{
            'ok': true,
            'bytes': audio.bytes.length,
            'contentType': audio.contentType,
            'played': played,
          };
        case 'cancel':
          bool ok;
          if (target == 'chat') {
            ok = (await ChatService.get.cancelOrCloseDisplay())
                .contains('cancelled');
          } else if (target == 'quickask') {
            await GlanceAssistantService.get.close();
            ok = true;
          } else {
            ok = await cancelActiveTurn();
          }
          return <String, dynamic>{'ok': true, 'cancelled': ok};
        case 'reset':
          if (target == 'chat') {
            await ChatService.get.resetSession();
          } else if (target == 'quickask') {
            await GlanceAssistantService.get.reset();
          } else {
            await resetConversation();
          }
          return <String, dynamic>{'ok': true};
        case 'ask':
        case 'ask_wav':
          HubTurnResult? res;
          if (target == 'chat') {
            res = await ChatService.get.runDebugTurn(
              text: cmd == 'ask' ? text : null,
              wavPath: cmd == 'ask_wav' ? wav : null,
              mode: mode,
              speakReplies: speak,
            );
          } else if (target == 'quickask') {
            res = await GlanceAssistantService.get.runDebugTurn(
              text: cmd == 'ask' ? text : null,
              wavPath: cmd == 'ask_wav' ? wav : null,
              mode: mode,
              speakReplies: speak,
            );
          } else if (cmd == 'ask_wav' && wav != null) {
            res = await submitWavFile(
              wav,
              mode: mode,
              speakReplies: speak,
              mirrorGlasses: glasses,
              deleteAfter: false,
            );
          } else if (text != null) {
            res = await sendText(
              text,
              mode: mode,
              speakReplies: speak,
              mirrorGlasses: glasses,
            );
          }
          if (res == null) {
            final lastErr = _entries.isNotEmpty ? _entries.last.errorMessage : null;
            return <String, dynamic>{
              'ok': false,
              'error': lastErr ?? 'no_result',
              'sessionId': hubSessionId,
            };
          }
          return <String, dynamic>{
            'ok': true,
            'sessionId': res.sessionId,
            'sessionNew': res.sessionNew,
            'turnId': res.turnId,
            'routeKind': res.routeKind,
            'routeViews': res.routeViews,
            'grounding': res.grounding,
            'sentences': res.sentences.length,
            'interrupted': res.interrupted,
            'pages': GlassesAnswerPaginator.paginate(res.sentences).pageCount,
            'glassesConnected': BleManager.get().isConnected,
          };
        default:
          return <String, dynamic>{'ok': false, 'error': 'unknown cmd $cmd'};
      }
    } on HubException catch (e) {
      return <String, dynamic>{
        'ok': false,
        'code': e.code,
        'http': e.statusCode,
        'message': e.message,
      };
    } catch (e) {
      return <String, dynamic>{'ok': false, 'error': '$e'};
    }
  }
}
