import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:even_companion/services/app_log.dart';
import 'package:even_companion/services/office_hub_config.dart';

/// Health snapshot from `GET /healthz`.
class HubHealth {
  const HubHealth({
    required this.service,
    required this.version,
    required this.commit,
    required this.ready,
    required this.startedAt,
  });

  final String service;
  final String version;
  final String? commit;
  final bool ready;
  final String? startedAt;

  factory HubHealth.fromJson(Map<String, dynamic> json) {
    return HubHealth(
      service: (json['service'] as String?) ?? 'companion-hub',
      version: (json['version'] as String?) ?? '',
      commit: json['commit'] as String?,
      ready: json['ready'] == true,
      startedAt: json['started_at'] as String?,
    );
  }
}

/// Identity & authorisation snapshot from `GET /v1/whoami`.
class HubIdentity {
  const HubIdentity({
    required this.authenticated,
    required this.login,
    required this.device,
    required this.deviceId,
    required this.via,
    required this.scopes,
    required this.reason,
  });

  final bool authenticated;
  final String? login;
  final String? device;
  final String? deviceId;
  final String via;
  final List<String> scopes;
  final String? reason;

  bool get canConverse => authenticated && scopes.contains('converse');
  bool get canRead => authenticated && scopes.contains('read');
  bool get hasSensitive => authenticated && scopes.contains('sensitive');

  factory HubIdentity.fromJson(Map<String, dynamic> json) {
    final rawScopes = json['scopes'];
    final scopes = rawScopes is List
        ? rawScopes.whereType<String>().toList(growable: false)
        : const <String>[];
    return HubIdentity(
      authenticated: json['authenticated'] == true,
      login: json['login'] as String?,
      device: json['device'] as String?,
      deviceId: json['device_id'] as String?,
      via: (json['via'] as String?) ?? 'none',
      scopes: scopes,
      reason: json['reason'] as String?,
    );
  }
}

/// Supported speech voices from `GET /v1/voice/voices`.
class HubVoices {
  const HubVoices({
    required this.defaultVoice,
    required this.voices,
  });

  final String defaultVoice;
  final List<String> voices;

  factory HubVoices.fromJson(Map<String, dynamic> json) {
    final raw = json['voices'];
    final voices = raw is List
        ? raw.whereType<String>().where((v) => v.trim().isNotEmpty).toList(growable: false)
        : const <String>[];
    final def = (json['default'] as String?)?.trim() ?? '';
    return HubVoices(
      defaultVoice: def.isNotEmpty ? def : (voices.isNotEmpty ? voices.first : ''),
      voices: voices,
    );
  }

  /// Resolves a user preference against the hub's currently advertised voices.
  /// Stale choices (e.g. old Kokoro voices when Mac queue mode is active) fall
  /// back to the hub's default voice rather than failing or requesting a dead
  /// voice.
  String resolveVoice(String? preferred) {
    final trimmed = preferred?.trim() ?? '';
    if (trimmed.isNotEmpty && voices.contains(trimmed)) {
      return trimmed;
    }
    return defaultVoice;
  }
}

/// One sentence emitted by `POST /v1/converse`.
class HubSentence {
  const HubSentence({
    required this.index,
    required this.text,
    required this.speak,
    required this.grounding,
    required this.sources,
    this.threadTitle,
    this.detailLabel,
    this.detailText,
  });

  final int index;
  final String text;
  final String speak;

  /// One of `data`, `chat`, `summary`, `system`, `unverified` (unknown values
  /// preserved verbatim per contract forward-compatibility rules).
  final String grounding;
  final List<String> sources;

  /// Set on `summary` sentences (`thread.title`).
  final String? threadTitle;

  /// Optional screen-only detail (`detail.label`, `detail.text`), never spoken.
  final String? detailLabel;
  final String? detailText;

  bool get hasDetail =>
      detailText != null && detailText!.trim().isNotEmpty;

  factory HubSentence.fromJson(Map<String, dynamic> json) {
    final rawSources = json['sources'];
    final sources = rawSources is List
        ? rawSources.whereType<String>().toList(growable: false)
        : const <String>[];
    final thread = json['thread'];
    final threadTitle = thread is Map ? thread['title'] as String? : null;
    final detail = json['detail'];
    final detailLabel = detail is Map ? detail['label'] as String? : null;
    final detailText = detail is Map ? detail['text'] as String? : null;
    return HubSentence(
      index: (json['index'] as num?)?.toInt() ?? 0,
      text: (json['text'] as String?) ?? '',
      speak: (json['speak'] as String?) ?? '',
      grounding: (json['grounding'] as String?) ?? 'system',
      sources: sources,
      threadTitle: threadTitle,
      detailLabel: detailLabel,
      detailText: detailText,
    );
  }
}

