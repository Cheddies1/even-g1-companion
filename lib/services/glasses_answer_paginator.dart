import 'package:even_companion/services/emoji_substitution.dart';
import 'package:even_companion/services/g1_text_layout.dart';
import 'package:even_companion/services/office_hub_client.dart';

/// Paginated G1 `0x4E` answer ready to render on the glasses.
class GlassesAnswerPages {
  const GlassesAnswerPages({
    required this.pages,
    required this.useTapSurface,
  });

  /// Each entry is the exact multi-line text for one 5-line G1 screen.
  final List<String> pages;

  /// True when the answer spans multiple pages and should open on the
  /// tap-enabled `0x4E` surface (`0x31` -> `0x51`) so single taps page it.
  final bool useTapSurface;

  int get pageCount => pages.length;
  bool get isMultiPage => pages.length > 1;
}

/// Adapts Office hub sentences for the Even G1 display.
///
/// Design rules (honouring `docs/hub-contract.md` §2 and §4.5):
/// - Hub sentences remain the single source of truth; caveats and counts are
///   preserved verbatim and never invented or dropped.
/// - `summary` sentences are clearly labelled `"Summary:"` (with thread title
///   on the first summary sentence when provided).
/// - `unverified` sentences are prefixed `"[Unverified] "`.
/// - Screen-only `detail` payloads (e.g. a 6,000-char T3 agent message) are
///   never dumped onto the 5-line glasses HUD; instead a short `(Full text on
///   phone)` note is appended so the user knows where to read it.
/// - Uses [G1TextLayout.splitIntoLines] for pixel-accurate wrapping.
class GlassesAnswerPaginator {
  GlassesAnswerPaginator._();

  static const int _linesPerFullPage = G1TextLayout.linesPerScreen; // 5
  static const int _contentLinesPerPagedScreen = 4; // + 1 footer line

  static GlassesAnswerPages paginate(List<HubSentence> sentences) {
    final displayText = formatDisplayText(sentences);
    if (displayText.isEmpty) {
      return const GlassesAnswerPages(pages: <String>[], useTapSurface: false);
    }

    // First try full-width 5-line layout: if it fits on one screen we avoid
    // the tap-surface open transition ("Even AI Listening" flash) completely.
    final fullLines = G1TextLayout.splitIntoLines(
      displayText,
      G1TextLayout.displayWidth,
    );
    if (fullLines.length <= _linesPerFullPage) {
      return GlassesAnswerPages(
        pages: <String>[fullLines.join('\n')],
        useTapSurface: false,
      );
    }

    // Multi-page: wrap to the tap-enabled Even AI layout width (400 px) and
    // reserve the 5th line for the page indicator + tap hint.
    final tapLines = G1TextLayout.splitIntoLines(
      displayText,
      G1TextLayout.evenAiLayoutWidth,
    );
    final totalPages =
        (tapLines.length + _contentLinesPerPagedScreen - 1) ~/
            _contentLinesPerPagedScreen;

    final pages = <String>[];
    for (var i = 0; i < totalPages; i++) {
      final start = i * _contentLinesPerPagedScreen;
      final end = (start + _contentLinesPerPagedScreen).clamp(0, tapLines.length);
      final body = tapLines.sublist(start, end);
      final footer = _footerFor(pageIndex: i, totalPages: totalPages);
      pages.add(<String>[...body, footer].join('\n'));
    }

    return GlassesAnswerPages(
      pages: pages,
      useTapSurface: pages.length > 1,
    );
  }

