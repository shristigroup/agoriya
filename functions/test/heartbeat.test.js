const test = require("node:test");
const assert = require("node:assert");
const { heartbeatAtMs } = require("../heartbeat");

const ts = (ms) => ({ toMillis: () => ms });
const NOW = 1_000_000;
const ID = "2026-11-30_10:00:00";

test("uses the Realtime Database heartbeat of this session", () => {
  assert.strictEqual(
    heartbeatAtMs({ tracking: {}, rtdbEntry: { ts: 650, trackingId: ID }, trackingId: ID, now: NOW }),
    650);
});

test("ignores a Realtime Database heartbeat that belongs to another session", () => {
  const tracking = { lastBatchSyncedAt: ts(500) };
  const rtdbEntry = { ts: 800, trackingId: "2026-11-29_09:00:00" };
  assert.strictEqual(heartbeatAtMs({ tracking, rtdbEntry, trackingId: ID, now: NOW }), 500);
});

test("no heartbeat anywhere: last batch sync, then older name, then start, then now", () => {
  const at = (tracking) => heartbeatAtMs({ tracking, rtdbEntry: undefined, trackingId: ID, now: NOW });
  assert.strictEqual(at({ lastBatchSyncedAt: ts(400), startTime: ts(100) }), 400);
  assert.strictEqual(at({ lastUpdatedAt: ts(300), startTime: ts(100) }), 300);
  assert.strictEqual(at({ startTime: ts(100) }), 100);
  assert.strictEqual(at({}), NOW);
});
