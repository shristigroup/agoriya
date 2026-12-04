import 'dart:async';
import 'dart:convert';
import 'dart:ui';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/material.dart';
import '../core/constants/app_constants.dart';
import '../core/utils/failure_text.dart';
import '../data/data_manager.dart';
import '../data/repositories/firestore_repository.dart';
import '../firebase_options.dart';
import 'location_sync_service.dart';

// Top-level FCM background handler (required to be top-level, and a
// separate isolate entry point on Android — needs its own plugin/Firebase
// init, same pattern as location_tracking_service.dart's _onStart).
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  print('[FCM] Background message received | data=${message.data}');

  final type = message.data['type'] as String?;

  if (type == 'auto_punch_out') {
    // The watchdog already closed the session server-side and sent this as
    // a display notification (not data-only) — the OS shows it on its own.
    // Nothing for the app to do.
    print('[FCM] auto_punch_out received — session already closed server-side');
    return;
  }

  if (type != 'location_wakeup') {
    print('[FCM] Ignoring — unrecognized type: $type');
    return;
  }

  final userId = message.data['userId'] as String?;
  final date = message.data['date'] as String?;
  final trackingId = message.data['trackingId'] as String?;
  if (userId == null || date == null || trackingId == null) {
    print('[FCM] location_wakeup missing userId/date/trackingId — ignoring '
        '(data=${message.data})');
    return;
  }

  print('[FCM] location_wakeup → restarting tracking '
      '| userId=$userId date=$date trackingId=$trackingId');

  try {
    DartPluginRegistrant.ensureInitialized();
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
    }

    // Acknowledge the wake-up on the Tracking doc so the server side can tell
    // "message never reached the phone" from "reached it but tracking would
    // not restart". Not awaited: offline, a Firestore write only completes
    // once it reaches the server, and recovery must not wait on that.
    final trackingRef = FirebaseFirestore.instance
        .collection(AppConstants.usersCollection)
        .doc(userId)
        .collection(AppConstants.trackingCollection)
        .doc(trackingId);
    Future<void> ack(Map<String, dynamic> fields) async {
      try {
        await trackingRef.update(fields).timeout(const Duration(seconds: 5));
      } catch (e) {
        print('[FCM] wake-up ack not written: $e');
      }
    }

    // ignore: unawaited_futures
    ack({
      'wakeupReceivedAt': Timestamp.now(),
      'wakeupCount': FieldValue.increment(1),
      'wakeupResult': 'received',
    });

    // Silent high-priority messages that never produce a notification can
    // lose their priority on Android (FCM then holds them while the phone
    // dozes), so each wake-up shows a quiet one. Fixed id: a second wake-up
    // replaces it rather than stacking.
    await _showWakeupNotice();

    // The watchdog may have auto-closed the session while this push was in
    // flight: resume it, so the user finds themselves still punched in.
    final skipReason = await _whySkipRestart(userId, trackingId);
    if (skipReason != null) {
      print('[FCM] location_wakeup ignored — $skipReason');
      await ack({'wakeupResult': 'skipped: $skipReason'});
      return;
    }

    // This handler is its own fresh engine, which never ran the app's
    // normal main(), so it always needs its own initialize()+start() —
    // safe to call even if the service was already alive (start() no-ops
    // to a param update).
    await LocationSyncService.initializeAndStart(userId, date, trackingId);

    // The watchdog now wakes the app off the fast heartbeat signal, which
    // can fire well before pendingSampleCount reaches the normal
    // batch-size threshold — so don't always force a sync, just restarting
    // sampling is often enough. Only force it if the last actual Firestore
    // sync is stale beyond a full batch interval, so a session that was
    // genuinely dead for a while doesn't sit waiting for the next natural
    // batch boundary to become visible to the manager again.
    final forceSync = await LocationSyncService.isFinalLocationsStale();
    final result = await LocationSyncService.processBatchAndEmitLatestLocationData(
      userId: userId,
      trackingId: trackingId,
      forceSync: forceSync,
    );
    if (result != null) {
      print('[FCM] Pending batch synced from background handler '
          '| ${result.finalLocations.length} points, '
          '${result.finalLocationsDistance.toStringAsFixed(3)} km');
    }

    print('[FCM] location_wakeup handled successfully');
    await ack({'wakeupResult': 'restarted'});
  } catch (e, st) {
    print('[FCM] location_wakeup error: $e\n$st');
    await _ackFailure(userId, trackingId, failureText(e, st));
  }
}

/// Null when tracking should restart for this wake-up; else why not.
///  - open: restart
///  - auto-closed by the watchdog and still the latest session: resume, restart
///  - closed any other way, or a newer session exists: no
/// Anything that cannot be confirmed also means no; the next ping tries again.
Future<String?> _whySkipRestart(String userId, String trackingId) async {
  try {
    final repo = FirestoreRepository();
    final tracking = await repo.getTrackingById(userId, trackingId);
    if (tracking == null) return 'session not found';
    if (tracking.isActive) return null;
    if (tracking.autoClosedReason != kAutoClosedNoLocation) {
      return 'session closed';
    }

    final latest = await repo.getLatestTracking(userId);
    if (latest != null && latest.id != trackingId) {
      return 'a newer session exists';
    }

    final resumed = await DataManager.resumeSessionOnServer(userId, trackingId,
        onlyIfAutoClosed: true);
    if (!resumed) return 'session closed';
    print('[FCM] resumed auto-closed session $trackingId');
    return null;
  } catch (e) {
    print('[FCM] could not confirm the session: $e');
    return 'session could not be confirmed';
  }
}

const _wakeupNoticeId = 9001;
const _wakeupChannel = AndroidNotificationChannel(
  'trackfolks_wakeup',
  'Tracking recovery',
  description: 'Shown briefly when TrackFolks restarts location tracking',
  importance: Importance.low,
);

