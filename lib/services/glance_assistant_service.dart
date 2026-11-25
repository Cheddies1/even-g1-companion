import 'dart:async';

import 'package:even_companion/ble_manager.dart';
import 'package:even_companion/models/chat_session_record.dart';
import 'package:even_companion/services/app_log.dart';
import 'package:even_companion/services/capture_service.dart';
import 'package:even_companion/services/chat_history_store.dart';
import 'package:even_companion/services/glasses_answer_paginator.dart';
import 'package:even_companion/services/office_conversation_session.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/phone_capture_service.dart';
import 'package:even_companion/services/proto.dart';
import 'package:even_companion/services/text_service.dart';

/// Glance-mode Quick Ask shortcut (left-hold `F5 17`/`F5 18`, or Galaxy Watch
/// `ask.start`/`ask.stop`) backed by the shared Office Companion hub.
///
/// Keeps an ephemeral 4-minute hub conversation session for follow-up asks
/// (`"tell me about the second one"`, `"more"`, etc.), then deletes the hub
/// session on inactivity expiry or mode switch.
class GlanceAssistantService {
  GlanceAssistantService._({
    OfficeConversationSession? session,
  }) : _session = session ?? OfficeConversationSession(logTag: _tag);

  static const _tag = 'GlanceAssistant';
  static const _sessionExpiry = Duration(minutes: 4);
  static const _singlePageVisibleDuration = Duration(seconds: 10);
  static const _multiPageVisibleDuration = Duration(seconds: 18);
  static const _previewDelay = Duration(milliseconds: 700);

  static GlanceAssistantService? _instance;
  static GlanceAssistantService get get =>
      _instance ??= GlanceAssistantService._();

  final OfficeConversationSession _session;

  String? _historySessionId;
  int _historySequence = 0;
  bool _isListening = false;
  bool _isThinking = false;
  bool _isDisplayVisible = false;
  int _requestVersion = 0;
  DateTime? _lastActivityAt;
  Timer? _sessionExpiryTimer;
  Timer? _displayClearTimer;
  bool _hostOpenedMic = false;

  GlassesAnswerPages _pages =
      const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
  int _currentPageIndex = 0;
  String _lastStatusLabel = '';

  bool get isListening => _isListening;
  bool get isThinking => _isThinking;
  bool get isSpeaking => _session.isSpeaking;
  bool get isBusy => _isListening || _isThinking || _session.isSpeaking;
  bool get isDisplayVisible => _isDisplayVisible;
  bool get hasEphemeralContext => _session.hubSessionId != null;
  String? get hubSessionId => _session.hubSessionId;

  /// True when a multi-page Quick Ask reply is up on the tap-enabled `0x4E`
  /// surface, so single taps (`F5 01` L/R) page through it.
  bool get isTapPagingActive =>
      _isDisplayVisible && _pages.isMultiPage && Proto.isTapSurfaceOpen;

  /// [hostTriggered]: started from somewhere other than the glasses' left
  /// long-press (the watch). Without the long-press the firmware never opens
  /// its own "Even AI is listening" screen, and with no surface up the mic
  /// streams silence, so put a text surface up first and close the mic on stop.
  Future<String> startListening({bool hostTriggered = false}) async {
    if (_isThinking) {
      AppLog.debug(
        '${DateTime.now()} start ignored -> still thinking',
        tag: _tag,
      );
      await _showText('Still working...');
      return 'Assistant still thinking';
    }
    if (_isListening) {
      return 'Assistant already listening';
    }

    // One microphone rule: never collide with an active saved recording.
    if (PhoneCaptureService.get.isRecording || CaptureService.get.isRecording) {
      await _showText('Mic busy\nStop recording first');
      _scheduleClear();
      return 'Mic busy with recording';
    }

    _expireSessionIfStale();
    _displayClearTimer?.cancel();
    await _session.stopSpeaking();
    _session.warm();

    // Exit any prior tap surface cleanly before opening the mic so consecutive
    // asks do not leave stale surface state behind.
    if (Proto.isStreamingTextActive || Proto.isTapSurfaceOpen) {
      await Proto.stopStreamingText(sendFinalFrame: false);
      await TextService.get.stopTextSendingByOS();
      await Proto.exit();
    }

    if (hostTriggered) {
      await _showText('Listening...');
    }

    final started = await BleManager.invokeMethod<bool>('startGlassesCapture');
    if (started != true) {
      AppLog.error('${DateTime.now()} recorder start failed', tag: _tag);
      await _showText('Mic start failed');
      _scheduleClear();
      return 'Assistant listen failed';
    }

    final (_, micStarted) = await Proto.micOn(lr: 'R');
    if (!micStarted) {
      AppLog.error('${DateTime.now()} micOn failed', tag: _tag);
      await BleManager.invokeMethod('cancelGlassesCapture');
      await _showText('Mic start failed');
      _scheduleClear();
      return 'Assistant mic failed';
    }

    _isListening = true;
    _hostOpenedMic = hostTriggered;
    _pages = const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    _currentPageIndex = 0;
    _lastStatusLabel = '';
    _lastActivityAt = DateTime.now();
    AppLog.info('${DateTime.now()} listening started', tag: _tag);
    return 'Listening for glance assistant';
  }

