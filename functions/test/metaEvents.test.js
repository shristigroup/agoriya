const test = require("node:test");
const assert = require("node:assert");
const {
  crossedSecondMember, needsRegistrationReport, normalizeExtinfo, buildRequest, isRetryableStatus,
} = require("../metaEvents");

test("fires when the owner's org goes from alone to having a second member", () => {
  assert.strictEqual(crossedSecondMember({ userId: "o", currentUserCount: 1 }, { userId: "o", currentUserCount: 2 }), true);
  assert.strictEqual(crossedSecondMember({ userId: "o", currentUserCount: 1 }, { userId: "o", currentUserCount: 3 }), true);
});

test("does not fire for later joins, leaves, creation, deletion or unrelated writes", () => {
  const at = (n) => ({ userId: "o", currentUserCount: n });
  assert.strictEqual(crossedSecondMember(at(2), at(3)), false);
  assert.strictEqual(crossedSecondMember(at(2), at(1)), false);
  assert.strictEqual(crossedSecondMember(at(1), at(1)), false);
  assert.strictEqual(crossedSecondMember(null, at(1)), false);
  assert.strictEqual(crossedSecondMember(at(1), null), false);
  assert.strictEqual(crossedSecondMember(at(1), { currentUserCount: 2 }), false); // no owner
});

test("extinfo is always 16 strings with the platform version marker first", () => {
  const out = normalizeExtinfo(["x", "com.agoriya.app", 32, null], "ios");
  assert.strictEqual(out.length, 16);
  assert.strictEqual(out[0], "i2");
  assert.strictEqual(out[2], "32");
  assert.strictEqual(out[3], "");
  assert.strictEqual(normalizeExtinfo(undefined, "android")[0], "a2");
  assert.strictEqual(normalizeExtinfo(new Array(30).fill("a"), "android").length, 16);
});

test("the request credits the owner's install and is deduplicated per org", () => {
  const body = buildRequest({
    eventId: "org_joined_ABC234",
    attribution: { anonId: "anon-1", madid: "idfa-1", platform: "android", advertiserTrackingEnabled: true, extinfo: [] },
    nowMs: 1_700_000_123_456,
    token: "T",
    testEventCode: "",
  });
  const e = body.data[0];
  assert.strictEqual(e.event_name, "OrgMemberJoined");
  assert.strictEqual(e.event_id, "org_joined_ABC234");
  assert.strictEqual(e.event_time, 1_700_000_123);
  assert.strictEqual(e.action_source, "app");
  assert.deepStrictEqual(e.user_data, { anon_id: "anon-1", madid: "idfa-1" });
  assert.strictEqual(e.app_data.advertiser_tracking_enabled, 1);
  assert.strictEqual(e.app_data.extinfo[0], "a2");
  assert.strictEqual(body.test_event_code, undefined);
});

test("no advertising id and tracking refused: neither is sent as true, test code is passed on", () => {
  const body = buildRequest({
    eventId: "org_joined_ABC234", nowMs: 1000, token: "T", testEventCode: "TEST1",
    attribution: { anonId: "anon-1", platform: "ios", advertiserTrackingEnabled: false },
  });
  assert.deepStrictEqual(body.data[0].user_data, { anon_id: "anon-1" });
  assert.strictEqual(body.data[0].app_data.advertiser_tracking_enabled, 0);
  assert.strictEqual(body.test_event_code, "TEST1");
});

test("only rate limits and server errors are retried", () => {
  assert.strictEqual(isRetryableStatus(429), true);
  assert.strictEqual(isRetryableStatus(500), true);
  assert.strictEqual(isRetryableStatus(503), true);
  assert.strictEqual(isRetryableStatus(400), false);
  assert.strictEqual(isRetryableStatus(401), false);
  assert.strictEqual(isRetryableStatus(403), false);
});

test("a sign-up is reported once, and only when there is an install to credit", () => {
  assert.strictEqual(needsRegistrationReport({ anonId: "a" }), true);
  assert.strictEqual(needsRegistrationReport({ anonId: "a", registrationSentAt: {} }), false);
  assert.strictEqual(needsRegistrationReport({}), false);
  assert.strictEqual(needsRegistrationReport(null), false);
});
