import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/office_hub_config.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordedRequest {
  _RecordedRequest({
    required this.method,
    required this.path,
    required this.headers,
    required this.bodyBytes,
  });

  final String method;
  final String path;
  final Map<String, dynamic> headers;
  final Uint8List bodyBytes;

  String get bodyText => utf8.decode(bodyBytes);
}

class _FakeHttpAdapter implements HttpClientAdapter {
  _FakeHttpAdapter(this.handler);

  final Future<ResponseBody> Function(
    RequestOptions options,
    Uint8List bodyBytes,
  ) handler;

  final List<_RecordedRequest> requests = <_RecordedRequest>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final chunks = <int>[];
    if (requestStream != null) {
      await for (final chunk in requestStream) {
        chunks.addAll(chunk);
      }
    }
    final bytes = Uint8List.fromList(chunks);
    requests.add(
      _RecordedRequest(
        method: options.method,
        path: options.path,
        headers: Map<String, dynamic>.from(options.headers),
        bodyBytes: bytes,
      ),
    );
    return handler(options, bytes);
  }

  @override
  void close({bool force = false}) {}
}

OfficeHubConfig _testConfig() => const OfficeHubConfig(
      baseUrl: 'https://hub.test:9448',
      usingRuntimeBaseUrl: false,
      speakReplies: true,
      preferredVoice: '',
    );

OfficeHubClient _makeClient(_FakeHttpAdapter adapter) {
  final dio = Dio(BaseOptions(baseUrl: 'https://hub.test:9448'))
    ..httpClientAdapter = adapter;
  return OfficeHubClient(
    dio: dio,
    configResolver: _testConfig,
    firstByteTimeout: const Duration(seconds: 2),
  );
}

Uint8List _minimalWavBytes() {
  // 44-byte RIFF header + 32 bytes (16 samples) of PCM16 silence.
  final data = Uint8List(76);
  final bd = ByteData.view(data.buffer);
  data.setAll(0, ascii.encode('RIFF'));
  bd.setUint32(4, 68, Endian.little);
  data.setAll(8, ascii.encode('WAVE'));
  data.setAll(12, ascii.encode('fmt '));
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little);
  bd.setUint16(22, 1, Endian.little);
  bd.setUint32(24, 16000, Endian.little);
  bd.setUint32(28, 32000, Endian.little);
  bd.setUint16(32, 2, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  data.setAll(36, ascii.encode('data'));
  bd.setUint32(40, 32, Endian.little);
  return data;
}