/// Provenance entry on a `final` converse payload.
class HubProvenance {
  const HubProvenance({
    required this.source,
    required this.status,
    this.fetchedAt,
    this.sourceTime,
    this.ageS,
  });

  final String source;
  final String status;
  final String? fetchedAt;
  final String? sourceTime;
  final int? ageS;

  factory HubProvenance.fromJson(Map<String, dynamic> json) {
    return HubProvenance(
      source: (json['source'] as String?) ?? '',
      status: (json['status'] as String?) ?? 'unknown',
      fetchedAt: json['fetched_at'] as String?,
      sourceTime: json['source_time'] as String?,
      ageS: (json['age_s'] as num?)?.round(),
    );
  }
}

/// Terminal `final` object from `POST /v1/converse`.
class HubTurnResult {
  const HubTurnResult({
    required this.sessionId,
    required this.sessionNew,
    required this.turnId,
    required this.text,
    required this.speak,
    required this.sentences,
    required this.grounding,
    required this.provenance,
    required this.routeKind,
    required this.routeViews,
    required this.interrupted,
    this.model,
    this.timingsMs = const <String, int?>{},
  });

  final String sessionId;
  final bool sessionNew;
  final String turnId;
  final String text;
  final String speak;
  final List<HubSentence> sentences;
  final String grounding;
  final List<HubProvenance> provenance;
  final String routeKind;
  final List<String> routeViews;
  final bool interrupted;
  final String? model;
  final Map<String, int?> timingsMs;

  factory HubTurnResult.fromJson(Map<String, dynamic> json) {
    final rawSentences = json['sentences'];
    final sentences = rawSentences is List
        ? rawSentences
            .whereType<Map>()
            .map((m) => HubSentence.fromJson(m.cast<String, dynamic>()))
            .toList(growable: false)
        : const <HubSentence>[];
    final rawProv = json['provenance'];
    final provenance = rawProv is List
        ? rawProv
            .whereType<Map>()
            .map((m) => HubProvenance.fromJson(m.cast<String, dynamic>()))
            .toList(growable: false)
        : const <HubProvenance>[];
    final route = json['route'];
    final routeKind =
        route is Map ? (route['kind'] as String?) ?? 'none' : 'none';
    final rawViews = route is Map ? route['views'] : null;
    final routeViews = rawViews is List
        ? rawViews.whereType<String>().toList(growable: false)
        : const <String>[];
    final rawTimings = json['timings_ms'];
    final timings = <String, int?>{};
    if (rawTimings is Map) {
      for (final entry in rawTimings.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        timings[key] = value is num ? value.toInt() : null;
      }
    }
    return HubTurnResult(
      sessionId: (json['session_id'] as String?) ?? '',
      sessionNew: json['session_new'] == true,
      turnId: (json['turn_id'] as String?) ?? '',
      text: (json['text'] as String?) ?? '',
      speak: (json['speak'] as String?) ?? '',
      sentences: sentences,
      grounding: (json['grounding'] as String?) ?? 'system',
      provenance: provenance,
      routeKind: routeKind,
      routeViews: routeViews,
      interrupted: json['interrupted'] == true,
      model: json['model'] as String?,
      timingsMs: timings,
    );
  }
}

/// Transcription result from `POST /v1/voice/transcribe`.
class HubTranscriptResult {
  const HubTranscriptResult({
    required this.text,
    required this.durationMs,
    required this.elapsedMs,
    required this.model,
  });

  final String text;
  final int durationMs;
  final int elapsedMs;
  final String model;

  factory HubTranscriptResult.fromJson(Map<String, dynamic> json) {
    return HubTranscriptResult(
      text: ((json['text'] as String?) ?? '').trim(),
      durationMs: (json['duration_ms'] as num?)?.toInt() ?? 0,
      elapsedMs: (json['elapsed_ms'] as num?)?.toInt() ?? 0,
      model: (json['model'] as String?) ?? '',
    );
  }
}

