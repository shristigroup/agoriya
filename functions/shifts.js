// Shift reminders: the time maths (pure, so it can be tested), the work done for
// each reminder, and the three Cloud Functions (see test/shifts.test.js).
//
// Every day at 00:00 UTC a job queues one Cloud Task per reminder due in the next
// 36 hours (at each shift's start, and shortly after its end). The task sends the
// reminder. Editing a shift queues fresh tasks for what is still ahead; a task
// checks the shift when it runs and does nothing if the shift was deleted or its
// time was changed after the task was queued.
//
// A shift doc (Codes/{code}/Shifts/{id}) looks like:
//   { name, timezone, startMinute?, endMinute?, endNextDay?, userIds: [...],
//     inLocation?: {lat, lng, name, address}, outLocation?, radiusM }
// startMinute / endMinute are minutes after midnight in the shift's own
// timezone (an IANA name such as "Asia/Kolkata", chosen by the owner when the
// shift is created). A shift with no times (location only) sends no reminders.

const admin = require("firebase-admin");
const { getFunctions } = require("firebase-admin/functions");
const { onSchedule } = require("firebase-functions/v2/scheduler");
const { onTaskDispatched } = require("firebase-functions/v2/tasks");
const { onDocumentWritten } = require("firebase-functions/v2/firestore");

