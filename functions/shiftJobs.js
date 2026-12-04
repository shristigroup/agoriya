// The work behind shift reminders, with everything outside the project passed
// in (the task queue, the push sender, Firestore reads), so it can be tested
// with fakes and against the Firestore emulator (test/shiftJobs.test.js).
const admin = require("firebase-admin");
const shifts = require("./shifts");

// Queue the reminders due soon for this shift (see shifts.dueTasks).
// `enqueue(payload, { scheduleTime, id })` is the Cloud Tasks call.
async function queueShiftTasks({ enqueue, code, shiftId, shift, now, log = console, onError }) {
  let queued = 0;
  for (const t of shifts.dueTasks(shift, now)) {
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
  if (shifts.isStale(shift, date, kind, expectedAt)) return 0;

  const title = kind === "in" ? "Time to punch in" : "Time to punch out";
  const body = shift.name ? `${shift.name} shift` : "Your shift";
  const since = shifts.addDays(date, -1);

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

module.exports = { queueShiftTasks, makeShiftData, makeOwnerNotice, runShiftReminder };