/// Synthesised audio bytes from `POST /v1/voice/speak`.
class HubSpeechAudio {
  const HubSpeechAudio({
    required this.bytes,
    required this.contentType,
  });

  final Uint8List bytes;

  /// `audio/wav` in Mac queue mode, or `audio/mpeg` in direct Speaches mode.
  final String contentType;

  bool get isWav => contentType.toLowerCase().contains('wav');
}

/// Structured contract/transport error from the Office hub.
class HubException implements Exception {
  const HubException({
    required this.code,
    required this.message,
    this.speakable,
    this.reason,
    this.statusCode,
    this.afterStreamStarted = false,
  });

  final String code;
  final String message;
  final String? speakable;
  final String? reason;
  final int? statusCode;
  final bool afterStreamStarted;

  bool get isBusy => code == 'busy' || statusCode == 429;
  bool get isAuth =>
      code == 'unauthorised' ||
      code == 'forbidden' ||
      statusCode == 401 ||
      statusCode == 403;
  bool get isSpeechUnavailable => code == 'speech_unavailable';
  bool get isBrainUnavailable => code == 'brain_unavailable';
  bool get isCancelled => code == 'cancelled' || code == 'interrupted';
  bool get isNetwork => code == 'network';
  bool get isTimeout => code == 'timeout' || code == 'no_response';

  @override
  String toString() => 'HubException($code${statusCode == null ? '' : ' http=$statusCode'}): $message';
}

/// Events yielded by [OfficeHubClient.converseStream].
sealed class HubTurnEvent {
  const HubTurnEvent();
}

class HubTurnStarted extends HubTurnEvent {
  const HubTurnStarted({
    required this.sessionId,
    required this.sessionNew,
    required this.turnId,
    this.startedAt,
  });

  final String sessionId;
  final bool sessionNew;
  final String turnId;
  final String? startedAt;
}

class HubTurnStatus extends HubTurnEvent {
  const HubTurnStatus({
    required this.phase,
    this.source,
  });

  /// `queued`, `warming`, `thinking`, or `reading`.
  final String phase;
  final String? source;
}

class HubTurnSentence extends HubTurnEvent {
  const HubTurnSentence(this.sentence);

  final HubSentence sentence;
}

class HubTurnFinal extends HubTurnEvent {
  const HubTurnFinal(this.result);

  final HubTurnResult result;
}

class HubTurnError extends HubTurnEvent {
  const HubTurnError(this.error);

  final HubException error;
}

/// Incremental SSE parser matching `docs/hub-contract.md` and `web/js/hub.js`.
///
/// Handles CRLF, LF, or CR line endings split across arbitrary chunk
/// boundaries. Only dispatches complete frames ended by a blank line; ignores
/// `: comment` pings.
class HubSseParser {
  HubSseParser(this.onFrame);

  /// Return `false` to stop parsing immediately (e.g. after `final`/`error`).
  final bool Function(String eventName, String data) onFrame;

  String _buffer = '';
  String _eventName = '';
  final List<String> _dataLines = <String>[];

  bool push(String chunk) {
    _buffer += chunk;
    var start = 0;
    while (true) {
      var i = start;
      final len = _buffer.length;
      while (i < len && _buffer.codeUnitAt(i) != 10 && _buffer.codeUnitAt(i) != 13) {
        i++;
      }
      if (i >= len) {
        break;
      }
      // A trailing CR may be the first half of CRLF split across chunks.
      if (_buffer.codeUnitAt(i) == 13 && i + 1 >= len) {
        break;
      }
      final line = _buffer.substring(start, i);
      final isCrlf =
          _buffer.codeUnitAt(i) == 13 && _buffer.codeUnitAt(i + 1) == 10;
      start = i + (isCrlf ? 2 : 1);
      if (!_handleLine(line)) {
        _buffer = '';
        return false;
      }
    }
    _buffer = _buffer.substring(start);
    return true;
  }

  void finish() {
    if (_buffer.endsWith('\r')) {
      push('\n');
    }
    _buffer = '';
    _eventName = '';
    _dataLines.clear();
  }