  Future<String> stopListeningAndSubmit() async {
    if (!_isListening) {
      return _isThinking ? 'Assistant still thinking' : 'Assistant not listening';
    }

    final requestVersion = ++_requestVersion;
    _isListening = false;
    _isThinking = true;

    try {
      final raw = await BleManager.invokeMethod<Map<dynamic, dynamic>>(
        'stopGlassesCaptureToTemp',
      );
      if (_hostOpenedMic) {
        _hostOpenedMic = false;
        await Proto.micOff(lr: 'R');
      }
      final filePath = (raw?['localPath'] as String?) ?? '';
      await TextService.get.stopTextSendingByOS();
      await Proto.exit();

      if (filePath.isEmpty) {
        await _showText("Didn't catch that");
        _scheduleClear();
        return 'No recorded audio';
      }

      return await _runWavTurn(
        requestVersion,
        filePath,
        deleteAfter: true,
      );
    } finally {
      if (_isCurrentRequest(requestVersion)) {
        _isThinking = false;
      }
    }
  }

  /// Debug/test entry point: runs a real hub turn through Quick Ask (text or
  /// WAV), rendering the result on the glasses.
  Future<HubTurnResult?> runDebugTurn({
    String? text,
    String? wavPath,
    String mode = 'voice',
    bool? speakReplies,
  }) async {
    _expireSessionIfStale();
    _displayClearTimer?.cancel();
    final requestVersion = ++_requestVersion;
    _isThinking = true;
    _pages = const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    _currentPageIndex = 0;
    _lastStatusLabel = '';
    try {
      if (wavPath != null && wavPath.isNotEmpty) {
        HubTurnResult? result;
        await _runWavTurn(
          requestVersion,
          wavPath,
          mode: mode,
          speakReplies: speakReplies,
          deleteAfter: false,
          onResult: (r) => result = r,
        );
        return result;
      }
      if (text != null && text.trim().isNotEmpty) {
        return await _runTextTurn(
          requestVersion,
          text.trim(),
          mode: mode,
          speakReplies: speakReplies,
        );
      }
      return null;
    } finally {
      if (_isCurrentRequest(requestVersion)) {
        _isThinking = false;
      }
    }
  }

  Future<String> _runWavTurn(
    int requestVersion,
    String filePath, {
    String mode = 'voice',
    bool? speakReplies,
    bool deleteAfter = true,
    void Function(HubTurnResult)? onResult,
  }) async {
    var emptySpeech = false;
    String? heardTranscript;
    try {
      final result = await _session.submitWavFile(
        filePath,
        mode: mode,
        speakReplies: speakReplies,
        deleteAfter: deleteAfter,
        onStatus: (phase, source) => _handleStatus(requestVersion, phase, source),
        onTranscript: (transcript) async {
          heardTranscript = transcript;
          if (!_isCurrentRequest(requestVersion)) return;
          await _ensureHistorySession();
          await _persistGlanceMessage(role: 'user', text: transcript);
          await _showText('You said:\n${_shortPreview(transcript)}');
          await Future<void>.delayed(_previewDelay);
        },
        onEmptyTranscript: () async {
          emptySpeech = true;
          if (!_isCurrentRequest(requestVersion)) return;
          await _showText("Didn't catch that");
          _scheduleClear();
        },
        onSentence: (_, all) => _handleSentences(requestVersion, all),
        onSpeechError: (err) {
          AppLog.error(
            '${DateTime.now()} spoken reply error: code=${err.code}',
            tag: _tag,
          );
        },
      );

      if (emptySpeech) return 'No speech detected';
      if (!_isCurrentRequest(requestVersion) || result == null) {
        return 'Assistant cancelled';
      }
      onResult?.call(result);
      await _commitFinalResult(requestVersion, result);
      return result.interrupted ? 'Assistant interrupted' : 'Assistant replied';
    } on HubException catch (e) {
      if (e.isCancelled || !_isCurrentRequest(requestVersion)) {
        return 'Assistant cancelled';
      }
      AppLog.error(
        '${DateTime.now()} hub error: code=${e.code} http=${e.statusCode} afterTranscript=${heardTranscript != null}',
        tag: _tag,
      );
      await _showText(
        GlassesAnswerPaginator.formatError(
          e,
          isVoice: heardTranscript == null,
        ),
      );
      _scheduleClear();
      return 'Hub error: ${e.code}';
    } catch (error) {
      if (!_isCurrentRequest(requestVersion)) {
        return 'Assistant cancelled';
      }
      AppLog.error(
        '${DateTime.now()} unexpected assistant failure -> $error',
        tag: _tag,
      );
      await _showText('Something went wrong');
      _scheduleClear();
      return 'Assistant failed';
    }
  }

