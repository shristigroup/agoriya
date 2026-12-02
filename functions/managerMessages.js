// What a manager is told when a team member's session closes or reopens
// (tests: test/managerMessages.test.js). An automatic close or reopen says so.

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

module.exports = { punchOutMessage, resumeMessage, isAutoResume };
