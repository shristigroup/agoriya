import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agoriya/core/constants/app_constants.dart';
import 'package:agoriya/data/local/local_storage_service.dart';
import 'package:agoriya/data/models/location_model.dart';
import 'package:agoriya/data/models/shift_model.dart';
import 'package:agoriya/data/models/tracking_model.dart';
import 'package:agoriya/data/models/user_model.dart';
import 'package:agoriya/features/auth/bloc/auth_bloc.dart';
import 'package:agoriya/features/auth/bloc/auth_event.dart';
import 'package:agoriya/features/auth/bloc/auth_state.dart';
import 'package:agoriya/features/home/bloc/home_bloc.dart';
import 'package:agoriya/features/home/bloc/home_event.dart';
import 'package:agoriya/features/home/bloc/home_state.dart';
import 'package:agoriya/features/home/screens/home_screen.dart';
import 'package:agoriya/services/location_sync_service.dart';
import 'package:agoriya/services/punch_services.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:latlong2/latlong.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:permission_handler/permission_handler.dart';

const office = ShiftLocation(lat: 21.25, lng: 81.63, name: 'Head Office');

/// A nine-hour day shift, with or without a place.
ShiftModel dayShift({ShiftLocation? place, bool hours = true}) => ShiftModel(
      id: 's1',
      name: 'Day',
      startMinute: hours ? 9 * 60 : null,
      endMinute: hours ? 18 * 60 : null,
      inLocation: place,
    );

/// A session that started [ago], still open unless [punchedOut].
TrackingModel session({
  required Duration ago,
  bool punchedOut = false,
  String? autoClosedReason,
}) {
  final start = DateTime.now().subtract(ago);
  return TrackingModel(
    id: 't1',
    date: '2026-01-01',
    startTime: start,
    stopTime: punchedOut ? DateTime.now() : null,
    autoClosedReason: autoClosedReason,
  );
}

/// The server and tracker. Every call is noted in [calls].
class FakeServices extends PunchServices {
  final calls = <String>[];

  ShiftModel? shift;
  TrackingModel? latest;
  bool online = true;
  List<LocationPoint> unsent = const [];
  Object? closeError;

  /// Set one of these to hold that call until the test completes it.
  Completer<void>? holdLatest, holdShift;

  @override
  Future<TrackingModel?> latestSession(String userId) async {
    calls.add('latestSession');
    await holdLatest?.future;
    return latest;
  }

  @override
  Future<ShiftModel?> myShift() async {
    calls.add('shift');
    await holdShift?.future;
    return shift;
  }

  @override
  Future<void> reportDevice(String userId) async {}

  @override
  Future<bool> isOnline() async {
    calls.add('online');
    return online;
  }

  @override
  Future<LocationSyncResult?> syncLocations({
    required String userId,
    required String trackingId,
    required bool forceSync,
    required bool punchOut,
    void Function(int done, int total)? onProgress,
  }) async {
    calls.add('sync');
    return LocationSyncResult(
      finalLocations: const [],
      finalLocationsDistance: 0,
      currentBatch: unsent,
      currentBatchDistance: 0,
      lastKnownLocation: null,
      lastActiveAt: null,
      sizeLimitJustHit: false,
    );
  }

  @override
  Future<TrackingModel> closeSession({
    required String userId,
    required TrackingModel tracking,
    required DateTime at,
    Map<String, dynamic>? anomaly,
  }) async {
    calls.add('close');
    if (closeError != null) throw closeError!;
    return tracking.copyWith(stopTime: at);
  }

  @override
  void stopTracking() => calls.add('stop');

  @override
  Stream<Map<String, dynamic>?> get locationUpdates => const Stream.empty();
}

LocationPoint unsentPoint() => LocationPoint(
      position: const LatLng(21.25, 81.63),
      timestamp: DateTime.now().subtract(const Duration(minutes: 1)),
    );

/// A HomeBloc that does nothing with events but note them; the test sets the state.
class FakeHomeBloc extends HomeBloc {
  FakeHomeBloc(FakeServices services) : super(userId: 'ravi', services: services);

  final events = <HomeEvent>[];

  @override
  void add(HomeEvent event) => events.add(event);

  void show(HomeState state) => emit(state);

  List<T> sent<T>() => events.whereType<T>().toList();
}

class FakeAuthBloc extends Fake implements AuthBloc {
  final events = <AuthEvent>[];

  @override
  void add(AuthEvent event) => events.add(event);

  @override
  Stream<AuthState> get stream => const Stream.empty();
}

/// The phone's plugins: permissions, GPS, camera and brand.
class FakePhone {
  // geolocator: 0 denied, 3 allowed all the time
  int location = 3;
  final denied = <Permission>{};
  bool gpsOff = false;
  bool mocked = false;
  double lat = office.lat;
  String brand = 'google';
  Completer<void>? holdPosition;

