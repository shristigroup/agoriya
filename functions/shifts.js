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
//     inLocation?: {lat, lng, name, address}, outLocation?, radiusM,
//     excludeDays?: "Sundays, and 2nd and 4th Saturdays" (the owner's own words) }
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

// ─── Days a shift does not run ───────────────────────────────────────────────
// The owner writes them in plain words (shift.excludeDays). Before reminders are
// queued, Gemini is asked which of the dates about to be queued are off. Code
// works out each date's weekday and place in the month, so the model only has to
// match the owner's sentence. If it cannot be asked or answers badly, reminders
// are queued as usual: a reminder too many beats one missed.

const GEMINI_MODEL = "gemini-3.5-flash-lite"; // Config/assistant.model overrides it
const WEEKDAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const NTH = ["1st", "2nd", "3rd", "4th", "5th"];

// "Sunday, the 2nd Sunday of the month (the last one)"
function dayFacts(dateStr) {
  const [y, m, d] = dateStr.split("-").map(Number);
  const weekday = WEEKDAYS[new Date(Date.UTC(y, m - 1, d)).getUTCDay()];
  const last = d + 7 > new Date(Date.UTC(y, m, 0)).getUTCDate();
  return `${weekday}, the ${NTH[Math.ceil(d / 7) - 1]} ${weekday} of the month${last ? " (the last one)" : ""}`;
}

function offDaysPrompt(excludeDays, dates) {
  return `The owner of a work shift wrote when the shift does NOT run: "${excludeDays}"\n\n` +
    "For each date below, decide whether the shift is off on that date. Judge each date by " +
    "its own weekday and place in the month. The owner's words may name days that are not " +
    "this date (for example \"Sundays\" or \"2nd and 4th Saturdays\"); the date is off only " +
    "if those words cover it.\n\n" +
    dates.map((d) => `${d}: ${dayFacts(d)}`).join("\n") +
    '\n\nReply with JSON only: {"off": ["yyyy-mm-dd", ...]} listing the dates that are off ' +
    "(an empty list if none).";
}

// The dates among [dates] the shift is off, as a Set. `ask(prompt)` returns the reply text.
async function offDates({ shift, dates, ask, log = console }) {
  const off = new Set();
  try {
    const reply = JSON.parse(await ask(offDaysPrompt(shift.excludeDays, dates)));
    if (!Array.isArray(reply.off)) throw new Error("no list of dates in the reply");
    reply.off.filter((d) => dates.includes(d)).forEach((d) => off.add(d));
  } catch (err) {
    log.error(`[shifts] could not work out the off days of "${shift.name || ""}", sending reminders:`, err.message);
  }
  return off;
}

// Asks Gemini, with the key and model in Config/assistant. Returns the reply text.
function geminiAsker(db) {
  return async (prompt) => {
    const cfg = (await db.doc("Config/assistant").get()).data() || {};
    if (!cfg.apiKey) throw new Error("no Gemini key in Config/assistant");
    const res = await fetch(
      `https://generativelanguage.googleapis.com/v1beta/models/${cfg.model || GEMINI_MODEL}:generateContent`,
      {
        method: "POST",
        headers: { "content-type": "application/json", "x-goog-api-key": cfg.apiKey },
        body: JSON.stringify({
          contents: [{ role: "user", parts: [{ text: prompt }] }],
          generationConfig: { temperature: 0, responseMimeType: "application/json" },
        }),
        signal: AbortSignal.timeout(15000),
      });
    if (!res.ok) throw new Error(`Gemini answered ${res.status}`);
    const parts = (await res.json()).candidates[0].content.parts;
    return parts.filter((p) => !p.thought).map((p) => p.text).join("");
  };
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

// "45 min" up to an hour, then "1h 5m" (or "2h"). Same as anomaly_text.dart.
function minutesText(minutes) {
  if (minutes <= 60) return `${minutes} min`;
  const m = minutes % 60;
  return `${Math.floor(minutes / 60)}h${m ? ` ${m}m` : ""}`;
}

// One line for the manager: "12 min late, 350 m from HQ". Empty if none.
function anomalyText(a) {
  if (!a) return "";
  const parts = [];
  if (a.lateMinutes > 0) parts.push(`${minutesText(a.lateMinutes)} late`);
  if (a.earlyMinutes > 0) parts.push(`${minutesText(a.earlyMinutes)} early`);
  if (a.distanceM > 0) {
    parts.push(`${formatDistance(a.distanceM)} from ${a.locationName || "the location"}`);
  }
  return parts.join(", ");
}

// Queue the reminders due soon for this shift (see dueTasks).
// `enqueue(payload, { scheduleTime, id })` is the Cloud Tasks call.
async function queueShiftTasks({ enqueue, code, shiftId, shift, now, log = console, onError, askOffDays }) {
  let queued = 0;
  let tasks = dueTasks(shift, now);
  if (shift.excludeDays && askOffDays && tasks.length) {
    const off = await offDates({
      shift, dates: [...new Set(tasks.map((t) => t.dateStr))], ask: askOffDays, log });
    tasks = tasks.filter((t) => !off.has(t.dateStr));
  }
  for (const t of tasks) {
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
    async getUser(userId) {
      const u = (await db.collection("Users").doc(userId).get()).data() || {};
      return {
        token: u.fcmToken || null,
        name: `${u.firstName || ""} ${u.lastName || ""}`.trim() || userId,
        managerId: u.managerId || null,
      };
    },
  };
}

// A message in someone's Track Bot chat, plus a push that opens it. [id] makes it
// once only: false if it is already there.
async function postNotice(db, send, { userId, id, text, title, body, now }) {
  const day = now.toISOString().slice(0, 10);
  try {
    await db.doc(`AssistantLogs/${userId}/Dates/${day}/Messages/${id}`).create({
      at: admin.firestore.Timestamp.fromDate(now),
      kind: "notice",
      data: { text },
      expireAt: admin.firestore.Timestamp.fromMillis(Date.parse(`${day}T00:00:00Z`) + 36 * 3600000),
    });
  } catch (e) {
    if (e.code === 6 || /already exists/i.test(e.message)) return false;
    throw e;
  }
  const token = (await db.doc(`Users/${userId}`).get()).get("fcmToken");
  if (token) await send(token, title, body, { type: "assistant", collapseKey: id });
  return true;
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
      return await postNotice(db, send, {
        userId: owner,
        id: `reminder_failed-${code}`,
        text: `Reminders for the "${shift.name || "unnamed"}" shift could not be scheduled ` +
          `(${String(err.message).slice(0, 200)}). Staff may not get their punch in/out reminders.`,
        title: "Shift reminders need attention",
        body: "Open the assistant to see what happened.",
        now,
      });
    } catch (e) {
      log.error(`[shifts] could not notify owner of ${code}:`, e.message);
      return false;
    }
  };
}

