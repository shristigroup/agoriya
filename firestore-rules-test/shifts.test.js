// Shifts (owner writes, org members read), the AI assistant's read-only config,
// and its per-day credit counter (+1 at a time, capped by Config/assistant).
const { test, before, after, beforeEach } = require("node:test");
const assert = require("node:assert");
const fs = require("node:fs");
const path = require("node:path");
const { initializeTestEnvironment, assertSucceeds, assertFails } = require("@firebase/rules-unit-testing");
const { doc, setDoc, getDoc, updateDoc, deleteDoc, writeBatch, arrayRemove, arrayUnion } = require("firebase/firestore");

let env;
before(async () => {
  env = await initializeTestEnvironment({
    projectId: "demo-agoriya",
    firestore: { rules: fs.readFileSync(path.join(__dirname, "..", "firestore.rules"), "utf8") },
  });
});
after(async () => env && env.cleanup());

const as = (userId) => env.authenticatedContext("auth-" + userId, { userId }).firestore();
const utcDay = () => new Date().toISOString().slice(0, 10);
const shift = (extra = {}) => ({ name: "Morning", timezone: "Asia/Kolkata", startMinute: 540, endMinute: 1080, userIds: ["member"], ...extra });

beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, "Codes/ORG1"), { userId: "owner", totalUserCount: 10 });
    await setDoc(doc(db, "Users/owner"), { uid: "u1", code: "ORG1", managers: [] });
    await setDoc(doc(db, "Users/member"), { uid: "u2", code: "ORG1", managers: ["owner"] });
    await setDoc(doc(db, "Users/stranger"), { uid: "u3", code: "OTHER", managers: [] });
    await setDoc(doc(db, "Config/assistant"), { dailyCredits: 3 });
    await setDoc(doc(db, "Codes/ORG1/Shifts/s1"), shift());
  });
});

// ─── Shifts ──────────────────────────────────────────────────────────────────

test("the code's owner can create, edit and delete a shift", async () => {
  const db = as("owner");
  await assertSucceeds(setDoc(doc(db, "Codes/ORG1/Shifts/s2"), shift({ name: "Evening" })));
  await assertSucceeds(updateDoc(doc(db, "Codes/ORG1/Shifts/s2"), { endMinute: 1200 }));
  await assertSucceeds(deleteDoc(doc(db, "Codes/ORG1/Shifts/s2")));
});

test("an org member can read shifts but not change them", async () => {
  const db = as("member");
  await assertSucceeds(getDoc(doc(db, "Codes/ORG1/Shifts/s1")));
  await assertFails(updateDoc(doc(db, "Codes/ORG1/Shifts/s1"), { userIds: [] }));
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/s2"), shift()));
  await assertFails(deleteDoc(doc(db, "Codes/ORG1/Shifts/s1")));
});

test("someone from another org cannot read or write shifts", async () => {
  const db = as("stranger");
  await assertFails(getDoc(doc(db, "Codes/ORG1/Shifts/s1")));
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/s2"), shift()));
});

test("a signed-out caller cannot read shifts", async () => {
  await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(), "Codes/ORG1/Shifts/s1")));
});

test("a shift must have sensible fields", async () => {
  const db = as("owner");
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/bad1"), shift({ startMinute: 1440 })));
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/bad2"), shift({ endMinute: -1 })));
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/bad3"), shift({ radiusM: 5 })));
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/bad4"), shift({ evil: true })));
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/bad5"), shift({ timezone: 5 })));
  // a location-only shift (no times) is fine
  await assertSucceeds(setDoc(doc(db, "Codes/ORG1/Shifts/ok"), {
    name: "Office", inLocation: { lat: 21.2, lng: 81.6, name: "HQ" }, radiusM: 100, userIds: [] }));
});

test("the Code doc itself stays read-only for the app", async () => {
  await assertSucceeds(getDoc(doc(as("stranger"), "Codes/ORG1")));
  await assertFails(updateDoc(doc(as("owner"), "Codes/ORG1"), { totalUserCount: 999 }));
});

// ─── Config/assistant ────────────────────────────────────────────────────────

test("a signed-in user can read Config/assistant but nobody can write it", async () => {
  await assertSucceeds(getDoc(doc(as("owner"), "Config/assistant")));
  await assertFails(updateDoc(doc(as("owner"), "Config/assistant"), { dailyCredits: 9999 }));
  await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(), "Config/assistant")));
});

test("the assistant's resource texts are readable when signed in and never writable", async () => {
  await env.withSecurityRulesDisabled(async (ctx) => setDoc(doc(ctx.firestore(), "Config/assistant/resources/shift"), { explanation: "x" }));
  await assertSucceeds(getDoc(doc(as("member"), "Config/assistant/resources/shift")));
  await assertFails(updateDoc(doc(as("owner"), "Config/assistant/resources/shift"), { explanation: "hacked" }));
  await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(), "Config/assistant/resources/shift")));
});

test("Config/app is still server-only", async () => {
  await env.withSecurityRulesDisabled(async (ctx) => setDoc(doc(ctx.firestore(), "Config/app"), { android: { minBuild: 1 } }));
  await assertFails(getDoc(doc(as("owner"), "Config/app")));
});

// ─── Assistant credits ───────────────────────────────────────────────────────

const usage = (userId, date = utcDay()) => doc(as(userId), `AssistantLog/${userId}/Dates/${date}`);

test("credits start at 0 or 1 and go up by one", async () => {
  await assertSucceeds(setDoc(usage("owner"), { credits: 1, entries: [] }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 2 }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 3 }));
});

