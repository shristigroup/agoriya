import 'package:flutter_test/flutter_test.dart';
import 'package:agoriya/core/utils/geofence.dart';
import 'package:agoriya/core/utils/shift_check.dart';
import 'package:agoriya/core/utils/shift_time.dart';
import 'package:agoriya/data/models/shift_model.dart';
import 'package:agoriya/data/repositories/shift_repository.dart';
import 'package:agoriya/features/assistant/assistant_models.dart';
import 'package:agoriya/features/assistant/resources/shift_resource.dart';
import 'support/fake_assistant_data.dart';

// Shifts, kept to the cases that matter: late / early, the distance check, the
// check that combines them, moving people, and the assistant's shift actions.
void main() {
  const day = ShiftModel(id: 'd', name: 'Day', startMinute: 9 * 60 + 30, endMinute: 18 * 60);
  const night = ShiftModel(
      id: 'n', name: 'Night', startMinute: 22 * 60, endMinute: 6 * 60, endNextDay: true);
  const hq = ShiftLocation(lat: 21.25, lng: 81.63, name: 'HQ');
  // 0.0035 degrees of latitude is about 390 m
  const near = KnownPosition(lat: 21.2501, lng: 81.63, age: Duration(minutes: 1));
  const far = KnownPosition(lat: 21.2535, lng: 81.63, age: Duration(minutes: 1));
  DateTime t(int d, int h, int m) => DateTime(2026, 11, d, h, m);

  // ── late / early ───────────────────────────────────────────────────────────

  test('late beyond the 10 minute grace is reported, on time and within the grace is not', () {
    expect(ShiftTime.lateMinutes(day, t(28, 9, 40)), 0);
    expect(ShiftTime.lateMinutes(day, t(28, 9, 55)), 25);
  });

  test('a night shift punch-in after midnight counts against the previous evening', () {
    expect(ShiftTime.lateMinutes(night, t(28, 22, 20)), 20);
    expect(ShiftTime.lateMinutes(night, t(29, 0, 30)), 150);
  });

  test('leaving early beyond the grace is reported', () {
    expect(ShiftTime.earlyMinutes(day, t(28, 17, 55)), 0);
    expect(ShiftTime.earlyMinutes(day, t(28, 17, 0)), 60);
  });

  // ── distance ───────────────────────────────────────────────────────────────

  test('distance maths: 0.001 degrees of latitude is about 111 m', () {
    expect(Geofence.distanceMeters(21.25, 81.63, 21.251, 81.63), closeTo(111.2, 1));
  });

  test('inside the radius is fine, outside warns', () {
    GeoResult at(double dLat) => Geofence.check(
        target: hq, radiusM: 100, lat: hq.lat + dLat, lng: hq.lng);
    expect(at(0.0004).verdict, GeoVerdict.ok);
    expect(at(0.0015).verdict, GeoVerdict.warn);
  });

  test('a position older than 30 minutes, or none at all, is skipped', () {
    expect(Geofence.check(target: hq, radiusM: 100, lat: 22, lng: 82, age: const Duration(minutes: 31)).verdict,
        GeoVerdict.skip);
    expect(Geofence.check(target: hq, radiusM: 100, lat: null, lng: null).verdict, GeoVerdict.skip);
  });

  // ── the combined check ─────────────────────────────────────────────────────

  test('far from the place warns, and the distance is recorded only if they carry on', () {
    final shift = day.copyWith(inLocation: hq);
    final c = evaluateShift(shift: shift, isPunchIn: true, now: t(28, 9, 30), position: far);
    expect(c.needsWarning, true);
    expect(c.anomaly(warnedAndContinued: false), isNull);
    final a = c.anomaly(warnedAndContinued: true)!;
    expect(a['locationName'], 'HQ');
    expect(a['distanceM'], inInclusiveRange(380, 400));
  });

  test('late at the place records only the lateness', () {
    final shift = day.copyWith(inLocation: hq);
    final c = evaluateShift(shift: shift, isPunchIn: true, now: t(28, 10, 15), position: near);
    expect(c.needsWarning, false);
    expect(c.anomaly(warnedAndContinued: false), {'lateMinutes': 45});
  });

  // ── moving people between shifts ───────────────────────────────────────────

  test('moving people takes each off the shift they were on, and only that one', () {
    const morning = ShiftModel(id: 'm', name: 'Morning', userIds: ['ravi', 'sunita']);
    const evening = ShiftModel(id: 'e', name: 'Evening', userIds: ['amit']);
    const other = ShiftModel(id: 'n', name: 'Night');
    expect(planAssignRemovals([morning, evening, other], 'n', ['ravi', 'amit', 'new']),
        {'m': ['ravi'], 'e': ['amit']});
  });

  // ── the assistant's shift actions ──────────────────────────────────────────

  group('shift actions', () {
    late FakeData data;
    late ResourceDef shift;
    setUp(() {
      data = FakeData();
      shift = shiftResource(data, ownerTimezone: 'Asia/Kolkata');
    });
    Future<ActionOutcome> run(String name, Map<String, dynamic> args) =>
        shift.actions.firstWhere((a) => a.name == name).run(args);

    test('create only proposes; Confirm saves, then assigns the people', () async {
      final out = await run('create',
          {'name': 'Late', 'start': '14:00', 'end': '22:00', 'memberIds': ['sunita']});
      expect(data.calls, isEmpty);
      await out.proposal!.apply();
      expect(data.calls, ['save:Late', 'assign:new1:sunita']);
    });

    test('a place must come from find_place: a made-up place id is refused', () async {
      expect((await run('create', {'name': 'X', 'inPlaceId': 'p99'})).error, contains('shift_find_place'));
      final found = await run('find_place', {'query': 'mall'});
      final id = (found.data!['candidates'] as List).first['placeId'] as String;
      final out = await run('create', {'name': 'Mall', 'start': '9:00', 'inPlaceId': id});
      expect(out.proposal!.lines.join('\n'), contains('Reliance Mall'));
    });

    test('edit changes only what was asked and keeps the people on the shift', () async {
      final out = await run('edit', {'shiftId': 's1', 'end': '19:00'});
      await out.proposal!.apply();
      expect(data.saved.single.userIds, ['ravi']);
      expect(data.saved.single.startMinute, 540);
      expect(data.saved.single.endMinute, 19 * 60);
    });

    test('a shift can have no times and only a place: it is created, sends no reminders, and still checks the place', () async {
      final found = await run('find_place', {'query': 'office'});
      final id = (found.data!['candidates'] as List).first['placeId'] as String;
      final out = await run('create', {'name': 'Office', 'inPlaceId': id});
      expect(out.proposal!.lines.join('\n'), contains('No times, so no reminders'));
      await out.proposal!.apply();

      final saved = data.saved.single;
      expect(saved.hasTimes, false);
      expect(saved.startMinute, isNull);
      expect(saved.inLocation!.name, 'Reliance Mall');

      // still judged on place, and never late or early
      final c = evaluateShift(shift: saved, isPunchIn: true, now: t(28, 15, 0), position: far);
      expect(c.needsWarning, true);
      expect(c.lateMinutes, 0);
    });
  });
}
