import 'dart:async';
import 'dart:io';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:firebase_messaging/firebase_messaging.dart' show AuthorizationStatus;
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'home_event.dart';
import 'home_state.dart';
import '../../../data/data_manager.dart';
import '../../../data/local/local_storage_service.dart';
import '../../../data/models/visit_model.dart';
import '../../../data/models/location_model.dart';
import '../../../data/models/tracking_model.dart';
import '../../../core/utils/app_utils.dart';
import '../../../services/location_tracking_service.dart';
import '../../../services/location_sync_service.dart';
import '../../../services/network_check.dart';
import '../../../services/notification_service.dart';
import '../../../services/punch_out_errors.dart';

class HomeBloc extends Bloc<HomeEvent, HomeState> {
  final String userId;

  bool _snapping = false;
  Completer<void>? _snapDone;
  bool _punchingOut = false;

  static const String _sizeLimitMessage =
      "We're unable to save any more of your location updates for today — "
      "the storage limit for today's tracking has been reached. Please "
      'contact the app administrator.';

  StreamSubscription? _newPointSub;
  StreamSubscription? _autoPunchOutSub;

  HomeBloc({required this.userId}) : super(HomeInitial()) {
    on<HomeInitEvent>(_onInit);
    on<PunchInEvent>(_onPunchIn);
    on<PunchOutEvent>(_onPunchOut);
    on<ResumeSessionEvent>(_onResumeSession);
    on<AppResumedEvent>(_onAppResumed);
    on<AppPausedEvent>(_onAppPaused);
    on<ReconcileWithServerEvent>(
        (event, emit) async => _reconcileAutoPunchOut(emit));
    on<AutoPunchOutAcknowledgedEvent>((event, emit) {
      final s = state;
      if (s is HomeLoaded) emit(s.copyWith(clearAutoPunchedOut: true));
    });
    on<PermissionPunchOutAcknowledgedEvent>((event, emit) {
      final s = state;
      if (s is HomeLoaded) emit(s.copyWith(clearPermissionPunchOut: true));
    });
    on<NewLocationPointEvent>(_onNewLocationPoint);
    on<CreateVisitEvent>(_onCreateVisit);
    on<UpdateVisitEvent>(_onUpdateVisit);
    on<CheckOutVisitEvent>(_onCheckOutVisit);
    on<AddCommentEvent>(_onAddComment);

    final bgService = FlutterBackgroundService();

    _autoPunchOutSub = NotificationService.autoPunchOutEvents
        .listen((_) => add(ReconcileWithServerEvent()));

    _newPointSub = bgService.on('newPoint').listen((data) {
      if (data == null) return;
      final batch = ((data['currentBatch'] as List?) ?? const [])
          .map((e) => LocationPoint.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      final anchorJson = data['lastConfirmedPoint'] as Map?;
      final anchor = anchorJson != null
          ? LocationPoint.fromJson(Map<String, dynamic>.from(anchorJson))
          : null;
      add(NewLocationPointEvent(
        processBatch: (data['processBatch'] as bool?) ?? false,
        currentBatch: batch,
        lastConfirmedPoint: anchor,
      ));
    });
  }

  @override
  Future<void> close() {
    _autoPunchOutSub?.cancel();
    _newPointSub?.cancel();
    return super.close();
  }

  // ── Init ──────────────────────────────────────────────────────────────────

  Future<void> _onInit(HomeInitEvent event, Emitter<HomeState> emit) async {
    emit(HomeLoading());

    final today = AppUtils.todayKey();

    await DataManager.seedTodayDataAsAppHasReinstalled(userId, today);

    final tracking = DataManager.getActiveTracking();
    final visits = await DataManager.getVisitsForDay(userId, today);

    emit(HomeLoaded(tracking: tracking, visits: visits));

    // The server may have closed the session while the app was dead — find
    // out before restarting tracking for a session that no longer exists.
    if (await _reconcileAutoPunchOut(emit)) return;

    // ...or reopened it (a late wake-up resumes a session the watchdog closed).
    final reopened = await _reconcileReopened(emit);

    await _ensureServiceMatchesTracking(reopened ?? tracking, emit,
        resendParams: true);
    await _processBatch(emit);
  }

  // ── Punch In ──────────────────────────────────────────────────────────────

  Future<void> _onPunchIn(
      PunchInEvent event, Emitter<HomeState> emit) async {
    try {
      final today = AppUtils.todayKey();
      final tracking = await DataManager.punchIn(
          userId, today, DateTime.now(), event.imageUrl,
          anomaly: event.anomaly);
      // fresh: true — a genuine new session, so the isolate wipes any
      // leftover cursor state (currentBatch/pendingSampleCount/
      // lastConfirmedPoint) from a previous day/session before sampling.
      // The one place autoPunchOutDisabled is read; the isolate keeps it.
      await LocationTrackingService.start(userId, today, tracking.id,
          fresh: true,
          heartbeatDisabled: await DataManager.isAutoPunchOutDisabled(userId));
      emit(PunchInSuccess(tracking));
    } catch (e) {
      emit(HomeError(e.toString()));
    }
  }

  // ── Punch Out ─────────────────────────────────────────────────────────────

  Future<void> _onPunchOut(
      PunchOutEvent event, Emitter<HomeState> emit) async {
    if (_punchingOut) return;
    _punchingOut = true;

    final current = state;
    if (current is! HomeLoaded) {
      _punchingOut = false;
      return;
    }
    if (current.tracking == null) {
      _punchingOut = false;
      return;
    }

    emit(current.copyWith(
      isPunchingOut: true,
      punchOutSynced: 0,
      punchOutTotal: 0,
      punchOutStartedAt: DateTime.now(),
    ));

    // Check the connection before touching anything. Offline, the final sync
    // and the punch-out write would just queue and never finish, and tracking
    // has to keep running if the user can't punch out.
    if (!await NetworkCheck.isOnline()) {
      emit(HomeError(PunchOutMessages.offline));
      emit(current.copyWith(isPunchingOut: false));
      _punchingOut = false;
      return;
    }

    try {
      final now = DateTime.now();

      // Sync EVERY pending point first (OSRM, clean, write, 10 at a time) and
      // only then close the session. The tracking isolate must still be alive
      // to answer the sync, so this happens before stop() below.
      await _processBatch(emit, forceSync: true, punchOut: true);

      // Everything up to the moment of the tap must now be stored. If not
      // (the connection dropped part-way) do not punch out.
      final latest = state is HomeLoaded ? state as HomeLoaded : current;
      if (latest.currentBatch.any((p) => !p.timestamp.isAfter(now))) {
        throw const PunchOutSyncIncomplete();
      }

      // Close the session on the server FIRST and stop tracking only once
      // that has succeeded. Stopping first would leave the session open on
      // the server, with nothing feeding it, whenever this write fails.
      // (If the write times out it may still land later; the next resume
      // then finds the session closed and reconciles it.)
      final updatedTracking = await DataManager.punchOut(
        userId: userId,
        currentTracking: current.tracking!,
        timestamp: now,
        anomaly: event.anomaly,
      );

      LocationTrackingService.stop();

      emit(PunchOutSuccess(
        tracking: updatedTracking,
        totalTime: updatedTracking.attendanceDuration,
        thenLogout: event.thenLogout,
      ));
    } catch (e) {
      print('[HomeBloc] punchOut error: $e');
      // Still punched in and still tracking: show why, and put the screen back
      // in its loaded state so the user can simply try again.
      final restored = (state is HomeLoaded ? state as HomeLoaded : current)
          .copyWith(isPunchingOut: false);
      emit(HomeError(PunchOutMessages.forError(e)));
      emit(restored);
    } finally {
      _punchingOut = false;
    }
  }

  // ── Resume Session ────────────────────────────────────────────────────────

  Future<void> _onResumeSession(
      ResumeSessionEvent event, Emitter<HomeState> emit) async {
    if (state is! HomeLoaded) return;
    final current = state as HomeLoaded;
    if (current.tracking?.isPunchedOut != true) return;

    try {
      final today = AppUtils.todayKey();
      final resumed =
          await DataManager.resumeSession(userId, current.tracking!);
      // Not fresh — continuing the same day's session, cursor state (if any
      // survived) should be kept.
      await LocationTrackingService.start(userId, today, resumed.id);
      emit(current.copyWith(tracking: resumed));
    } catch (e) {
      // Nothing was written and tracking was not started; the user can retry.
      print('[HomeBloc] resumeSession error: $e');
      emit(HomeError(ResumeMessages.forError(e)));
      emit(current);
    }
  }

  // ── App Resumed (foreground) ──────────────────────────────────────────────

  Future<void> _onAppResumed(
      AppResumedEvent event, Emitter<HomeState> emit) async {
    if (state is! HomeLoaded) return;
    var current = state as HomeLoaded;

    // An auto-closed session may have been reopened on the server meanwhile.
    if (current.tracking?.isPunchedIn != true) {
      if (await _reconcileReopened(emit) == null) return;
      current = state as HomeLoaded;
    }

    // First, has the server closed this session behind our back?
    if (await _reconcileAutoPunchOut(emit)) return;

    // Reopen locationsBox/settingsBox + reacquire the lock released in
    // _onAppPaused — must happen before _processBatch reads finalLocations,
    // since the FCM watchdog may have synced a batch to disk while we were
    // backgrounded and not holding the lock.
    await LocalStorageService.reopenLocationsBoxForForeground();

    // The isolate may have been killed by the OS while backgrounded, or the
    // user may have revoked a permission while away — reconcile before
    // syncing, same check _onInit uses.
    await _ensureServiceMatchesTracking(current.tracking, emit);
    await _processBatch(emit);
  }

  // ── Reconcile with server-side auto punch-out ────────────────────────────
  // The watchdog (Cloud Function) can close a session itself when the phone
  // stops reporting. It tells the user by push, but the app used to keep
  // trusting its LOCAL model — still showing "punched in" and still
  // tracking into a session the manager already sees as closed. This asks
  // the server and, if it's closed, brings the phone in line. Returns true
  // if the session turned out to be closed.

  Future<bool> _reconcileAutoPunchOut(Emitter<HomeState> emit) async {
    final current = state;
    if (current is! HomeLoaded) return false;
    // Only ever for the signed-in user's own session (HomeBloc is also used
    // to view a team member read-only).
    if (LocalStorageService.getUser()?.id != userId) return false;
    final local = current.tracking;
    if (local == null || !local.isPunchedIn) return false;

    try {
      final remote =
          await DataManager.fetchTrackingFromServer(userId, local.id);
      if (remote == null || !remote.isStopped) return false;

      // Push whatever the isolate still holds to the (now closed) session so
      // its distance and points aren't lost, then stop tracking.
      try {
        await _processBatch(emit, forceSync: true);
      } catch (_) {}
      LocationTrackingService.stop();
      await LocalStorageService.saveTracking(remote);

      final latest = state;
      if (latest is HomeLoaded) {
        emit(latest.copyWith(
          tracking: remote,
          isRefreshing: false,
          // Only the watchdog's closes get the notice; a close made from the
          // user's own other device doesn't need one.
          autoPunchedOutAt:
              remote.wasAutoClosed ? (remote.stopTime ?? DateTime.now()) : null,
        ));
      }
      print('[HomeBloc] session ${local.id} was closed by the server '
          '(reason=${remote.autoClosedReason}) — local state reconciled');
      return true;
    } catch (e) {
      // Offline or a transient error — leave the local state alone; the next
      // resume/init tries again.
      print('[HomeBloc] reconcile skipped: $e');
      return false;
    }
  }

  // The local copy says the watchdog closed the session, but a late wake-up
  // reopened it on the server (its isolate can't update this one's copy): bring
  // the copy and the screen in line. Returns the reopened session, or null.

  Future<TrackingModel?> _reconcileReopened(Emitter<HomeState> emit) async {
    final current = state;
    if (current is! HomeLoaded) return null;
    if (LocalStorageService.getUser()?.id != userId) return null;
    final local = current.tracking;
    if (local == null || !local.isStopped || !local.wasAutoClosed) return null;

    try {
      final remote =
          await DataManager.fetchTrackingFromServer(userId, local.id);
      if (remote == null || !remote.isActive) return null;

      await LocalStorageService.saveTracking(remote);
      await LocalStorageService.saveActiveTrackingId(remote.id);
      final latest = state;
      if (latest is HomeLoaded) {
        emit(latest.copyWith(tracking: remote, clearAutoPunchedOut: true));
      }
      print('[HomeBloc] session ${local.id} was reopened on the server — '
          'local state reconciled');
      return remote;
    } catch (e) {
      // Offline etc. — leave things as they are; the next open tries again.
      print('[HomeBloc] reopen check skipped: $e');
      return null;
    }
  }

  // ── App Paused (backgrounded) ─────────────────────────────────────────────

  Future<void> _onAppPaused(
      AppPausedEvent event, Emitter<HomeState> emit) async {
    if (state is! HomeLoaded) return;
    final current = state as HomeLoaded;
    if (current.tracking?.isPunchedIn != true) return;

    // Release locationsBox/settingsBox + the cross-isolate lock so the FCM
    // watchdog (and, once added, a boot/update-triggered recovery) can
    // safely sync while we're backgrounded — see LocationsBoxLock. Safe to
    // do while still punched in: the isolate's own newPoint signals keep
    // arriving and _processBatch keeps working regardless, since it routes
    // through LocationSyncService.processBatchAndEmitLatestLocationData,
    // which checks the lock's actual state and transiently reacquires it
    // itself per call rather than assuming the box is already open.
    // Reacquired for the whole foreground session again in _onAppResumed.
    await LocalStorageService.closeLocationsBoxForBackground();
  }

  // ── Service Reconciliation ────────────────────────────────────────────────
  // Shared by _onInit (cold start) and _onAppResumed (warm resume) — the
  // one part of those two flows that's genuinely identical: given a
  // tracking model, is the service in the right run/stop state, and does it
  // have what it needs to run. Location ("Allow all the time") and
  // notification permission (and, on Android, the battery exemption) are
  // mandatory while punched in — without notification permission the manager
  // never gets punch/visit notifications. If any is missing while punched in
  // (a reinstall restores an open session with nothing granted; or the user
  // revoked one while away) the user is punched out right here rather than
  // left in a session that can't track. Permissions are only ever REQUESTED
  // from the punch-in flow in home_screen.dart, never from here.

  // [resendParams]: on a cold start the plugin may already have started the
  // service (boot, app update) with no user or session; start() then sends them.
  Future<void> _ensureServiceMatchesTracking(
      TrackingModel? tracking, Emitter<HomeState> emit,
      {bool resendParams = false}) async {
    if (state is! HomeLoaded) return;
    emit((state as HomeLoaded).copyWith(isRefreshing: true));

    final serviceRunning = await LocationTrackingService.isRunning;

    if (tracking?.isPunchedIn == true) {
      final missing = await _missingRequiredPermissions();
      if (missing.isEmpty) {
        if (!serviceRunning || resendParams) {
          await LocationTrackingService.start(
              userId, AppUtils.todayKey(), tracking!.id);
        }
      } else if (LocalStorageService.getUser()?.id == userId) {
        // Only ever the signed-in user's own session — HomeBloc is also used
        // to view a team member read-only.
        if (await _punchOutForMissingPermissions(tracking!, missing, emit)) {
          return;
        }
      }
    } else if (serviceRunning) {
      LocationTrackingService.stop();
    }

    if (state is HomeLoaded) {
      emit((state as HomeLoaded).copyWith(isRefreshing: false));
    }
  }

  /// Closes the session now. Returns true if it was closed (state emitted).
  Future<bool> _punchOutForMissingPermissions(TrackingModel tracking,
      List<String> missing, Emitter<HomeState> emit) async {
    try {
      // Push whatever the isolate still holds before stopping, if it is
      // still around; failures here must not stop the punch-out itself.
      try {
        await _processBatch(emit, forceSync: true);
      } catch (_) {}
      LocationTrackingService.stop();

      final updated = await DataManager.punchOut(
        userId: userId,
        currentTracking: tracking,
        timestamp: DateTime.now(),
        reason: 'permissions_missing',
      );
      if (state is HomeLoaded) {
        emit((state as HomeLoaded).copyWith(
          tracking: updated,
          isRefreshing: false,
          permissionPunchOut: missing,
        ));
      }
      print('[HomeBloc] punched out — permissions missing: $missing');
      return true;
    } catch (e) {
      // Offline etc. — leave the session as it is; the next resume retries.
      print('[HomeBloc] permission punch-out failed: $e');
      return false;
    }
  }

  /// Names of the mandatory-while-punched-in permissions this phone lacks.
  Future<List<String>> _missingRequiredPermissions() async {
    final missing = <String>[];
    if (await Geolocator.checkPermission() != LocationPermission.always) {
      missing.add('Location set to "Allow all the time"');
    }
    if (await NotificationService.getPermissionStatus() !=
        AuthorizationStatus.authorized) {
      missing.add('Notifications enabled');
    }
    // Android-only — permission_handler has no concept of battery
    // optimization on iOS, so there's nothing to check there.
    if (Platform.isAndroid &&
        !(await Permission.ignoreBatteryOptimizations.status).isGranted) {
      missing.add('Battery optimization disabled for TrackFolks');
    }
    return missing;
  }

  // ── New Location Point ────────────────────────────────────────────────────
  // The background isolate is the sole owner of currentBatch/
  // lastConfirmedPoint and pushes their current values with every sample.
  // Every sample gets a cheap, purely in-memory UI update straight from the
  // event payload — no Hive/isolate round-trip. Only on a flush signal does
  // this go on to drive the OSRM+Firestore sync via _processBatch.

  Future<void> _onNewLocationPoint(
      NewLocationPointEvent event, Emitter<HomeState> emit) async {
    if (state is! HomeLoaded) return;
    final current = state as HomeLoaded;
    if (current.tracking?.isPunchedIn != true) return;

    final point = LocationSyncService.resolveLastKnownLocationWithTimestamp(
      currentBatch: event.currentBatch,
      lastConfirmedPoint: event.lastConfirmedPoint,
      finalLocations: current.finalLocations,
    );

    emit(current.copyWith(
      currentBatch: event.currentBatch,
      currentBatchDistance: LocationSyncService.batchDistanceKm(
          event.currentBatch, current.finalLocations),
      lastKnownLocation: point?.position ?? current.lastKnownLocation,
      lastGpsUpdateTime: point != null
          ? point.timestamp.add(Duration(seconds: point.durationSeconds ?? 0))
          : current.lastGpsUpdateTime,
    ));

    if (event.processBatch) await _processBatch(emit);
  }

  // ── Process Batch ─────────────────────────────────────────────────────────
  // Thin Bloc-side wrapper around LocationSyncService.
  // processBatchAndEmitLatestLocationData — the shared entry point also
  // used by the FCM watchdog. This just adds what only a Bloc can do:
  // re-entrancy guard, isSnapping UI state, applying the result via emit,
  // and the one-time size-limit toast. [forceSync] is used by punch-out to
  // flush whatever's pending regardless of the normal batch-size threshold.

  Future<void> _processBatch(Emitter<HomeState> emit,
      {bool forceSync = false, bool punchOut = false}) async {
    if (state is! HomeLoaded) return;
    if (_snapping) {
      // Punch-out must not skip its final sync: wait for the one running.
      if (!punchOut) return;
      while (_snapping) {
        await _snapDone?.future;
      }
      if (state is! HomeLoaded) return;
    }

    final current = state as HomeLoaded;
    if (current.tracking == null) return;

    _snapping = true;
    _snapDone = Completer<void>();
    emit(current.copyWith(isSnapping: true));

    bool sizeLimitJustHit = false;

    try {
      final result =
          await LocationSyncService.processBatchAndEmitLatestLocationData(
        userId: userId,
        trackingId: current.tracking!.id,
        forceSync: forceSync,
        punchOut: punchOut,
        onProgress: punchOut
            ? (done, total) {
                if (state is HomeLoaded) {
                  emit((state as HomeLoaded)
                      .copyWith(punchOutSynced: done, punchOutTotal: total));
                }
              }
            : null,
      );
      sizeLimitJustHit = result?.sizeLimitJustHit ?? false;

      if (state is HomeLoaded) {
        final latest = state as HomeLoaded;
        emit(result == null
            ? latest.copyWith(isSnapping: false)
            : latest.copyWith(
                isSnapping: false,
                finalLocations: result.finalLocations,
                finalLocationsDistance: result.finalLocationsDistance,
                currentBatch: result.currentBatch,
                currentBatchDistance: result.currentBatchDistance,
                lastKnownLocation: result.lastKnownLocation,
                lastGpsUpdateTime: result.lastActiveAt,
              ));
      }
    } catch (e) {
      // The service already catches its own errors and returns null for
      // expected sync failures — this is a backstop for anything else (e.g.
      // a LocationsBoxLock violation, which should never happen in correct
      // code), so isSnapping never gets stuck true. Surfaced via HomeError
      // since this class of error is worth the user seeing and reporting,
      // unlike an expected/retryable sync failure.
      print('[HomeBloc] processBatch error: $e');
      if (state is HomeLoaded) {
        final restored = (state as HomeLoaded).copyWith(isSnapping: false);
        emit(HomeError(e.toString()));
        emit(restored);
      }
    } finally {
      _snapping = false;
      _snapDone?.complete();
      _snapDone = null;
    }

    // sizeLimitJustHit comes from LocationSyncService, which computed it
    // safely while the lock was held — never read LocalStorageService
    // directly here, since by this point the box may have already been
    // closed again (the backgrounded case) and a direct read would throw.
    if (sizeLimitJustHit) {
      final latestLoaded = state is HomeLoaded ? state as HomeLoaded : current;
      emit(HomeError(_sizeLimitMessage));
      emit(latestLoaded.copyWith());
    }
  }

  // ── Visits ────────────────────────────────────────────────────────────────

  Future<void> _onCreateVisit(
      CreateVisitEvent event, Emitter<HomeState> emit) async {
    if (state is! HomeLoaded) return;
    final current = state as HomeLoaded;
    try {
      final today = AppUtils.todayKey();
      final now = DateTime.now();
      final visitId =
          AppUtils.visitDocId(event.clientName, event.location, now);
      final visit = VisitModel(
        id: visitId,
        clientName: event.clientName,
        location: event.location,
        checkinTimestamp: now,
      );

      final updatedTracking =
          await DataManager.createVisit(userId, visit, current.tracking);
      final allVisits = await DataManager.getVisitsForDay(userId, today);

      emit(VisitCreated(visit));
      emit(current.copyWith(
        tracking: updatedTracking ?? current.tracking,
        visits: allVisits,
      ));
    } catch (e) {
      emit(HomeError(e.toString()));
    }
  }

  Future<void> _onUpdateVisit(
      UpdateVisitEvent event, Emitter<HomeState> emit) async {
    if (state is! HomeLoaded) return;
    final current = state as HomeLoaded;
    try {
      await DataManager.updateVisit(userId, event.visit);
      final allVisits =
          await DataManager.getVisitsForDay(userId, AppUtils.todayKey());
      emit(VisitUpdated(event.visit));
      emit(current.copyWith(visits: allVisits));
    } catch (e) {
      emit(HomeError(e.toString()));
    }
  }

  Future<void> _onCheckOutVisit(
      CheckOutVisitEvent event, Emitter<HomeState> emit) async {
    add(UpdateVisitEvent(
        event.visit.copyWith(checkoutTimestamp: DateTime.now())));
  }

  Future<void> _onAddComment(
      AddCommentEvent event, Emitter<HomeState> emit) async {
    try {
      await DataManager.addComment(
          event.targetUserId, event.visitId, event.text);
    } catch (e) {
      emit(HomeError(e.toString()));
    }
  }
}
