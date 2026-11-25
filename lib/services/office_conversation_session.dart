import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:even_companion/services/app_log.dart';
import 'package:even_companion/services/hub_speech_player.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/office_hub_config.dart';

/// Shared state & lifecycle owner for one Office hub conversation session.
///
/// Used by Chat mode, Glance Quick Ask, and the phone Assistant UI so all three
/// entry points speak the exact same hub protocol:
/// - `POST /v1/voice/transcribe` (for WAV input)
/// - `POST /v1/converse` (SSE streaming, `client.kind: "even"`)
/// - `POST /v1/voice/speak` (sequential WAV playback via [HubSpeechPlayer])
/// - `POST /v1/converse/cancel` (with `{session_id, turn_id}` on barge-in)
/// - `DELETE /v1/sessions/{session_id}` (on session reset/expiry)
/// - `POST /v1/warm` (on mic open / session entry)
///
/// Never retries failed turns or speech requests automatically.
class OfficeConversationSession {
  OfficeConversationSession({
    required this.logTag,
    OfficeHubClient? client,
    HubSpeechPlayer? speechPlayer,
    OfficeHubConfig Function()? configResolver,
  })  : _client = client ?? OfficeHubClient.get,
        _speechPlayer = speechPlayer ??
            HubSpeechPlayer(
              client: client,
              configResolver: configResolver,
            ),
        _configResolver = configResolver ?? OfficeHubConfig.resolve;

  final String logTag;
  final OfficeHubClient _client;
  final HubSpeechPlayer _speechPlayer;
  final OfficeHubConfig Function() _configResolver;

  String? _hubSessionId;
  String? _activeTurnId;
  CancelToken? _activeCancelToken;
  int _generation = 0;
  bool _turnInFlight = false;

  String? get hubSessionId => _hubSessionId;
  String? get activeTurnId => _activeTurnId;
  bool get isTurnInFlight => _turnInFlight;
  bool get isSpeaking => _speechPlayer.isSpeaking;
  bool get isBusy => _turnInFlight || _speechPlayer.isSpeaking;
  HubSpeechPlayer get speechPlayer => _speechPlayer;

  /// Best-effort warm-up (`POST /v1/warm`).
  void warm() {
    unawaited(_client.warm());
  }

  /// Transcribes [wavPath] via `POST /v1/voice/transcribe`, always deletes
  /// [wavPath] in `finally` when [deleteAfter] is true, and then runs a
  /// streamed conversation turn on `POST /v1/converse`.
  ///
  /// Returns `null` if the turn was cancelled or no speech was detected (the
  /// caller is notified via [onEmptyTranscript] when speech was empty).
  Future<HubTurnResult?> submitWavFile(
    String wavPath, {
    String mode = 'voice',
    bool? speakReplies,
    bool deleteAfter = true,
    FutureOr<void> Function(String phase, String? source)? onStatus,
    FutureOr<void> Function(String transcript)? onTranscript,
    FutureOr<void> Function()? onEmptyTranscript,
    FutureOr<void> Function(HubSentence sentence, List<HubSentence> all)? onSentence,
    FutureOr<void> Function(HubException error)? onSpeechError,
  }) async {
    final gen = ++_generation;
    final token = CancelToken();
    _activeCancelToken = token;
    _turnInFlight = true;
    await _speechPlayer.stop();

    String transcript;
    try {
      await onStatus?.call('transcribing', null);
      final result = await _client.transcribeFile(wavPath, cancelToken: token);
      transcript = result.text.trim();
    } finally {
      if (deleteAfter) {
        await _safeDeleteFile(wavPath);
      }
      if (_activeCancelToken == token) {
        _activeCancelToken = null;
      }
      if (gen == _generation) {
        _turnInFlight = false;
      }
    }

    if (gen != _generation || token.isCancelled) {
      return null;
    }

    if (transcript.isEmpty) {
      await onEmptyTranscript?.call();
      return null;
    }

    await onTranscript?.call(transcript);
    if (gen != _generation) {
      return null;
    }

    return submitText(
      transcript,
      mode: mode,
      speakReplies: speakReplies,
      onStatus: onStatus,
      onSentence: onSentence,
      onSpeechError: onSpeechError,
    );
  }