test("credits cannot jump by more than one, start above one, or go down", async () => {
  await assertFails(setDoc(usage("owner"), { credits: 2, entries: [] }));
  await assertSucceeds(setDoc(usage("owner"), { credits: 1, entries: [] }));
  await assertFails(updateDoc(usage("owner"), { credits: 3 }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 2 }));
  await assertFails(updateDoc(usage("owner"), { credits: 1 }));
});

test("credits stop at the limit in Config/assistant, and a changed limit applies at once", async () => {
  await assertSucceeds(setDoc(usage("owner"), { credits: 1, entries: [] }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 2 }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 3 }));
  await assertFails(updateDoc(usage("owner"), { credits: 4 }));
  await env.withSecurityRulesDisabled(async (ctx) => updateDoc(doc(ctx.firestore(), "Config/assistant"), { dailyCredits: 5 }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 4 }));
});

test("only today's usage doc can be written", async () => {
  await assertFails(setDoc(usage("owner", "2020-01-01"), { credits: 1, entries: [] }));
  await assertFails(setDoc(usage("owner", "2099-12-31"), { credits: 1, entries: [] }));
});

test("one user cannot touch another user's credits, and nobody can delete them", async () => {
  await assertSucceeds(setDoc(usage("owner"), { credits: 1, entries: [] }));
  await assertFails(setDoc(doc(as("member"), `AssistantLog/owner/Dates/${utcDay()}`), { credits: 0, entries: [] }));
  await assertFails(getDoc(doc(as("member"), `AssistantLog/owner/Dates/${utcDay()}`)));
  await assertSucceeds(getDoc(usage("owner")));
  await assertFails(deleteDoc(usage("owner")));
});

test("log entries can only be added, one at a time", async () => {
  await assertSucceeds(setDoc(usage("owner"), { credits: 0, entries: [] }));
  await assertSucceeds(updateDoc(usage("owner"), { entries: [{ kind: "declined", text: "rank my team" }] }));
  await assertFails(updateDoc(usage("owner"), { entries: [] }));
  await assertFails(updateDoc(usage("owner"), { entries: [{ a: 1 }, { b: 2 }, { c: 3 }] }));
  await assertFails(updateDoc(usage("owner"), { extra: 1 }));
});

// ─── Moving people between shifts (what ShiftRepository.assignUsers writes) ───

const moveBatch = (db, from, to, users) => {
  const batch = writeBatch(db);
  batch.update(doc(db, `Codes/ORG1/Shifts/${from}`), { userIds: arrayRemove(...users) });
  batch.update(doc(db, `Codes/ORG1/Shifts/${to}`), { userIds: arrayUnion(...users) });
  return batch.commit();
};

test("the owner can move a person from one shift to another in one batch", async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), "Codes/ORG1/Shifts/s2"), shift({ name: "Evening", userIds: ["other"] }));
  });
  const db = as("owner");
  await assertSucceeds(moveBatch(db, "s1", "s2", ["member"]));
  const s1 = (await getDoc(doc(db, "Codes/ORG1/Shifts/s1"))).data();
  const s2 = (await getDoc(doc(db, "Codes/ORG1/Shifts/s2"))).data();
  assert.deepStrictEqual(s1.userIds, []);                       // no longer on the old shift
  assert.deepStrictEqual(s2.userIds.sort(), ["member", "other"]); // on the new one, others untouched
});

test("a member cannot move people between shifts, and a failed batch changes nothing", async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), "Codes/ORG1/Shifts/s2"), shift({ name: "Evening", userIds: [] }));
  });
  await assertFails(moveBatch(as("member"), "s1", "s2", ["member"]));
  const s1 = (await getDoc(doc(as("owner"), "Codes/ORG1/Shifts/s1"))).data();
  assert.deepStrictEqual(s1.userIds, ["member"]);
});

// ─── Chat storage (what is saved of the assistant chats) ─────────────────────

const message = (kind = "user") => ({ at: new Date(), kind, data: { text: "hi" }, expireAt: new Date(Date.now() + 90 * 864e5) });
const msgDoc = (userId, id = "m1") => doc(as(userId), `AssistantLog/${userId}/Dates/${utcDay()}/Messages/${id}`);

test("chats are saved only while chat_storage is verbose (the default), and never readable from the app", async () => {
  await assertSucceeds(setDoc(msgDoc("owner"), message()));          // no field: verbose
  await assertFails(getDoc(msgDoc("owner")));
  await assertFails(deleteDoc(msgDoc("owner")));
  for (const level of ["error", "none"]) {
    await env.withSecurityRulesDisabled(async (ctx) => updateDoc(doc(ctx.firestore(), "Users/owner"), { chat_storage: level }));
    await assertFails(setDoc(msgDoc("owner", "m2"), message()));
  }
  await assertFails(setDoc(doc(as("member"), `AssistantLog/owner/Dates/${utcDay()}/Messages/m3`), message())); // someone else's log
});

test("only the user changes their chat_storage, to a known value; a manager cannot", async () => {
  await assertSucceeds(updateDoc(doc(as("member"), "Users/member"), { chat_storage: "none" }));
  await assertFails(updateDoc(doc(as("member"), "Users/member"), { chat_storage: "everything" }));
  await assertFails(updateDoc(doc(as("owner"), "Users/member"), { chat_storage: "verbose" })); // owner is in member's chain
  await assertSucceeds(updateDoc(doc(as("owner"), "Users/member"), { firstName: "Mem" }));      // other edits still work
});

test("with chat_storage none, declined and failed requests are not logged either, but credits still count", async () => {
  await env.withSecurityRulesDisabled(async (ctx) => updateDoc(doc(ctx.firestore(), "Users/owner"), { chat_storage: "none" }));
  await assertFails(setDoc(usage("owner"), { credits: 0, entries: [{ kind: "declined" }] }));
  await assertSucceeds(setDoc(usage("owner"), { credits: 1, entries: [] }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 2 }));
});
