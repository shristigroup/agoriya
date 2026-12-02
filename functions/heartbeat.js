// Heartbeat helpers for the watchdog (tests: test/heartbeat.test.js).
// The app writes heartbeat/{userId} = { ts, trackingId } to the Realtime
// Database; the server seeds it at punch-in and resume.

const HEARTBEAT_PATH = "heartbeat";

function millis(ts) {
  if (ts && typeof ts.toMillis === "function") return ts.toMillis();
  return typeof ts === "number" ? ts : null;
}

// When a punched-in session last showed signs of life, in ms. A Realtime
// Database entry counts only if it is for THIS session (trackingId). With no
// heartbeat at all: the last batch sync, then the start.
function heartbeatAtMs({ tracking, rtdbEntry, trackingId, now }) {
  const candidates = [];
  if (rtdbEntry && rtdbEntry.trackingId === trackingId && typeof rtdbEntry.ts === "number") {
    candidates.push(rtdbEntry.ts);
  }
  if (candidates.length) return Math.max(...candidates);

  // lastBatchSyncedAt was called lastUpdatedAt in older builds.
  const synced = millis(tracking.lastBatchSyncedAt) ?? millis(tracking.lastUpdatedAt);
  if (synced !== null) return synced;
  const started = millis(tracking.startTime);
  return started !== null ? started : now;
}

module.exports = { HEARTBEAT_PATH, heartbeatAtMs };
