import 'package:even_companion/services/glasses_answer_paginator.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('GlassesAnswerPaginator', () {
    test('short answer renders on a single full-width page without tap surface', () {
      final pages = GlassesAnswerPaginator.paginate(const [
        HubSentence(
          index: 0,
          text: 'In T3, nothing needs you.',
          speak: 'In T3, nothing needs you.',
          grounding: 'data',
          sources: ['attention'],
        ),
      ]);
      expect(pages.pageCount, 1);
      expect(pages.useTapSurface, isFalse);
      expect(pages.pages.single, 'In T3, nothing needs you.');
    });

    test('long answer paginates onto tap-enabled 5-line pages with footers', () {
      final pages = GlassesAnswerPaginator.paginate(const [
        HubSentence(
          index: 0,
          text: 'As of 12 minutes ago, on the board, 14 cards are waiting on you across 5 projects.',
          speak: 'As of 12 minutes ago, on the board, 14 cards are waiting on you across 5 projects.',
          grounding: 'data',
          sources: ['board'],
        ),
        HubSentence(
          index: 1,
          text: 'The most are in demo-gateway with 5, followed by office-companion with 4 and even-app with 3.',
          speak: 'The most are in demo-gateway with 5.',
          grounding: 'data',
          sources: ['board'],
        ),
        HubSentence(
          index: 2,
          text: 'In T3, 3 threads need you: the oldest is titled "Approve migration", in demo-gateway, waiting since 09:15 today.',
          speak: 'In T3, 3 threads need you.',
          grounding: 'data',
          sources: ['attention'],
        ),
      ]);

      expect(pages.pageCount, greaterThan(1));
      expect(pages.useTapSurface, isTrue);
      // Preserves leading caveat verbatim on page 1.
      expect(pages.pages.first, startsWith('As of 12 minutes ago,'));
      expect(pages.pages.first, contains('1/${pages.pageCount}  [R: next]'));
      expect(
        pages.pages.last,
        contains('${pages.pageCount}/${pages.pageCount}  [L: prev]'),
      );
      for (final page in pages.pages) {
        expect(page.split('\n').length, lessThanOrEqualTo(5));
      }
    });

    test('labels summary sentences and points screen-only detail to the phone', () {
      final formatted = GlassesAnswerPaginator.formatDisplayText(const [
        HubSentence(
          index: 0,
          text: 'The agent finished updating the router tests.',
          speak: 'The agent finished updating the router tests.',
          grounding: 'summary',
          sources: ['thread'],
          threadTitle: 'Router cleanup',
        ),
        HubSentence(
          index: 1,
          text: "The agent's last message is shown in full below.",
          speak: "The agent's last message is shown in full below.",
          grounding: 'data',
          sources: ['thread'],
          detailLabel: 'Last message from the agent',
          detailText: 'A very long 5000-character raw agent message that must never flood the glasses.',
        ),
      ]);

      expect(formatted, contains('Summary (Router cleanup): The agent finished'));
      expect(formatted, contains('available in full on the phone.'));
      expect(formatted, isNot(contains('5000-character')));
    });

    test('formats busy, speech offline, auth and network errors cleanly', () {
      expect(
        GlassesAnswerPaginator.formatError(
          const HubException(code: 'busy', message: 'busy', statusCode: 429),
          isVoice: true,
        ),
        'Mac speech busy\nTry again shortly',
      );
      expect(
        GlassesAnswerPaginator.formatError(
          const HubException(code: 'speech_unavailable', message: 'down'),
          isVoice: true,
        ),
        'Mac speech offline',
      );
      expect(
        GlassesAnswerPaginator.formatError(
          const HubException(code: 'unauthorised', message: 'no', statusCode: 401),
        ),
        'Device not authorised\nCheck hub settings',
      );
      expect(
        GlassesAnswerPaginator.formatError(
          const HubException(code: 'network', message: 'offline'),
        ),
        'Office hub unreachable',
      );
    });
  });
}
