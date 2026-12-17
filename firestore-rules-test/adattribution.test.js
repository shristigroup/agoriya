// AdAttribution/{user}: the user writes their own Meta-ads identifiers, nobody reads
// them from the app, and the server-only sentAt / sentCode cannot be set or changed.
const { test, before, after, beforeEach } = require("node:test");
const fs = require("node:fs");
const path = require("node:path");
const { initializeTestEnvironment, assertSucceeds, assertFails } = require("@firebase/rules-unit-testing");
const { doc, setDoc, getDoc, updateDoc, deleteDoc } = require("firebase/firestore");

let env;
before(async () => {
  env = await initializeTestEnvironment({
    projectId: "demo-agoriya",
    firestore: { rules: fs.readFileSync(path.join(__dirname, "..", "firestore.rules"), "utf8") },
  });
});
after(async () => env && env.cleanup());

const as = (userId) => env.authenticatedContext("auth-" + userId, { userId }).firestore();
const attribution = (extra = {}) => ({
  anonId: "anon-1", platform: "android", advertiserTrackingEnabled: true,
  extinfo: ["a2", "com.agoriya.app"], ...extra,
});

beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), "Users/owner"), { uid: "u1", code: "ORG1", managers: [] });
    await setDoc(doc(ctx.firestore(), "Users/boss"), { uid: "u2", managers: [] });
  });
});

test("a user can create and refresh their own doc", async () => {
  const db = as("owner");
  await assertSucceeds(setDoc(doc(db, "AdAttribution/owner"), attribution()));
  await assertSucceeds(setDoc(doc(db, "AdAttribution/owner"), attribution({ advertiserTrackingEnabled: false, madid: "idfa" }), { merge: true }));
});

test("nobody reads it from the app, not even the owner or a manager", async () => {
  await env.withSecurityRulesDisabled((ctx) => setDoc(doc(ctx.firestore(), "AdAttribution/owner"), attribution()));
  await assertFails(getDoc(doc(as("owner"), "AdAttribution/owner")));
  await assertFails(getDoc(doc(as("boss"), "AdAttribution/owner")));
});

test("nobody writes someone else's doc, or deletes one", async () => {
  await assertFails(setDoc(doc(as("boss"), "AdAttribution/owner"), attribution()));
  await env.withSecurityRulesDisabled((ctx) => setDoc(doc(ctx.firestore(), "AdAttribution/owner"), attribution()));
  await assertFails(deleteDoc(doc(as("owner"), "AdAttribution/owner")));
});

test("the user cannot set or change the server's sent marker", async () => {
  const db = as("owner");
  await assertFails(setDoc(doc(db, "AdAttribution/owner"), attribution({ sentAt: new Date() })));
  await env.withSecurityRulesDisabled((ctx) =>
    setDoc(doc(ctx.firestore(), "AdAttribution/owner"), attribution({ sentAt: new Date(1000), sentCode: "ABC234" })));
  await assertSucceeds(updateDoc(doc(db, "AdAttribution/owner"), { anonId: "anon-2" })); // keeps sentAt as is
  await assertFails(updateDoc(doc(db, "AdAttribution/owner"), { sentAt: new Date(2000) }));
});

test("the user cannot set or change the server's registration marker", async () => {
  const db = as("owner");
  await assertFails(setDoc(doc(db, "AdAttribution/owner"), attribution({ registrationSentAt: new Date() })));
  await env.withSecurityRulesDisabled((ctx) =>
    setDoc(doc(ctx.firestore(), "AdAttribution/owner"), attribution({ registrationSentAt: new Date(1000) })));
  await assertSucceeds(updateDoc(doc(db, "AdAttribution/owner"), { anonId: "anon-2" }));
  await assertFails(updateDoc(doc(db, "AdAttribution/owner"), { registrationSentAt: new Date(2000) }));
});

test("only the expected fields, of the expected kinds", async () => {
  const db = as("owner");
  await assertFails(setDoc(doc(db, "AdAttribution/owner"), attribution({ phone: "+911234567890" })));
  await assertFails(setDoc(doc(db, "AdAttribution/owner"), attribution({ platform: "web" })));
  await assertFails(setDoc(doc(db, "AdAttribution/owner"), attribution({ anonId: "" })));
  await assertFails(setDoc(doc(db, "AdAttribution/owner"), attribution({ advertiserTrackingEnabled: "yes" })));
  await assertFails(setDoc(doc(db, "AdAttribution/owner"), attribution({ extinfo: new Array(40).fill("a") })));
});
