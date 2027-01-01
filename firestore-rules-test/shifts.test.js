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

test("a shift can carry the days it does not run, as text of up to 200 characters", async () => {
  const db = as("owner");
  await assertSucceeds(setDoc(doc(db, "Codes/ORG1/Shifts/s2"), shift({ excludeDays: "Sundays, and 2nd and 4th Saturdays" })));
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/s3"), shift({ excludeDays: "x".repeat(201) })));
  await assertFails(setDoc(doc(db, "Codes/ORG1/Shifts/s3"), shift({ excludeDays: ["Sunday"] })));
});

test("only the owner can ask for reminders to be scheduled again (retryAt)", async () => {
  const stamp = { retryAt: new Date() };
  await assertSucceeds(updateDoc(doc(as("owner"), "Codes/ORG1/Shifts/s1"), stamp));
  await assertFails(updateDoc(doc(as("member"), "Codes/ORG1/Shifts/s1"), stamp));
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

// ─── Config/assistant ────────────────────────────────────────────────────────

test("a signed-in user can read Config/assistant but nobody can write it", async () => {
  await assertSucceeds(getDoc(doc(as("owner"), "Config/assistant")));
  await assertFails(updateDoc(doc(as("owner"), "Config/assistant"), { dailyCredits: 9999 }));
  await assertFails(getDoc(doc(env.unauthenticatedContext().firestore(), "Config/assistant")));
});

// ─── Assistant credits ───────────────────────────────────────────────────────

const usage = (userId, date = utcDay()) => doc(as(userId), `AssistantLogs/${userId}/Dates/${date}`);

test("credits cannot jump by more than one, start above one, or go down", async () => {
  await assertFails(setDoc(usage("owner"), { credits: 2 }));
  await assertSucceeds(setDoc(usage("owner"), { credits: 1 }));
  await assertFails(updateDoc(usage("owner"), { credits: 3 }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 2 }));
  await assertFails(updateDoc(usage("owner"), { credits: 1 }));
});

test("credits stop at 100 a day", async () => {
  await env.withSecurityRulesDisabled(async (ctx) =>
    setDoc(doc(ctx.firestore(), `AssistantLogs/owner/Dates/${utcDay()}`), { credits: 99 }));
  await assertSucceeds(updateDoc(usage("owner"), { credits: 100 }));
  await assertFails(updateDoc(usage("owner"), { credits: 101 }));
});

test("only today's usage doc can be written", async () => {
  await assertFails(setDoc(usage("owner", "2020-01-01"), { credits: 1 }));
  await assertFails(setDoc(usage("owner", "2099-12-31"), { credits: 1 }));
});

test("one user cannot touch another user's credits, and nobody can delete them", async () => {
  await assertSucceeds(setDoc(usage("owner"), { credits: 1 }));
  await assertFails(setDoc(doc(as("member"), `AssistantLogs/owner/Dates/${utcDay()}`), { credits: 0 }));
  await assertFails(getDoc(doc(as("member"), `AssistantLogs/owner/Dates/${utcDay()}`)));
  await assertSucceeds(getDoc(usage("owner")));
  await assertFails(deleteDoc(usage("owner")));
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

// ─── Chat storage and the day's messages ─────────────────────────────────────

const msg = (kind = "user", days = 90) => ({ at: new Date(), kind, data: { text: "hi" }, expireAt: new Date(Date.now() + days * 864e5 - 6e4) });
const msgDoc = (userId, id = "m1", who = userId) => doc(as(who), `AssistantLogs/${userId}/Dates/${utcDay()}/Messages/${id}`);
const setLevel = (level) => env.withSecurityRulesDisabled(async (ctx) =>
  setDoc(doc(ctx.firestore(), "AssistantLogs/owner"), { chat_storage: level }));

test("only the user reads or changes their chat_storage, to a known value", async () => {
  await assertSucceeds(setDoc(doc(as("owner"), "AssistantLogs/owner"), { chat_storage: "none" }));
  await assertSucceeds(getDoc(doc(as("owner"), "AssistantLogs/owner")));
  await assertFails(setDoc(doc(as("owner"), "AssistantLogs/owner"), { chat_storage: "everything" }));
  await assertFails(setDoc(doc(as("owner"), "AssistantLogs/owner"), { chat_storage: "none", extra: 1 }));
  await assertFails(setDoc(doc(as("member"), "AssistantLogs/owner"), { chat_storage: "verbose" }));
  await assertFails(getDoc(doc(as("member"), "AssistantLogs/owner")));
});

test("verbose (the default) keeps messages 90 days; the owner reads them, nobody changes or deletes", async () => {
  await assertSucceeds(setDoc(msgDoc("owner"), msg()));
  await assertFails(setDoc(msgDoc("owner", "m2"), msg("user", 200)));      // too long
  await assertSucceeds(getDoc(msgDoc("owner")));
  await assertFails(getDoc(msgDoc("owner", "m1", "member")));              // someone else's chat
  await assertFails(setDoc(msgDoc("owner", "m3", "member"), msg()));
  await assertFails(updateDoc(msgDoc("owner"), { kind: "assistant" }));
  await assertFails(deleteDoc(msgDoc("owner")));
});

test("error keeps only failures 90 days; none keeps everything one day at most", async () => {
  await setLevel("error");
  await assertSucceeds(setDoc(msgDoc("owner", "a"), msg("error")));
  await assertSucceeds(setDoc(msgDoc("owner", "b"), msg("user", 1)));
  await assertFails(setDoc(msgDoc("owner", "c"), msg("user")));
  await setLevel("none");
  await assertSucceeds(setDoc(msgDoc("owner", "d"), msg("user", 1)));
  await assertFails(setDoc(msgDoc("owner", "e"), msg("error")));
});
