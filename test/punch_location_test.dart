import 'dart:async';

import 'package:agoriya/core/utils/shift_check.dart';
import 'package:agoriya/core/utils/shift_time.dart';
import 'package:agoriya/data/models/shift_model.dart';
import 'package:agoriya/services/shift_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

// Punch in / out against the shift's place, and what Punch In does after a
// punch-out: the shift's length, the resume decision, the saved shift and the
// fresh position.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const day = ShiftModel(id: 'd', name: 'Day', startMinute: 9 * 60, endMinute: 18 * 60);
  const night = ShiftModel(
      id: 'n', name: 'Night', startMinute: 22 * 60, endMinute: 6 * 60, endNextDay: true);
  const hq = ShiftLocation(lat: 21.25, lng: 81.63, name: 'HQ');
  const gate = ShiftLocation(lat: 21.26, lng: 81.64, name: 'Gate');
  DateTime t(int d, int h, int m) => DateTime(2026, 11, d, h, m);

  group('shift length', () {
    test('a day shift, a night shift', () {
      expect(ShiftTime.duration(day), const Duration(hours: 9));
      expect(ShiftTime.duration(night), const Duration(hours: 8));
    });

    test('no length without both times, or when the end is not after the start', () {
      expect(ShiftTime.duration(const ShiftModel(id: 'a', name: 'A', startMinute: 540)), isNull);
      expect(ShiftTime.duration(const ShiftModel(id: 'a', name: 'A', endMinute: 1080)), isNull);
      expect(ShiftTime.duration(const ShiftModel(id: 'a', name: 'A')), isNull);
      expect(ShiftTime.duration(const ShiftModel(id: 'a', name: 'A', startMinute: 1080, endMinute: 540)), isNull);
    });
  });

  group('Punch In after a punch-out', () {
    PunchInRoute route(ShiftModel? shift, DateTime start, DateTime now) =>
        punchInRoute(shift: shift, sessionStart: start, now: now);

    test('without a shift, or a shift without hours, the user chooses', () {
      expect(route(null, t(28, 9, 0), t(28, 12, 0)), PunchInRoute.ask);
      expect(route(day.copyWith(clearTimes: true), t(28, 9, 0), t(28, 12, 0)), PunchInRoute.ask);
    });

    test('resumes while the session is younger than the shift, then punches in afresh', () {
      expect(route(day, t(28, 8, 30), t(28, 12, 0)), PunchInRoute.resume);
      expect(route(day, t(28, 8, 30), t(28, 17, 29)), PunchInRoute.resume);
      expect(route(day, t(28, 8, 30), t(28, 17, 30)), PunchInRoute.fresh); // exactly one shift
      expect(route(day, t(28, 8, 30), t(28, 17, 31)), PunchInRoute.fresh);
    });

    test('a night shift works across midnight', () {
      expect(route(night, t(28, 22, 5), t(29, 1, 0)), PunchInRoute.resume);
      expect(route(night, t(28, 22, 5), t(29, 7, 0)), PunchInRoute.fresh);
    });

    test('the clock zone of the phone does not matter, only the time between', () {
      final start = DateTime.utc(2026, 11, 28, 3, 0);
      expect(route(day, start, start.add(const Duration(hours: 8))), PunchInRoute.resume);
      expect(route(day, start, start.add(const Duration(hours: 9))), PunchInRoute.fresh);
    });
  });

  group('the place a punch is checked against', () {
    final both = day.copyWith(inLocation: hq, outLocation: gate);
    test('none without a shift or a place', () {
      expect(placeFor(null, true), isNull);
      expect(placeFor(day, true), isNull);
      expect(placeFor(day, false), isNull);
    });

    test('punch-in uses the in place; punch-out its own place, else the in place', () {
      expect(placeFor(both, true), hq);
      expect(placeFor(both, false), gate);
      expect(placeFor(day.copyWith(inLocation: hq), false), hq);
    });
  });

  group('the shift kept on the phone', () {
    final shift = day.copyWith(inLocation: hq, userIds: ['ravi']);
    ShiftModel? stored;

    setUp(() => stored = null);

    Future<ShiftModel?> run(Future<ShiftModel?> Function() fetch) => ShiftService.myShift(
        fetch: fetch, load: () => stored, save: (s) async => stored = s);

    test('a shift from the server is returned and saved', () async {
      expect(await run(() async => shift), shift);
      expect(stored, shift);
    });

    test('no shift on the server clears the saved copy', () async {
      stored = shift;
      expect(await run(() async => null), isNull);
      expect(stored, isNull);
    });

    test('when the server cannot be reached the saved copy is used', () async {
      stored = shift;
      expect(await run(() async => throw Exception('offline')), shift);
      expect(stored, shift);
    });

    test('unreachable server and nothing saved gives no shift', () async {
      expect(await run(() async => throw Exception('offline')), isNull);
    });

    test('the saved copy keeps everything, including the id', () {
      final full = ShiftModel(
          id: 'abc', name: 'Night', timezone: 'Asia/Kolkata', startMinute: 22 * 60, endMinute: 6 * 60,
          endNextDay: true, inLocation: hq, outLocation: gate, radiusM: 250, graceMinutes: 20,
          remindAfterMinutes: 5, userIds: const ['a', 'b']);
      final back = ShiftModel.fromJson(full.toJson());
      expect(back.id, 'abc');
      expect(back.toMap(), full.toMap());
    });
  });

  group('the current position', () {
    const channel = MethodChannel('flutter.baseflow.com/geolocator');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    Map<String, Object> fix({bool mocked = false}) => {
          'latitude': 21.25,
          'longitude': 81.63,
          'accuracy': 12.0,
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          'is_mocked': mocked,
        };

    void phone(Future<Object?> Function() answer) => messenger.setMockMethodCallHandler(
        channel, (call) => call.method == 'getCurrentPosition' ? answer() : Future.value(null));

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('a normal fix is used, with its accuracy, and is brand new', () async {
      phone(() async => fix());
      final r = await ShiftService.currentPosition();
      expect(r.failure, isNull);
      expect(r.position!.lat, 21.25);
      expect(r.position!.accuracyM, 12.0);
      expect(r.position!.age, Duration.zero);
    });

    test('a mocked position is refused', () async {
      phone(() async => fix(mocked: true));
      final r = await ShiftService.currentPosition();
      expect(r.position, isNull);
      expect(r.failure, PositionFailure.mocked);
    });

    test('location services off, permission denied and no answer in time each have their reason', () async {
      phone(() async => throw PlatformException(code: 'LOCATION_SERVICES_DISABLED'));
      expect((await ShiftService.currentPosition()).failure, PositionFailure.servicesOff);

      phone(() async => throw PlatformException(code: 'PERMISSION_DENIED'));
      expect((await ShiftService.currentPosition()).failure, PositionFailure.denied);

      phone(() => Completer<Object?>().future);
      expect((await ShiftService.currentPosition(limit: const Duration(milliseconds: 50))).failure,
          PositionFailure.timedOut);
    });
  });
}
