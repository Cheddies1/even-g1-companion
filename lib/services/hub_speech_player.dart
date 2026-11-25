import 'dart:async';
import 'dart:collection';

import 'package:dio/dio.dart';
import 'package:even_companion/services/app_log.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/office_hub_config.dart';
import 'package:flutter/services.dart';

/// Platform audio playback bridge for WAV/MP3 bytes returned by `/v1/voice/speak`.
abstract class AudioBytesPlayer {
  /// Plays [bytes] of [contentType] (`audio/wav` or `audio/mpeg`).
  /// Returns `true` if playback completed normally, `false` if stopped early.
  Future<bool> playBytes(Uint8List bytes, {required String contentType});

  /// Stops playback immediately.
  Future<void> stop();
}

/// Native Android implementation backed by `AudioPlaybackHelper.kt` over
/// `method.audio` (`MediaPlayer` with in-memory `MediaDataSource` — no audio
/// written to disk).
class NativeAudioBytesPlayer implements AudioBytesPlayer {
  static const _channel = MethodChannel('method.audio');
  int _nextId = 0;

  @override
  Future<bool> playBytes(Uint8List bytes, {required String contentType}) async {
    final id = ++_nextId;
    final ok = await _channel.invokeMethod<bool>(
      'playAudio',
      <String, dynamic>{
        'bytes': bytes,
        'mimeType': contentType,
        'requestId': id,
      },
    );
    return ok == true;
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stopAudio');
    } catch (_) {}
  }
}

/// Speaks a turn's `speak` sentences in order via `POST /v1/voice/speak`.
///
/// Key properties for the 1-slot Mac voice queue:
/// - Never fires two concurrent `/v1/voice/speak` requests: sentence `i + 1`
///   begins synthesising only once sentence `i`'s WAV download has finished
///   (while sentence `i` plays aloud on the phone). This eliminates
///   self-contention on the Mac slot while still hiding inter-sentence latency.
/// - Obtains supported voices from `GET /v1/voice/voices` and ignores stale
///   voice preferences (e.g. old Kokoro names) in favour of the hub default.
/// - Supports immediate barge-in/cancellation via [stop].
/// - Never retries failed synthesis calls automatically.
class HubSpeechPlayer {
  HubSpeechPlayer({
    OfficeHubClient? client,
    AudioBytesPlayer? audioPlayer,
    OfficeHubConfig Function()? configResolver,
  })  : _client = client ?? OfficeHubClient.get,
        _audioPlayer = audioPlayer ?? NativeAudioBytesPlayer(),
        _configResolver = configResolver ?? OfficeHubConfig.resolve;

  static const _tag = 'HubSpeech';

  final OfficeHubClient _client;
  final AudioBytesPlayer _audioPlayer;
  final OfficeHubConfig Function() _configResolver;

  HubVoices? _cachedVoices;
  _SpeechRun? _activeRun;

  bool get isSpeaking => _activeRun != null && !_activeRun!.stopped;
  HubVoices? get cachedVoices => _cachedVoices;

  Future<HubVoices?> refreshVoices({CancelToken? cancelToken}) async {
    try {
      final fetched = await _client.voices(cancelToken: cancelToken);
      _cachedVoices = fetched;
      return fetched;
    } catch (e) {
      AppLog.debug('${DateTime.now()} refreshVoices failed: $e', tag: _tag);
      return _cachedVoices;
    }
  }

  /// Begins a new speech run (stopping any previous run immediately).
  /// Call [enqueue] for each `sentence.speak` string, then [finish] once the
  /// turn completes.
  Future<bool> begin({
    void Function(int index)? onSentencePlaying,
    void Function(HubException error)? onError,
    void Function()? onIdle,
  }) {
    unawaited(stop());
    final run = _SpeechRun(
      onSentencePlaying: onSentencePlaying,
      onError: onError,
      onIdle: onIdle,
    );
    _activeRun = run;
    run.done = _drainLoop(run).whenComplete(() {
      if (_activeRun == run) {
        _activeRun = null;
      }
      run.onIdle?.call();
    });
    return run.done;
  }

  void enqueue(String speakText) {
    final run = _activeRun;
    final trimmed = speakText.trim();
    if (run == null || run.stopped || trimmed.isEmpty) {
      return;
    }
    run.queue.add(trimmed);
    run.wake();
  }

  void finish() {
    final run = _activeRun;
    if (run == null) return;
    run.ended = true;
    run.wake();
  }