  bool _handleLine(String line) {
    if (line.isEmpty) {
      final name = _eventName.isEmpty ? 'message' : _eventName;
      final data = _dataLines.join('\n');
      _eventName = '';
      _dataLines.clear();
      if (data.isEmpty) {
        return true;
      }
      return onFrame(name, data);
    }
    if (line.startsWith(':')) {
      return true;
    }
    final colon = line.indexOf(':');
    final field = colon == -1 ? line : line.substring(0, colon);
    var value = colon == -1 ? '' : line.substring(colon + 1);
    if (value.startsWith(' ')) {
      value = value.substring(1);
    }
    if (field == 'event') {
      _eventName = value;
    } else if (field == 'data') {
      _dataLines.add(value);
    }
    return true;
  }
}

/// Client for the shared Office Companion hub (`docs/hub-contract.md`).
///
/// Rules enforced here:
/// - Never retries `/v1/converse`, `/v1/voice/transcribe`, or `/v1/voice/speak`.
/// - Never attaches an `Authorization` header (Tailscale Serve device auth).
/// - Refuses redirects (`followRedirects: false`).
/// - Never logs user utterances, transcripts, source titles, summaries or audio.
class OfficeHubClient {
  OfficeHubClient({
    Dio? dio,
    OfficeHubConfig Function()? configResolver,
    Duration firstByteTimeout = const Duration(seconds: 10),
  })  : _injectedDio = dio,
        _configResolver = configResolver ?? OfficeHubConfig.resolve,
        _firstByteTimeout = firstByteTimeout;

  static const _tag = 'OfficeHub';
  static const int maxAudioBytes = 10 * 1024 * 1024;
  static const int maxSpeakChars = 600;
  static const int maxConverseChars = 2000;

  static OfficeHubClient? _instance;
  static OfficeHubClient get get => _instance ??= OfficeHubClient();

  final Dio? _injectedDio;
  final OfficeHubConfig Function() _configResolver;
  final Duration _firstByteTimeout;

  OfficeHubConfig _requireConfig() {
    final config = _configResolver();
    if (!config.isConfigured) {
      throw const HubException(
        code: 'bad_request',
        message: 'Office hub URL is not configured.',
        speakable: 'The office hub address is not set.',
      );
    }
    return config;
  }

  Dio _clientFor(
    OfficeHubConfig config, {
    required Duration receiveTimeout,
    Duration? sendTimeout,
  }) {
    if (_injectedDio != null) {
      return _injectedDio;
    }
    return Dio(
      BaseOptions(
        baseUrl: config.baseUrl,
        connectTimeout: OfficeHubConfig.connectTimeout,
        receiveTimeout: receiveTimeout,
        sendTimeout: sendTimeout ?? receiveTimeout,
        followRedirects: false,
        maxRedirects: 0,
        validateStatus: (status) => status != null && status >= 200 && status < 300,
        headers: const <String, Object>{
          'Cache-Control': 'no-store',
        },
      ),
    );
  }

  Future<HubHealth> healthz({CancelToken? cancelToken}) async {
    final config = _requireConfig();
    final dio = _clientFor(
      config,
      receiveTimeout: OfficeHubConfig.controlTimeout,
    );
    try {
      final response = await dio.get<dynamic>(
        '/healthz',
        cancelToken: cancelToken,
      );
      final map = _asJsonMap(response.data);
      return HubHealth.fromJson(map);
    } on DioException catch (e) {
      throw _mapDioException(e);
    }
  }

  Future<HubIdentity> whoami({CancelToken? cancelToken}) async {
    final config = _requireConfig();
    final dio = _clientFor(
      config,
      receiveTimeout: OfficeHubConfig.controlTimeout,
    );
    try {
      final response = await dio.get<dynamic>(
        '/v1/whoami',
        cancelToken: cancelToken,
      );
      final map = _asJsonMap(response.data);
      return HubIdentity.fromJson(map);
    } on DioException catch (e) {
      throw _mapDioException(e);
    }
  }

  /// Best-effort warm-up (`POST /v1/warm`). Never throws; logs only failures.
  Future<void> warm({CancelToken? cancelToken}) async {
    try {
      final config = _requireConfig();
      final dio = _clientFor(
        config,
        receiveTimeout: OfficeHubConfig.controlTimeout,
      );
      await dio.post<dynamic>(
        '/v1/warm',
        cancelToken: cancelToken,
      );
      AppLog.debug('${DateTime.now()} warm requested', tag: _tag);
    } catch (e) {
      AppLog.debug('${DateTime.now()} warm skipped/failed: $e', tag: _tag);
    }
  }

