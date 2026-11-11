import 'package:even_companion/models/companion_notification.dart';
import 'package:even_companion/services/notification_policy.dart';
import 'package:flutter_test/flutter_test.dart';

CompanionNotification _own({required String channelId, bool ongoing = false}) =>
    CompanionNotification.fromMap({
      'key': '0|com.eddie.evencompanion|4105|t-1|10654',
      'packageName': 'com.eddie.evencompanion',
      'source': 'Even Companion',
      'channelId': channelId,
      'isOngoing': ongoing,
      'title': 'Review PR 7550',
      'text': 'Needs input (xburst): CloudFlow device API token',
      'message': 'Review PR 7550: Needs input (xburst): CloudFlow device API token',
    });

void main() {
  test('T3 thread alerts from the app reach Glance', () {
    expect(NotificationPolicy.classify(_own(channelId: 't3_waiting')), NotificationDisposition.normal);
    expect(NotificationPolicy.classify(_own(channelId: 't3_threads')), NotificationDisposition.normal);
  });

  test('the app\'s other notifications stay blocked', () {
    expect(NotificationPolicy.classify(_own(channelId: 't3_service', ongoing: true)),
        NotificationDisposition.blocked);
    expect(NotificationPolicy.classify(_own(channelId: 'region_sync')), NotificationDisposition.blocked);
    expect(NotificationPolicy.classify(_own(channelId: '')), NotificationDisposition.blocked);
  });
}
