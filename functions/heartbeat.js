// Liveness heartbeat helpers, shared by the watchdog and its tests
// (functions/test/heartbeat.test.js).
//
// The app writes `heartbeat/{key}` = { ts, trackingId, userId } to the Realtime
// Database once a minute while a session is being tracked (Realtime Database
// bills by bytes stored/downloaded, not per write, unlike Firestore). Builds
// that predate this still write `locationHeartbeatTimestamp` on the Tracking
// doc, so the watchdog accepts either and uses the newer. Once every user is
// on a build that writes to the Realtime Database, that fallback goes (see
// "AFTER MIGRATION" in index.js).

const HEARTBEAT_PATH = "heartbeat";

// Realtime Database keys cannot contain . # $ [ ] / — user ids are
// first-last-phone with free-text names, so those characters are replaced.
// database.rules.json and the app (AppConstants.heartbeatKey) do the same.
function heartbeatKey(userId) {
  return String(userId).replace(/[.#$\[\]/]/g, "_");
}

function millis(ts) {
  if (ts && typeof ts.toMillis === "function") return ts.toMillis();
  return typeof ts === "number" ? ts : null;
}

// When a punched-in session last showed signs of life, in ms.
//   rtdbEntry  the session owner's node under heartbeat/ ({ ts, trackingId }),
//              or undefined. Counts only if it is for THIS session, so
//              yesterday's session can never vouch for today's.
//   tracking   the Tracking doc's data.
// With no heartbeat from either source (a session that has not sent one yet,
// or a very old build) it falls back to the last batch sync, then the start.
function heartbeatAtMs({ tracking, rtdbEntry, trackingId, now }) {
  const candidates = [];
  if (rtdbEntry && rtdbEntry.trackingId === trackingId && typeof rtdbEntry.ts === "number") {
    candidates.push(rtdbEntry.ts);
  }
  // AFTER MIGRATION: delete these two lines (the Firestore heartbeat).
  const fromDoc = millis(tracking.locationHeartbeatTimestamp);
  if (fromDoc !== null) candidates.push(fromDoc);
  if (candidates.length) return Math.max(...candidates);

  // lastBatchSyncedAt was called lastUpdatedAt in older builds.
  const synced = millis(tracking.lastBatchSyncedAt) ?? millis(tracking.lastUpdatedAt);
  if (synced !== null) return synced;
  const started = millis(tracking.startTime);
  return started !== null ? started : now;
}

module.exports = { HEARTBEAT_PATH, heartbeatKey, heartbeatAtMs };
