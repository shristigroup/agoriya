// Reopens a session the watchdog closed when its phone's heartbeat reappears,
// and the manager notifications for that (tests: test/autoResume.test.js).
//
// The watchdog closes a session when the phone goes quiet; a phone that was
// only out of signal starts sending again, and its session is reopened. Only
// the watchdog's own closes are reopened, and only the user's latest session,
// on the day it was closed (so a phone that wakes up the next morning does not
// reopen last night's session).

const { onValueCreated } = require("firebase-functions/v2/database");
const admin = require("firebase-admin");
const { HEARTBEAT_PATH } = require("./heartbeat");

const IST_OFFSET_MS = 330 * 60 * 1000;

function istDay(ms) {
  return new Date(ms + IST_OFFSET_MS).toISOString().slice(0, 10);
}

// Pure, so it can be unit-tested.
function canAutoResume({ tracking, trackingId, entryTrackingId, newerSessionExists, now }) {
  if (!tracking || trackingId !== entryTrackingId) return false;
  if (tracking.isPunchedIn === true || !tracking.stopTime) return false;
  if (!tracking.autoClosedReason) return false;
  if (newerSessionExists) return false;
  return istDay(tracking.stopTime.toMillis()) === istDay(now);
}

// A heartbeat entry appears at punch-in/resume (the server seeds it) and when a
// phone that is still tracking writes it again after the watchdog closed its
// session (the close purges the entry). In the second case the phone was only
// out of signal for a while: reopen the session.
function onHeartbeatCreated({ sendNotification }) {
  return onValueCreated(
    { ref: `/${HEARTBEAT_PATH}/{userId}`, region: "asia-southeast1" },
    async (event) => {
      const { userId } = event.params;
      const entry = event.data.val();
      if (!entry || !entry.trackingId) return;

      const db = admin.firestore();
      const sessions = db.collection("Users").doc(userId).collection("Tracking");
      const ref = sessions.doc(entry.trackingId);
      const resumed = await db.runTransaction(async (tx) => {
        const snap = await tx.get(ref);
        if (!snap.exists) return false;
        const newer = await tx.get(
          sessions.where(admin.firestore.FieldPath.documentId(), ">", ref.id).limit(1));
        if (!canAutoResume({
          tracking: snap.data(),
          trackingId: ref.id,
          entryTrackingId: entry.trackingId,
          newerSessionExists: !newer.empty,
          now: Date.now(),
        })) return false;
        tx.update(ref, {
          stopTime: admin.firestore.FieldValue.delete(),
          isPunchedIn: true,
          autoClosedReason: admin.firestore.FieldValue.delete(),
          autoClosedDetail: admin.firestore.FieldValue.delete(),
          autoResumedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        return true;
      });
      if (!resumed) return;

      console.log(`[onHeartbeatCreated] auto-resumed ${userId} (${ref.id})`);
      const userSnap = await db.collection("Users").doc(userId).get();
      await sendNotification(
        userSnap.exists ? userSnap.data().fcmToken : null,
        "Tracking restored",
        "Your phone is sending location again, so your session is back on.",
        { type: "auto_resume", trackingId: ref.id }
      );
    }
  );
}

// What a manager is told when a team member's session closes or reopens. An
// automatic close or reopen says so.

function punchOutMessage({ userName, autoClosed, durationText }) {
  if (autoClosed) {
    return {
      title: `${userName} got punched out`,
      body: durationText
        ? `Phone stopped sending location · Total time: ${durationText}`
        : "Phone stopped sending location",
    };
  }
  return {
    title: `${userName} punched out`,
    body: durationText ? `Total time: ${durationText}` : "Has ended their work day.",
  };
}

// True when this write is onHeartbeatCreated reopening the session: it sets
// autoResumedAt, which a user's own resume never does.
function isAutoResume(before, after) {
  const at = after && after.autoResumedAt;
  if (!at) return false;
  const previous = before && before.autoResumedAt;
  return !previous || previous.toMillis() !== at.toMillis();
}

function resumeMessage({ userName, autoResumed }) {
  return autoResumed
    ? { title: `${userName} session is auto resumed`, body: "Location is coming in again" }
    : { title: `${userName} resumed session`, body: "Session resumed" };
}

module.exports = {
  canAutoResume, onHeartbeatCreated, punchOutMessage, resumeMessage, isAutoResume,
};
