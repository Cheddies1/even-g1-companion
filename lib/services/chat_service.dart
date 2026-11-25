import 'dart:async';

import 'package:even_companion/ble_manager.dart';
import 'package:even_companion/services/app_log.dart';
import 'package:even_companion/services/capture_service.dart';
import 'package:even_companion/services/chat_history_store.dart';
import 'package:even_companion/services/glasses_answer_paginator.dart';
import 'package:even_companion/services/office_conversation_session.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/phone_capture_service.dart';
import 'package:even_companion/services/proto.dart';
import 'package:even_companion/services/text_service.dart';

/// Voice-driven multi-turn Chat mode backed by the shared Office Companion hub.
///
/// - Captures audio from the glasses mic (respecting the single-mic rule).
/// - Sends audio to `POST /v1/voice/transcribe` (Mac voice queue via hub).
/// - Streams replies from `POST /v1/converse` (`mode: "voice"`, `client.kind: "even"`),
///   preserving hub `session_id` across follow-up turns until Chat mode exits.
/// - Renders hub responses onto the G1 using [GlassesAnswerPaginator]: single-page
///   full-width `0x4E` when concise, tap-enabled `0x4E` (`F5 01` L/R paging) when
///   multi-page.
/// - Speaks each `sentence.speak` string via `POST /v1/voice/speak` (WAV playback)
///   when spoken replies are enabled.
/// - Supports immediate barge-in/cancellation (`F5 00`, mode switch, transport
///   loss) via `POST /v1/converse/cancel` and audio stop.
class ChatService {
  static const _closeGestureGraceWindow = Duration(milliseconds: 1500);
  static const _tag = 'Chat';

  static ChatService? _instance;
  static ChatService get get => _instance ??= ChatService._();

  ChatService._({
    OfficeConversationSession? session,
  }) : _session = session ?? OfficeConversationSession(logTag: _tag);

  final OfficeConversationSession _session;

  String? _historySessionId;
  int _sessionVersion = 0;
  bool _modeActive = false;
  bool _isListening = false;
  bool _isThinking = false;
  bool _isDisplayVisible = false;
  DateTime? _lastSubmitStartedAt;
  int _messageSequence = 0;
  int _persistedMessageCount = 0;

  GlassesAnswerPages _pages =
      const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
  int _currentPageIndex = 0;
  String _lastStatusLabel = '';

  bool get hasActiveSession => _historySessionId != null;
  String? get hubSessionId => _session.hubSessionId;
  bool get isDisplayVisible => _isDisplayVisible;
  bool get isListening => _isListening;
  bool get isThinking => _isThinking;
  bool get isSpeaking => _session.isSpeaking;
  bool get isBusy => _isListening || _isThinking || _session.isSpeaking;
  bool get isReady => _modeActive && !_isListening && !_isThinking;

  /// True when a multi-page Chat reply is up on the tap-enabled `0x4E` surface,
  /// so single taps (`F5 01` L/R) page through it.
  bool get isTapPagingActive =>
      _modeActive &&
      _isDisplayVisible &&
      _pages.isMultiPage &&
      Proto.isTapSurfaceOpen;

  int get pageCount => _pages.pageCount;
  int get currentPageIndex => _currentPageIndex;

  void markDisplayVisible({
    required bool value,
    required String source,
  }) {
    if (_isDisplayVisible == value) {
      return;
    }
    AppLog.debug(
      '${DateTime.now()} DisplayState: source=$source service=Chat old=$_isDisplayVisible new=$value mode=Chat',
    );
    _isDisplayVisible = value;
  }

  Future<void> enterMode({
    bool showReadyCard = true,
  }) async {
    await resetSession();
    _modeActive = true;
    _sessionVersion++;
    _historySessionId = DateTime.now().millisecondsSinceEpoch.toString();
    _messageSequence = 0;
    _persistedMessageCount = 0;
    _session.warm();
    await ChatHistoryStore.get.startSession(
      id: _historySessionId!,
      startedAt: DateTime.now(),
    );
    if (showReadyCard) {
      await _showText('Chat ready\nTilt up to talk');
    }
    AppLog.info(
      '${DateTime.now()} session started -> $_historySessionId',
      tag: _tag,
    );
  }

  Future<void> resetSession() async {
    final historyId = _historySessionId;
    final shouldDeleteSession =
        historyId != null && _persistedMessageCount == 0;
    final shouldCloseSession = historyId != null && _persistedMessageCount > 0;

    _sessionVersion++;
    _modeActive = false;
    _isListening = false;
    _isThinking = false;
    _lastSubmitStartedAt = null;
    _messageSequence = 0;
    _persistedMessageCount = 0;
    _pages = const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    _currentPageIndex = 0;
    _lastStatusLabel = '';
    _historySessionId = null;

    markDisplayVisible(value: false, source: 'Chat.resetSession');

    await _session.resetSession();
    await BleManager.invokeMethod('cancelGlassesCapture');
    await Proto.stopStreamingText(sendFinalFrame: false);
    await TextService.get.stopTextSendingByOS();
    await Proto.exit();

    if (shouldDeleteSession) {
      await ChatHistoryStore.get.deleteSession(historyId);
    } else if (shouldCloseSession) {
      await ChatHistoryStore.get.endSession(
        sessionId: historyId,
        endedAt: DateTime.now(),
      );
    }
    AppLog.info('${DateTime.now()} session reset', tag: _tag);
  }