void main() {
  group('HubSseParser', () {
    test('parses split chunks, CRLF/LF/CR endings, ignores comments, stops on false', () {
      final frames = <(String, String)>[];
      final parser = HubSseParser((event, data) {
        frames.add((event, data));
        return event != 'final';
      });

      expect(parser.push(': ping\r\n\r\nevent: turn\r'), isTrue);
      expect(parser.push('\ndata: {"session_id":"s-1"}\r\n\r\n'), isTrue);
      expect(
        parser.push('event: sentence\ndata: {"index":0,"text":"Hi"}\n\nevent: final\ndata: {"ok":true}\n\nevent: ignored\ndata: {}\n\n'),
        isFalse,
      );

      expect(frames.length, 3);
      expect(frames[0], ('turn', '{"session_id":"s-1"}'));
      expect(frames[1], ('sentence', '{"index":0,"text":"Hi"}'));
      expect(frames[2], ('final', '{"ok":true}'));
    });
  });

  group('OfficeHubClient voices & identity', () {
    test('fetches Mac Samantha voice list and ignores stale Kokoro selection', () async {
      final adapter = _FakeHttpAdapter((options, _) async {
        expect(options.headers.containsKey('Authorization'), isFalse);
        return ResponseBody.fromString(
          jsonEncode({'default': 'Samantha', 'voices': ['Samantha']}),
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });
      final client = _makeClient(adapter);
      final voices = await client.voices();
      expect(voices.defaultVoice, 'Samantha');
      expect(voices.voices, ['Samantha']);
      expect(voices.resolveVoice('bm_george'), 'Samantha');
      expect(voices.resolveVoice('Samantha'), 'Samantha');
      expect(voices.resolveVoice(''), 'Samantha');
    });

    test('parses /v1/whoami with scopes and device identity', () async {
      final adapter = _FakeHttpAdapter((options, _) async {
        return ResponseBody.fromString(
          jsonEncode({
            'authenticated': true,
            'login': 'eddie@example.com',
            'device': 's24-ultra',
            'device_id': 'nTEST123',
            'via': 'tailscale',
            'scopes': ['converse', 'read', 'sensitive'],
            'reason': null,
          }),
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });
      final who = await _makeClient(adapter).whoami();
      expect(who.authenticated, isTrue);
      expect(who.canConverse, isTrue);
      expect(who.hasSensitive, isTrue);
      expect(who.device, 's24-ultra');
    });
  });

  group('OfficeHubClient voice routes', () {
    test('transcribeWav posts raw audio/wav with no Authorization header', () async {
      final adapter = _FakeHttpAdapter((options, bytes) async {
        expect(options.path, '/v1/voice/transcribe');
        expect(options.contentType, 'audio/wav');
        expect(options.headers.containsKey('Authorization'), isFalse);
        expect(bytes.length, 76);
        return ResponseBody.fromString(
          jsonEncode({
            'text': "What's waiting on me?",
            'duration_ms': 1200,
            'elapsed_ms': 410,
            'model': 'whisper-large-v3-turbo-mlx',
          }),
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });

      final result = await _makeClient(adapter).transcribeWav(_minimalWavBytes());
      expect(result.text, "What's waiting on me?");
      expect(result.model, 'whisper-large-v3-turbo-mlx');
      expect(adapter.requests.length, 1);
    });

    test('transcribeWav maps 429 busy without retrying', () async {
      final adapter = _FakeHttpAdapter((_, __) async {
        return ResponseBody.fromString(
          jsonEncode({
            'error': {
              'code': 'busy',
              'message': 'The Mac voice worker is busy.',
              'speakable': 'The Mac is busy with another voice job.',
            },
          }),
          429,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });

      await expectLater(
        _makeClient(adapter).transcribeWav(_minimalWavBytes()),
        throwsA(
          isA<HubException>()
              .having((e) => e.isBusy, 'isBusy', isTrue)
              .having((e) => e.statusCode, 'statusCode', 429)
              .having((e) => e.speakable, 'speakable', contains('Mac is busy')),
        ),
      );
      expect(adapter.requests.length, 1);
    });

    test('transcribeWav maps 503 speech_unavailable without retrying', () async {
      final adapter = _FakeHttpAdapter((_, __) async {
        return ResponseBody.fromString(
          jsonEncode({
            'error': {
              'code': 'speech_unavailable',
              'message': 'The Mac voice worker is unavailable.',
              'speakable': "Speech isn't working right now.",
            },
          }),
          503,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      });

      await expectLater(
        _makeClient(adapter).transcribeWav(_minimalWavBytes()),
        throwsA(
          isA<HubException>().having(
            (e) => e.isSpeechUnavailable,
            'isSpeechUnavailable',
            isTrue,
          ),
        ),
      );
      expect(adapter.requests.length, 1);
    });

    test('speak returns WAV bytes from /v1/voice/speak', () async {
      final wav = _minimalWavBytes();
      final adapter = _FakeHttpAdapter((options, body) async {
        expect(options.path, '/v1/voice/speak');
        final decoded = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
        expect(decoded['text'], 'On the board, 2 cards are waiting on you.');
        expect(decoded['voice'], 'Samantha');
        return ResponseBody.fromBytes(
          wav,
          200,
          headers: {
            Headers.contentTypeHeader: ['audio/wav'],
          },
        );
      });

      final audio = await _makeClient(adapter).speak(
        'On the board, 2 cards are waiting on you.',
        voice: 'Samantha',
      );
      expect(audio.isWav, isTrue);
      expect(audio.bytes, wav);
    });
  });

  group('OfficeHubClient converseStream', () {
    test('streams turn, status, sentence (with detail & summary), and final', () async {
      final ssePayload = [
        'event: turn\ndata: {"session_id":"s-abc","session_new":true,"turn_id":"u-1","started_at":"2026-11-24T09:00:00.000Z"}\n\n',
        'event: status\ndata: {"phase":"reading","source":"board"}\n\n',
        'event: sentence\ndata: {"index":0,"text":"On the board, 2 cards are waiting on you.","speak":"On the board, 2 cards are waiting on you.","grounding":"data","sources":["board"]}\n\n',
        'event: sentence\ndata: {"index":1,"text":"The agent finished the build.","speak":"The agent finished the build.","grounding":"summary","sources":["thread"],"thread":{"title":"Build fix"},"detail":{"label":"Last message","text":"Full log body"}}\n\n',
        'event: final\ndata: {"session_id":"s-abc","session_new":true,"turn_id":"u-1","text":"On the board, 2 cards are waiting on you. The agent finished the build.","speak":"On the board, 2 cards are waiting on you. The agent finished the build.","sentences":[{"index":0,"text":"On the board, 2 cards are waiting on you.","speak":"On the board, 2 cards are waiting on you.","grounding":"data","sources":["board"]},{"index":1,"text":"The agent finished the build.","speak":"The agent finished the build.","grounding":"summary","sources":["thread"],"thread":{"title":"Build fix"},"detail":{"label":"Last message","text":"Full log body"}}],"grounding":"data","provenance":[{"source":"board","status":"ok","age_s":12}],"route":{"kind":"views","views":["board"]},"interrupted":false,"model":"qwen2.5:7b","timings_ms":{"total":350}}\n\n',
      ].join();

      final adapter = _FakeHttpAdapter((options, body) async {
        expect(options.path, '/v1/converse');
        final req = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
        expect(req['client'], {'kind': 'even'});
        expect(req['mode'], 'voice');
        expect(req['stream'], isTrue);
        return ResponseBody.fromString(
          ssePayload,
          200,
          headers: {
            Headers.contentTypeHeader: ['text/event-stream; charset=utf-8'],
          },
        );
      });

      final events = await _makeClient(adapter)
          .converseStream(text: "What's waiting on me?", mode: 'voice')
          .toList();

      expect(events.length, 5);
      expect(events[0], isA<HubTurnStarted>());
      expect(events[1], isA<HubTurnStatus>());
      expect(events[2], isA<HubTurnSentence>());
      final summaryEvent = events[3] as HubTurnSentence;
      expect(summaryEvent.sentence.grounding, 'summary');
      expect(summaryEvent.sentence.threadTitle, 'Build fix');
      expect(summaryEvent.sentence.detailText, 'Full log body');
      final finalEvent = events[4] as HubTurnFinal;
      expect(finalEvent.result.sessionId, 's-abc');
      expect(finalEvent.result.provenance.first.source, 'board');
      expect(finalEvent.result.provenance.first.ageS, 12);
    });

    test('throws interrupted if stream ends without final or error', () async {
      final adapter = _FakeHttpAdapter((_, __) async {
        return ResponseBody.fromString(
          'event: turn\ndata: {"session_id":"s-1","session_new":false,"turn_id":"u-9"}\n\n',
          200,
          headers: {
            Headers.contentTypeHeader: ['text/event-stream'],
          },
        );
      });

      await expectLater(
        _makeClient(adapter)
            .converseStream(text: 'Hello', sessionId: 's-1')
            .toList(),
        throwsA(
          isA<HubException>()
              .having((e) => e.code, 'code', 'interrupted')
              .having((e) => e.afterStreamStarted, 'afterStreamStarted', isTrue),
        ),
      );
      expect(adapter.requests.length, 1);
    });

    test('cancelTurn and forgetSession hit exact contract routes', () async {
      final adapter = _FakeHttpAdapter((options, body) async {
        if (options.path == '/v1/converse/cancel') {
          final map = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
          expect(map, {'session_id': 's-1', 'turn_id': 'u-2'});
          return ResponseBody.fromString('{"cancelled":true}', 200, headers: {
            Headers.contentTypeHeader: ['application/json'],
          });
        }
        if (options.path == '/v1/sessions/s-1' && options.method == 'DELETE') {
          return ResponseBody.fromString('{"deleted":true}', 200, headers: {
            Headers.contentTypeHeader: ['application/json'],
          });
        }
        throw StateError('Unexpected ${options.method} ${options.path}');
      });

      final client = _makeClient(adapter);
      expect(await client.cancelTurn(sessionId: 's-1', turnId: 'u-2'), isTrue);
      expect(await client.forgetSession('s-1'), isTrue);
    });
  });
}