  Future<HubVoices> voices({CancelToken? cancelToken}) async {
    final config = _requireConfig();
    final dio = _clientFor(
      config,
      receiveTimeout: OfficeHubConfig.controlTimeout,
    );
    try {
      final response = await dio.get<dynamic>(
        '/v1/voice/voices',
        cancelToken: cancelToken,
      );
      final map = _asJsonMap(response.data);
      final parsed = HubVoices.fromJson(map);
      AppLog.info(
        '${DateTime.now()} voices fetched: count=${parsed.voices.length} default=${parsed.defaultVoice}',
        tag: _tag,
      );
      return parsed;
    } on DioException catch (e) {
      throw _mapDioException(e);
    }
  }

  Future<HubTranscriptResult> transcribeFile(
    String filePath, {
    CancelToken? cancelToken,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw const HubException(
        code: 'bad_request',
        message: 'Recorded audio file not found.',
        speakable: "I couldn't find that recording.",
      );
    }
    final bytes = await file.readAsBytes();
    return transcribeWav(bytes, cancelToken: cancelToken);
  }

  /// Sends raw 16-bit PCM WAV bytes to `POST /v1/voice/transcribe`.
  /// Never retries automatically.
  Future<HubTranscriptResult> transcribeWav(
    Uint8List wavBytes, {
    CancelToken? cancelToken,
  }) async {
    if (wavBytes.length <= 44) {
      throw const HubException(
        code: 'bad_request',
        message: 'Recorded audio is empty.',
        speakable: "I didn't catch any audio.",
      );
    }
    if (wavBytes.length > maxAudioBytes) {
      throw const HubException(
        code: 'too_large',
        message: 'Audio is larger than 10 MB.',
        speakable: 'That recording was too long for me.',
      );
    }

    final config = _requireConfig();
    final dio = _clientFor(
      config,
      receiveTimeout: OfficeHubConfig.voiceReceiveTimeout,
      sendTimeout: const Duration(seconds: 20),
    );
    final sw = Stopwatch()..start();
    try {
      final response = await dio.post<dynamic>(
        '/v1/voice/transcribe',
        data: Stream<List<int>>.fromIterable(<List<int>>[wavBytes]),
        cancelToken: cancelToken,
        options: Options(
          contentType: 'audio/wav',
          headers: <String, Object>{
            Headers.contentLengthHeader: wavBytes.length,
          },
        ),
      );
      final map = _asJsonMap(response.data);
      final result = HubTranscriptResult.fromJson(map);
      AppLog.info(
        '${DateTime.now()} transcribe ok: bytes=${wavBytes.length} durationMs=${result.durationMs} elapsedMs=${sw.elapsedMilliseconds} model=${result.model} chars=${result.text.length}',
        tag: _tag,
      );
      return result;
    } on DioException catch (e) {
      final mapped = _mapDioException(e);
      AppLog.error(
        '${DateTime.now()} transcribe failed: code=${mapped.code} http=${mapped.statusCode} elapsedMs=${sw.elapsedMilliseconds}',
        tag: _tag,
      );
      throw mapped;
    }
  }

  /// Synthesises one sentence via `POST /v1/voice/speak`.
  /// Returns WAV (`audio/wav`) in Mac queue mode or MP3 (`audio/mpeg`) in
  /// direct mode. Never retries automatically.
  Future<HubSpeechAudio> speak(
    String text, {
    String? voice,
    CancelToken? cancelToken,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const HubException(
        code: 'bad_request',
        message: 'Cannot speak empty text.',
      );
    }
    final bounded = trimmed.length <= maxSpeakChars
        ? trimmed
        : trimmed.substring(0, maxSpeakChars).trimRight();

    final config = _requireConfig();
    final dio = _clientFor(
      config,
      receiveTimeout: OfficeHubConfig.voiceReceiveTimeout,
    );
    final payload = <String, dynamic>{
      'text': bounded,
      if (voice != null && voice.trim().isNotEmpty) 'voice': voice.trim(),
    };
    final sw = Stopwatch()..start();
    try {
      final response = await dio.post<List<int>>(
        '/v1/voice/speak',
        data: jsonEncode(payload),
        cancelToken: cancelToken,
        options: Options(
          contentType: 'application/json',
          responseType: ResponseType.bytes,
        ),
      );
      final rawBytes = response.data;
      if (rawBytes == null || rawBytes.isEmpty) {
        throw const HubException(
          code: 'speech_unavailable',
          message: 'Speech returned no audio.',
          speakable: "Speech isn't working right now.",
        );
      }
      final bytes = rawBytes is Uint8List ? rawBytes : Uint8List.fromList(rawBytes);
      final contentType =
          response.headers.value(Headers.contentTypeHeader) ?? 'audio/wav';
      AppLog.info(
        '${DateTime.now()} speak ok: chars=${bounded.length} bytes=${bytes.length} type=$contentType elapsedMs=${sw.elapsedMilliseconds}',
        tag: _tag,
      );
      return HubSpeechAudio(bytes: bytes, contentType: contentType);
    } on DioException catch (e) {
      final mapped = _mapDioException(e);
      AppLog.error(
        '${DateTime.now()} speak failed: code=${mapped.code} http=${mapped.statusCode} elapsedMs=${sw.elapsedMilliseconds}',
        tag: _tag,
      );
      throw mapped;
    }
  }

