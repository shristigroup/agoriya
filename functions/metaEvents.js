// Reports "a member joined the owner's org" to Meta (tests: test/metaEvents.test.js).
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
const GIVE_UP_AFTER_MS = 24 * 3600 * 1000;

// The owner has just got their first other member: the count went from below 2
// (the owner alone) to 2 or more. Pure.
function crossedSecondMember(before, after) {
  if (!after || !after.userId) return false;
  const was = before && typeof before.currentUserCount === "number" ? before.currentUserCount : 0;
  const now = typeof after.currentUserCount === "number" ? after.currentUserCount : 0;
  return was < 2 && now >= 2;
}

// Apple counts sharing an id for ad measurement as tracking, so nothing is sent
// for an iPhone owner who has not allowed it. Android has no such prompt. Pure.
function mayReport(attribution) {
  return attribution.platform !== "ios" || attribution.advertiserTrackingEnabled === true;
}

// Meta wants all 16 extinfo positions, "" where unknown. Pure.
function normalizeExtinfo(extinfo, platform) {
  const out = Array.isArray(extinfo) ? extinfo.slice(0, 16).map((v) => (v == null ? "" : String(v))) : [];
  while (out.length < 16) out.push("");
  out[0] = platform === "ios" ? "i2" : "a2";
  return out;
}

// The Conversions API request body for one event. Pure.
function buildRequest({ code, memberCount, attribution, nowMs, token, testEventCode }) {
  const userData = { anon_id: attribution.anonId };
  if (attribution.madid) userData.madid = attribution.madid;
  const body = {
    access_token: token,
    data: [{
      event_name: EVENT_NAME,
      event_time: Math.floor(nowMs / 1000),
      event_id: `org_joined_${code}`, // one event per org; Meta drops a repeat
      action_source: "app",
      user_data: userData,
      app_data: {
        advertiser_tracking_enabled: attribution.advertiserTrackingEnabled ? 1 : 0,
        application_tracking_enabled: 1,
        extinfo: normalizeExtinfo(attribution.extinfo, attribution.platform),
      },
      custom_data: { members: memberCount },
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

function orgMemberJoinedPostToMeta({ db = admin.firestore(), now = Date.now, fetchImpl = fetch } = {}) {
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
      if (!mayReport(attribution)) return; // iPhone owner who declined tracking

      const body = buildRequest({
        code,
        memberCount: after.currentUserCount,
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

module.exports = {
  orgMemberJoinedPostToMeta,
  crossedSecondMember,
  mayReport,
  normalizeExtinfo,
  buildRequest,
  isRetryableStatus,
  EVENT_NAME,
};
