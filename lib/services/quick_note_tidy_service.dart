import 'package:even_companion/services/app_log.dart';
import 'package:even_companion/services/quick_note_classifier.dart';

/// Cleans and classifies raw QuickNote transcripts locally on-device.
///
/// Direct cloud OpenAI calls were retired when Even Companion moved onto the
/// private Office Companion hub (which has no separate note-tidying route).
/// Keeping cleanup local ensures QuickNote transcripts never leave our own
/// machines.
class QuickNoteTidyService {
  QuickNoteTidyService._();

  static QuickNoteTidyService? _instance;
  static QuickNoteTidyService get get =>
      _instance ??= QuickNoteTidyService._();

  static const _tag = 'QuickNoteTidy';

  Future<({String text, String category})> tidy(String rawTranscript) async {
    final trimmed = rawTranscript.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (trimmed.isEmpty) {
      return (text: rawTranscript, category: 'notes');
    }
    final category = QuickNoteClassifier.classify(trimmed);
    AppLog.info(
      '${DateTime.now()} QuickNoteTidy local: chars=${trimmed.length} category=$category',
      tag: _tag,
    );
    return (text: trimmed, category: category);
  }
}