  /// Streams one conversation turn via `POST /v1/converse` with `stream: true`
  /// and `client: {"kind": "even"}`.
  ///
  /// Never retries automatically. Cancelling [cancelToken] closes the HTTP
  /// stream immediately.
  Stream<HubTurnEvent> converseStream({
    required String text,
    String? sessionId,
    String mode = 'voice',
    CancelToken? cancelToken,
  }) async* {
    final trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw const HubException(
        code: 'bad_request',
        message: 'text is required.',
        speakable: "Sorry, I couldn't take that request.",
      );
    }
    final bounded = trimmed.length <= maxConverseChars
        ? trimmed
        : trimmed.substring(0, maxConverseChars);

    final config = _requireConfig();
    final dio = _clientFor(
      config,
      receiveTimeout: OfficeHubConfig.turnReceiveTimeout,
    );

    final innerCancel = CancelToken();
    var firstByteTimedOut = false;
    var streamStarted = false;
    var sawTerminal = false;

    if (cancelToken != null) {
      if (cancelToken.isCancelled) {
        innerCancel.cancel('caller_cancelled');
      } else {
        cancelToken.whenCancel.then((_) {
          if (!innerCancel.isCancelled) {
            innerCancel.cancel('caller_cancelled');
          }
        });
      }
    }

    final firstByteTimer = Timer(_firstByteTimeout, () {
      if (!streamStarted && !innerCancel.isCancelled) {
        firstByteTimedOut = true;
        innerCancel.cancel('first_byte_timeout');
      }
    });

    final payload = <String, dynamic>{
      'text': bounded,
      if (sessionId != null && sessionId.isNotEmpty) 'session_id': sessionId,
      'stream': true,
      'mode': mode == 'text' ? 'text' : 'voice',
      'client': const <String, String>{'kind': 'even'},
    };

