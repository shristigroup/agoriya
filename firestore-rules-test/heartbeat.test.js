// Who may write a heartbeat to the Realtime Database: only the user it is for,
// only as { ts: <server time>, trackingId }. Nobody reads it from a client.
const { test, before, after, beforeEach } = require("node:test");
const fs = require("node:fs");
const path = require("node:path");
const { initializeTestEnvironment, assertSucceeds, assertFails } = require("@firebase/rules-unit-testing");
const { ref, set, get, remove, serverTimestamp } = require("firebase/database");

let env;
before(async () => {
  env = await initializeTestEnvironment({
    projectId: "demo-agoriya",
    database: { rules: fs.readFileSync(path.join(__dirname, "..", "database.rules.json"), "utf8") },
  });
});
after(async () => env && env.cleanup());
beforeEach(async () => env.clearDatabase());

const as = (userId) => env.authenticatedContext("auth-" + userId, { userId }).database();
const beat = (userId) => ({ ts: serverTimestamp(), trackingId: "2026-11-30_10:00:00", userId });

test("a user writes and removes their own heartbeat", async () => {
  await assertSucceeds(set(ref(as("asha-patil-+911234567890"), "heartbeat/asha-patil-+911234567890"), beat("asha-patil-+911234567890")));
  await assertSucceeds(remove(ref(as("asha-patil-+911234567890"), "heartbeat/asha-patil-+911234567890")));
});

test("a user whose id holds a forbidden character writes under the replaced key", async () => {
  const id = "dr.-rao-+919999999999";
  await assertSucceeds(set(ref(as(id), "heartbeat/dr_-rao-+919999999999"), beat(id)));
});

test("nobody writes another user's heartbeat", async () => {
  await assertFails(set(ref(as("asha-patil-+911234567890"), "heartbeat/ravi-kumar-+919876543210"), beat("ravi-kumar-+919876543210")));
});

test("signed-out callers can neither write nor read", async () => {
  const anon = env.unauthenticatedContext().database();
  await assertFails(set(ref(anon, "heartbeat/asha-patil-+911234567890"), beat("asha-patil-+911234567890")));
  await assertFails(get(ref(anon, "heartbeat")));
});

test("signed-in users cannot read heartbeats", async () => {
  await assertFails(get(ref(as("asha-patil-+911234567890"), "heartbeat/asha-patil-+911234567890")));
});

test("the value must be a server timestamp and a short trackingId, nothing else", async () => {
  const id = "asha-patil-+911234567890";
  const db = as(id);
  await assertFails(set(ref(db, `heartbeat/${id}`), { ts: 12345, trackingId: "t", userId: id }));
  await assertFails(set(ref(db, `heartbeat/${id}`), { ts: serverTimestamp(), userId: id }));
  await assertFails(set(ref(db, `heartbeat/${id}`), { ...beat(id), userId: "ravi-kumar-+919876543210" }));
  await assertFails(set(ref(db, `heartbeat/${id}`), { ts: serverTimestamp(), trackingId: "x".repeat(65), userId: id }));
  await assertFails(set(ref(db, `heartbeat/${id}`), { ...beat(id), extra: 1 }));
});
