import 'package:flutter_background_service/flutter_background_service.dart';
import '../data/data_manager.dart';
import '../data/models/shift_model.dart';
import '../data/models/tracking_model.dart';
import '../data/repositories/firestore_repository.dart';
import 'device_info_service.dart';
import 'location_sync_service.dart';
import 'location_tracking_service.dart';
import 'network_check.dart';
import 'shift_service.dart';

/// Everything punch in and punch out need from the server and the tracker, in
/// one place so tests can stand in for it. No logic belongs here.
class PunchServices {
  const PunchServices();

  Future<TrackingModel?> latestSession(String userId) =>
      FirestoreRepository().getLatestTracking(userId);

  Future<ShiftModel?> myShift() => ShiftService.myShift();

  Future<void> reportDevice(String userId) =>
      DeviceInfoService.report(userId, force: true);

  Future<bool> isOnline() => NetworkCheck.isOnline();

  Future<LocationSyncResult?> syncLocations({
    required String userId,
    required String trackingId,
    required bool forceSync,
    required bool punchOut,
    void Function(int done, int total)? onProgress,
  }) =>
      LocationSyncService.processBatchAndEmitLatestLocationData(
        userId: userId,
        trackingId: trackingId,
        forceSync: forceSync,
        punchOut: punchOut,
        onProgress: onProgress,
      );

  Future<TrackingModel> closeSession({
    required String userId,
    required TrackingModel tracking,
    required DateTime at,
    Map<String, dynamic>? anomaly,
  }) =>
      DataManager.punchOut(
          userId: userId, currentTracking: tracking, timestamp: at, anomaly: anomaly);

  void stopTracking() => LocationTrackingService.stop();

  /// New points from the tracking service.
  Stream<Map<String, dynamic>?> get locationUpdates =>
      FlutterBackgroundService().on('newPoint');
}
