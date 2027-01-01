// Reminder sending and task queueing. The first groups use plain fakes; the last
// runs the real Firestore queries against the emulator (skipped when none is
// running, so a plain `node --test` still passes). Run all of it with:
//   npm run test:emulator
const test = require("node:test");
const assert = require("node:assert/strict");
const admin = require("firebase-admin");
const {
  queueShiftTasks, offDates, geminiAsker, makeShiftData, makeOwnerNotice, runShiftReminder, atMinute,
} = require("../shifts");

const quiet = { log() {}, error() {} };
const ist = (date, hh, mm) => atMinute(date, hh * 60 + mm, "Asia/Kolkata");
const at = (tz) => (date, hh, mm) => atMinute(date, hh * 60 + mm, tz);

// ─── queueShiftTasks ─────────────────────────────────────────────────────────

const IN = { timezone: "Asia/Kolkata" };

test("queues a task for the start and one just after the end, with a unique id", async () => {
  const calls = [];
  const enqueue = async (payload, opts) => calls.push({ payload, opts });
  const shift = { ...IN, startMinute: 9 * 60, endMinute: 17 * 60 };
  const n = await queueShiftTasks({
    enqueue, code: "ORG", shiftId: "s1", shift, now: ist("2026-11-28", 0, 0), log: quiet });
  // today's two, plus tomorrow's start (the job looks 36 hours ahead; a repeat is harmless)
  assert.equal(n, 3);
  assert.deepEqual(calls.map((c) => `${c.payload.date}:${c.payload.kind}`),
    ["2026-11-28:in", "2026-11-28:out", "2026-11-29:in"]);
  assert.equal(calls[0].opts.scheduleTime.getTime(), ist("2026-11-28", 9, 10).getTime());
  assert.equal(calls[1].opts.scheduleTime.getTime(), ist("2026-11-28", 17, 10).getTime());
  assert.equal(calls[0].opts.id, `s1-2026-11-28-in-${ist("2026-11-28", 9, 10).getTime()}`);
  assert.deepEqual(calls[0].payload, {
    code: "ORG", shiftId: "s1", kind: "in", date: "2026-11-28",
    expectedAt: ist("2026-11-28", 9, 10).getTime() });
});

test("a shift in another timezone is queued at its own local time", async () => {
  const calls = [];
  const enqueue = async (payload, opts) => calls.push({ payload, opts });
  const dubai = at("Asia/Dubai");
  // 09:00 in Dubai (UTC+4) is 05:00 UTC, which is 10:30 in India
  const shift = { timezone: "Asia/Dubai", startMinute: 9 * 60 };
  await queueShiftTasks({
    enqueue, code: "O", shiftId: "s1", shift, now: dubai("2026-11-28", 0, 5), log: quiet });
  assert.equal(calls[0].opts.scheduleTime.toISOString(), "2026-11-28T05:10:00.000Z");
  assert.equal(calls[0].payload.date, "2026-11-28");
});

test("a second run of the midnight job is harmless: 'already exists' is not an error", async () => {
  const errors = [];
  const enqueue = async () => { const e = new Error("Task already exists"); e.code = "functions/task-already-exists"; throw e; };
  const n = await queueShiftTasks({
    enqueue, code: "ORG", shiftId: "s1", shift: { ...IN, startMinute: 600 },
    now: ist("2026-11-28", 0, 0), log: { error: (...a) => errors.push(a) } });
  assert.equal(n, 0);
  assert.equal(errors.length, 0);
});

test("any other queueing error is logged, and the next reminder is still queued", async () => {
  const errors = [];
  let first = true;
  const queued = [];
  const enqueue = async (payload) => {
    if (first) { first = false; throw new Error("quota exceeded"); }
    queued.push(payload.kind);
  };
  const n = await queueShiftTasks({
    enqueue, code: "ORG", shiftId: "s1", shift: { ...IN, startMinute: 540, endMinute: 1020 },
    now: ist("2026-11-28", 0, 0), log: { error: (...a) => errors.push(a) } });
  assert.equal(n, 2); // today's end, and tomorrow's start
  assert.deepEqual(queued, ["out", "in"]);
  assert.match(errors[0].join(" "), /could not queue in/);
});

test("nothing is queued for a place-only shift or for a reminder over an hour late", async () => {
  const enqueue = async () => assert.fail("should not queue");
  assert.equal(await queueShiftTasks({ enqueue, code: "O", shiftId: "s", shift: { ...IN, inLocation: {} },
    now: ist("2026-11-28", 0, 0), log: quiet }), 0);
  assert.equal(await queueShiftTasks({ enqueue, code: "O", shiftId: "s", shift: { ...IN, startMinute: 540 },
    now: ist("2026-11-28", 11, 0), log: quiet }), 0);
});

// ─── Days a shift does not run ───────────────────────────────────────────────

const SUNDAYS_AND_SATURDAYS = "Sundays, and 2nd and 4th Saturdays";