  /// Combines hub sentences into clean G1-safe text without dropping caveats.
  static String formatDisplayText(List<HubSentence> sentences) {
    if (sentences.isEmpty) {
      return '';
    }
    final parts = <String>[];
    var labelledSummary = false;
    var hasAnyDetail = false;

    for (final sentence in sentences) {
      var text = _sanitiseForG1(sentence.text);
      if (text.isEmpty) {
        continue;
      }
      if (sentence.hasDetail) {
        hasAnyDetail = true;
        // Hub says "The agent's last message is shown in full below." for web.
        // On the glasses, point to the phone instead of saying "below".
        text = text.replaceAll(
          RegExp(r'shown in full below\.?', caseSensitive: false),
          'available in full on the phone.',
        );
      }
      if (sentence.grounding == 'summary' && !labelledSummary) {
        labelledSummary = true;
        final title = sentence.threadTitle == null
            ? ''
            : _sanitiseForG1(sentence.threadTitle!);
        final prefix = title.isNotEmpty
            ? 'Summary (${_trimTitle(title)}): '
            : 'Summary of thread: ';
        text = '$prefix$text';
      } else if (sentence.grounding == 'unverified') {
        text = '[Unverified] $text';
      }
      parts.add(text);
    }

    if (hasAnyDetail &&
        !parts.any((p) => p.toLowerCase().contains('on the phone'))) {
      parts.add('(Full detail on phone)');
    }

    return parts.join('\n');
  }

  /// Concise live status card for `status` SSE events.
  static String formatStatus(String phase, {String? source}) {
    switch (phase) {
      case 'transcribing':
        return 'Transcribing...';
      case 'queued':
        return 'Waiting for hub...';
      case 'warming':
        return 'Warming model...';
      case 'reading':
        final label = _sourceLabel(source);
        return label == null ? 'Checking sources...' : 'Checking $label...';
      case 'thinking':
      default:
        return 'Thinking...';
    }
  }

  /// Short, truthful G1 HUD message for a [HubException]. Never prints tokens
  /// or raw exception stacks.
  static String formatError(HubException error, {bool isVoice = false}) {
    if (error.isCancelled) {
      return 'Cancelled';
    }
    if (error.isBusy) {
      return isVoice
          ? 'Mac speech busy\nTry again shortly'
          : 'Hub busy\nTry again shortly';
    }
    if (error.isSpeechUnavailable) {
      return 'Mac speech offline';
    }
    if (error.isBrainUnavailable) {
      return 'Hub model offline';
    }
    if (error.isAuth) {
      return 'Device not authorised\nCheck hub settings';
    }
    if (error.isNetwork) {
      return 'Office hub unreachable';
    }
    if (error.isTimeout) {
      return isVoice ? 'Speech timed out' : 'Hub timed out';
    }
    switch (error.code) {
      case 'too_large':
        return 'Audio too long\nKeep under 60s';
      case 'bad_request':
        return isVoice ? "Couldn't read audio" : 'Request rejected';
      case 'source_unavailable':
        return 'Hub unavailable';
      default:
        return 'Hub error\nPlease ask again';
    }
  }

  static String _footerFor({
    required int pageIndex,
    required int totalPages,
  }) {
    final num = pageIndex + 1;
    if (pageIndex == 0) {
      return '$num/$totalPages  [R: next]';
    }
    if (pageIndex == totalPages - 1) {
      return '$num/$totalPages  [L: prev]';
    }
    return '$num/$totalPages  [L: prev  R: next]';
  }

  static String? _sourceLabel(String? source) {
    if (source == null || source.isEmpty) return null;
    switch (source) {
      case 'attention':
        return 'T3';
      case 'board':
        return 'board';
      case 'tickets':
        return 'tickets';
      case 'system':
        return 'DeepThought';
      case 'vibe':
        return 'Vibe';
      case 'health':
        return 'health';
      case 'house':
        return 'house';
      case 'calendar':
        return 'calendar';
      case 'mail':
        return 'mail';
      case 'thread':
        return 'thread';
      default:
        return source;
    }
  }

  static String _trimTitle(String title) {
    if (title.length <= 28) return title;
    return '${title.substring(0, 25).trimRight()}...';
  }

  static String _sanitiseForG1(String raw) {
    var out = EmojiSubstitution.apply(raw);
    out = out
        .replaceAll('\u2014', '-')
        .replaceAll('\u2013', '-')
        .replaceAll('\u2018', "'")
        .replaceAll('\u2019', "'")
        .replaceAll('\u201C', '"')
        .replaceAll('\u201D', '"')
        .replaceAll('\u2026', '...');
    return out.replaceAll(RegExp(r'\s+'), ' ').trim();
  }
}