  /// How many times the current position was asked for.
  int fixes = 0;

  void install() {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    void mock(String name, Future<Object?> Function(MethodCall call) handler) {
      messenger.setMockMethodCallHandler(MethodChannel(name), handler);
      addTearDown(() => messenger.setMockMethodCallHandler(MethodChannel(name), null));
    }

    int status(int value) => denied.any((p) => p.value == value) ? 0 : 1;

    mock('flutter.baseflow.com/permissions/methods', (call) async => switch (call.method) {
          'checkPermissionStatus' => status(call.arguments as int),
          'requestPermissions' => {for (final v in call.arguments as List) v as int: status(v)},
          _ => null,
        });
    mock('flutter.baseflow.com/geolocator', (call) async {
      switch (call.method) {
        case 'checkPermission':
        case 'requestPermission':
          return location;
        case 'getCurrentPosition':
          fixes++;
          await holdPosition?.future;
          if (gpsOff) throw PlatformException(code: 'LOCATION_SERVICES_DISABLED');
          return {
            'latitude': lat,
            'longitude': office.lng,
            'accuracy': 10.0,
            'timestamp': DateTime.now().millisecondsSinceEpoch,
            'is_mocked': mocked,
          };
      }
      return null;
    });
    // Never answers, so the selfie screen stays open once reached.
    mock('plugins.flutter.io/camera', (_) => Completer<Object?>().future);
    // No answer about the timezone: the app then takes it to match the shift's.
    mock('flutter_timezone', (_) async => null);
    mock('com.agoriya.app/oem', (call) async => call.method == 'manufacturer' ? brand : null);
  }
}

/// Call from setUpAll: in-memory storage, so nothing waits on a real disk.
Future<void> openStorage() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dir = await Directory.systemTemp.createTemp('punch_test');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
  for (final name in [
    AppConstants.userBox,
    AppConstants.attendanceBox,
    AppConstants.visitsBox,
    AppConstants.locationsBox,
    AppConstants.reportsBox,
    AppConstants.settingsBox,
  ]) {
    await Hive.openBox(name, bytes: Uint8List(0));
  }
  await LocalStorageService.init();
}

class Harness {
  Harness._(this.tester, this.services, this.bloc, this.auth, this.phone);

  final WidgetTester tester;
  final FakeServices services;
  final FakeHomeBloc bloc;
  final FakeAuthBloc auth;
  final FakePhone phone;

  /// Lets dialogs and replies arrive. Spinners never settle, so no pumpAndSettle.
  Future<void> settle() async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> tap(String text) async {
    await tester.tap(find.text(text).last);
    await settle();
  }

  Future<void> show(HomeState state) async {
    bloc.show(state);
    await settle();
  }
}

/// Puts the home screen up, loaded with [tracking], and runs [body].
/// [build] is this app's build; the server asks for an update below 30.
Future<void> withHomeScreen(
  WidgetTester tester,
  Future<void> Function(Harness h) body, {
  TrackingModel? tracking,
  int build = 31,
  FakeServices? services,
  FakePhone? phone,
  Completer<void>? holdVersion,
}) async {
  final fakes = services ?? FakeServices();
  final device = phone ?? FakePhone();
  device.install();
  PackageInfo.setMockInitialValues(
      appName: 'TrackFolks', packageName: 'x', version: '5.1.0', buildNumber: '$build', buildSignature: '');
  await LocalStorageService.saveUser(
      const UserModel(id: 'ravi', uid: 'u', firstName: 'Ravi', lastName: 'K', phoneNumber: '1'));
  addTearDown(() async {
    for (final name in [AppConstants.userBox, AppConstants.attendanceBox, AppConstants.settingsBox]) {
      await Hive.box(name).clear();
    }
  });

  final server = MockClient((request) async {
    if (request.method != 'POST') return http.Response('', 404); // map tiles, fonts
    await holdVersion?.future;
    final sent = (jsonDecode(request.body) as Map)['buildNumber'] as int;
    return sent >= 30
        ? http.Response('{}', 200)
        : http.Response('{"code":"update_required","message":"Please update."}', 426);
  });

  await http.runWithClient(() async {
    final bloc = FakeHomeBloc(fakes);
    final auth = FakeAuthBloc();
    await tester.pumpWidget(MultiBlocProvider(
      providers: [
        BlocProvider<HomeBloc>.value(value: bloc),
        BlocProvider<AuthBloc>.value(value: auth),
      ],
      child: MaterialApp(home: HomeScreen(services: fakes)),
    ));
    final h = Harness._(tester, fakes, bloc, auth, device);
    await h.show(HomeLoaded(tracking: tracking));
    await body(h);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 10));
  }, () => server);
}