  /// Cancels any active listening/turn/speech if in progress; otherwise closes
  /// the visible display while keeping the hub conversation session alive for
  /// follow-up questions.
  Future<String> cancelOrCloseDisplay() async {
    if (!_modeActive) {
      return 'Chat not active';
    }
    final wasActive = _isListening || _isThinking || _session.isBusy;
    if (wasActive) {
      _sessionVersion++;
      _isListening = false;
      _isThinking = false;
      await BleManager.invokeMethod('cancelGlassesCapture');
      await _session.cancelActiveTurn();
    } else {
      await _session.stopSpeaking();
    }

    _pages = const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    _currentPageIndex = 0;
    await Proto.stopStreamingText(sendFinalFrame: false);
    await TextService.get.stopTextSendingByOS();
    await Proto.exit();
    markDisplayVisible(value: false, source: 'Chat.cancelOrCloseDisplay');
    AppLog.info(
      '${DateTime.now()} ${wasActive ? 'turn cancelled' : 'visible display closed'}',
      tag: _tag,
    );
    return wasActive ? 'Chat cancelled' : 'Chat ready';
  }

  Future<void> closeVisibleDisplay() async {
    await cancelOrCloseDisplay();
  }

  /// Immediately stops any in-progress spoken WAV reply without closing the
  /// glasses display or resetting the session.
  Future<void> stopSpeaking() => _session.stopSpeaking();

  Future<void> nextPage() async {
    if (!isTapPagingActive) return;
    if (_currentPageIndex + 1 >= _pages.pageCount) return;
    _currentPageIndex++;
    await _renderCurrentPage();
  }

  Future<void> previousPage() async {
    if (!isTapPagingActive) return;
    if (_currentPageIndex <= 0) return;
    _currentPageIndex--;
    await _renderCurrentPage();
  }

  Future<String> startListening() async {
    if (!_modeActive) {
      await enterMode(showReadyCard: false);
    }
    if (_isThinking) {
      await _showText('Still working...\nDouble-tap to cancel');
      return 'Chat still thinking';
    }
    if (_isListening) {
      return 'Already listening';
    }

    // One microphone rule: refuse if a saved recording owns the audio session.
    if (PhoneCaptureService.get.isRecording || CaptureService.get.isRecording) {
      await _showText('Mic busy\nStop recording first');
      return 'Mic busy with recording';
    }

    // Barge-in: stop speaking if the user tilts up for a follow-up while the
    // previous answer is still playing aloud.
    await _session.stopSpeaking();
    _session.warm();

    if (Proto.isStreamingTextActive || Proto.isTapSurfaceOpen) {
      await Proto.stopStreamingText(sendFinalFrame: false);
      await TextService.get.stopTextSendingByOS();
      await Proto.exit();
    }

    final started = await BleManager.invokeMethod<bool>('startGlassesCapture');
    if (started != true) {
      await _showText('Mic start failed');
      return 'Chat listen failed';
    }

    final (_, micStarted) = await Proto.micOn(lr: 'R');
    if (!micStarted) {
      await BleManager.invokeMethod('cancelGlassesCapture');
      await _showText('Mic start failed');
      return 'Chat mic failed';
    }

    _isListening = true;
    _pages = const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    _currentPageIndex = 0;
    await _showText('Listening...');
    AppLog.info('${DateTime.now()} listening started', tag: _tag);
    return 'Listening for chat';
  }

