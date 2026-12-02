// Whether a heartbeat that shows up for a closed session should reopen it
// (tests: test/autoResume.test.js). Pure, so it can be unit-tested.
//
// The watchdog closes a session when the phone goes quiet; a phone that was
// only out of signal starts sending again, and its session is reopened. Only
// the watchdog's own closes are reopened, and only the user's latest session,
// on the day it was closed (so a phone that wakes up the next morning does not
// reopen last night's session).

const IST_OFFSET_MS = 330 * 60 * 1000;

function istDay(ms) {
  return new Date(ms + IST_OFFSET_MS).toISOString().slice(0, 10);
}

function canAutoResume({ tracking, trackingId, entryTrackingId, newerSessionExists, now }) {
  if (!tracking || trackingId !== entryTrackingId) return false;
  if (tracking.isPunchedIn === true || !tracking.stopTime) return false;
  if (!tracking.autoClosedReason) return false;
  if (newerSessionExists) return false;
  return istDay(tracking.stopTime.toMillis()) === istDay(now);
}

module.exports = { canAutoResume };
