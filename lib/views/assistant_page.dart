import 'package:even_companion/ble_manager.dart';
import 'package:even_companion/services/app_settings_store.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/phone_assistant_service.dart';
import 'package:flutter/material.dart';

/// Shared Office Companion assistant surface on the phone.
///
/// Supports typed turns (`mode: "text"`, full 10-item lists and consequential
/// Home Assistant scripts), phone push-to-talk (`mode: "voice"` via Mac voice
/// queue), spoken WAV playback (`POST /v1/voice/speak`), grounding & provenance
/// badges with honest ages, full screen-only `detail` blocks (e.g. T3 thread
/// messages), optional mirroring to connected G1 glasses, and immediate
/// barge-in cancellation (`POST /v1/converse/cancel`).
class AssistantPage extends StatefulWidget {
  const AssistantPage({super.key});

  @override
  State<AssistantPage> createState() => _AssistantPageState();
}

class _AssistantPageState extends State<AssistantPage> {
  final TextEditingController _inputController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    PhoneAssistantService.get.addListener(_onStateChanged);
    AppSettingsStore.get.addListener(_onStateChanged);
    PhoneAssistantService.get.refreshHubStatus(warm: true);
  }

  @override
  void dispose() {
    PhoneAssistantService.get.removeListener(_onStateChanged);
    AppSettingsStore.get.removeListener(_onStateChanged);
    _inputController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onStateChanged() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _sendTyped() async {
    final text = _inputController.text.trim();
    if (text.isEmpty) return;
    _inputController.clear();
    FocusScope.of(context).unfocus();
    await PhoneAssistantService.get.sendText(text, mode: 'text');
  }

  Future<void> _toggleMic() async {
    final svc = PhoneAssistantService.get;
    if (svc.isListening) {
      await svc.stopPhoneVoiceAndSubmit();
      return;
    }
    final err = await svc.startPhoneVoice();
    if (err != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(err)),
      );
    }
  }

  Widget _buildStatusBanner() {
    final svc = PhoneAssistantService.get;
    final identity = svc.identity;
    final voices = svc.voices;
    final speakOn = AppSettingsStore.get.officeHubSpeakReplies;
    final glassesUp = BleManager.get().isConnected;

    Color accent = const Color(0xFF2E8A7A);
    String title = 'Checking Office hub...';
    String subtitle = '';

    if (svc.checkingStatus && identity == null) {
      title = 'Connecting to Office hub...';
    } else if (svc.statusError != null) {
      accent = const Color(0xFFC06252);
      title = 'Office hub unreachable';
      subtitle = svc.statusError!;
    } else if (identity != null && !identity.authenticated) {
      accent = const Color(0xFFC06252);
      title = 'Not authorised (${identity.reason ?? 'unauthorised'})';
      subtitle = identity.device != null
          ? 'Device: ${identity.device}'
          : 'Check Tailscale connection and hub device allow-list.';
    } else if (identity != null) {
      final voiceName = voices?.resolveVoice(AppSettingsStore.get.officeHubVoice);
      title = '${identity.device ?? 'Authorised'} • ${identity.via}';
      final scopeLabel = identity.scopes.join(', ');
      final speechLabel = !speakOn
          ? 'Speech: off (text only)'
          : ((voiceName != null && voiceName.isNotEmpty)
              ? 'Speech: on ($voiceName)'
              : 'Speech: on');
      subtitle = 'Scopes: $scopeLabel  •  $speechLabel';
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: const Color(0xFF10161C),
        border: Border(
          bottom: BorderSide(color: accent.withValues(alpha: 0.45)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  color: accent,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
              IconButton(
                tooltip: speakOn
                    ? 'Spoken responses on — tap for text only'
                    : 'Text only — tap to enable spoken responses',
                visualDensity: VisualDensity.compact,
                onPressed: () {
                  PhoneAssistantService.get.setSpokenResponsesEnabled(!speakOn);
                },
                icon: Icon(
                  speakOn ? Icons.volume_up_rounded : Icons.volume_off_rounded,
                  size: 20,
                  color: speakOn
                      ? const Color(0xFF6FC4B4)
                      : const Color(0xFF7C8C99),
                ),
              ),
              IconButton(
                tooltip: 'Refresh hub status',
                visualDensity: VisualDensity.compact,
                onPressed: svc.checkingStatus
                    ? null
                    : () => svc.refreshHubStatus(),
                icon: const Icon(Icons.refresh_rounded, size: 20),
              ),
            ],
          ),
          if (subtitle.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              subtitle,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: const Color(0xFF9AB7C8),
                  ),
            ),
          ],
          if (glassesUp) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                FilterChip(
                  label: const Text('Mirror answers to glasses'),
                  selected: svc.mirrorToGlasses,
                  onSelected: svc.setMirrorToGlasses,
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    const prompts = <String>[
      "What's waiting on me?",
      'Which should I do first?',
      'Any T3 threads waiting?',
      "What's my next meeting?",
      'How is DeepThought?',
      'Are any lights on?',
    ];
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.forum_outlined,
              size: 40,
              color: Color(0xFF6FC4B4),
            ),
            const SizedBox(height: 12),
            Text(
              'Office Companion',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 6),
            Text(
              'Shared hub on DeepThought with Mac speech. Type a question or tap the mic to speak.',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: const Color(0xFF9AB7C8),
                  ),
            ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: prompts
                  .map(
                    (p) => ActionChip(
                      label: Text(p),
                      onPressed: PhoneAssistantService.get.isBusy
                          ? null
                          : () => PhoneAssistantService.get.sendText(p),
                    ),
                  )
                  .toList(growable: false),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEntryCard(PhoneAssistantEntry entry) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 310),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF13232D),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFF1F5E54)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.mode == 'voice' ? 'You (voice)' : 'You',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: const Color(0xFF6FC4B4),
                  ),
                ),
                const SizedBox(height: 4),
                SelectableText(
                  entry.userText,
                  style: theme.textTheme.bodyMedium,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF10161C),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: entry.errorMessage != null
                  ? const Color(0xFFC06252)
                  : const Color(0xFF28313A),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    'Office Companion',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: const Color(0xFF9AB7C8),
                    ),
                  ),
                  if (entry.interrupted) ...[
                    const SizedBox(width: 8),
                    _buildSmallChip('Cancelled', const Color(0xFFC06252)),
                  ],
                  const Spacer(),
                  if (!entry.inProgress && entry.speakableLines.isNotEmpty)
                    IconButton(
                      tooltip: 'Play spoken reply',
                      visualDensity: VisualDensity.compact,
                      onPressed: PhoneAssistantService.get.isBusy
                          ? null
                          : () => PhoneAssistantService.get.replayEntry(entry),
                      icon: const Icon(
                        Icons.play_arrow_rounded,
                        size: 20,
                        color: Color(0xFF6FC4B4),
                      ),
                    ),
                ],
              ),
              if (entry.statusLabel != null) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        entry.statusLabel!,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: const Color(0xFF9AB7C8),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
              if (entry.sentences.isNotEmpty) ...[
                const SizedBox(height: 8),
                ...entry.sentences.map(_buildSentenceBlock),
              ],
              if (entry.provenance.isNotEmpty) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: entry.provenance.map(_buildProvenanceChip).toList(),
                ),
              ],
              if (entry.errorMessage != null) ...[
                const SizedBox(height: 8),
                Text(
                  entry.errorMessage!,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: const Color(0xFFE5988B),
                  ),
                ),
              ],
              if (entry.speechNotice != null) ...[
                const SizedBox(height: 6),
                Text(
                  'Speech: ${entry.speechNotice!}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: const Color(0xFFE5988B),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSentenceBlock(HubSentence sentence) {
    final theme = Theme.of(context);
    final isSystem = sentence.grounding == 'system';
    final isSummary = sentence.grounding == 'summary';
    final isUnverified = sentence.grounding == 'unverified';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (isSummary)
            Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: _buildSmallChip(
                sentence.threadTitle != null && sentence.threadTitle!.isNotEmpty
                    ? 'Summary: ${sentence.threadTitle}'
                    : 'Summary of the thread',
                const Color(0xFF66BFF8),
              ),
            ),
          if (isUnverified)
            Padding(
              padding: const EdgeInsets.only(bottom: 3),
              child: _buildSmallChip('Unverified', const Color(0xFFC06252)),
            ),
          SelectableText(
            sentence.text,
            style: theme.textTheme.bodyLarge?.copyWith(
              height: 1.4,
              color: isSystem
                  ? const Color(0xFF9AB7C8)
                  : const Color(0xFFE7EEF4),
              fontStyle: isSystem ? FontStyle.italic : FontStyle.normal,
            ),
          ),
          if (sentence.hasDetail) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF141A20),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFF28313A)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${sentence.detailLabel ?? 'Detail'} (screen only)',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: const Color(0xFF6FC4B4),
                    ),
                  ),
                  const SizedBox(height: 6),
                  SelectableText(
                    sentence.detailText!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: const Color(0xFFD4DDE5),
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildProvenanceChip(HubProvenance prov) {
    final isBad = prov.status == 'unavailable';
    final isStale = prov.status == 'stale';
    final color = isBad
        ? const Color(0xFFC06252)
        : isStale
            ? const Color(0xFFD9A441)
            : const Color(0xFF6FC4B4);
    final ageLabel = prov.ageS != null ? ' • ${_formatAge(prov.ageS!)}' : '';
    final statusLabel = isBad
        ? ' unavailable'
        : isStale
            ? ' stale$ageLabel'
            : ageLabel;
    return _buildSmallChip('${prov.source}$statusLabel', color);
  }

  Widget _buildSmallChip(String text, Color color) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.55)),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: color,
              fontWeight: FontWeight.w600,
            ),
      ),
    );
  }

  String _formatAge(int seconds) {
    if (seconds < 60) return '${seconds}s ago';
    if (seconds < 3600) return '${seconds ~/ 60}m ago';
    return '${seconds ~/ 3600}h ago';
  }

  Widget _buildComposer() {
    final svc = PhoneAssistantService.get;
    final listening = svc.isListening;
    final active = svc.isTurnInFlight || svc.isSpeaking;

    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
        decoration: const BoxDecoration(
          color: Color(0xFF10161C),
          border: Border(top: BorderSide(color: Color(0xFF1D262E))),
        ),
        child: Row(
          children: [
            if (active)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: FilledButton.tonalIcon(
                  onPressed: svc.cancelActiveTurn,
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF3A1D1B),
                    foregroundColor: const Color(0xFFFFB4A9),
                  ),
                  icon: const Icon(Icons.stop_rounded, size: 18),
                  label: const Text('Stop'),
                ),
              ),
            Expanded(
              child: TextField(
                controller: _inputController,
                enabled: !listening && !svc.isTurnInFlight,
                textInputAction: TextInputAction.send,
                onSubmitted: (_) => _sendTyped(),
                decoration: InputDecoration(
                  hintText: listening
                      ? 'Listening... tap mic to send'
                      : 'Ask Office Companion...',
                  isDense: true,
                  filled: true,
                  fillColor: const Color(0xFF141A20),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: const BorderSide(color: Color(0xFF28313A)),
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filledTonal(
              tooltip: listening ? 'Stop & send voice' : 'Voice question',
              onPressed: svc.isTurnInFlight ? null : _toggleMic,
              style: IconButton.styleFrom(
                backgroundColor: listening
                    ? const Color(0xFFB3261E)
                    : const Color(0xFF141A20),
                foregroundColor: Colors.white,
              ),
              icon: Icon(listening ? Icons.stop_rounded : Icons.mic_rounded),
            ),
            const SizedBox(width: 6),
            IconButton.filled(
              tooltip: 'Send typed question',
              onPressed: listening || svc.isTurnInFlight ? null : _sendTyped,
              icon: const Icon(Icons.send_rounded),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final svc = PhoneAssistantService.get;
    final entries = svc.entries;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Office Assistant'),
        actions: [
          if (entries.isNotEmpty || svc.hubSessionId != null)
            IconButton(
              tooltip: 'New conversation',
              onPressed: svc.resetConversation,
              icon: const Icon(Icons.delete_sweep_outlined),
            ),
        ],
      ),
      body: Column(
        children: [
          _buildStatusBanner(),
          Expanded(
            child: entries.isEmpty
                ? _buildEmptyState()
                : ListView.separated(
                    controller: _scrollController,
                    padding: const EdgeInsets.all(16),
                    itemCount: entries.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 16),
                    itemBuilder: (_, index) => _buildEntryCard(entries[index]),
                  ),
          ),
          _buildComposer(),
        ],
      ),
    );
  }
}