  Future<HubTurnResult?> _runTextTurn(
    int requestVersion,
    String text, {
    String mode = 'voice',
    bool? speakReplies,
  }) async {
    await _ensureHistorySession();
    await _persistGlanceMessage(role: 'user', text: text);
    await _showText('You said:\n${_shortPreview(text)}');
    try {
      final result = await _session.submitText(
        text,
        mode: mode,
        speakReplies: speakReplies,
        onStatus: (phase, source) => _handleStatus(requestVersion, phase, source),
        onSentence: (_, all) => _handleSentences(requestVersion, all),
        onSpeechError: (err) {
          AppLog.error(
            '${DateTime.now()} spoken reply error: code=${err.code}',
            tag: _tag,
          );
        },
      );
      if (!_isCurrentRequest(requestVersion) || result == null) {
        return null;
      }
      await _commitFinalResult(requestVersion, result);
      return result;
    } on HubException catch (e) {
      if (e.isCancelled || !_isCurrentRequest(requestVersion)) {
        return null;
      }
      AppLog.error(
        '${DateTime.now()} hub error: code=${e.code} http=${e.statusCode}',
        tag: _tag,
      );
      await _showText(GlassesAnswerPaginator.formatError(e));
      _scheduleClear();
      return null;
    }
  }

  Future<void> _handleStatus(
    int requestVersion,
    String phase,
    String? source,
  ) async {
    if (!_isCurrentRequest(requestVersion) || _pages.pageCount > 0) {
      return;
    }
    final label = GlassesAnswerPaginator.formatStatus(phase, source: source);
    if (label == _lastStatusLabel) return;
    _lastStatusLabel = label;
    await _showText(label);
  }

  Future<void> _handleSentences(
    int requestVersion,
    List<HubSentence> sentences,
  ) async {
    if (!_isCurrentRequest(requestVersion)) return;
    final nextPages = GlassesAnswerPaginator.paginate(sentences);
    if (nextPages.pageCount == 0) return;

    final wasMultiPage = _pages.isMultiPage;
    _pages = nextPages;
    if (_currentPageIndex >= _pages.pageCount) {
      _currentPageIndex = 0;
    }
    if (_currentPageIndex == 0 || (!wasMultiPage && _pages.isMultiPage)) {
      await _renderCurrentPage();
    }
  }

  Future<void> _commitFinalResult(
    int requestVersion,
    HubTurnResult result,
  ) async {
    if (!_isCurrentRequest(requestVersion)) return;
    final persistedText = _formatForHistory(result);
    if (persistedText.isNotEmpty) {
      await _persistGlanceMessage(role: 'assistant', text: persistedText);
    }
    _lastActivityAt = DateTime.now();
    _restartSessionExpiryTimer();

    final finalPages = GlassesAnswerPaginator.paginate(result.sentences);
    if (finalPages.pageCount > 0) {
      _pages = finalPages;
      if (_currentPageIndex >= _pages.pageCount) {
        _currentPageIndex = 0;
      }
      await _renderCurrentPage();
    }
    _scheduleClear();
  }

  Future<void> nextPage() async {
    if (!isTapPagingActive) return;
    if (_currentPageIndex + 1 >= _pages.pageCount) return;
    _currentPageIndex++;
    await _renderCurrentPage();
    _scheduleClear();
  }

  Future<void> previousPage() async {
    if (!isTapPagingActive) return;
    if (_currentPageIndex <= 0) return;
    _currentPageIndex--;
    await _renderCurrentPage();
    _scheduleClear();
  }

  Future<void> _renderCurrentPage() async {
    if (_pages.pageCount == 0) return;
    await _showText(
      _pages.pages[_currentPageIndex],
      tapSurface: _pages.useTapSurface,
    );
  }

  Future<void> close() async {
    _requestVersion++;
    _isListening = false;
    _isThinking = false;
    _displayClearTimer?.cancel();
    _displayClearTimer = null;
    _isDisplayVisible = false;
    _pages = const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    _currentPageIndex = 0;
    _lastStatusLabel = '';
    AppLog.info(
      '${DateTime.now()} close -> cancel capture/turn and clear',
      tag: _tag,
    );
    await _session.cancelActiveTurn();
    await BleManager.invokeMethod('cancelGlassesCapture');
    if (_hostOpenedMic) {
      _hostOpenedMic = false;
      await Proto.micOff(lr: 'R');
    }
    await TextService.get.stopTextSendingByOS();
    await Proto.clearDisplay();
  }

