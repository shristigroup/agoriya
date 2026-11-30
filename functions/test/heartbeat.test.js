const test = require("node:test");
const assert = require("node:assert");
const { heartbeatKey, heartbeatAtMs } = require("../heartbeat");

const ts = (ms) => ({ toMillis: () => ms });
const NOW = 1_000_000;
const ID = "2026-11-30_10:00:00";

test("heartbeatKey replaces the characters Realtime Database forbids", () => {
  assert.strictEqual(heartbeatKey("dr.-rao-+919999999999"), "dr_-rao-+919999999999");
  assert.strictEqual(heartbeatKey("a#b$c[d]e/f"), "a_b_c_d_e_f");
  assert.strictEqual(heartbeatKey("asha-patil-+911234567890"), "asha-patil-+911234567890");
});

test("takes the newer of the Realtime Database and Firestore heartbeats", () => {
  const tracking = { locationHeartbeatTimestamp: ts(500) };
  const rtdbEntry = { ts: 800, trackingId: ID };
  assert.strictEqual(heartbeatAtMs({ tracking, rtdbEntry, trackingId: ID, now: NOW }), 800);
  assert.strictEqual(
    heartbeatAtMs({ tracking: { locationHeartbeatTimestamp: ts(900) }, rtdbEntry, trackingId: ID, now: NOW }),
    900);
});

test("ignores a Realtime Database heartbeat that belongs to another session", () => {
  const tracking = { locationHeartbeatTimestamp: ts(500) };
  const rtdbEntry = { ts: 800, trackingId: "2026-11-29_09:00:00" };
  assert.strictEqual(heartbeatAtMs({ tracking, rtdbEntry, trackingId: ID, now: NOW }), 500);
});

test("old build: only the Firestore heartbeat exists", () => {
  const tracking = { locationHeartbeatTimestamp: ts(700) };
  assert.strictEqual(heartbeatAtMs({ tracking, rtdbEntry: undefined, trackingId: ID, now: NOW }), 700);
});

test("new build, Firestore field absent: the Realtime Database value is used", () => {
  assert.strictEqual(
    heartbeatAtMs({ tracking: {}, rtdbEntry: { ts: 650, trackingId: ID }, trackingId: ID, now: NOW }),
    650);
});

test("no heartbeat anywhere: last batch sync, then older name, then start, then now", () => {
  const at = (tracking) => heartbeatAtMs({ tracking, rtdbEntry: undefined, trackingId: ID, now: NOW });
  assert.strictEqual(at({ lastBatchSyncedAt: ts(400), startTime: ts(100) }), 400);
  assert.strictEqual(at({ lastUpdatedAt: ts(300), startTime: ts(100) }), 300);
  assert.strictEqual(at({ startTime: ts(100) }), 100);
  assert.strictEqual(at({}), NOW);
});
