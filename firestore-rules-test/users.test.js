// A user's id is first-last-phone and is also the key of their heartbeat in the
// Realtime Database, which cannot hold . # $ [ ] / — so names may not either.
const { test, before, after, beforeEach } = require("node:test");
const fs = require("node:fs");
const path = require("node:path");
const { initializeTestEnvironment, assertSucceeds, assertFails } = require("@firebase/rules-unit-testing");
const { doc, setDoc, updateDoc } = require("firebase/firestore");

let env;
before(async () => {
  env = await initializeTestEnvironment({
    projectId: "demo-agoriya-users",
    firestore: { rules: fs.readFileSync(path.join(__dirname, "..", "firestore.rules"), "utf8") },
  });
});
after(async () => env && env.cleanup());
beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), "Users/asha-patil-+911234567890"),
      { uid: "u1", firstName: "Asha", lastName: "Patil", managers: [] });
  });
});

const ID = "asha-patil-+911234567890";
const asUser = () => env.authenticatedContext("u1", { userId: ID }).firestore();
const profile = (firstName, lastName) => ({ uid: "u1", firstName, lastName });

test("a name without those characters is accepted", async () => {
  await assertSucceeds(setDoc(doc(env.authenticatedContext("u2").firestore(), "Users/new-user-+911111111111"),
    { ...profile("Mary Ann", "O'Neil-Smith"), uid: "u2" }));
  await assertSucceeds(updateDoc(doc(asUser(), `Users/${ID}`), { firstName: "Asha Rani" }));
});

test("a new user cannot sign up with one of . # $ [ ] / in a name", async () => {
  const db = env.authenticatedContext("u2").firestore();
  for (const bad of ["Dr.", "a#b", "a$b", "a[b", "a]b", "a/b", "line\n."]) {
    await assertFails(setDoc(doc(db, "Users/x-y-+911111111111"), { ...profile(bad, "Patil"), uid: "u2" }));
    await assertFails(setDoc(doc(db, "Users/x-y-+911111111111"), { ...profile("Asha", bad), uid: "u2" }));
  }
});

test("an existing user cannot change a name to one with those characters", async () => {
  await assertFails(updateDoc(doc(asUser(), `Users/${ID}`), { firstName: "Dr. Asha" }));
  await assertFails(updateDoc(doc(asUser(), `Users/${ID}`), { lastName: "Patil[2]" }));
});

test("other updates to the user document are unaffected", async () => {
  await assertSucceeds(updateDoc(doc(asUser(), `Users/${ID}`), { fcmToken: "t", appBuild: 21 }));
});
