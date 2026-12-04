// Pure helpers for shift reminders and anomaly text. Kept free of Firebase so
// they can be tested (see test/shiftJobs.test.js).
//
// A shift doc (Codes/{code}/Shifts/{id}) looks like:
//   { name, timezone, startMinute?, endMinute?, endNextDay?, userIds: [...],
//     inLocation?: {lat, lng, name, address}, outLocation?, radiusM }
// startMinute / endMinute are minutes after midnight in the shift's own
// timezone (an IANA name such as "Asia/Kolkata", chosen by the owner when the
// shift is created). A shift with no times (location only) sends no reminders.

const DEFAULT_TIMEZONE = "Asia/Kolkata"; // a shift saved without a (valid) timezone
// The punch-out reminder goes this long AFTER the shift ends, to whoever is still punched in.
const OUT_DELAY_MINUTES = 5;
// A reminder that is already this late (scheduler outage, a shift edited just
// after its time) is no use any more and is skipped.
const MAX_LATE_MS = 60 * 60 * 1000;
// How far ahead the daily job queues reminders.
const HORIZON_MS = 36 * 60 * 60 * 1000;

const isMinute = (v) => Number.isInteger(v) && v >= 0 && v < 1440;

function isValidTimeZone(tz) {
  if (typeof tz !== "string" || !tz) return false;
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: tz });
    return true;
  } catch {
    return false;
  }
}

function shiftTimezone(shift) {
  return shift && isValidTimeZone(shift.timezone) ? shift.timezone : DEFAULT_TIMEZONE;
}

function zonedParts(date, tz) {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone: tz, hourCycle: "h23", year: "numeric", month: "2-digit", day: "2-digit",
    hour: "2-digit", minute: "2-digit", second: "2-digit",
  }).formatToParts(date);
  const o = {};
  for (const p of parts) o[p.type] = p.value;
  return o;
}

// "2026-11-28": the date on a clock in `tz` at this instant.
function zonedDateString(date, tz) {
  const p = zonedParts(date, tz);
  return `${p.year}-${p.month}-${p.day}`;
}

// How far `tz` is ahead of UTC at this instant, in ms.
function offsetMs(tz, date) {
  const p = zonedParts(date, tz);
  const hour = Number(p.hour) === 24 ? 0 : Number(p.hour);
  const asUtc = Date.UTC(Number(p.year), Number(p.month) - 1, Number(p.day), hour,
    Number(p.minute), Number(p.second));
  return asUtc - Math.floor(date.getTime() / 1000) * 1000;
}

function addDays(dateStr, n) {
  const d = new Date(`${dateStr}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}

// The instant when a clock in `tz` reads `minute` minutes after midnight on dateStr.
function atMinute(dateStr, minute, tz) {
  const [y, m, d] = dateStr.split("-").map(Number);
  const guess = Date.UTC(y, m - 1, d, 0, minute);
  let t = guess - offsetMs(tz, new Date(guess));
  t = guess - offsetMs(tz, new Date(t)); // once more, in case the offset changed in between
  return new Date(t);
}

// When this shift's reminders are due for the shift day that STARTS on dateStr
// (a date in the shift's timezone). A shift that ends next day (a night shift)
// has its punch-out reminder on the following morning.
function reminderTimes(shift, dateStr) {
  const tz = shiftTimezone(shift);
  const times = {};
  if (isMinute(shift.startMinute)) times.in = atMinute(dateStr, shift.startMinute, tz);
  if (isMinute(shift.endMinute)) {
    const endDay = shift.endNextDay ? addDays(dateStr, 1) : dateStr;
    times.out = new Date(
      atMinute(endDay, shift.endMinute, tz).getTime() + OUT_DELAY_MINUTES * 60000);
  }
  return times;
}

// Reminders to queue now, for any shift day whose reminder falls between an
// hour ago and the next 36 hours:
// [{ kind: "in" | "out", dateStr, expectedAt: ms, scheduleTime: Date }].
function dueTasks(shift, now) {
  const tz = shiftTimezone(shift);
  const today = zonedDateString(now, tz);
  const tasks = [];
  for (const dateStr of [-1, 0, 1, 2].map((n) => addDays(today, n))) {
    const times = reminderTimes(shift, dateStr);
    for (const kind of ["in", "out"]) {
      const at = times[kind];
      if (!at) continue;
      const ahead = at.getTime() - now.getTime();
      if (ahead < -MAX_LATE_MS || ahead > HORIZON_MS) continue;
      tasks.push({
        kind, dateStr, expectedAt: at.getTime(),
        scheduleTime: ahead >= 0 ? at : now,
      });
    }
  }
  return tasks;
}

// A queued task is stale if the shift was edited after it was queued: its
// expected time no longer matches the shift as it is now.
function isStale(shift, dateStr, kind, expectedAt) {
  const at = reminderTimes(shift, dateStr)[kind];
  return !at || Math.abs(at.getTime() - expectedAt) > 60 * 1000;
}

function formatDistance(m) {
  return m >= 1000 ? `${(m / 1000).toFixed(1)} km` : `${Math.round(m)} m`;
}

// One line for the manager: "12 min late, 350 m from HQ". Empty if none.
function anomalyText(a) {
  if (!a) return "";
  const parts = [];
  if (a.lateMinutes > 0) parts.push(`${a.lateMinutes} min late`);
  if (a.earlyMinutes > 0) parts.push(`${a.earlyMinutes} min early`);
  if (a.distanceM > 0) {
    parts.push(`${formatDistance(a.distanceM)} from ${a.locationName || "the location"}`);
  }
  return parts.join(", ");
}

module.exports = {
  DEFAULT_TIMEZONE, OUT_DELAY_MINUTES, MAX_LATE_MS, HORIZON_MS,
  isValidTimeZone, shiftTimezone, zonedDateString, addDays, atMinute,
  reminderTimes, dueTasks, isStale, anomalyText,
};
