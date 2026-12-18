import 'dart:io' show File;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:firebase_messaging/firebase_messaging.dart'
    show AuthorizationStatus;
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/utils/app_utils.dart';
import '../../../data/local/local_storage_service.dart';
import '../../../data/data_manager.dart';
import '../../../data/models/shift_model.dart';
import '../../../data/models/tracking_model.dart';
import '../../../data/models/visit_model.dart';
import '../../../data/repositories/firestore_repository.dart';
import '../bloc/home_bloc.dart';
import '../bloc/home_event.dart';
import '../bloc/home_state.dart';
import '../track/track_tab.dart';
import '../visits/visits_tab.dart';
import '../visits/check_in_screen.dart';
import '../screens/punch_in_camera_screen.dart';
import '../screens/punch_animations_screen.dart';
import '../../auth/bloc/auth_bloc.dart';
import '../../auth/bloc/auth_event.dart';
import '../../reports/screens/reports_screen.dart';
import '../../assistant/assistant_screen.dart';
import '../../history/screens/history_screen.dart';
import '../../../services/app_version_service.dart';
import '../../../services/auto_punch_out_report.dart';
import '../../../services/oem_settings_service.dart';
import '../../../services/punch_services.dart';
import '../../../services/notification_service.dart';
import '../../../core/utils/shift_check.dart';
import '../../../core/utils/shift_time.dart';
import '../../../services/device_timezone.dart';
import '../../../services/shift_service.dart';
import '../widgets/geofence_dialog.dart';

class HomeScreen extends StatefulWidget {
  /// When set, this is a manager viewing a report's home screen
  final String? viewingUserId;
  final String? viewingUserName;
  final PunchServices services;

  const HomeScreen({
    super.key,
    this.viewingUserId,
    this.viewingUserName,
    this.services = const PunchServices(),
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late TabController _tabController;
  int _currentTab = 0;
  bool _loadingDialogOpen = false;
  int _loadingDialogId = 0;

  /// Bumped on app resume; the map tab's key, so it re-renders (and redraws).
  int _resumeCount = 0;

  // Not _isAndroid / isIOS: tests can set this one.
  bool get _isAndroid => defaultTargetPlatform == TargetPlatform.android;
  bool get _isIOS => defaultTargetPlatform == TargetPlatform.iOS;

  bool get _isReadOnly => widget.viewingUserId != null;
  String get _targetUserId {
    if (_isReadOnly) return widget.viewingUserId!;
    return LocalStorageService.getUser()?.id ?? '';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(() {
      setState(() => _currentTab = _tabController.index);
    });
    if (!_isReadOnly) {
      _checkNotificationPermission();
      ShiftActionBus.pending.addListener(_onShiftAction);
    }
  }

  /// A tapped shift reminder: open the punch-in or punch-out flow, if it still
  /// applies. Waits (leaves the request pending) until the home screen has loaded.
  void _onShiftAction() {
    final action = ShiftActionBus.pending.value;
    if (action == null || _isReadOnly || !mounted) return;
    final s = context.read<HomeBloc>().state;
    if (s is! HomeLoaded) return;
    ShiftActionBus.pending.value = null;
    final punchedIn = s.tracking != null && s.tracking!.isPunchedIn;
    if (action == 'in' && !punchedIn) {
      _punchIn();
    } else if (action == 'out' && punchedIn) {
      _handlePunchOut();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isReadOnly || !mounted) return;
    if (state == AppLifecycleState.resumed) {
      setState(() => _resumeCount++);
      context.read<HomeBloc>().add(AppResumedEvent());
    } else if (state == AppLifecycleState.paused) {
      context.read<HomeBloc>().add(AppPausedEvent());
    }
  }

  Future<void> _checkNotificationPermission() async {
    final user = LocalStorageService.getUser();
    if (user == null || user.reports.isEmpty) return;
    final status = await NotificationService.getPermissionStatus();
    if (status != AuthorizationStatus.authorized && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _showNotificationPrompt();
      });
    }
  }

