import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:even_companion/services/hub_speech_player.dart';
import 'package:even_companion/services/office_conversation_session.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/office_hub_config.dart';
import 'package:flutter_test/flutter_test.dart';

class _NoopAudioPlayer implements AudioBytesPlayer {
  int stopCount = 0;

  @override
  Future<bool> playBytes(Uint8List bytes, {required String contentType}) async =>
      true;

  @override
  Future<void> stop() async {
    stopCount++;
  }
}

class _SessionAdapter implements HttpClientAdapter {
  final List<String> calls = <String>[];
  final List<Map<String, dynamic>> conversePayloads = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> cancelPayloads = <Map<String, dynamic>>[];
  bool failTranscribe = false;
  bool holdSecondTurn = false;
  Completer<void>? turnStartedSignal;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final chunks = <int>[];
    if (requestStream != null) {
      await for (final c in requestStream) {
        chunks.addAll(c);
      }
    }
    calls.add('${options.method} ${options.path}');

    if (options.path == '/v1/voice/transcribe') {
      if (failTranscribe) {
        return ResponseBody.fromString(
          jsonEncode({
            'error': {
              'code': 'speech_unavailable',
              'message': 'Mac offline',
              'speakable': "Speech isn't working right now.",
            },
          }),
          503,
          headers: {Headers.contentTypeHeader: ['application/json']},
        );
      }
      return ResponseBody.fromString(
        jsonEncode({
          'text': 'What is waiting on me?',
          'duration_ms': 1000,
          'elapsed_ms': 200,
          'model': 'whisper-large-v3-turbo-mlx',
        }),
        200,
        headers: {Headers.contentTypeHeader: ['application/json']},
      );
    }

    if (options.path == '/v1/converse') {
      final body = jsonDecode(utf8.decode(chunks)) as Map<String, dynamic>;
      conversePayloads.add(body);
      final sessionId = (body['session_id'] as String?) ?? 's-session-1';
      final isNew = body['session_id'] == null;
      final turnId = 'u-${conversePayloads.length}';

      if (holdSecondTurn && conversePayloads.length >= 2) {
        final controller = StreamController<Uint8List>();
        controller.add(
          Uint8List.fromList(
            utf8.encode(
              'event: turn\ndata: {"session_id":"$sessionId","session_new":false,"turn_id":"$turnId"}\n\n',
            ),
          ),
        );
        turnStartedSignal?.complete();
        cancelFuture?.then((_) {
          if (!controller.isClosed) controller.close();
        });
        return ResponseBody(
          controller.stream,
          200,
          headers: {Headers.contentTypeHeader: ['text/event-stream']},
        );
      }

      final sse = [
        'event: turn\ndata: {"session_id":"$sessionId","session_new":$isNew,"turn_id":"$turnId"}\n\n',
        'event: sentence\ndata: {"index":0,"text":"Reply $turnId.","speak":"Reply $turnId.","grounding":"data","sources":["board"]}\n\n',
        'event: final\ndata: {"session_id":"$sessionId","session_new":$isNew,"turn_id":"$turnId","text":"Reply $turnId.","speak":"Reply $turnId.","sentences":[{"index":0,"text":"Reply $turnId.","speak":"Reply $turnId.","grounding":"data","sources":["board"]}],"grounding":"data","provenance":[],"route":{"kind":"views","views":["board"]},"interrupted":false,"model":"qwen2.5:7b","timings_ms":{"total":100}}\n\n',
      ].join();
      return ResponseBody.fromString(
        sse,
        200,
        headers: {Headers.contentTypeHeader: ['text/event-stream']},
      );
    }

    if (options.path == '/v1/converse/cancel') {
      cancelPayloads.add(jsonDecode(utf8.decode(chunks)) as Map<String, dynamic>);
      return ResponseBody.fromString('{"cancelled":true}', 200, headers: {
        Headers.contentTypeHeader: ['application/json'],
      });
    }

    if (options.path.startsWith('/v1/sessions/') && options.method == 'DELETE') {
      return ResponseBody.fromString('{"deleted":true}', 200, headers: {
        Headers.contentTypeHeader: ['application/json'],
      });
    }

