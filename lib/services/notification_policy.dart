import 'package:even_companion/models/companion_notification.dart';
import 'package:even_companion/services/notification_settings_store.dart';

enum NotificationDisposition {
  blocked,
  suppressed,
  callAbsorbed,
  mediaAbsorbed,
  protected,
  normal,
}

class NotificationPolicy {
  NotificationPolicy._();

  static const Set<String> _blockedPackages = {
    'com.eddie.evencompanion',
  };

  /// The app's own notifications stay off the glasses, except T3 thread
  /// alerts (docs/plans/t3-notifications.md), which exist to reach them.
  static const Set<String> _ownChannelsForGlance = {
    't3_waiting',
    't3_threads',
  };

  static const Set<String> _protectedPackages = {
    'com.google.android.apps.youtube',
    'com.google.android.youtube',
    'com.google.android.apps.maps',
  };

  static NotificationDisposition classify(CompanionNotification notification) {
    final packageName = notification.packageName.trim().toLowerCase();
    if (_blockedPackages.contains(packageName) &&
        !_ownChannelsForGlance.contains(notification.channelId)) {
      return NotificationDisposition.blocked;
    }
    if (notification.isCall) {
      return NotificationDisposition.callAbsorbed;
    }
    if (_isProtectedPinnedLiveScoreNotification(notification)) {
      return NotificationDisposition.protected;
    }
    if (notification.isSamsungAodMirror) {
      return NotificationDisposition.suppressed;
    }
    if (_isMediaAbsorbedNotification(notification, packageName)) {
      return NotificationDisposition.mediaAbsorbed;
    }
    if (NotificationSettingsStore.get.isPackageSuppressed(packageName)) {
      return NotificationDisposition.suppressed;
    }
    if (_shouldSuppressOpenOnPhone(notification)) {
      return NotificationDisposition.suppressed;
    }
    if (notification.isOngoing) {
      return NotificationDisposition.suppressed;
    }
    if (_protectedPackages.contains(packageName)) {
      return NotificationDisposition.protected;
    }
    return NotificationDisposition.normal;
  }

  static bool shouldBlockFromGlance(CompanionNotification notification) {
    final disposition = classify(notification);
    return disposition == NotificationDisposition.blocked ||
        disposition == NotificationDisposition.suppressed ||
        disposition == NotificationDisposition.callAbsorbed ||
        disposition == NotificationDisposition.mediaAbsorbed;
  }

  static bool canDismissFromGlance(CompanionNotification notification) {
    return classify(notification) == NotificationDisposition.normal;
  }

  static bool isDismissibleInGlance(CompanionNotification notification) {
    return classify(notification) == NotificationDisposition.normal;
  }

  static bool _shouldSuppressOpenOnPhone(CompanionNotification notification) {
    final combined = _normalize(
      [
        notification.title,
        notification.text,
        notification.bigText,
        notification.message,
      ].join(' '),
    );
    if (combined.isEmpty) {
      return false;
    }
    if (combined == 'open on phone' ||
        combined == 'open your phone for details' ||
        combined.endsWith(' open on phone') ||
        combined.contains(' tap to open on phone')) {
      return true;
    }
    final informativeFields = <String>[
      notification.navPrimaryInfo,
      notification.navSecondaryInfo,
      notification.subText,
    ].map(_normalize).where((value) => value.isNotEmpty).toList();
    return informativeFields.isEmpty &&
        (combined.contains('open on phone') ||
            combined.contains('open your phone for details'));
  }

  static bool _isProtectedPinnedLiveScoreNotification(
    CompanionNotification notification,
  ) {
    if (_isSamsungAodSportsWrapper(notification)) {
      return true;
    }

    final packageName = _normalize(notification.packageName);
    if (packageName != 'com.google.android.googlequicksearchbox') {
      return false;
    }

    if (!notification.isOngoing) {
      return false;
    }

    final channelId = _normalize(notification.channelId);
    if (channelId.contains('xblend_bubble_persistent_notification')) {
      return true;
    }

    final combined = _normalize(
      [
        notification.title,
        notification.text,
        notification.bigText,
        notification.subText,
        notification.summaryText,
        notification.message,
      ].join(' '),
    );
    return combined.contains('pinned live score');
  }

  static bool _isSamsungAodSportsWrapper(CompanionNotification notification) {
    if (!notification.isSamsungAodMirror) {
      return false;
    }
    final channelId = _normalize(notification.channelId);
    final liveScoreHint = _normalize(notification.liveScoreHint);
    return channelId.contains('google_sports_nowbar_ongoing_channel') ||
        liveScoreHint.contains('ambientdata:sportsscore:');
  }

  static bool _isMediaAbsorbedNotification(
    CompanionNotification notification,
    String normalizedPackageName,
  ) {
    final override =
        NotificationSettingsStore.get.isPackageMedia(normalizedPackageName);
    if (override == true) {
      return true;
    }
    if (override == false) {
      return false;
    }
    // Auto-detect: must be MediaStyle AND transport-related.
    // Explicitly requires isMediaStyle so non-transport YouTube notifications
    // (e.g. "New video from X") are not absorbed.
    if (!notification.isMediaStyle) {
      return false;
    }
    final category = _normalize(notification.category);
    final channelId = _normalize(notification.channelId);
    return category == 'transport' ||
        channelId.contains('media') ||
        channelId.contains('playback') ||
        channelId.contains('transport');
  }

  // ignore: unused_element
  static bool _isProtectedMediaNotification(CompanionNotification notification) {
    final category = _normalize(notification.category);
    final channelId = _normalize(notification.channelId);
    if (notification.isYouTubeLike) {
      return true;
    }
    if (!notification.isMediaStyle) {
      return false;
    }
    return category == 'transport' ||
        channelId.contains('media') ||
        channelId.contains('playback') ||
        channelId.contains('transport');
  }

  static String _normalize(String value) {
    return value.replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
  }
}
