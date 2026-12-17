// Reports "an owner signed up" and "a member joined the owner's org" to Meta
// (tests: test/metaEvents.test.js). The app logs neither: it only saves
// AdAttribution/{ownerId} when a new owner signs up, and both are sent from here.
//
// Meta ads are for owners: the person who clicked the ad installs the app and
// creates an org. The conversion is that someone else joins with their org code.
// The join happens on the joiner's phone, so it is sent from here, credited to
// the OWNER's install using what the owner's phone saved in AdAttribution/{ownerId}
// (the SDK's anonymous id, tracking consent, device info). Owners without that
// doc (created before the ads) are skipped.

const { onDocumentWritten } = require("firebase-functions/v2/firestore");
const { defineSecret } = require("firebase-functions/params");
const admin = require("firebase-admin");

const capiToken = defineSecret("META_CAPI_TOKEN");

const API_VERSION = "v25.0";
const DATASET_ID = process.env.META_DATASET_ID || "2096869330970409";
const TEST_EVENT_CODE = process.env.META_TEST_EVENT_CODE || ""; // set only while testing
const EVENT_NAME = "OrgMemberJoined";
const REGISTRATION_EVENT = "CompleteRegistration"; // Meta's standard event
const GIVE_UP_AFTER_MS = 24 * 3600 * 1000;

// The owner has just got their first other member: the count went from below 2
// (the owner alone) to 2 or more. Pure.
function crossedSecondMember(before, after) {
  if (!after || !after.userId) return false;
  const was = before && typeof before.currentUserCount === "number" ? before.currentUserCount : 0;
  const now = typeof after.currentUserCount === "number" ? after.currentUserCount : 0;
  return was < 2 && now >= 2;
}

// Meta wants all 16 extinfo positions, "" where unknown. Pure.
function normalizeExtinfo(extinfo, platform) {
  const out = Array.isArray(extinfo) ? extinfo.slice(0, 16).map((v) => (v == null ? "" : String(v))) : [];
  while (out.length < 16) out.push("");
  out[0] = platform === "ios" ? "i2" : "a2";
  return out;
}

// The Conversions API request body for one event. Pure.
function buildRequest({
  eventName = EVENT_NAME, eventId, customData, attribution, nowMs, token, testEventCode,
}) {
  const userData = { anon_id: attribution.anonId };
  if (attribution.madid) userData.madid = attribution.madid;
  const body = {
    access_token: token,
    data: [{
      event_name: eventName,
      event_time: Math.floor(nowMs / 1000),
      event_id: eventId, // Meta drops a repeat of the same id
      action_source: "app",
      user_data: userData,
      app_data: {
        advertiser_tracking_enabled: attribution.advertiserTrackingEnabled ? 1 : 0,
        application_tracking_enabled: 1,
        extinfo: normalizeExtinfo(attribution.extinfo, attribution.platform),
      },
      custom_data: customData,
    }],
  };
  if (testEventCode) body.test_event_code = testEventCode;
  return body;
}

// Whether a failed request is worth retrying: network errors, rate limits and
// Meta-side errors yes; a rejected request (bad token, bad data) never will work. Pure.
function isRetryableStatus(status) {
  return status === 429 || status >= 500;
}

async function postToMeta(body, fetchImpl = fetch) {
  const res = await fetchImpl(`https://graph.facebook.com/${API_VERSION}/${DATASET_ID}/events`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const text = await res.text();
  return { ok: res.ok, status: res.status, text };
}

function onOrgCodeWritten({ db = admin.firestore(), now = Date.now, fetchImpl = fetch } = {}) {
  return onDocumentWritten(
    { document: "Codes/{code}", region: "asia-south1", secrets: [capiToken], retry: true },
    async (event) => {
      const before = event.data.before.exists ? event.data.before.data() : null;
      const after = event.data.after.exists ? event.data.after.data() : null;
      if (!crossedSecondMember(before, after)) return;

      const { code } = event.params;
      if (now() - Date.parse(event.time) > GIVE_UP_AFTER_MS) {
        console.error(`[metaEvents] ${code}: giving up, event is older than a day`);
        return;
      }

      const ref = db.collection("AdAttribution").doc(after.userId);
      const snap = await ref.get();
      if (!snap.exists) return; // an owner from before the ads
      const attribution = snap.data();
      if (attribution.sentAt) return; // already reported
      if (!attribution.anonId) return; // the SDK never gave an id: nothing to credit

      const body = buildRequest({
        eventId: `org_joined_${code}`,
        customData: { members: after.currentUserCount },
        attribution,
        nowMs: now(),
        token: capiToken.value(),
        testEventCode: TEST_EVENT_CODE,
      });

      let result;
      try {
        result = await postToMeta(body, fetchImpl);
      } catch (err) {
        console.error(`[metaEvents] ${code}: request failed, will retry:`, err.message);
        throw err;
      }
      if (!result.ok) {
        // Never log the body: it holds the access token.
        console.error(`[metaEvents] ${code}: Meta answered ${result.status}: ${result.text.slice(0, 300)}`);
        if (isRetryableStatus(result.status)) throw new Error(`Meta ${result.status}`);
        return;
      }
      await ref.update({ sentAt: admin.firestore.FieldValue.serverTimestamp(), sentCode: code });
      console.log(`[metaEvents] ${code}: reported ${EVENT_NAME} for owner ${after.userId}`);
    }
  );
}

// A new owner's phone has saved its ids: that is the sign-up. Pure.
function needsRegistrationReport(after) {
  return Boolean(after && after.anonId && !after.registrationSentAt);
}

function onAdAttributionWritten({ now = Date.now, fetchImpl = fetch } = {}) {
  return onDocumentWritten(
    { document: "AdAttribution/{userId}", region: "asia-south1", secrets: [capiToken], retry: true },
    async (event) => {
      const after = event.data.after.exists ? event.data.after.data() : null;
      if (!needsRegistrationReport(after)) return;

      const { userId } = event.params;
      const eventMs = Date.parse(event.time);
      if (now() - eventMs > GIVE_UP_AFTER_MS) {
        console.error(`[metaEvents] ${userId}: giving up on ${REGISTRATION_EVENT}, event is older than a day`);
        return;
      }

      // The event that woke us may be stale: an earlier one may have sent already.
      const ref = event.data.after.ref;
      const current = await ref.get();
      if (!current.exists || !needsRegistrationReport(current.data())) return;
      const attribution = current.data();

      const body = buildRequest({
        eventName: REGISTRATION_EVENT,
        eventId: `owner_registered_${attribution.anonId}`,
        customData: { registration_method: "phone" },
        attribution,
        nowMs: eventMs,
        token: capiToken.value(),
        testEventCode: TEST_EVENT_CODE,
      });
      const result = await postToMeta(body, fetchImpl);
      if (!result.ok) {
        console.error(`[metaEvents] ${userId}: Meta answered ${result.status}: ${result.text.slice(0, 300)}`);
        if (isRetryableStatus(result.status)) throw new Error(`Meta ${result.status}`);
        return;
      }
      await ref.update({ registrationSentAt: admin.firestore.FieldValue.serverTimestamp() });
      console.log(`[metaEvents] reported ${REGISTRATION_EVENT} for owner ${userId}`);
    }
  );
}

module.exports = {
  onOrgCodeWritten,
  onAdAttributionWritten,
  needsRegistrationReport,
  crossedSecondMember,
  normalizeExtinfo,
  buildRequest,
  isRetryableStatus,
  EVENT_NAME,
};