    throw StateError('Unexpected ${options.method} ${options.path}');
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  OfficeHubConfig config() => const OfficeHubConfig(
        baseUrl: 'https://hub.test:9448',
        usingRuntimeBaseUrl: false,
        speakReplies: false,
        preferredVoice: '',
      );

  test('follow-up turns preserve hub session_id and resetSession deletes it', () async {
    final adapter = _SessionAdapter();
    final dio = Dio(BaseOptions(baseUrl: 'https://hub.test:9448'))
      ..httpClientAdapter = adapter;
    final client = OfficeHubClient(dio: dio, configResolver: config);
    final session = OfficeConversationSession(
      logTag: 'Test',
      client: client,
      speechPlayer: HubSpeechPlayer(
        client: client,
        audioPlayer: _NoopAudioPlayer(),
        configResolver: config,
      ),
      configResolver: config,
    );

    final first = await session.submitText("What's waiting on me?");
    expect(first?.sessionId, 's-session-1');
    expect(adapter.conversePayloads[0]['session_id'], isNull);

    final second = await session.submitText('Tell me about the second one');
    expect(second?.sessionId, 's-session-1');
    expect(adapter.conversePayloads[1]['session_id'], 's-session-1');

    await session.resetSession();
    // Allow unawaited DELETE to run.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(adapter.calls, contains('DELETE /v1/sessions/s-session-1'));
    expect(session.hubSessionId, isNull);
  });

  test('cancelActiveTurn aborts stream and sends POST /v1/converse/cancel', () async {
    final adapter = _SessionAdapter()
      ..holdSecondTurn = true
      ..turnStartedSignal = Completer<void>();
    final dio = Dio(BaseOptions(baseUrl: 'https://hub.test:9448'))
      ..httpClientAdapter = adapter;
    final client = OfficeHubClient(dio: dio, configResolver: config);
    final session = OfficeConversationSession(
      logTag: 'Test',
      client: client,
      speechPlayer: HubSpeechPlayer(
        client: client,
        audioPlayer: _NoopAudioPlayer(),
        configResolver: config,
      ),
      configResolver: config,
    );

    await session.submitText('First turn');
    final inFlight = session.submitText('Slow follow-up');
    final inFlightError = inFlight.then<Object?>((_) => null, onError: (Object e) => e);
    await adapter.turnStartedSignal!.future;
    await Future<void>.delayed(const Duration(milliseconds: 15));

    final cancelled = await session.cancelActiveTurn();
    expect(cancelled, isTrue);
    expect(adapter.cancelPayloads, [
      {'session_id': 's-session-1', 'turn_id': 'u-2'},
    ]);

    final err = await inFlightError;
    expect(err, isA<HubException>().having((e) => e.isCancelled, 'isCancelled', isTrue));
  });

  test('submitWavFile deletes temporary WAV even when transcribe fails', () async {
    final adapter = _SessionAdapter()..failTranscribe = true;
    final dio = Dio(BaseOptions(baseUrl: 'https://hub.test:9448'))
      ..httpClientAdapter = adapter;
    final client = OfficeHubClient(dio: dio, configResolver: config);
    final session = OfficeConversationSession(
      logTag: 'Test',
      client: client,
      speechPlayer: HubSpeechPlayer(
        client: client,
        audioPlayer: _NoopAudioPlayer(),
        configResolver: config,
      ),
      configResolver: config,
    );

    final tmpDir = await Directory.systemTemp.createTemp('even_wav_test_');
    final wavFile = File('${tmpDir.path}/sample.wav');
    await wavFile.writeAsBytes(Uint8List(80));
    expect(await wavFile.exists(), isTrue);

    await expectLater(
      session.submitWavFile(wavFile.path),
      throwsA(isA<HubException>().having((e) => e.isSpeechUnavailable, 'speech_unavailable', isTrue)),
    );
    expect(await wavFile.exists(), isFalse);
    await tmpDir.delete(recursive: true);
  });
}