test("excluded days: Gemini is given each date's weekday and place in the month, and the dates it says are off are not queued", async () => {
  const queued = [];
  const enqueue = async (payload) => queued.push(`${payload.date}:${payload.kind}`);
  const shift = { ...IN, startMinute: 540, endMinute: 1020, excludeDays: SUNDAYS_AND_SATURDAYS };
  // Saturday 16 Jan 2027 is the 3rd Saturday (a working day); Sunday the 17th is off.
  const now = ist("2027-01-16", 0, 0);
  const prompts = [];
  const ask = async (prompt) => { prompts.push(prompt); return JSON.stringify({ off: ["2027-01-17"] }); };

  await queueShiftTasks({ enqueue, code: "O", shiftId: "s1", shift, now, askOffDays: ask, log: quiet });
  assert.deepEqual(queued, ["2027-01-16:in", "2027-01-16:out"]);
  assert.equal(prompts.length, 1); // one call for the shift, whatever the number of dates
  assert.match(prompts[0], /Sundays, and 2nd and 4th Saturdays/);
  assert.match(prompts[0], /2027-01-16: Saturday, the 3rd Saturday of the month/);
  assert.match(prompts[0], /2027-01-17: Sunday, the 3rd Sunday of the month/);

  // If Gemini cannot be asked, or does not answer as told, every reminder is queued.
  for (const broken of [async () => { throw new Error("down"); }, async () => "not json", async () => "{}"]) {
    queued.length = 0;
    await queueShiftTasks({ enqueue, code: "O", shiftId: "s1", shift, now, askOffDays: broken, log: quiet });
    assert.deepEqual(queued, ["2027-01-16:in", "2027-01-16:out", "2027-01-17:in"]);
  }
});

// Real Gemini, with the key in Config/assistant (read with your gcloud login). Skipped unless asked:
//   LIVE_GEMINI=1 node --test test/shifts.test.js
// The owner's words name Sundays and Saturdays, but most of the dates are neither, or the wrong Saturday.
test("live Gemini: works out which dates the owner's words cover", {
  skip: process.env.LIVE_GEMINI ? false : "set LIVE_GEMINI=1 to call the real Gemini",
}, async () => {
  const db = (admin.apps.find((a) => a.name === "live") ||
    admin.initializeApp({ projectId: "agoriya-app" }, "live")).firestore();
  const dates = ["2027-01-05", "2027-01-09", "2027-01-10", "2027-01-16", "2027-01-23"];
  const off = await offDates({
    shift: { name: "Day", excludeDays: SUNDAYS_AND_SATURDAYS }, dates, ask: geminiAsker(db), log: console });
  // Tue 5 (on), Sat 9 = 2nd Saturday (off), Sun 10 (off), Sat 16 = 3rd Saturday (on), Sat 23 = 4th Saturday (off)
  assert.deepEqual([...off].sort(), ["2027-01-09", "2027-01-10", "2027-01-23"]);
});

// ─── runShiftReminder, with plain fakes ──────────────────────────────────────

const DAY = "2026-11-28";
function fakes({ shift, sessions = {}, tokens = {} }) {
  const sent = [];
  return {
    sent,
    deps: {
      getShift: async () => shift,
      getSessions: async (u) => { if (sessions[u] instanceof Error) throw sessions[u]; return sessions[u] || []; },
      getUser: async (u) => ({ token: u in tokens ? tokens[u] : `token-${u}`, name: u, managerId: null }),
      send: async (token, title, body, data) => sent.push({ token, title, body, data }),
      log: quiet,
    },
  };
}
const job = (kind) => ({
  code: "ORG", shiftId: "s1", kind, date: DAY,
  expectedAt: kind === "in" ? ist(DAY, 9, 10).getTime() : ist(DAY, 18, 10).getTime(),
});
const dayShift = { name: "Morning", timezone: "Asia/Kolkata", startMinute: 540, endMinute: 1080, userIds: ["a", "b", "c", "d"] };

test("punch-in reminder: only people with no session today and none open", async () => {
  const { sent, deps } = fakes({
    shift: dayShift,
    sessions: {
      b: [{ id: `${DAY}_09:02:00`, isPunchedIn: true }],          // already punched in today
      c: [{ id: "2026-11-27_22:00:00", isPunchedIn: true }],      // still open from last night
      d: [{ id: "2026-11-27_09:00:00", isPunchedIn: false }],     // worked yesterday, not today
    },
  });
  const n = await runShiftReminder({ data: job("in"), ...deps });
  assert.equal(n, 2);
  assert.deepEqual(sent.map((s) => s.token).sort(), ["token-a", "token-d"]);
  assert.equal(sent[0].title, "Time to punch in");
  assert.match(sent[0].body, /Morning shift started/);
  assert.deepEqual([sent[0].data.type, sent[0].data.kind], ["shift", "in"]);
  assert.equal(sent[0].data.collapseKey, `shift-s1-${DAY}-in`);
});