  /// Immediately stops audio playback and aborts any in-flight `/v1/voice/speak`
  /// request.
  Future<void> stop() async {
    final run = _activeRun;
    if (run != null) {
      run.stopped = true;
      _activeRun = null;
      run.cancelActiveFetch();
      run.wake();
    }
    await _audioPlayer.stop();
  }

  Future<String?> _resolveVoice(_SpeechRun run) async {
    final preferred = _configResolver().preferredVoice;
    if (_cachedVoices == null) {
      try {
        final token = CancelToken();
        run.activeToken = token;
        _cachedVoices = await _client.voices(cancelToken: token);
      } catch (_) {
        // Proceed without a voice override; hub picks its configured default.
        return null;
      } finally {
        run.activeToken = null;
      }
    }
    final resolved = _cachedVoices?.resolveVoice(preferred) ?? '';
    return resolved.isEmpty ? null : resolved;
  }

  Future<bool> _drainLoop(_SpeechRun run) async {
    final voice = await _resolveVoice(run);
    if (run.stopped) return false;

    Future<HubSpeechAudio>? nextFetch;
    var index = 0;

    while (true) {
      if (run.stopped) return false;
      if (run.queue.isEmpty && nextFetch == null) {
        if (run.ended) return true;
        await run.waitForItem();
        continue;
      }

      // Fetch current sentence (or await the one started while the prior
      // sentence was playing aloud).
      final Future<HubSpeechAudio> currentFetch;
      if (nextFetch != null) {
        currentFetch = nextFetch;
        nextFetch = null;
      } else {
        final text = run.queue.removeFirst();
        currentFetch = _fetchOne(run, text, voice);
      }

      final HubSpeechAudio audio;
      try {
        audio = await currentFetch;
      } on HubException catch (e) {
        if (run.stopped || e.isCancelled) return false;
        AppLog.error(
          '${DateTime.now()} speak sentence failed: code=${e.code}',
          tag: _tag,
        );
        run.onError?.call(e);
        run.stopped = true;
        return false;
      } catch (e) {
        if (run.stopped) return false;
        AppLog.error('${DateTime.now()} speak unexpected error: $e', tag: _tag);
        run.onError?.call(
          const HubException(
            code: 'speech_unavailable',
            message: 'Speech playback failed.',
            speakable: "Speech isn't working right now.",
          ),
        );
        run.stopped = true;
        return false;
      }

      if (run.stopped) return false;

      // Current WAV is now local — the Mac voice slot is free! If another
      // sentence is already queued, begin synthesising it while we play this
      // one aloud (at most one Mac job in flight at any instant).
      if (run.queue.isNotEmpty && !run.stopped) {
        final nextText = run.queue.removeFirst();
        nextFetch = _fetchOne(run, nextText, voice);
        // Prevent unhandled async errors if stop() interrupts playback first.
        unawaited(nextFetch.then<void>((_) {}, onError: (_) {}));
      }

      run.onSentencePlaying?.call(index);
      index++;
      final completed = await _audioPlayer.playBytes(
        audio.bytes,
        contentType: audio.contentType,
      );
      if (run.stopped || !completed) {
        run.cancelActiveFetch();
        return false;
      }
    }
  }

  Future<HubSpeechAudio> _fetchOne(
    _SpeechRun run,
    String text,
    String? voice,
  ) {
    final token = CancelToken();
    run.activeToken = token;
    return _client
        .speak(text, voice: voice, cancelToken: token)
        .whenComplete(() {
      if (run.activeToken == token) {
        run.activeToken = null;
      }
    });
  }
}

class _SpeechRun {
  _SpeechRun({
    this.onSentencePlaying,
    this.onError,
    this.onIdle,
  });

  final void Function(int index)? onSentencePlaying;
  final void Function(HubException error)? onError;
  final void Function()? onIdle;

  final Queue<String> queue = Queue<String>();
  bool ended = false;
  bool stopped = false;
  CancelToken? activeToken;
  Completer<void>? _waiter;
  late Future<bool> done;

  void wake() {
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) {
      w.complete();
    }
  }

  Future<void> waitForItem() {
    _waiter ??= Completer<void>();
    return _waiter!.future;
  }

  void cancelActiveFetch() {
    final token = activeToken;
    activeToken = null;
    if (token != null && !token.isCancelled) {
      token.cancel('speech_stopped');
    }
  }
}