// What a manager is told about their own people after the reminders went out.
function summary({ shift, kind, people }) {
  const names = (list) => list.slice(0, 20).map((p) => p.name).join(", ") +
    (list.length > 20 ? ` and ${list.length - 20} more` : "");
  const count = (list) => `${list.length} ${list.length === 1 ? "person" : "people"}`;
  const reached = people.filter((p) => p.reached);
  const missed = people.filter((p) => !p.reached);
  const label = shift.name ? `${shift.name} shift` : "Shift";
  const rest = (reached.length ? ` reminder sent to: ${names(reached)}.` : " reminder.") +
    (missed.length ? ` Could not reach: ${names(missed)}.` : "");
  return {
    title: reached.length ? `Punch-${kind} reminder sent to ${count(reached)}` :
      `Punch-${kind} reminder: could not reach ${count(missed)}`,
    body: label + rest, // the push; its title already says in or out
    text: `${label} punch-${kind}${rest}`, // the chat message
  };
}

// The Cloud Task for one reminder: notify the shift's people who need it.
// Returns how many were notified.
async function runShiftReminder({
  data, getShift, getSessions, getUser, send, notifyManager = async () => {}, log = console,
}) {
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
    if (kind === "in" ? (open || today) : !open) return null;
    const user = await getUser(userId);
    let reached = false;
    if (user.token) {
      const text = user.managerId ? `${body} Your manager has been told.` : body;
      reached = (await send(user.token, title, text, {
        type: "shift",
        kind,
        shiftId,
        date,
        collapseKey: `shift-${shiftId}-${date}-${kind}`,
      })) !== false;
    }
    return { name: user.name, managerId: user.managerId, reached };
  };

  const ids = shift.userIds || [];
  const pending = []; // those who had not punched
  for (let i = 0; i < ids.length; i += 10) {
    const results = await Promise.all(ids.slice(i, i + 10).map((u) =>
      remind(u).catch((err) => {
        log.error(`[shifts] reminder failed for ${u}:`, err.message);
        return null;
      })));
    pending.push(...results.filter(Boolean));
  }
  const byManager = new Map();
  for (const p of pending) {
    if (p.managerId) byManager.set(p.managerId, [...(byManager.get(p.managerId) || []), p]);
  }
  for (const [managerId, people] of byManager) {
    await notifyManager({
      userId: managerId,
      id: `summary-${shiftId}-${expectedAt}-${kind}`, // a moved shift gets a new one
      ...summary({ shift, kind, people }),
    }).catch((err) => log.error(`[shifts] summary for ${managerId} failed:`, err.message));
  }
  const sent = pending.filter((p) => p.reached).length;
  log.log(`[shifts] ${kind} reminder for ${code}/${shiftId}: ${sent} of ${ids.length} notified`);
  return sent;
}

// The three Cloud Functions; index.js exports them. `sendNotification` is its FCM sender.
function shiftFunctions({ sendNotification }) {
  const REGION = "asia-south1";
  const db = admin.firestore();
  const notifyOwner = makeOwnerNotice(db, sendNotification);
  const askOffDays = geminiAsker(db);
  const queue = (code, shiftId, shift, now) => queueShiftTasks({
    askOffDays,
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
        const keys = ["startMinute", "endMinute", "endNextDay", "timezone", "retryAt", "remindAfterMinutes", "excludeDays"];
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
        await runShiftReminder({
          data: req.data,
          ...makeShiftData(db),
          send: sendNotification,
          notifyManager: (notice) => postNotice(db, sendNotification, { ...notice, now: new Date() }),
        });
      }
    ),
  };
}

module.exports = {
  REMIND_AFTER_MINUTES, MAX_LATE_MS, HORIZON_MS, atMinute, anomalyText, reminderTimes,
  dueTasks, isStale, addDays, zonedDateString, shiftTimezone, isValidTimeZone,
  queueShiftTasks, offDates, geminiAsker, makeShiftData, makeOwnerNotice, runShiftReminder, shiftFunctions,
};