test("punch-out reminder: only people whose session is still open", async () => {
  const { sent, deps } = fakes({
    shift: dayShift,
    sessions: {
      a: [{ id: `${DAY}_09:00:00`, isPunchedIn: true }],
      b: [{ id: `${DAY}_09:00:00`, isPunchedIn: false }],
    },
  });
  const n = await runShiftReminder({ data: job("out"), ...deps });
  assert.equal(n, 1);
  assert.equal(sent[0].token, "token-a");
  assert.deepEqual([sent[0].data.type, sent[0].data.kind], ["shift", "out"]);
});

test("people without a push token are skipped, and one failure does not stop the others", async () => {
  const { sent, deps } = fakes({
    shift: dayShift,
    sessions: { b: new Error("read failed") },
    tokens: { c: null },
  });
  const n = await runShiftReminder({ data: job("in"), ...deps });
  assert.equal(n, 2); // a and d
  assert.deepEqual(sent.map((s) => s.token).sort(), ["token-a", "token-d"]);
});

test("a deleted shift, or one edited after the task was queued, sends nothing", async () => {
  const gone = fakes({ shift: null });
  assert.equal(await runShiftReminder({ data: job("in"), ...gone.deps }), 0);
  const edited = fakes({ shift: { ...dayShift, startMinute: 10 * 60 } });
  assert.equal(await runShiftReminder({ data: job("in"), ...edited.deps }), 0);
  assert.equal(gone.sent.length + edited.sent.length, 0);
});

// ─── The real Firestore reads, against the emulator ──────────────────────────

const emulator = process.env.FIRESTORE_EMULATOR_HOST;
const skip = emulator ? false : "no Firestore emulator (run: npm run test:emulator)";

test("reminders read real sessions and tokens correctly (emulator)", { skip }, async () => {
  if (!admin.apps.length) admin.initializeApp({ projectId: "demo-agoriya" });
  const db = admin.firestore();
  await fetch(`http://${emulator}/emulator/v1/projects/demo-agoriya/databases/(default)/documents`, { method: "DELETE" });

  const put = (path, data) => db.doc(path).set(data);
  await put("Codes/ORG/Shifts/s1", dayShift);
  for (const u of ["a", "b", "c", "d"]) await put(`Users/${u}`, { fcmToken: `token-${u}` });
  await put("Users/d", {});                                            // d has no token
  await put(`Users/b/Tracking/${DAY}_09:02:00`, { isPunchedIn: true });   // today
  await put("Users/c/Tracking/2026-11-27_22:00:00", { isPunchedIn: true }); // open from last night
  await put("Users/a/Tracking/2026-11-20_09:00:00", { isPunchedIn: false }); // old session, ignored

  const sent = [];
  const data = makeShiftData(db);
  const n = await runShiftReminder({ data: job("in"), ...data,
    send: async (token) => sent.push(token), log: quiet });
  assert.equal(n, 1);
  assert.deepEqual(sent, ["token-a"]); // b worked today, c is open, d has no token

  // and the punch-out side: only c has an open session, and it started last night
  const sentOut = [];
  await runShiftReminder({ data: job("out"), ...data,
    send: async (token) => sentOut.push(token), log: quiet });
  assert.deepEqual(sentOut.sort(), ["token-b", "token-c"]);
});

test("a failed queueing leaves one notice and one push per code per day (emulator)", { skip }, async () => {
  if (!admin.apps.length) admin.initializeApp({ projectId: "demo-agoriya" });
  const db = admin.firestore();
  await fetch(`http://${emulator}/emulator/v1/projects/demo-agoriya/databases/(default)/documents`, { method: "DELETE" });
  await db.doc("Codes/ORG").set({ userId: "owner" });
  await db.doc("Users/owner").set({ fcmToken: "token-owner" });

  const pushes = [];
  const notify = makeOwnerNotice(db, async (token, title, body, data) => pushes.push({ token, data }), quiet);
  const now = new Date("2026-11-28T10:00:00Z");
  const shift = { name: "Morning" };
  await notify({ code: "ORG", shift, err: new Error("quota exceeded"), now });
  await notify({ code: "ORG", shift, err: new Error("quota exceeded"), now }); // same day: nothing new

  const msgs = await db.collection("AssistantLogs/owner/Dates/2026-11-28/Messages").get();
  assert.equal(msgs.size, 1);
  assert.equal(msgs.docs[0].get("kind"), "notice");
  assert.match(msgs.docs[0].get("data.text"), /Morning.*quota exceeded/);
  assert.equal(pushes.length, 1);
  assert.equal(pushes[0].data.type, "assistant");
});

test("an error while queueing reaches onError", async () => {
  const seen = [];
  await queueShiftTasks({
    enqueue: async () => { throw new Error("quota exceeded"); }, code: "ORG", shiftId: "s1",
    shift: { ...IN, startMinute: 540 }, now: ist("2026-11-28", 0, 0), log: quiet,
    onError: async (err) => seen.push(err.message) });
  assert.ok(seen.length >= 1 && seen[0] === "quota exceeded");
});