    final sw = Stopwatch()..start();
    try {
      final response = await dio.post<ResponseBody>(
        '/v1/converse',
        data: jsonEncode(payload),
        cancelToken: innerCancel,
        options: Options(
          contentType: 'application/json',
          responseType: ResponseType.stream,
          headers: const <String, Object>{
            'Accept': 'text/event-stream',
          },
        ),
      );
      final body = response.data;
      if (body == null) {
        throw const HubException(
          code: 'internal',
          message: 'Hub returned an empty response stream.',
          speakable: 'Something went wrong on my side. Please ask again.',
        );
      }

      final pending = <HubTurnEvent>[];
      final parser = HubSseParser((name, rawData) {
        dynamic decoded;
        try {
          decoded = jsonDecode(rawData);
        } catch (_) {
          return true;
        }
        if (decoded is! Map) {
          return true;
        }
        final map = decoded.cast<String, dynamic>();
        switch (name) {
          case 'turn':
            pending.add(
              HubTurnStarted(
                sessionId: (map['session_id'] as String?) ?? '',
                sessionNew: map['session_new'] == true,
                turnId: (map['turn_id'] as String?) ?? '',
                startedAt: map['started_at'] as String?,
              ),
            );
            return true;
          case 'status':
            pending.add(
              HubTurnStatus(
                phase: (map['phase'] as String?) ?? 'thinking',
                source: map['source'] as String?,
              ),
            );
            return true;
          case 'sentence':
            pending.add(HubTurnSentence(HubSentence.fromJson(map)));
            return true;
          case 'final':
            sawTerminal = true;
            pending.add(HubTurnFinal(HubTurnResult.fromJson(map)));
            return false;
          case 'error':
            sawTerminal = true;
            pending.add(HubTurnError(_parseErrorEnvelope(map)));
            return false;
          default:
            return true;
        }
      });

      const decoder = Utf8Decoder(allowMalformed: true);
      await for (final chunk in body.stream) {
        if (chunk.isNotEmpty && !streamStarted) {
          streamStarted = true;
          firstByteTimer.cancel();
        }
        final keepGoing = parser.push(decoder.convert(chunk));
        while (pending.isNotEmpty) {
          yield pending.removeAt(0);
        }
        if (!keepGoing) {
          break;
        }
      }

      if (!sawTerminal) {
        parser.finish();
        while (pending.isNotEmpty) {
          yield pending.removeAt(0);
        }
      }

      if (!sawTerminal) {
        if (cancelToken?.isCancelled == true) {
          throw const HubException(
            code: 'cancelled',
            message: 'Turn cancelled.',
            afterStreamStarted: true,
          );
        }
        throw HubException(
          code: 'interrupted',
          message: 'Connection ended before the turn completed.',
          speakable: 'The connection dropped before the answer finished.',
          afterStreamStarted: streamStarted,
        );
      }

      AppLog.info(
        '${DateTime.now()} converse stream ended: mode=$mode elapsedMs=${sw.elapsedMilliseconds}',
        tag: _tag,
      );
    } on DioException catch (e) {
      if (firstByteTimedOut && !streamStarted) {
        throw const HubException(
          code: 'no_response',
          message: 'The hub did not start an answer within 10 seconds.',
          speakable: 'The hub did not answer in time. Please ask again.',
        );
      }
      if (cancelToken?.isCancelled == true ||
          e.type == DioExceptionType.cancel) {
        throw HubException(
          code: 'cancelled',
          message: 'Turn cancelled.',
          afterStreamStarted: streamStarted,
        );
      }
      throw _mapDioException(e, afterStreamStarted: streamStarted);
    } finally {
      firstByteTimer.cancel();
    }
  }

  /// Cancels an active turn on the hub (`POST /v1/converse/cancel`).
  Future<bool> cancelTurn({
    required String sessionId,
    String? turnId,
  }) async {
    if (sessionId.isEmpty) {
      return false;
    }
    try {
      final config = _requireConfig();
      final dio = _clientFor(
        config,
        receiveTimeout: const Duration(seconds: 5),
      );
      final response = await dio.post<dynamic>(
        '/v1/converse/cancel',
        data: jsonEncode(<String, dynamic>{
          'session_id': sessionId,
          if (turnId != null && turnId.isNotEmpty) 'turn_id': turnId,
        }),
        options: Options(contentType: 'application/json'),
      );
      final map = _asJsonMap(response.data);
      final cancelled = map['cancelled'] == true;
      AppLog.info(
        '${DateTime.now()} converse/cancel: session=$sessionId turn=${turnId ?? '-'} cancelled=$cancelled',
        tag: _tag,
      );
      return cancelled;
    } catch (e) {
      AppLog.debug('${DateTime.now()} converse/cancel failed: $e', tag: _tag);
      return false;
    }
  }

  /// Forgets a conversation session on the hub (`DELETE /v1/sessions/{id}`).
  Future<bool> forgetSession(String sessionId) async {
    if (sessionId.isEmpty) {
      return false;
    }
    try {
      final config = _requireConfig();
      final dio = _clientFor(
        config,
        receiveTimeout: const Duration(seconds: 5),
      );
      final response = await dio.delete<dynamic>(
        '/v1/sessions/${Uri.encodeComponent(sessionId)}',
      );
      final map = _asJsonMap(response.data);
      final deleted = map['deleted'] == true;
      AppLog.info(
        '${DateTime.now()} session deleted: session=$sessionId deleted=$deleted',
        tag: _tag,
      );
      return deleted;
    } catch (e) {
      AppLog.debug('${DateTime.now()} forgetSession failed: $e', tag: _tag);
      return false;
    }
  }

  Map<String, dynamic> _asJsonMap(dynamic raw) {
    if (raw is Map<String, dynamic>) {
      return raw;
    }
    if (raw is Map) {
      return raw.cast<String, dynamic>();
    }
    if (raw is String && raw.trim().isNotEmpty) {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.cast<String, dynamic>();
      }
    }
    if (raw is List<int> && raw.isNotEmpty) {
      final decoded = jsonDecode(utf8.decode(raw, allowMalformed: true));
      if (decoded is Map) {
        return decoded.cast<String, dynamic>();
      }
    }
    throw const HubException(
      code: 'internal',
      message: 'Hub returned an invalid JSON payload.',
    );
  }

  HubException _parseErrorEnvelope(
    Map<String, dynamic> map, {
    int? statusCode,
    bool afterStreamStarted = false,
  }) {
    final err = map['error'];
    if (err is Map) {
      return HubException(
        code: (err['code'] as String?) ??
            (statusCode == null ? 'internal' : 'http_$statusCode'),
        message: (err['message'] as String?) ?? 'Request failed.',
        speakable: err['speakable'] as String?,
        reason: err['reason'] as String?,
        statusCode: statusCode,
        afterStreamStarted: afterStreamStarted,
      );
    }
    return HubException(
      code: statusCode == null ? 'internal' : 'http_$statusCode',
      message: 'Request failed.',
      statusCode: statusCode,
      afterStreamStarted: afterStreamStarted,
    );
  }

  HubException _mapDioException(
    DioException e, {
    bool afterStreamStarted = false,
  }) {
    if (e.type == DioExceptionType.cancel) {
      return HubException(
        code: 'cancelled',
        message: 'Request cancelled.',
        afterStreamStarted: afterStreamStarted,
      );
    }
    final status = e.response?.statusCode;
    final rawData = e.response?.data;
    if (rawData != null) {
      try {
        Map<String, dynamic>? parsed;
        if (rawData is Map) {
          parsed = rawData.cast<String, dynamic>();
        } else if (rawData is String && rawData.trim().startsWith('{')) {
          final dec = jsonDecode(rawData);
          if (dec is Map) parsed = dec.cast<String, dynamic>();
        } else if (rawData is List<int> && rawData.isNotEmpty) {
          final dec = jsonDecode(utf8.decode(rawData, allowMalformed: true));
          if (dec is Map) parsed = dec.cast<String, dynamic>();
        }
        if (parsed != null && parsed['error'] is Map) {
          return _parseErrorEnvelope(
            parsed,
            statusCode: status,
            afterStreamStarted: afterStreamStarted,
          );
        }
      } catch (_) {}
    }

    if (status == 401) {
      return HubException(
        code: 'unauthorised',
        message: 'This device is not authorised on the hub.',
        speakable: "This device isn't allowed to talk to me.",
        statusCode: status,
        afterStreamStarted: afterStreamStarted,
      );
    }
    if (status == 403) {
      return HubException(
        code: 'forbidden',
        message: 'This device does not have permission for that request.',
        speakable: "This device isn't allowed to do that.",
        statusCode: status,
        afterStreamStarted: afterStreamStarted,
      );
    }
    if (status == 429) {
      return HubException(
        code: 'busy',
        message: 'The hub or Mac voice worker is busy.',
        speakable: "One moment. I'm still busy with the last request.",
        statusCode: status,
        afterStreamStarted: afterStreamStarted,
      );
    }
    if (status == 413) {
      return HubException(
        code: 'too_large',
        message: 'Request was too large.',
        speakable: 'That was too long for me.',
        statusCode: status,
        afterStreamStarted: afterStreamStarted,
      );
    }
    if (status == 503) {
      return HubException(
        code: 'source_unavailable',
        message: 'Hub service is temporarily unavailable.',
        statusCode: status,
        afterStreamStarted: afterStreamStarted,
      );
    }
    if (e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.sendTimeout ||
        e.type == DioExceptionType.receiveTimeout) {
      return HubException(
        code: 'timeout',
        message: 'Request to the office hub timed out.',
        speakable: 'The hub took too long to answer.',
        statusCode: status,
        afterStreamStarted: afterStreamStarted,
      );
    }
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.unknown) {
      return HubException(
        code: 'network',
        message: 'Could not reach the office hub.',
        speakable: "I can't reach the office hub right now.",
        statusCode: status,
        afterStreamStarted: afterStreamStarted,
      );
    }
    return HubException(
      code: status == null ? 'internal' : 'http_$status',
      message: status == null
          ? 'Office hub request failed.'
          : 'Office hub returned HTTP $status.',
      statusCode: status,
      afterStreamStarted: afterStreamStarted,
    );
  }
}
