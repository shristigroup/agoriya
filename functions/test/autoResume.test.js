const test = require("node:test");
const assert = require("node:assert");
const {
  canAutoResume, punchOutMessage, resumeMessage, isAutoResume,
} = require("../autoResume");

const ts = (iso) => ({ toMillis: () => Date.parse(iso) });
const ID = "2026-12-02_11:16:23";
const closed = {
  isPunchedIn: false,
  stopTime: ts("2026-12-02T06:03:00Z"), // 11:33 IST
  autoClosedReason: "no_location_data",
};
const base = {
  tracking: closed,
  trackingId: ID,
  entryTrackingId: ID,
  newerSessionExists: false,
  now: Date.parse("2026-12-02T07:30:00Z"), // 13:00 IST, same day
};
const can = (over) => canAutoResume({ ...base, ...over });

test("reopens a session the watchdog closed, the same day", () => {
  assert.strictEqual(can({}), true);
});

test("never reopens a session closed any other way", () => {
  assert.strictEqual(can({ tracking: { ...closed, autoClosedReason: undefined } }), false);
});

test("does nothing for a session that is already open", () => {
  assert.strictEqual(can({ tracking: { isPunchedIn: true } }), false);
});

test("the heartbeat must be for this session", () => {
  assert.strictEqual(can({ entryTrackingId: "2026-12-01_09:00:00" }), false);
});

test("not when the user has started a newer session", () => {
  assert.strictEqual(can({ newerSessionExists: true }), false);
});

test("not on a later day than the close", () => {
  assert.strictEqual(can({ now: Date.parse("2026-12-02T19:00:00Z") }), false); // 00:30 IST next day
});

test("the day is the Indian day: a close at 00:10 IST counts for 00:50 IST", () => {
  const tracking = { ...closed, stopTime: ts("2026-12-01T18:40:00Z") }; // 00:10 IST Dec 2
  assert.strictEqual(can({ tracking, now: Date.parse("2026-12-01T19:20:00Z") }), true);
});

test("a missing session or stopTime is never reopened", () => {
  assert.strictEqual(can({ tracking: undefined }), false);
  assert.strictEqual(can({ tracking: { isPunchedIn: false, autoClosedReason: "no_location_data" } }), false);
});

test("a user's own punch-out", () => {
  assert.deepStrictEqual(
    punchOutMessage({ userName: "Asha", autoClosed: false, durationText: "8h 5m" }),
    { title: "Asha punched out", body: "Total time: 8h 5m" });
  assert.strictEqual(
    punchOutMessage({ userName: "Asha", autoClosed: false, durationText: "" }).body,
    "Has ended their work day.");
});

test("an automatic close says so and why", () => {
  assert.deepStrictEqual(
    punchOutMessage({ userName: "Asha", autoClosed: true, durationText: "17m" }),
    { title: "Asha got punched out", body: "Phone stopped sending location · Total time: 17m" });
  assert.strictEqual(
    punchOutMessage({ userName: "Asha", autoClosed: true, durationText: "" }).body,
    "Phone stopped sending location");
});

test("a user's own resume vs an automatic one", () => {
  assert.strictEqual(resumeMessage({ userName: "Asha", autoResumed: false }).title, "Asha resumed session");
  assert.strictEqual(resumeMessage({ userName: "Asha", autoResumed: true }).title, "Asha session is auto resumed");
});

const at = (ms) => ({ toMillis: () => ms });

test("isAutoResume: autoResumedAt newly set or changed", () => {
  assert.strictEqual(isAutoResume({}, { autoResumedAt: at(5) }), true);
  assert.strictEqual(isAutoResume({ autoResumedAt: at(5) }, { autoResumedAt: at(9) }), true);
  assert.strictEqual(isAutoResume({ autoResumedAt: at(5) }, { autoResumedAt: at(5) }), false);
  assert.strictEqual(isAutoResume({ autoResumedAt: at(5) }, {}), false);
  assert.strictEqual(isAutoResume({}, {}), false);
});