const DEFAULT_TIMEZONE = "Asia/Kolkata"; // a shift saved without a (valid) timezone
// Reminders go this long after the shift starts and ends, unless the shift says
// otherwise (remindAfterMinutes).
const REMIND_AFTER_MINUTES = 10;
const remindAfter = (shift) => Number.isInteger(shift.remindAfterMinutes) ?
  shift.remindAfterMinutes : REMIND_AFTER_MINUTES;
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
  const later = (day, minute) =>
    new Date(atMinute(day, minute, tz).getTime() + remindAfter(shift) * 60000);
  if (isMinute(shift.startMinute)) times.in = later(dateStr, shift.startMinute);
  if (isMinute(shift.endMinute)) {
    const endDay = shift.endNextDay ? addDays(dateStr, 1) : dateStr;
    times.out = later(endDay, shift.endMinute);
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

// Queue the reminders due soon for this shift (see dueTasks).
// `enqueue(payload, { scheduleTime, id })` is the Cloud Tasks call.
async function queueShiftTasks({ enqueue, code, shiftId, shift, now, log = console, onError }) {
  let queued = 0;
  for (const t of dueTasks(shift, now)) {
    try {
      await enqueue(
        { code, shiftId, kind: t.kind, date: t.dateStr, expectedAt: t.expectedAt },
        {
          scheduleTime: t.scheduleTime,
          // Unique per shift, day, kind and time: an edit makes a new task, and
          // the midnight job can run twice without queueing a duplicate.
          id: `${shiftId}-${t.dateStr}-${t.kind}-${t.expectedAt}`,
        }
      );
      queued++;
    } catch (err) {
      if (!/already exists|task-already-exists/i.test(`${err.code} ${err.message}`)) {
        log.error(`[shifts] could not queue ${t.kind} for ${code}/${shiftId}:`, err.message);
        if (onError) await onError(err).catch(() => {});
      }
    }
  }
  return queued;
}

// Firestore reads used by the reminder. `db` is an admin Firestore.
function makeShiftData(db) {
  return {
    async getShift(code, shiftId) {
      const d = await db.doc(`Codes/${code}/Shifts/${shiftId}`).get();
      return d.exists ? d.data() : null;
    },
    // Sessions from `since` (a yyyy-MM-dd; session ids start with their date) on.
    async getSessions(userId, since) {
      const snap = await db.collection("Users").doc(userId).collection("Tracking")
        .orderBy(admin.firestore.FieldPath.documentId()).startAt(since)
        .select("isPunchedIn").get();
      return snap.docs.map((d) => ({ id: d.id, isPunchedIn: d.get("isPunchedIn") === true }));
    },
    async getToken(userId) {
      const u = await db.collection("Users").doc(userId).get();
      return (u.exists && u.data().fcmToken) || null;
    },
  };
}

// Tells a code's owner that reminders could not be scheduled: a notice in their
// assistant chat for today (shown when they open it, and given to the assistant as
// context), plus a push that opens the chat. The notice has a fixed id per code per
// day, so a failing nightly job adds it, and sends the push, only once.
// `db` is an admin Firestore.
function makeOwnerNotice(db, send, log = console) {
  return async function notifyOwner({ code, shift, err, now = new Date() }) {
    try {
      const owner = (await db.doc(`Codes/${code}`).get()).get("userId");
      if (!owner) return false;
      const day = now.toISOString().slice(0, 10);
      const id = `reminder_failed-${code}`;
      try {
        await db.doc(`AssistantLogs/${owner}/Dates/${day}/Messages/${id}`).create({
          at: admin.firestore.Timestamp.fromDate(now),
          kind: "notice",
          data: {
            text: `Reminders for the "${shift.name || "unnamed"}" shift could not be scheduled ` +
              `(${String(err.message).slice(0, 200)}). Staff may not get their punch in/out reminders.`,
          },
          expireAt: admin.firestore.Timestamp.fromMillis(Date.parse(`${day}T00:00:00Z`) + 36 * 3600000),
        });
      } catch (e) {
        if (e.code === 6 || /already exists/i.test(e.message)) return false;
        throw e;
      }
      const u = await db.doc(`Users/${owner}`).get();
      const token = u.exists && u.get("fcmToken");
      if (token) {
        await send(token, "Shift reminders need attention",
          "Open the assistant to see what happened.", { type: "assistant", collapseKey: id });
      }
      return true;
    } catch (e) {
      log.error(`[shifts] could not notify owner of ${code}:`, e.message);
      return false;
    }
  };
}

// The Cloud Task for one reminder: notify the shift's people who need it.
// Returns how many were notified.
async function runShiftReminder({ data, getShift, getSessions, getToken, send, log = console }) {
  const { code, shiftId, kind, date, expectedAt } = data;
  const shift = await getShift(code, shiftId);
  if (!shift) return 0;
  if (isStale(shift, date, kind, expectedAt)) return 0;

  const title = kind === "in" ? "Time to punch in" : "Time to punch out";
  const body = `It's been ${remindAfter(shift)} minutes since your ${shift.name ? `${shift.name} ` : ""}shift ` +
    (kind === "in" ? "started and you haven't punched in." : "ended and you haven't punched out.");
  const since = addDays(date, -1);

  const remind = async (userId) => {
    // Someone with a session today, or one still open from last night, is not
    // nudged to punch in; only someone with an open session is nudged to punch out.
    const sessions = await getSessions(userId, since);
    const open = sessions.some((s) => s.isPunchedIn);
    const today = sessions.some((s) => s.id.startsWith(date));
    if (kind === "in" ? (open || today) : !open) return 0;
    const token = await getToken(userId);
    if (!token) return 0;
    await send(token, title, body, {
      type: "shift",
      kind,
      shiftId,
      date,
      collapseKey: `shift-${shiftId}-${date}-${kind}`,
    });
    return 1;
  };

  const ids = shift.userIds || [];
  let sent = 0;
  for (let i = 0; i < ids.length; i += 10) {
    const results = await Promise.all(ids.slice(i, i + 10).map((u) =>
      remind(u).catch((err) => {
        log.error(`[shifts] reminder failed for ${u}:`, err.message);
        return 0;
      })));
    sent += results.reduce((a, b) => a + b, 0);
  }
  log.log(`[shifts] ${kind} reminder for ${code}/${shiftId}: ${sent} of ${ids.length} notified`);
  return sent;
}

// The three Cloud Functions; index.js exports them. `sendNotification` is its FCM sender.
function shiftFunctions({ sendNotification }) {
  const REGION = "asia-south1";
  const db = admin.firestore();
  const notifyOwner = makeOwnerNotice(db, sendNotification);
  const queue = (code, shiftId, shift, now) => queueShiftTasks({
    enqueue: (payload, opts) =>
      getFunctions().taskQueue(`locations/${REGION}/functions/shiftReminder`).enqueue(payload, opts),
    code, shiftId, shift, now,
    onError: (err) => notifyOwner({ code, shift, err, now }),
  });

  return {
    scheduleShiftTasks: onSchedule(
      { schedule: "0 0 * * *", timeZone: "UTC", region: REGION },
      async () => {
        const now = new Date();
        const snap = await db.collectionGroup("Shifts").get();
        for (const doc of snap.docs) {
          await queue(doc.ref.parent.parent.id, doc.id, doc.data(), now);
        }
        console.log(`[shifts] queued reminders for ${snap.size} shifts`);
      }
    ),

    // Queue fresh tasks when a shift is created or its times, timezone or retryAt change.
    // Who is on the shift is read when the reminder runs, so that needs nothing.
    onShiftWrite: onDocumentWritten(
      { document: "Codes/{code}/Shifts/{shiftId}", region: REGION },
      async (event) => {
        if (!event.data.after.exists) return;
        const after = event.data.after.data();
        const before = event.data.before.exists ? event.data.before.data() : null;
        const keys = ["startMinute", "endMinute", "endNextDay", "timezone", "retryAt", "remindAfterMinutes"];
        if (before && keys.every((k) => before[k] === after[k])) return;
        await queue(event.params.code, event.params.shiftId, after, new Date());
      }
    ),

    shiftReminder: onTaskDispatched(
      {
        region: REGION,
        retryConfig: { maxAttempts: 3, minBackoffSeconds: 30 },
        rateLimits: { maxConcurrentDispatches: 5 },
      },
      async (req) => {
        await runShiftReminder({ data: req.data, ...makeShiftData(db), send: sendNotification });
      }
    ),
  };
}

module.exports = {
  REMIND_AFTER_MINUTES, MAX_LATE_MS, HORIZON_MS, atMinute, anomalyText, reminderTimes,
  dueTasks, isStale, addDays, zonedDateString, shiftTimezone, isValidTimeZone,
  queueShiftTasks, makeShiftData, makeOwnerNotice, runShiftReminder, shiftFunctions,
};