  /// Runs one streamed conversation turn on `POST /v1/converse` in the current
  /// hub session (or starts a new session if [_hubSessionId] is null/expired).
  Future<HubTurnResult?> submitText(
    String text, {
    String mode = 'voice',
    bool? speakReplies,
    FutureOr<void> Function(String phase, String? source)? onStatus,
    FutureOr<void> Function(HubSentence sentence, List<HubSentence> all)? onSentence,
    FutureOr<void> Function(HubException error)? onSpeechError,
  }) async {
    final gen = ++_generation;
    final token = CancelToken();
    _activeCancelToken = token;
    _activeTurnId = null;
    _turnInFlight = true;
    await _speechPlayer.stop();

    final shouldSpeak = speakReplies ?? _configResolver().speakReplies;
    Future<bool>? speechDone;
    if (shouldSpeak) {
      speechDone = _speechPlayer.begin(
        onError: (err) {
          onSpeechError?.call(err);
        },
      );
    }

    final sentences = <HubSentence>[];
    HubTurnResult? finalResult;

    try {
      await for (final event in _client.converseStream(
        text: text,
        sessionId: _hubSessionId,
        mode: mode,
        cancelToken: token,
      )) {
        if (gen != _generation || token.isCancelled) {
          break;
        }
        switch (event) {
          case HubTurnStarted():
            if (event.sessionId.isNotEmpty) {
              _hubSessionId = event.sessionId;
            }
            _activeTurnId = event.turnId;
            AppLog.info(
              '${DateTime.now()} turn started: session=${event.sessionId} new=${event.sessionNew} turn=${event.turnId}',
              tag: logTag,
            );
          case HubTurnStatus():
            await onStatus?.call(event.phase, event.source);
          case HubTurnSentence():
            sentences.add(event.sentence);
            if (shouldSpeak && event.sentence.speak.trim().isNotEmpty) {
              _speechPlayer.enqueue(event.sentence.speak);
            }
            await onSentence?.call(
              event.sentence,
              List<HubSentence>.unmodifiable(sentences),
            );
          case HubTurnFinal():
            finalResult = event.result;
            if (event.result.sessionId.isNotEmpty) {
              _hubSessionId = event.result.sessionId;
            }
            AppLog.info(
              '${DateTime.now()} turn final: session=${event.result.sessionId} turn=${event.result.turnId} route=${event.result.routeKind} sentences=${event.result.sentences.length} interrupted=${event.result.interrupted}',
              tag: logTag,
            );
          case HubTurnError():
            throw event.error;
        }
      }

      if (shouldSpeak) {
        if (gen == _generation && !token.isCancelled) {
          _speechPlayer.finish();
        } else {
          await _speechPlayer.stop();
        }
      }

      if (gen != _generation || token.isCancelled) {
        return null;
      }

      return finalResult;
    } catch (e) {
      await _speechPlayer.stop();
      rethrow;
    } finally {
      if (_activeCancelToken == token) {
        _activeCancelToken = null;
      }
      if (gen == _generation) {
        _activeTurnId = null;
        _turnInFlight = false;
      }
      // Keep speechDone referenced cleanly without blocking the turn result
      // return if speech is still finishing playback.
      if (speechDone != null) {
        unawaited(speechDone.then<void>((_) {}, onError: (_) {}));
      }
    }
  }

  /// Stops any in-flight transcribe/converse/speech immediately and notifies
  /// the hub via `POST /v1/converse/cancel` when a turn is active.
  Future<bool> cancelActiveTurn() async {
    _generation++;
    final sessionId = _hubSessionId;
    final turnId = _activeTurnId;
    final token = _activeCancelToken;
    _activeCancelToken = null;
    _activeTurnId = null;
    _turnInFlight = false;

    var cancelled = false;
    if (token != null && !token.isCancelled) {
      token.cancel('user_cancelled');
      cancelled = true;
    }
    if (_speechPlayer.isSpeaking) {
      cancelled = true;
    }
    await _speechPlayer.stop();

    if (sessionId != null && sessionId.isNotEmpty && turnId != null && turnId.isNotEmpty) {
      final hubCancelled = await _client.cancelTurn(
        sessionId: sessionId,
        turnId: turnId,
      );
      cancelled = cancelled || hubCancelled;
    }
    return cancelled;
  }

  /// Stops speech playback only (leaves session intact).
  Future<void> stopSpeaking() => _speechPlayer.stop();

  /// Cancels any active turn and forgets the hub session via
  /// `DELETE /v1/sessions/{session_id}`.
  Future<void> resetSession() async {
    final sessionId = _hubSessionId;
    await cancelActiveTurn();
    _hubSessionId = null;
    if (sessionId != null && sessionId.isNotEmpty) {
      unawaited(_client.forgetSession(sessionId));
    }
  }

  /// Transport-lost cleanup: cancels in-flight HTTP and stops audio locally.
  void handleTransportLost() {
    unawaited(cancelActiveTurn());
  }

  static Future<void> _safeDeleteFile(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}
