import '../../data/models/shift_model.dart';

/// Late / early arithmetic for punch-in and punch-out against a shift.
/// All times are the phone's local clock (callers only use this when that
/// clock is in the shift's timezone, see shift_check.dart).
class ShiftTime {
  static DateTime _at(DateTime day, int minute) =>
      DateTime(day.year, day.month, day.day).add(Duration(minutes: minute));

  /// The shift's end for the shift day that starts on [day]. A night shift
  /// ends the next morning.
  static DateTime? endOn(ShiftModel s, DateTime day) {
    if (s.endMinute == null) return null;
    final end = _at(day, s.endMinute!);
    return s.endNextDay ? end.add(const Duration(days: 1)) : end;
  }

  /// How long the shift lasts, or null when it has no start or no end time.
  static Duration? duration(ShiftModel s) {
    if (s.startMinute == null || s.endMinute == null) return null;
    final minutes = s.endMinute! - s.startMinute! + (s.endNextDay ? 24 * 60 : 0);
    return minutes > 0 ? Duration(minutes: minutes) : null;
  }

  static DateTime _closest(Iterable<DateTime> candidates, DateTime t) =>
      candidates.reduce((a, b) =>
          a.difference(t).abs() <= b.difference(t).abs() ? a : b);

  /// Minutes late (0 if on time, early, or the shift has no start time). A
  /// punch-in at 00:30 for a 22:00 night shift counts against yesterday's start.
  static int lateMinutes(ShiftModel s, DateTime punchIn) {
    if (s.startMinute == null) return 0;
    final day = DateTime(punchIn.year, punchIn.month, punchIn.day);
    final start = _closest([
      for (final d in [-1, 0, 1]) _at(day.add(Duration(days: d)), s.startMinute!)
    ], punchIn);
    final late = punchIn.difference(start).inMinutes;
    return late > s.graceMinutes ? late : 0;
  }

  /// Minutes before the shift's end the user punched out (0 if on time or
  /// after, or the shift has no end time).
  static int earlyMinutes(ShiftModel s, DateTime punchOut) {
    if (s.endMinute == null) return 0;
    final day = DateTime(punchOut.year, punchOut.month, punchOut.day);
    final end = _closest([
      for (final d in [-1, 0, 1])
        endOn(s, day.add(Duration(days: d)))!
    ], punchOut);
    final early = end.difference(punchOut).inMinutes;
    return early > s.graceMinutes ? early : 0;
  }
}

/// What Punch In does after a punch-out.
enum PunchInRoute {
  /// Carry on the same session.
  resume,

  /// Start a new session (selfie and location check).
  fresh,

  /// No shift hours to decide with: let the user choose.
  ask,
}

/// With a shift that has hours, a session can be resumed only until it has run
/// for one shift length; after that the user punches in afresh. Without one,
/// the user chooses.
PunchInRoute punchInRoute({
  required ShiftModel? shift,
  required DateTime sessionStart,
  required DateTime now,
}) {
  final length = shift == null ? null : ShiftTime.duration(shift);
  if (length == null) return PunchInRoute.ask;
  return now.difference(sessionStart) < length
      ? PunchInRoute.resume
      : PunchInRoute.fresh;
}
