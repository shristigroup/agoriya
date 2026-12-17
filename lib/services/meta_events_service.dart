import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:facebook_app_events/facebook_app_events.dart';
import '../core/constants/app_constants.dart';
import '../data/local/local_storage_service.dart';

/// Meta (Facebook / Instagram) ads measurement, on Android and iOS. The ads are
/// aimed at owners, and every event is sent from the owner's phone:
///  - install and app open: by the SDK itself
///  - sign-up: when a new user creates an org
///  - OrgMemberJoined: on the first launch after someone has joined their org
///
/// On iOS the tracking permission is never asked for, so there is no advertising
/// id and Meta gets aggregated numbers (SKAdNetwork).
///
/// Nothing here may affect login or punch-in: every call swallows its errors.
class MetaEventsService {
  static final FacebookAppEvents _fb = FacebookAppEvents();
  static Future<bool>? _init;
  static String? _checkedFor;

  /// Starts the SDK (it is held back at launch, see the manifest and Info.plist).
  /// Safe to call more than once. False when it did not start.
  static Future<bool> init() => _init ??= _start();

  static Future<bool> _start() async {
    try {
      await _fb.initializeSdk();
      await _fb.activateApp();
      return true;
    } catch (e) {
      print('[Meta] init failed: $e');
      return false;
    }
  }

  /// A new user has just created the org [code] (signed up without an org code).
  static Future<void> onOwnerSignedUp(String userId, String code) async {
    try {
      await LocalStorageService.saveMetaPendingJoin(userId, code);
      if (!await init()) return;
      await _fb.logCompletedRegistration(registrationMethod: 'phone');
    } catch (e) {
      print('[Meta] onOwnerSignedUp failed: $e');
    }
  }

  /// Logs OrgMemberJoined once, if this user created an org on this phone and it
  /// now has a second member. Checks once per launch; for everyone else, and after
  /// the event is logged, there is nothing saved and this returns without a read.
  static Future<void> reportJoinIfAny(String userId) async {
    try {
      final code = LocalStorageService.getMetaPendingJoin(userId);
      if (code == null) return;
      // The auth builder that calls this rebuilds often.
      if (_checkedFor == userId) return;
      _checkedFor = userId;

      final doc = await FirebaseFirestore.instance
          .collection(AppConstants.codesCollection)
          .doc(code)
          .get(const GetOptions(source: Source.server));
      final members = (doc.data()?['currentUserCount'] as num?)?.toInt() ?? 0;
      if (members < 2) return;

      if (!await init()) return;
      await _fb.logEvent(name: 'OrgMemberJoined');
      await LocalStorageService.clearMetaPendingJoin(userId);
    } catch (e) {
      print('[Meta] join check failed: $e');
    }
  }
}
