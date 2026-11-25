import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:even_companion/services/hub_speech_player.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/office_hub_config.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeAudioPlayer implements AudioBytesPlayer {
  final List<(int, String)> played = <(int, String)>[];
  bool stopCalled = false;
  Completer<bool>? holdCurrent;

  @override
  Future<bool> playBytes(Uint8List bytes, {required String contentType}) async {
    played.add((bytes.length, contentType));
    final hold = holdCurrent;
    if (hold != null) {
      return hold.future;
    }
    return true;
  }

  @override
  Future<void> stop() async {
    stopCalled = true;
    final hold = holdCurrent;
    if (hold != null && !hold.isCompleted) {
      hold.complete(false);
    }
  }
}

class _CountingSpeakAdapter implements HttpClientAdapter {
  _CountingSpeakAdapter({this.failSpeakWith});

  final int? failSpeakWith;
  int inFlightSpeak = 0;
  int maxConcurrentSpeak = 0;
  final List<String> spokenTexts = <String>[];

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
    if (options.path == '/v1/voice/voices') {
      return ResponseBody.fromString(
        jsonEncode({'default': 'Samantha', 'voices': ['Samantha']}),
        200,
        headers: {Headers.contentTypeHeader: ['application/json']},
      );
    }
    if (options.path == '/v1/voice/speak') {
      inFlightSpeak++;
      if (inFlightSpeak > maxConcurrentSpeak) {
        maxConcurrentSpeak = inFlightSpeak;
      }
      try {
        final req = jsonDecode(utf8.decode(chunks)) as Map<String, dynamic>;
        spokenTexts.add(req['text'] as String);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        if (failSpeakWith != null) {
          return ResponseBody.fromString(
            jsonEncode({
              'error': {
                'code': failSpeakWith == 429 ? 'busy' : 'speech_unavailable',
                'message': 'failed',
                'speakable': 'Speech busy.',
              },
            }),
            failSpeakWith!,
            headers: {Headers.contentTypeHeader: ['application/json']},
          );
        }
        return ResponseBody.fromBytes(
          Uint8List.fromList([1, 2, 3, 4]),
          200,
          headers: {Headers.contentTypeHeader: ['audio/wav']},
        );
      } finally {
        inFlightSpeak--;
      }
    }
    throw StateError('Unexpected ${options.path}');
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  OfficeHubConfig config() => const OfficeHubConfig(
        baseUrl: 'https://hub.test:9448',
        usingRuntimeBaseUrl: false,
        speakReplies: true,
        preferredVoice: 'bm_george', // stale Kokoro voice must resolve to Samantha
      );

  test('plays sentences in order with at most 1 Mac speak request in flight', () async {
    final adapter = _CountingSpeakAdapter();
    final dio = Dio(BaseOptions(baseUrl: 'https://hub.test:9448'))
      ..httpClientAdapter = adapter;
    final audio = _FakeAudioPlayer();
    final player = HubSpeechPlayer(
      client: OfficeHubClient(dio: dio, configResolver: config),
      audioPlayer: audio,
      configResolver: config,
    );

    final done = player.begin();
    player.enqueue('First sentence.');
    player.enqueue('Second sentence.');
    player.enqueue('Third sentence.');
    player.finish();

    expect(await done, isTrue);
    expect(adapter.spokenTexts, ['First sentence.', 'Second sentence.', 'Third sentence.']);
    expect(adapter.maxConcurrentSpeak, 1);
    expect(audio.played.length, 3);
    expect(audio.played.every((e) => e.$2 == 'audio/wav'), isTrue);
  });

  test('reports busy error once and stops without retrying', () async {
    final adapter = _CountingSpeakAdapter(failSpeakWith: 429);
    final dio = Dio(BaseOptions(baseUrl: 'https://hub.test:9448'))
      ..httpClientAdapter = adapter;
    final audio = _FakeAudioPlayer();
    final player = HubSpeechPlayer(
      client: OfficeHubClient(dio: dio, configResolver: config),
      audioPlayer: audio,
      configResolver: config,
    );

    HubException? caught;
    final done = player.begin(onError: (e) => caught = e);
    player.enqueue('Hello.');
    player.enqueue('Never sent.');
    player.finish();

    expect(await done, isFalse);
    expect(caught?.isBusy, isTrue);
    expect(adapter.spokenTexts, ['Hello.']);
    expect(audio.played, isEmpty);
  });

  test('stop() interrupts active WAV playback immediately', () async {
    final adapter = _CountingSpeakAdapter();
    final dio = Dio(BaseOptions(baseUrl: 'https://hub.test:9448'))
      ..httpClientAdapter = adapter;
    final audio = _FakeAudioPlayer()..holdCurrent = Completer<bool>();
    final player = HubSpeechPlayer(
      client: OfficeHubClient(dio: dio, configResolver: config),
      audioPlayer: audio,
      configResolver: config,
    );

    final playing = Completer<void>();
    final done = player.begin(
      onSentencePlaying: (_) {
        if (!playing.isCompleted) playing.complete();
      },
    );
    player.enqueue('Sentence one.');
    player.enqueue('Sentence two.');
    player.finish();

    await playing.future;
    await player.stop();

    expect(await done, isFalse);
    expect(audio.stopCalled, isTrue);
    expect(audio.played.length, 1);
  });
}