  Future<void> reset() async {
    await close();
    await _clearEphemeralContext();
    _lastActivityAt = null;
    _sessionExpiryTimer?.cancel();
    _sessionExpiryTimer = null;
  }

  /// Immediately stops any in-progress spoken WAV reply without clearing the
  /// glasses display.
  Future<void> stopSpeaking() => _session.stopSpeaking();

  /// Called when BLE transport is lost. Clears flags and cancels any active
  /// turn/speech without performing BLE IO.
  void handleTransportLost() {
    _isListening = false;
    _hostOpenedMic = false;
    _isThinking = false;
    _isDisplayVisible = false;
    _displayClearTimer?.cancel();
    _displayClearTimer = null;
    _pages = const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    _currentPageIndex = 0;
    _lastStatusLabel = '';
    _requestVersion++;
    _session.handleTransportLost();
    AppLog.info(
      '${DateTime.now()} transport lost — flags cleared',
      tag: _tag,
    );
  }

  Future<void> _showText(String text, {bool tapSurface = false}) async {
    _displayClearTimer?.cancel();
    if (!tapSurface && Proto.isTapSurfaceOpen) {
      await TextService.get.stopTextSendingByOS();
      await Proto.exit();
    }
    _isDisplayVisible = true;
    await TextService.get.startSendText(text, tapSurface: tapSurface);
  }

  void _scheduleClear() {
    _displayClearTimer?.cancel();
    final duration = _pages.isMultiPage
        ? _multiPageVisibleDuration
        : _singlePageVisibleDuration;
    AppLog.info(
      '${DateTime.now()} assistant clear timer STARTED (${duration.inSeconds}s)',
      tag: 'GlanceClear',
    );
    _displayClearTimer = Timer(duration, () async {
      if (_isListening || _isThinking || _session.isSpeaking) {
        // Keep the answer up while speech is still playing; re-arm once.
        if (_session.isSpeaking) {
          _scheduleClear();
        }
        return;
      }
      AppLog.info(
        '${DateTime.now()} assistant clear timer FIRED — clearing display',
        tag: 'GlanceClear',
      );
      _isDisplayVisible = false;
      _pages =
          const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
      _currentPageIndex = 0;
      await TextService.get.stopTextSendingByOS();
      await Proto.clearDisplay();
    });
  }

  void _expireSessionIfStale() {
    final lastActivityAt = _lastActivityAt;
    if (lastActivityAt == null) return;
    if (DateTime.now().difference(lastActivityAt) < _sessionExpiry) return;
    unawaited(_clearEphemeralContext());
    _lastActivityAt = null;
    _sessionExpiryTimer?.cancel();
    _sessionExpiryTimer = null;
  }

  void _restartSessionExpiryTimer() {
    _sessionExpiryTimer?.cancel();
    _sessionExpiryTimer = Timer(_sessionExpiry, () {
      unawaited(_clearEphemeralContext());
      _lastActivityAt = null;
    });
  }

  Future<void> _ensureHistorySession() async {
    if (_historySessionId != null) return;
    final id = 'qa-${DateTime.now().millisecondsSinceEpoch}';
    _historySessionId = id;
    _historySequence = 0;
    await ChatHistoryStore.get.startSession(
      id: id,
      startedAt: DateTime.now(),
      kind: ChatSessionKind.quickAsk,
    );
  }

  Future<void> _persistGlanceMessage({
    required String role,
    required String text,
  }) async {
    final sessionId = _historySessionId;
    if (sessionId == null) return;
    await ChatHistoryStore.get.appendMessage(
      sessionId: sessionId,
      role: role,
      text: text,
      sequence: _historySequence,
      createdAt: DateTime.now(),
    );
    _historySequence++;
  }

  Future<void> _clearEphemeralContext() async {
    final sessionId = _historySessionId;
    _historySessionId = null;
    _historySequence = 0;
    await _session.resetSession();
    if (sessionId != null) {
      unawaited(
        ChatHistoryStore.get.endSession(
          sessionId: sessionId,
          endedAt: DateTime.now(),
        ),
      );
    }
  }

  bool _isCurrentRequest(int requestVersion) =>
      requestVersion == _requestVersion;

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

  String _shortPreview(String text, {int max = 80}) {
    final cleaned = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.length <= max) return cleaned;
    return '${cleaned.substring(0, max - 1)}...';
  }
}