/// Quiet "restoring tracking" notice. Tapping it opens the app (default
/// behaviour). Best effort: a failure here must never stop the restart.
Future<void> _showWakeupNotice() async {
  try {
    // The background isolate has its own plugin instance; it needs its own init.
    final plugin = FlutterLocalNotificationsPlugin();
    await plugin.initialize(const InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    ));
    await plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(_wakeupChannel);
    await plugin.show(
      _wakeupNoticeId,
      'TrackFolks',
      'Restoring location tracking',
      NotificationDetails(
        android: AndroidNotificationDetails(
          _wakeupChannel.id,
          _wakeupChannel.name,
          channelDescription: _wakeupChannel.description,
          importance: Importance.low,
          priority: Priority.low,
          icon: '@mipmap/ic_launcher',
          timeoutAfter: 5 * 60 * 1000, // don't leave a stale notice behind
        ),
        iOS: const DarwinNotificationDetails(
          presentSound: false,
          presentBadge: false,
        ),
      ),
    );
  } catch (e) {
    print('[FCM] wake-up notice not shown: $e');
  }
}

/// Failure ack from the catch block, where the `ack` closure above is out of
/// scope. Best effort — Firebase may be what failed.
Future<void> _ackFailure(String userId, String trackingId, String reason) async {
  try {
    await FirebaseFirestore.instance
        .collection(AppConstants.usersCollection)
        .doc(userId)
        .collection(AppConstants.trackingCollection)
        .doc(trackingId)
        .update({'wakeupResult': 'failed: $reason'}).timeout(const Duration(seconds: 5));
  } catch (_) {}
}

class NotificationService {
  static final FirebaseMessaging _fcm = FirebaseMessaging.instance;
  static final FlutterLocalNotificationsPlugin _localNotifications =
      FlutterLocalNotificationsPlugin();

  static const AndroidNotificationChannel _channel = AndroidNotificationChannel(
    'trackfolks_notifications',
    'TrackFolks Notifications',
    description: 'Notifications for TrackFolks activities',
    importance: Importance.high,
  );

  /// Called by the app to navigate on notification tap.
  /// Receives a decoded Map<String, dynamic> of FCM data.
  static Function(Map<String, dynamic> data)? onNotificationTap;

  static final StreamController<void> _autoPunchOutController =
      StreamController<void>.broadcast();

  /// Fires when an `auto_punch_out` push arrives while the app is open, so
  /// HomeBloc can reconcile its local state with the server's.
  static Stream<void> get autoPunchOutEvents => _autoPunchOutController.stream;

  static Future<void> initialize() async {
    // Register background handler
    FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);

    const androidSettings =
        AndroidInitializationSettings('@mipmap/ic_launcher');
    const iosSettings = DarwinInitializationSettings(
      requestAlertPermission: false,
      requestBadgePermission: false,
      requestSoundPermission: false,
    );
    await _localNotifications.initialize(
      const InitializationSettings(
          android: androidSettings, iOS: iosSettings),
      onDidReceiveNotificationResponse: (details) {
        if (details.payload != null) {
          try {
            final data =
                Map<String, dynamic>.from(jsonDecode(details.payload!));
            onNotificationTap?.call(data);
          } catch (_) {}
        }
      },
    );

    await _localNotifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(_channel);

    // Foreground FCM
    FirebaseMessaging.onMessage.listen((message) {
      _showLocalNotification(message);
      if (message.data['type'] == 'auto_punch_out') {
        _autoPunchOutController.add(null);
      }
    });

    // App opened from background via notification tap
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      onNotificationTap?.call(message.data);
    });

    // App launched from terminated state via notification tap
    final initial = await _fcm.getInitialMessage();
    if (initial != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        onNotificationTap?.call(initial.data);
      });
    }
  }

  static Future<bool> requestPermission() async {
    final settings = await _fcm.requestPermission(
      alert: true,
      badge: true,
      sound: true,
    );
    return settings.authorizationStatus == AuthorizationStatus.authorized;
  }

  static Future<AuthorizationStatus> getPermissionStatus() async {
    final settings = await _fcm.getNotificationSettings();
    return settings.authorizationStatus;
  }

  static Future<String?> getToken() async {
    return await _fcm.getToken();
  }

  /// A notification made by the app itself (not pushed), for example when the
  /// assistant's reply arrives while the app is in the background.
  static Future<void> showLocal(String title, String body, Map<String, dynamic> data) =>
      _localNotifications.show(
        title.hashCode & 0x7fffffff,
        title,
        body,
        NotificationDetails(
          android: AndroidNotificationDetails(
            _channel.id,
            _channel.name,
            channelDescription: _channel.description,
            importance: Importance.high,
            priority: Priority.high,
            icon: '@mipmap/ic_launcher',
          ),
          iOS: const DarwinNotificationDetails(),
        ),
        payload: jsonEncode(data),
      );

  static void _showLocalNotification(RemoteMessage message) {
    final notification = message.notification;
    if (notification == null) return;

    // A team member's events share one collapseId (set by the server): same
    // notification id, so the newest replaces the earlier one in the tray.
    final collapseId = message.data['collapseId'] as String?;
    _localNotifications.show(
      collapseId != null ? collapseId.hashCode & 0x7fffffff : message.hashCode,
      notification.title,
      notification.body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channel.id,
          _channel.name,
          channelDescription: _channel.description,
          importance: Importance.high,
          priority: Priority.high,
          icon: '@mipmap/ic_launcher',
        ),
        iOS: const DarwinNotificationDetails(),
      ),
      // Encode data as JSON string for payload
      payload: jsonEncode(message.data),
    );
  }
}
