import 'dart:async';
import 'dart:io';
import 'dart:ui';
import 'package:app_tracking_transparency/app_tracking_transparency.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:facebook_app_events/facebook_app_events.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../data/local/local_storage_service.dart';

/// Meta (Facebook / Instagram) ads measurement. On for Android. Fully set up for
/// iOS but switched off there until the iOS app is released, see [_iosEnabled].
///
/// The ads are aimed at owners: the person who clicks an ad installs the app and
/// creates an org, and the goal is that someone joins with their org code. The
/// SDK reports installs and app opens on its own. The join happens on another
/// person's phone, so it is reported by the server (functions/metaEvents.js);
/// this service gives the server what it needs to credit the right install, by
/// saving the SDK's anonymous id to AdAttribution/{userId}.
///
/// Nothing here may affect login or punch-in: every call swallows its errors.
class MetaEventsService {
  static final FacebookAppEvents _fb = FacebookAppEvents();
  static Future<bool>? _init;
  static String? _refreshedFor;

  /// The one switch for Meta on iOS. While false, the SDK is never started there
  /// (Info.plist has FacebookAutoInitEnabled false), the tracking prompt is never
  /// shown and nothing is saved or sent. To release iOS with ads: set
  /// defaultValue to true, and update the privacy policy and the App Store privacy
  /// answers. To try it before that: --dart-define=META_IOS_ENABLED=true
  static const bool _iosEnabled =
      bool.fromEnvironment('META_IOS_ENABLED', defaultValue: false);

  static bool get _enabled => Platform.isAndroid || (Platform.isIOS && _iosEnabled);

  /// Starts the SDK (it is held back at launch, see the manifest). Safe to call
  /// more than once. False when it did not start or is switched off. On iOS the
  /// tracking permission is asked first, so the install is reported with the
  /// person's answer.
  static Future<bool> init() => _init ??= _start();

  static Future<bool> _start() async {
    if (!_enabled) return false;
    try {
      if (Platform.isIOS &&
          await AppTrackingTransparency.trackingAuthorizationStatus ==
              TrackingStatus.notDetermined) {
        // iOS skips the prompt without saying so if the app is not active yet.
        await Future<void>.delayed(const Duration(seconds: 1));
        await AppTrackingTransparency.requestTrackingAuthorization();
      }
      await _fb.initializeSdk();
      await _fb.activateApp();
      return true;
    } catch (e) {
      print('[Meta] init failed: $e');
      return false;
    }
  }

  /// A new user has just created an org (signed up without an org code).
  /// The only user the ads are about, so only they get the registration event
  /// and a doc for the server to find.
  static Future<void> onOwnerSignedUp(String userId) async {
    try {
      if (!_enabled) return;
      await LocalStorageService.saveMetaOwner(userId);
      if (!await init()) return;
      await _fb.logCompletedRegistration(registrationMethod: 'phone');
      await saveAttribution(userId);
    } catch (e) {
      print('[Meta] onOwnerSignedUp failed: $e');
    }
  }

  /// Saves the ids and consent again for an owner who signed up with ads on: the
  /// SDK's anonymous id can change, and so can the person's tracking choice.
  static Future<void> refreshIfOwner(String userId) async {
    try {
      if (!_enabled) return;
      // The auth builder that calls this rebuilds often: once per launch is enough.
      if (_refreshedFor == userId) return;
      if (!LocalStorageService.isMetaOwner(userId)) return;
      _refreshedFor = userId;
      if (!await init()) return;
      await saveAttribution(userId);
    } catch (e) {
      print('[Meta] refresh failed: $e');
    }
  }

  static Future<void> saveAttribution(String userId) async {
    final anonId = await _fb.getAnonymousId();
    if (anonId == null || anonId.isEmpty) return;

    var trackingAllowed = true; // Android has no tracking prompt
    var madid = '';
    if (Platform.isIOS) {
      trackingAllowed = await AppTrackingTransparency.trackingAuthorizationStatus ==
          TrackingStatus.authorized;
      if (trackingAllowed) {
        madid = await AppTrackingTransparency.getAdvertisingIdentifier();
        if (madid == '00000000-0000-0000-0000-000000000000') madid = '';
      }
    }

    await FirebaseFirestore.instance.collection('AdAttribution').doc(userId).set({
      'anonId': anonId,
      // Removed when there is none, so a withdrawn permission does not leave the old id.
      'madid': madid.isEmpty ? FieldValue.delete() : madid,
      'platform': Platform.isIOS ? 'ios' : 'android',
      'advertiserTrackingEnabled': trackingAllowed,
      'extinfo': await _extinfo(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  /// Meta's "extended device info": 16 values in a fixed order, "" where unknown.
  /// The server sets the first (platform version marker) itself.
  static Future<List<String>> _extinfo() async {
    final pkg = await PackageInfo.fromPlatform();
    final plugin = DeviceInfoPlugin();
    String os;
    String model;
    if (Platform.isIOS) {
      final ios = await plugin.iosInfo;
      os = ios.systemVersion;
      model = ios.utsname.machine;
    } else {
      final android = await plugin.androidInfo;
      os = android.version.release;
      model = android.model;
    }
    final view = PlatformDispatcher.instance.views.firstOrNull;
    final size = view?.physicalSize;
    final zone = DateTime.now().timeZoneName;
    return [
      '', // 0 version marker, set by the server
      pkg.packageName, // 1
      pkg.buildNumber, // 2
      pkg.version, // 3
      os, // 4
      model, // 5
      PlatformDispatcher.instance.locale.toString(), // 6
      zone, // 7
      '', // 8 carrier
      size == null ? '' : size.width.round().toString(), // 9
      size == null ? '' : size.height.round().toString(), // 10
      view == null ? '' : view.devicePixelRatio.toStringAsFixed(2), // 11
      Platform.numberOfProcessors.toString(), // 12
      '', // 13 total storage
      '', // 14 free storage
      zone, // 15
    ];
  }
}