  Future<String> stopListeningAndSubmit() async {
    if (!_isListening) {
      return _isThinking ? 'Chat still thinking' : 'Chat not listening';
    }

    final requestVersion = _sessionVersion;
    _isListening = false;
    _isThinking = true;
    _lastSubmitStartedAt = DateTime.now();

    try {
      final raw = await BleManager.invokeMethod<Map<dynamic, dynamic>>(
        'stopGlassesCaptureToTemp',
      );
      final filePath = (raw?['localPath'] as String?) ?? '';
      await TextService.get.stopTextSendingByOS();
      await Proto.exit();

      if (filePath.isEmpty) {
        await _showText("Didn't catch that");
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

  /// Debug/test entry point: runs a real hub turn through Chat mode (text or
  /// WAV), displaying the paginated answer on the glasses and persisting to
  /// ChatHistoryStore.
  Future<HubTurnResult?> runDebugTurn({
    String? text,
    String? wavPath,
    String mode = 'voice',
    bool? speakReplies,
  }) async {
    if (!_modeActive) {
      await enterMode(showReadyCard: false);
    }
    final requestVersion = _sessionVersion;
    _isThinking = true;
    _lastSubmitStartedAt = DateTime.now();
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
          await _persistMessage(role: 'user', text: transcript);
          await _showText('You: ${_shortPreview(transcript)}');
        },
        onEmptyTranscript: () async {
          emptySpeech = true;
          if (!_isCurrentRequest(requestVersion)) return;
          await _showText("Didn't catch that");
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
        return 'Chat cancelled';
      }
      onResult?.call(result);
      await _commitFinalResult(requestVersion, result);
      return result.interrupted ? 'Chat interrupted' : 'Assistant replied';
    } on HubException catch (e) {
      if (e.isCancelled || !_isCurrentRequest(requestVersion)) {
        return 'Chat cancelled';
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
      return 'Hub error: ${e.code}';
    } catch (e) {
      if (!_isCurrentRequest(requestVersion)) {
        return 'Chat cancelled';
      }
      AppLog.error('${DateTime.now()} unexpected chat error: $e', tag: _tag);
      await _showText('Something went wrong');
      return 'Chat failed';
    }
  }

  Future<HubTurnResult?> _runTextTurn(
    int requestVersion,
    String text, {
    String mode = 'voice',
    bool? speakReplies,
  }) async {
    await _persistMessage(role: 'user', text: text);
    await _showText('You: ${_shortPreview(text)}');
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

    // Re-render page 0 as sentences stream in (or update page footer when
    // additional pages arrive), without jumping away if the user already
    // paged forward.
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
      await _persistMessage(role: 'assistant', text: persistedText);
    }
    final finalPages = GlassesAnswerPaginator.paginate(result.sentences);
    if (finalPages.pageCount > 0) {
      _pages = finalPages;
      if (_currentPageIndex >= _pages.pageCount) {
        _currentPageIndex = 0;
      }
      await _renderCurrentPage();
    }
  }

  Future<void> _renderCurrentPage() async {
    if (!_modeActive || _pages.pageCount == 0) return;
    final pageText = _pages.pages[_currentPageIndex];
    await _showText(pageText, tapSurface: _pages.useTapSurface);
  }

  /// Only guards the short self-inflicted `F5 00` window immediately after
  /// tilt-down submit clears the listening screen. Deliberate double-taps
  /// afterwards are NOT ignored — they cancel an active turn or close the
  /// visible reply.
  bool shouldIgnoreCloseGesture() {
    if (!_modeActive) {
      return false;
    }
    final lastSubmitStartedAt = _lastSubmitStartedAt;
    if (lastSubmitStartedAt == null) {
      return false;
    }
    return DateTime.now().difference(lastSubmitStartedAt) <
        _closeGestureGraceWindow;
  }

  String get summary =>
      'Chat mode streams multi-turn voice conversations through the shared Office Companion hub and Mac speech worker, with paginated glasses display and optional spoken WAV replies.';

  Future<void> showReadyPrompt() async {
    if (!_modeActive || _isListening || _isThinking) {
      return;
    }
    await _showText('Chat ready\nTilt up to talk');
  }

  Future<void> _showText(String text, {bool tapSurface = false}) async {
    if (!_modeActive) {
      return;
    }
    await Proto.stopStreamingText(sendFinalFrame: false);
    if (!tapSurface && Proto.isTapSurfaceOpen) {
      await TextService.get.stopTextSendingByOS();
      await Proto.exit();
    }
    markDisplayVisible(value: true, source: 'Chat.showText');
    await TextService.get.startSendText(text, tapSurface: tapSurface);
  }

  /// Called when BLE transport is lost. Clears flags and cancels any active
  /// turn/speech without performing BLE IO.
  void handleTransportLost() {
    _isListening = false;
    _isThinking = false;
    _lastSubmitStartedAt = null;
    _pages = const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    _currentPageIndex = 0;
    _lastStatusLabel = '';
    markDisplayVisible(value: false, source: 'Chat.handleTransportLost');
    _sessionVersion++;
    _session.handleTransportLost();
    AppLog.info(
      '${DateTime.now()} transport lost — flags cleared',
      tag: _tag,
    );
  }

  bool _isCurrentRequest(int requestVersion) {
    return _modeActive && requestVersion == _sessionVersion;
  }

  Future<void> _persistMessage({
    required String role,
    required String text,
  }) async {
    final sessionId = _historySessionId;
    if (sessionId == null) {
      return;
    }
    await ChatHistoryStore.get.appendMessage(
      sessionId: sessionId,
      role: role,
      text: text,
      sequence: _messageSequence,
      createdAt: DateTime.now(),
    );
    _messageSequence++;
    _persistedMessageCount++;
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

  String _shortPreview(String text, {int max = 80}) {
    final cleaned = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (cleaned.length <= max) return cleaned;
    return '${cleaned.substring(0, max - 1)}...';
  }
}
