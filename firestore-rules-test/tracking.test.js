// Who may touch a Tracking session: the user and their managers. The app build
// is not checked here (the app's own version check does that).
const { test, before, after, beforeEach } = require("node:test");
const fs = require("node:fs");
const path = require("node:path");
const { initializeTestEnvironment, assertSucceeds, assertFails } = require("@firebase/rules-unit-testing");
const { doc, setDoc, getDoc, updateDoc, deleteDoc, serverTimestamp } = require("firebase/firestore");

let env;
before(async () => {
  env = await initializeTestEnvironment({
    projectId: "demo-agoriya",
    firestore: { rules: fs.readFileSync(path.join(__dirname, "..", "firestore.rules"), "utf8") },
  });
});
after(async () => env && env.cleanup());

beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    // `fresh` is a user record just created: it has not reported any app build yet.
    await setDoc(doc(db, "Users/fresh"), { uid: "u1", managers: ["boss"] });
    await setDoc(doc(db, "Users/other"), { uid: "u2", managers: [] });
    await setDoc(doc(db, "Users/boss"), { uid: "u9", managers: [] });
    await setDoc(doc(db, "Users/fresh/Tracking/open"), { isPunchedIn: true, distance: 0 });
    await setDoc(doc(db, "Users/fresh/Tracking/closed"), { isPunchedIn: false, distance: 0 });
  });
});

const as = (userId) => env.authenticatedContext("auth-" + userId, { userId }).firestore();
const session = () => ({ isPunchedIn: true, distance: 0, startTime: serverTimestamp() });

test("a user whose record has no app build yet can start a session", async () => {
  await assertSucceeds(setDoc(doc(as("fresh"), "Users/fresh/Tracking/new1"), session()));
});

test("nobody else can start a session for them", async () => {
  await assertFails(setDoc(doc(as("other"), "Users/fresh/Tracking/new1"), session()));
});

test("a user can update and close their open session", async () => {
  const ref = doc(as("fresh"), "Users/fresh/Tracking/open");
  await assertSucceeds(updateDoc(ref, { locationHeartbeatTimestamp: serverTimestamp() }));
  await assertSucceeds(updateDoc(ref, { distance: 3.2, locations: [] }));
  await assertSucceeds(updateDoc(ref, { isPunchedIn: false, stopTime: serverTimestamp() }));
});

test("a user can reopen a closed session (resume)", async () => {
  await assertSucceeds(updateDoc(doc(as("fresh"), "Users/fresh/Tracking/closed"), { isPunchedIn: true }));
});

test("a manager can read a team member's session; others cannot", async () => {
  await assertSucceeds(getDoc(doc(as("boss"), "Users/fresh/Tracking/closed")));
  await assertFails(getDoc(doc(as("other"), "Users/fresh/Tracking/closed")));
});

test("the owner can delete their own session", async () => {
  await assertSucceeds(deleteDoc(doc(as("fresh"), "Users/fresh/Tracking/closed")));
});