  void _showNotificationPrompt() {
    showDialog(
      context: context,
      barrierDismissible: !_isIOS,
      builder: (_) => AlertDialog(
        title: const Text('Enable Notifications'),
        content: const Text(
          'You have team members reporting to you. Enable notifications to stay updated on their activities.',
        ),
        actions: [
          // iOS: no "Later" — the user always proceeds to the system prompt.
          if (!_isIOS)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Later'),
            ),
          ElevatedButton(
            onPressed: () async {
              Navigator.pop(context);
              await NotificationService.requestPermission();
            },
            child: Text(_isIOS ? 'Continue' : 'Enable'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    ShiftActionBus.pending.removeListener(_onShiftAction);
    WidgetsBinding.instance.removeObserver(this);
    _tabController.dispose();
    super.dispose();
  }

  /// Shows a dialog explaining a permission issue with an "Open Settings" button.
  Future<void> _showPermissionDialog(String title, String message) async {
    if (!mounted) return;
    await showDialog(
      context: context,
      builder: (_) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () async {
              Navigator.pop(context);
              await openAppSettings();
            },
            child: const Text('Open Settings'),
          ),
        ],
      ),
    );
  }

  /// Returns true only when foreground and background location are both granted.
  /// Uses Geolocator's permission API so it accepts approximate location too —
  /// the user does NOT need to enable "Precise location".
  /// Google Play's prominent disclosure: shown BEFORE any location permission
  /// request (not dismissible — back or tapping outside counts as "Not now"),
  /// saying what is collected, why, and who sees it. [extra] is appended for
  /// the background step.
  Future<bool> _showLocationDisclosure({String extra = ''}) async {
    if (!mounted) return false;
    final agreed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: const Text('Location access'),
          content: Text(
            'TrackFolks collects your location data while you are punched in, '
            'to show your route and visits, even when the app is closed or '
            'not in use, and to provide this information to you and your '
            "manager. This is required for the app's main functionality.$extra",
          ),
          actions: [
            // Apple 5.1.1(iv): on iOS the user must always proceed to the
            // system permission request, so no "Not now" and a "Continue"
            // button. Android keeps the Play-style opt-in/decline.
            if (!_isIOS)
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Not now'),
              ),
            ElevatedButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(_isIOS ? 'Continue' : 'Agree'),
            ),
          ],
        ),
      ),
    );
    return agreed == true;
  }

  Future<bool> _ensureLocationPermission() async {
    // ── Step 1: foreground location (coarse or fine both accepted) ────────────
    var perm = await Geolocator.checkPermission();

    if (perm == LocationPermission.denied) {
      // Disclosure first; the system prompt must follow it immediately.
      if (!await _showLocationDisclosure()) return false;
      perm = await Geolocator.requestPermission();
    }

    if (perm == LocationPermission.deniedForever) {
      await _showPermissionDialog(
        'Location Permission Required',
        'Location access has been permanently denied.\n\n'
        'Please go to Settings → TrackFolks → Permissions → Location and enable it.',
      );
      return false;
    }

    if (perm == LocationPermission.denied) {
      await _showPermissionDialog(
        'Location Permission Required',
        'TrackFolks needs location access to track your field visits.\n\n'
        'Please enable location permission in Settings.',
      );
      return false;
    }

    // Already "always" — nothing more to do.
    if (perm == LocationPermission.always) return true;

    // ── Step 2: background location ("Allow all the time") ───────────────────
    // perm is whileInUse at this point — need to upgrade.
    var bgStatus = await Permission.locationAlways.status;
    if (bgStatus.isGranted) return true;

    // Same disclosure again, immediately before the background request.
    final proceed = await _showLocationDisclosure(
        extra: _isIOS
            ? '\n\nOn the next screen, choose "Change to Always Allow".'
            : '\n\nOn the next screen, choose "Allow all the time".');
    if (!proceed) return false;

    bgStatus = await Permission.locationAlways.request();

    // If still not granted, show dialog with Settings button (don't just snackbar).
    if (!bgStatus.isGranted) {
      await _showPermissionDialog(
        'Background Location Needed',
        'Please go to Settings → TrackFolks → Permissions → Location '
        'and select "Allow all the time".\n\n'
        'You do not need to enable "Precise location".',
      );
      return false;
    }

    return true;
  }

  Future<bool> _ensureCameraPermission() =>
      _ensureSimplePermission(
        permission: Permission.camera,
        title: 'Camera Permission Required',
        permanentlyDeniedMessage:
            'Camera access has been permanently denied.\n\n'
            'Please go to Settings → TrackFolks → Camera and enable it.',
        deniedMessage:
            'TrackFolks needs camera access to take a selfie when you punch in.\n\n'
            'Please enable camera permission in Settings.',
      );

  /// Generic helper for single-step permissions (camera, photos, etc.).
  /// Location uses a custom multi-step flow and is handled separately.
  Future<bool> _ensureSimplePermission({
    required Permission permission,
    required String title,
    required String permanentlyDeniedMessage,
    required String deniedMessage,
  }) async {
    var status = await permission.status;
    if (status.isGranted) return true;
    if (status.isPermanentlyDenied) {
      await _showPermissionDialog(title, permanentlyDeniedMessage);
      return false;
    }
    status = await permission.request();
    if (status.isGranted) return true;
    await _showPermissionDialog(title, deniedMessage);
    return false;
  }

  /// Exemption from Android battery optimization, so OEM battery managers
  /// (Xiaomi, Vivo, Oppo, OnePlus, etc.) are less likely to kill the
  /// location-tracking foreground service outright. Mandatory, same as
  /// location/notification — see HomeBloc._missingRequiredPermissions, which
  /// re-checks this on every _onInit/_onAppResumed. Android-only; callers
  /// must gate with _isAndroid, since permission_handler treats
  /// this permission as a no-op on iOS.
  Future<bool> _ensureBatteryOptimizationExemption() => _ensureSimplePermission(
        permission: Permission.ignoreBatteryOptimizations,
        title: 'Battery Optimization Exemption Required',
        permanentlyDeniedMessage:
            'Battery optimization exemption has been permanently denied.\n\n'
            'Please go to Settings → TrackFolks → Battery and allow '
            'unrestricted background activity.',
        deniedMessage:
            'Some phones aggressively stop background apps to save battery, '
            'which can interrupt location tracking.\n\n'
            'TrackFolks needs to run without battery restrictions for '
            'reliable tracking while punched in. Please allow this in Settings.',
      );

  Future<bool> _ensureNotificationPermission() => _ensureSimplePermission(
        permission: Permission.notification,
        title: 'Notification Permission Required',
        permanentlyDeniedMessage:
            'Notification access has been permanently denied.\n\n'
            'Please go to Settings → TrackFolks → Notifications and enable it.',
        deniedMessage:
            'TrackFolks needs notification access to tell you if you are '
            'punched out automatically because of app inactivity.\n\n'
            'Please enable notification permission in Settings.',
      );

  /// Camera, notifications and (Android) battery exemption are all needed to
  /// punch in. Any that are missing are explained together in ONE dialog
  /// before their system prompts, instead of each prompt appearing cold with
  /// the reason shown only after a denial. A permission that is already
  /// permanently denied can't be prompted, so it skips the explanation and
  /// goes straight to the existing "open Settings" dialog.
  Future<bool> _ensurePunchInPermissions() async {
    Future<bool> canPrompt(Permission p) async {
      final status = await p.status;
      return !status.isGranted && !status.isPermanentlyDenied;
    }

    final reasons = <String>[
      if (await canPrompt(Permission.camera))
        '• Camera: TrackFolks takes your selfie for attendance when you punch in.',
      if (await canPrompt(Permission.notification))
        '• Notifications: TrackFolks notifies you if you are punched out '
            'automatically because of app inactivity.',
      if (_isAndroid &&
          await canPrompt(Permission.ignoreBatteryOptimizations))
        '• Battery: allow TrackFolks to keep running in the background so '
            'tracking is not interrupted.',
    ];

    if (reasons.isNotEmpty) {
      if (!mounted) return false;
      // iOS: not dismissible and no "Not now" (Apple 5.1.1(iv)).
      final proceed = await showDialog<bool>(
        context: context,
        barrierDismissible: !_isIOS,
        builder: (_) => AlertDialog(
          title: const Text('Permissions needed to punch in'),
          content: Text(reasons.join('\n\n')),
          actions: [
            if (!_isIOS)
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Not now'),
              ),
            ElevatedButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Continue'),
            ),
          ],
        ),
      );
      if (proceed != true) return false;
    }

    if (!await _ensureCameraPermission()) return false;
    if (!await _ensureNotificationPermission()) return false;
    if (_isAndroid && !await _ensureBatteryOptimizationExemption()) {
      return false;
    }
    return true;
  }

  /// Advisory steps shown before punching in or resuming. Never blocks either.
  ///  - Android phone brands that kill background apps: a guide to the
  ///    vendor's autostart/battery screens — first time, and again whenever
  ///    the latest session was auto-closed after the user last confirmed.
  ///  - iPhone: a one-time "don't force-close the app" note.
  Future<void> _maybeShowPunchInGuides() async {
    final user = LocalStorageService.getUser();
    if (user == null) return;

    if (_isAndroid) {
      DateTime? lastAutoClosedAt;
      _showLoadingDialog('Checking your last session...');
      try {
        final latest = await widget.services.latestSession(user.id);
        if (latest != null && latest.wasAutoClosed) {
          lastAutoClosedAt = latest.stopTime;
        }
      } catch (_) {}
      final brand = await OemSettingsService.brandIfGuideNeeded(
          lastAutoClosedAt: lastAutoClosedAt);
      if (mounted) _dismissLoadingDialog();
      if (brand != null && mounted) {
        await OemSettingsService.showGuide(context, user.id, brand);
      }
    } else if (_isIOS) {
      const key = 'ios_force_close_note_seen';
      if (LocalStorageService.getSetting<bool>(key) != true && mounted) {
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Keep TrackFolks open in the background'),
            content: const Text(
              'While you are punched in, please do not swipe TrackFolks away '
              'from the app switcher. Closing it that way stops location '
              'tracking and you will be punched out automatically.',
            ),
            actions: [
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('OK'),
              ),
            ],
          ),
        );
        await LocalStorageService.setSetting(key, true);
      }
    }
  }

  /// Server-side minimum-build gate. Fails open if the check can't run.
  /// Returns false (after showing the update dialog) when the app is too old.
  Future<bool> _passesVersionGate() async {
    _showLoadingDialog('Checking app version...');
    final update = await AppVersionService.checkPunchInAllowed();
    if (mounted) _dismissLoadingDialog();
    if (update == null) return true;
    if (mounted) await AppVersionService.showUpdateRequiredDialog(context, update);
    return false;
  }

  /// The one way to punch in: the button, a shift reminder and the "punched
  /// out automatically" dialog all come here. It decides whether this resumes
  /// today's session or starts a new one. [wantsResume] is set when the user
  /// has already tapped "Resume session", so they are not asked again.
  Future<void> _punchIn({bool wantsResume = false}) async {
    // Before any permission prompt or selfie, so an outdated app fails fast.
    if (!await _passesVersionGate()) return;
    // Refresh the user's device/permission snapshot as they start a session.
    final currentUser = LocalStorageService.getUser();
    if (currentUser != null) {
      widget.services.reportDevice(currentUser.id);
    }

    // Also needed to resume: permissions may have been turned off since.
    if (!await _ensureLocationPermission()) return;
    if (!await _ensurePunchInPermissions()) return;
    await _maybeShowPunchInGuides();
    if (!mounted) return;

    final shift = await _fetchShift();
    if (!mounted) return;

    final bloc = context.read<HomeBloc>();
    final state = bloc.state;
    if (state is! HomeLoaded || state.isPunchedIn) return;

    // A session punched out today may be resumed instead of starting a new one.
    final session = state.tracking;
    if (session != null && session.isPunchedOut) {
      PunchInRoute? route = punchInRoute(
          shift: shift, sessionStart: session.startTime, now: DateTime.now());
      if (route == PunchInRoute.ask) {
        route = wantsResume ? PunchInRoute.resume : await _showPunchInOptions(state);
      }
      if (route == null || !mounted) return;
      if (route == PunchInRoute.resume) {
        bloc.add(ResumeSessionEvent());
        return;
      }
    }

    final shiftCheck = await _punchCheckWithShiftBoundaryAndLocation(shift, isPunchIn: true);
    if (!shiftCheck.proceed || !mounted) return;

    final file = await Navigator.of(context).push<File>(
      MaterialPageRoute(builder: (_) => const PunchInCameraScreen()),
    );
    if (file == null || !mounted) return;

    _showLoadingDialog('Uploading selfie...');

    try {
      final user = LocalStorageService.getUser()!;
      final today = AppUtils.todayKey();
      final now = DateTime.now();
      final imageUrl = await FirestoreRepository()
          .uploadPunchInImage(user.id, today, file);

      if (mounted) _dismissLoadingDialog();

      context.read<HomeBloc>().add(
          PunchInEvent(imageUrl, anomaly: shiftCheck.anomaly));

      // Build a minimal tracking for the animation screen while the real
      // punch-in is processed by HomeBloc in the background.
      final att = TrackingModel(
        id: TrackingModel.buildId(today, now),
        date: today,
        startTime: now,
        punchInImage: imageUrl,
      );

      if (mounted) {
        await Navigator.of(context).push(
          PageRouteBuilder(
            pageBuilder: (_, __, ___) => PunchInSuccessScreen(attendance: att),
            transitionDuration: const Duration(milliseconds: 400),
            transitionsBuilder: (_, anim, __, child) =>
                FadeTransition(opacity: anim, child: child),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        _dismissLoadingDialog();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(e.toString()), backgroundColor: AppTheme.error),
        );
      }
    }
  }

  /// True once punched out. [fromLogout] skips the confirmation (logout has
  /// asked already) and the reload of a screen that is about to go.
  Future<bool> _handlePunchOut({bool fromLogout = false}) async {
    final state = context.read<HomeBloc>().state;
    if (state is HomeLoaded && state.isSnapping) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Route calculation in progress, please wait...'),
          duration: Duration(seconds: 3),
        ),
      );
      return false;
    }
    final confirmed = fromLogout || await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Punch Out?'),
        content: const Text('Are you sure you want to punch out for today?'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel')),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, true),
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.punchOut),
            child: const Text('Punch Out'),
          ),
        ],
      ),
    ) == true;
    if (confirmed && mounted) {
      final shift = await _fetchShift();
      final shiftCheck =
          await _punchCheckWithShiftBoundaryAndLocation(shift, isPunchIn: false);
      if (!shiftCheck.proceed || !mounted) return false;
      context.read<HomeBloc>().add(PunchOutEvent(anomaly: shiftCheck.anomaly));
      return _openPunchOutScreen(reload: !fromLogout);
    }
    return false;
  }

  // Sync progress, then the day summary; it closes itself on a failed punch-out.
  // True if the punch-out went through.
  Future<bool> _openPunchOutScreen({required bool reload}) {
    final bloc = context.read<HomeBloc>();
    return Navigator.of(context)
        .push<bool>(
      PageRouteBuilder(
        pageBuilder: (_, __, ___) => BlocProvider.value(
          value: bloc,
          child: const PunchOutSummaryScreen(),
        ),
        transitionDuration: const Duration(milliseconds: 400),
        transitionsBuilder: (_, anim, __, child) =>
            FadeTransition(opacity: anim, child: child),
      ),
    )
        .then((done) {
      if (done == true && reload && mounted) {
        bloc.add(HomeInitEvent(_targetUserId));
      }
      return done == true;
    });
  }

  /// The user's shift: from the server, else the copy on the phone, else none.
  Future<ShiftModel?> _fetchShift() async {
    _showLoadingDialog('Checking your shift...');
    final shift = await widget.services.myShift();
    if (mounted) _dismissLoadingDialog();
    return shift;
  }

  /// Compares this punch-in / punch-out with the user's shift (if they have
  /// one): late or early, and far from the shift's place. If the shift has a
  /// place, the user's actual position is required (no position, no punch). If
  /// they are far, asks first. `proceed` false means they chose not to carry on.
  Future<({bool proceed, Map<String, dynamic>? anomaly})> _punchCheckWithShiftBoundaryAndLocation(
      ShiftModel? shift,
      {required bool isPunchIn}) async {
    if (shift == null) return (proceed: true, anomaly: null);
    final place = placeFor(shift, isPunchIn);
    KnownPosition? position;
    if (place != null) {
      position = await _requirePosition(place.name);
      if (position == null) return (proceed: false, anomaly: null);
    }
    final check = evaluateShift(
        shift: shift,
        isPunchIn: isPunchIn,
        now: DateTime.now(),
        position: position,
        deviceTimezone: await DeviceTimezone.get());
    var warned = false;
    if (check.needsWarning) {
      if (!mounted) return (proceed: false, anomaly: null);
      final choice = await showGeofenceDialog(
        context,
        distanceM: check.geo.distanceM!.round(),
        placeName: check.target?.name ?? 'the location',
      );
      if (choice == GeofenceChoice.openMaps) await openGoogleMaps();
      if (choice != GeofenceChoice.carryOn) return (proceed: false, anomaly: null);
      warned = true;
    }
    return (proceed: true, anomaly: check.anomaly(warnedAndContinued: warned));
  }

  /// The phone's current position, asking again until it has one. Null if the
  /// user gives up.
  Future<KnownPosition?> _requirePosition(String placeName) async {
    Future<PositionResult> fetch() async {
      _showLoadingDialog('Checking your location...');
      final result = await ShiftService.currentPosition();
      if (mounted) _dismissLoadingDialog();
      return result;
    }

    var result = await fetch();
    while (mounted && result.position == null) {
      final choice = await showLocationUnavailableDialog(context,
          reason: result.failure!, placeName: placeName);
      switch (choice) {
        case LocationChoice.tryAgain:
          result = await fetch();
        case LocationChoice.openMaps:
          await openGoogleMaps();
        case LocationChoice.openSettings:
          await openLocationSettings();
        case null:
          return null;
      }
    }
    return result.position;
  }

  void _showLoadingDialog(String message) {
    if (_loadingDialogOpen) return;
    _loadingDialogOpen = true;
    final id = ++_loadingDialogId;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        content: Row(
          children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Text(message, style: AppTheme.sora(14)),
          ],
        ),
      ),
    ).whenComplete(() {
      if (id == _loadingDialogId) _loadingDialogOpen = false;
    });
  }

  void _dismissLoadingDialog() {
    if (_loadingDialogOpen && mounted) {
      _loadingDialogOpen = false;
      Navigator.of(context, rootNavigator: true).pop();
    }
  }

  /// Logging out while punched in would leave the session open on the server
  /// and tracking running with no signed-in user (until the watchdog gave up
  /// on it), so punch out first, through HomeBloc's own punch-out.
  /// Opens a section of the website ("features", "contact") in the browser.
  Future<void> _openWebsite(String section) async {
    try {
      final opened = await launchUrl(
        Uri.parse('https://tf.shristigroup.com/#$section'),
        mode: LaunchMode.externalApplication,
      );
      if (!opened && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not open the website.')),
        );
      }
    } catch (e) {
      print('[Home] could not open website: $e');
    }
  }

  Future<void> _handleLogout() async {
    final user = LocalStorageService.getUser();
    final tracking = DataManager.getActiveTracking();
    if (user != null && tracking?.isPunchedIn == true) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Log out?'),
          content: const Text(
              "You're punched in. Logging out will punch you out first."),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Cancel')),
            ElevatedButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('Punch out & log out')),
          ],
        ),
      );
      if (ok != true || !mounted) return;

      // The same punch-out as the button; sign out only once it has succeeded.
      if (!await _handlePunchOut(fromLogout: true)) return;
    }
    if (mounted) context.read<AuthBloc>().add(LogoutEvent());
  }

  /// Deletes the signed-in user's account and all their data, server-side,
  /// via FirestoreRepository.deleteMyAccount(). Only signs out and clears
  /// local state — via the existing LogoutEvent, which already does exactly
  /// that — once the server confirms success; on failure the user stays
  /// signed in with their data intact, so they can see the error and retry.
  Future<void> _handleDeleteAccount() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Delete Account'),
        content: const Text(
          'This permanently deletes your account, attendance history, '
          'visit records, and photos. This cannot be undone.\n\n'
          'Are you sure you want to continue?',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppTheme.error),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    _showLoadingDialog('Deleting your account...');
    try {
      await FirestoreRepository().deleteMyAccount();
      if (mounted) _dismissLoadingDialog();
      if (mounted) context.read<AuthBloc>().add(AccountDeletedEvent());
    } catch (e) {
      if (mounted) _dismissLoadingDialog();
      if (mounted) {
        final msg = e is AccountHasReportsException
            ? 'You still have team members reporting to you. They must change their manager before you can delete your account.'
            : 'Could not delete account. Please try again.';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            backgroundColor: AppTheme.error,
          ),
        );
      }
    }
  }

  /// Shown once when the server closed this session because the phone stopped
  /// sending location (see HomeBloc._reconcileAutoPunchOut).
  Future<void> _showAutoPunchOutDialog(
      BuildContext context, HomeBloc bloc, DateTime at,
      DateTime? sessionStart) async {
    // The session can be resumed unless the shift's hours say it has run long enough.
    final shift = await widget.services.myShift();
    final canResume = sessionStart == null ||
        punchInRoute(shift: shift, sessionStart: sessionStart, now: DateTime.now()) !=
            PunchInRoute.fresh;
    if (!context.mounted) return;
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Punched out automatically'),
        content: Text(
          'You were punched out at ${AppUtils.formatTime(at)} because your '
          "phone stopped sending location updates.\n\n"
          'To avoid this, keep TrackFolks allowed to run in the background '
          '(battery set to "Unrestricted").'
          '${canResume ? ' You can resume your session now.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Close'),
          ),
          // Sends support the phone/permission details over WhatsApp so a
          // persistent case can be exempted from auto punch-out.
          TextButton(
            onPressed: () =>
                AutoPunchOutReport.open(dialogContext, autoPunchedOutAt: at),
            child: const Text('Report problem'),
          ),
          if (canResume)
            ElevatedButton(
              onPressed: () {
                Navigator.pop(dialogContext);
                _punchIn(wantsResume: true);
              },
              child: const Text('Resume session'),
            ),
        ],
      ),
    );
  }

  /// Bottom sheet shown when the user taps "Punch In" after already being
  /// punched out today. Offers "Resume Session" (undo punch-out) or
  /// "Fresh Punch In" (start a brand-new session, overwriting today's data).
  /// Asks "resume or start afresh?"; null if dismissed.
  Future<PunchInRoute?> _showPunchInOptions(HomeLoaded state) {
    final punchOutTime = state.tracking?.stopTime;

    return showModalBottomSheet<PunchInRoute>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: AppTheme.divider,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 20),
              Text('Punch In',
                  style: AppTheme.sora(18, weight: FontWeight.w700)),
              const SizedBox(height: 20),
              if (punchOutTime != null) ...[
                _punchInOption(
                  context: context,
                  icon: Icons.replay_rounded,
                  iconColor: AppTheme.accent,
                  title: 'Resume Session',
                  subtitle:
                      'Punched out at ${AppUtils.formatTime(punchOutTime)}',
                  onTap: () => Navigator.pop(context, PunchInRoute.resume),
                ),
                const SizedBox(height: 12),
              ],
              _punchInOption(
                context: context,
                icon: Icons.fingerprint_rounded,
                iconColor: AppTheme.punchIn,
                title: 'Fresh Punch In',
                subtitle: 'Start a new session for today',
                onTap: () => Navigator.pop(context, PunchInRoute.fresh),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  Widget _punchInOption({
    required BuildContext context,
    required IconData icon,
    required Color iconColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: iconColor.withOpacity(0.06),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: iconColor.withOpacity(0.2)),
        ),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: iconColor.withOpacity(0.12),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: iconColor, size: 24),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: AppTheme.sora(14, weight: FontWeight.w600)),
                  const SizedBox(height: 2),
                  Text(subtitle,
                      style: AppTheme.sora(12,
                          color: AppTheme.textSecondary)),
                ],
              ),
            ),
            const Icon(Icons.chevron_right,
                color: AppTheme.textHint, size: 20),
          ],
        ),
      ),
    );
  }

  /// Shown once when HomeBloc punched the user out because a permission that
  /// is mandatory while punched in was missing (see
  /// HomeBloc._ensureServiceMatchesTracking). Nothing is requested here —
  /// the usual step-by-step requests happen at the next punch-in.
  void _showPermissionPunchOutDialog(BuildContext context, List<String> missing) {
    showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Punched out'),
        content: Text(
          'You were punched out because TrackFolks is missing permissions it '
          'needs while you are punched in:\n\n'
          '${missing.map((m) => '• $m').join('\n')}\n\n'
          'You will be asked for them again when you punch in.',
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return BlocConsumer<HomeBloc, HomeState>(
      listener: (context, state) {
        if (state is HomeLoaded) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _onShiftAction());
        }
        if (state is PunchInSuccess) {
          context.read<HomeBloc>().add(HomeInitEvent(_targetUserId));
        } else if (state is HomeError) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(state.message),
              backgroundColor: AppTheme.error,
            ),
          );
        } else if (state is HomeLoaded &&
            state.autoPunchedOutAt != null &&
            !_isReadOnly) {
          final at = state.autoPunchedOutAt!;
          final bloc = context.read<HomeBloc>();
          bloc.add(AutoPunchOutAcknowledgedEvent()); // show it only once
          _showAutoPunchOutDialog(context, bloc, at, state.tracking?.startTime);
        } else if (state is HomeLoaded &&
            state.permissionPunchOut != null &&
            !_isReadOnly) {
          final missing = state.permissionPunchOut!;
          context
              .read<HomeBloc>()
              .add(PermissionPunchOutAcknowledgedEvent()); // show it once
          _showPermissionPunchOutDialog(context, missing);
        }
      },
      builder: (context, state) {
        final loaded = state is HomeLoaded ? state : null;
        final isPunchedIn = loaded?.isPunchedIn ?? false;
        final isPunchedOut = loaded?.isPunchedOut ?? false;
        final isPunchingOut = loaded?.isPunchingOut ?? false;
        final tracking = loaded?.tracking;

        return Scaffold(
          appBar: AppBar(
            backgroundColor: AppTheme.primary,
            elevation: 0,
            leading: _isReadOnly
                ? IconButton(
                    icon: const Icon(Icons.arrow_back, color: Colors.white),
                    onPressed: () => Navigator.of(context).pop(),
                  )
                : null,
            title: Text(
              _isReadOnly ? (widget.viewingUserName ?? 'Team Member') : 'TrackFolks',
              style: AppTheme.sora(22, weight: FontWeight.w700, color: Colors.white),
            ),
            actions: [
              PopupMenuButton<String>(
                icon: const Icon(Icons.menu, color: Colors.white),
                onSelected: (val) {
                  if (val == 'history') {
                    Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => HistoryScreen(
                        userId: _targetUserId,
                        userName: _isReadOnly ? widget.viewingUserName : null,
                      ),
                    ));
                  } else if (val == 'reports') {
                    Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const ReportsScreen(),
                    ));
                  } else if (val == 'track_bot') {
                    Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => const AssistantScreen(),
                    ));
                  } else if (val == 'features') {
                    _openWebsite('features');
                  } else if (val == 'support') {
                    _openWebsite('contact');
                  } else if (val == 'logout') {
                    _handleLogout();
                  } else if (val == 'delete_account') {
                    _handleDeleteAccount();
                  }
                },
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    value: 'history',
                    child: Row(children: [
                      Icon(Icons.history_rounded, size: 18, color: AppTheme.primary),
                      SizedBox(width: 10),
                      Text('History'),
                    ]),
                  ),
                  if (!_isReadOnly) ...[
                    const PopupMenuItem(
                      value: 'reports',
                      child: Row(children: [
                        Icon(Icons.people_alt_rounded, size: 18, color: AppTheme.primary),
                        SizedBox(width: 10),
                        Text('People Under Me'),
                      ]),
                    ),
                    const PopupMenuItem(
                      value: 'track_bot',
                      child: Row(children: [
                        Icon(Icons.smart_toy_outlined, size: 18, color: AppTheme.primary),
                        SizedBox(width: 10),
                        Text('Track Bot'),
                      ]),
                    ),
                    const PopupMenuItem(
                      value: 'features',
                      child: Row(children: [
                        Icon(Icons.auto_awesome_outlined, size: 18, color: AppTheme.primary),
                        SizedBox(width: 10),
                        Text('Features'),
                      ]),
                    ),
                    const PopupMenuItem(
                      value: 'support',
                      child: Row(children: [
                        Icon(Icons.support_agent_rounded, size: 18, color: AppTheme.primary),
                        SizedBox(width: 10),
                        Text('Support'),
                      ]),
                    ),
                    const PopupMenuItem(
                      value: 'logout',
                      child: Row(children: [
                        Icon(Icons.logout_rounded, size: 18, color: AppTheme.error),
                        SizedBox(width: 10),
                        Text('Logout', style: TextStyle(color: AppTheme.error)),
                      ]),
                    ),
                    const PopupMenuItem(
                      value: 'delete_account',
                      child: Row(children: [
                        Icon(Icons.delete_forever_rounded, size: 18, color: AppTheme.error),
                        SizedBox(width: 10),
                        Text('Delete Account', style: TextStyle(color: AppTheme.error)),
                      ]),
                    ),
                  ],
                ],
              ),
            ],
          ),
          body: Column(
            children: [
              // ── Stats strip ───────────────────────────────────────────────
              Container(
                color: AppTheme.primary,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: _buildStatsRow(loaded, tracking),
              ),
              // ── Tab bar ───────────────────────────────────────────────────
              Container(
                color: AppTheme.primary,
                child: TabBar(
                  controller: _tabController,
                  indicatorColor: AppTheme.accent,
                  indicatorWeight: 3,
                  labelColor: Colors.white,
                  unselectedLabelColor: Colors.white60,
                  labelStyle: AppTheme.sora(14, weight: FontWeight.w600),
                  unselectedLabelStyle: AppTheme.sora(14),
                  tabs: const [
                    Tab(text: 'Track'),
                    Tab(text: 'Visits'),
                  ],
                ),
              ),
              // ── Tab content ───────────────────────────────────────────────
              Expanded(
                child: state is HomeLoading
                    ? const Center(
                        child: CircularProgressIndicator(
                            color: AppTheme.primary))
                    : TabBarView(
                        controller: _tabController,
                        children: [
                          TrackTab(
                            key: ValueKey('track-$_resumeCount'),
                            attendance: tracking,
                            locations: loaded?.allLocations ?? [],
                            lastKnownLocation: loaded?.lastKnownLocation,
                            lastGpsUpdateTime: loaded?.lastGpsUpdateTime,
                            isReadOnly: _isReadOnly,
                            isSnapping: loaded?.isSnapping ?? false,
                          ),
                          BlocProvider.value(
                            value: context.read<HomeBloc>(),
                            child: VisitsTab(
                              visits: loaded?.visits ?? [],
                              targetUserId: _targetUserId,
                              isReadOnly: _isReadOnly,
                              isPunchedOut: isPunchedOut,
                            ),
                          ),
                        ],
                      ),
              ),
            ],
          ),
          floatingActionButton: _isReadOnly
              ? null
              : _buildFAB(context, loaded, isPunchedIn, isPunchedOut, isPunchingOut),
          floatingActionButtonLocation: FloatingActionButtonLocation.startFloat,
        );
      },
    );
  }

  Widget _buildStatsRow(HomeLoaded? loaded, TrackingModel? tracking) {
    final isPunchedIn = loaded?.isPunchedIn ?? false;
    final isTrackTab = _currentTab == 0;

    return Row(
        children: [
          _statChip(
            isTrackTab ? 'Time' : 'Visits',
            isTrackTab
                ? (isPunchedIn
                    ? AppUtils.formatDuration(
                        loaded!.tracking!.attendanceDuration)
                    : '-')
                : (isPunchedIn
                    ? '${loaded!.tracking?.visitCount ?? 0}'
                    : '-'),
            isTrackTab ? Icons.access_time_rounded : Icons.storefront_rounded,
          ),
          const SizedBox(width: 12),
          _statChip(
            isTrackTab ? 'Distance' : 'Expense',
            isTrackTab
                ? (isPunchedIn
                    ? AppUtils.formatDistance(loaded!.displayDistance)
                    : '-')
                : (isPunchedIn
                    ? '₹${_totalExpense(loaded?.visits ?? []).toStringAsFixed(0)}'
                    : '-'),
            isTrackTab ? Icons.route_rounded : Icons.receipt_rounded,
          ),
        ],
    );
  }

  double _totalExpense(List<VisitModel> visits) {
    double total = 0;
    for (final v in visits) {
      if (AppUtils.isSameDay(v.checkinTimestamp, DateTime.now())) {
        total += v.expenseAmount ?? 0;
      }
    }
    return total;
  }

  Widget _statChip(String label, String value, IconData icon) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.12),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white.withOpacity(0.2)),
        ),
        child: Row(
          children: [
            Icon(icon, color: AppTheme.accent, size: 20),
            const SizedBox(width: 10),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(label, style: AppTheme.sora(11, color: Colors.white.withOpacity(0.65))),
                Text(value, style: AppTheme.sora(18, weight: FontWeight.w800, color: Colors.white)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget? _buildFAB(
    BuildContext context,
    HomeLoaded? loaded,
    bool isPunchedIn,
    bool isPunchedOut,
    bool isPunchingOut,
  ) {
    // Not punched in (including punched out earlier today).
    if (isPunchedOut || !isPunchedIn) {
      return FloatingActionButton.extended(
        onPressed: loaded != null ? _punchIn : null,
        backgroundColor: AppTheme.punchIn,
        icon: const Icon(Icons.fingerprint_rounded),
        label: Text('Punch In', style: AppTheme.sora(14, weight: FontWeight.w600, color: Colors.white)),
      );
    }

    // Punched in — Track tab shows Punch Out.
    if (_currentTab == 0) {
      return FloatingActionButton.extended(
        onPressed: _handlePunchOut,
        backgroundColor: AppTheme.punchOut,
        icon: const Icon(Icons.logout_rounded),
        label: Text('Punch Out', style: AppTheme.sora(14, weight: FontWeight.w600, color: Colors.white)),
      );
    }

    // Punched in — Visits tab shows Check In.
    return FloatingActionButton.extended(
      onPressed: () {
        Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => BlocProvider.value(
            value: context.read<HomeBloc>(),
            child: const CheckInScreen(),
          ),
        ));
      },
      backgroundColor: AppTheme.checkIn,
      icon: const Icon(Icons.add_location_alt_rounded),
      label: Text('Check In', style: AppTheme.sora(14, weight: FontWeight.w600, color: Colors.white)),
    );
  }
}
