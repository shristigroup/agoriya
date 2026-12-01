#!/usr/bin/env node
/**
 * One-time report: users who are the only person in their org, i.e. people who
 * probably created their own org instead of joining their team's.
 *
 *   node scripts/single_person_orgs.js
 *
 * A user is left out if
 *   - their name is in EXCLUDE below (known test/personal accounts, or people
 *     already checked by hand), or
 *   - another user with the same name (or the same first name and last initial)
 *     is in an org with more than one user: probably the same person on a
 *     different phone number.
 *
 * Read only. Auth: Application Default Credentials, project agoriya-app.
 */
const path = require("path");
const admin = require(path.join(__dirname, "..", "functions", "node_modules", "firebase-admin"));

const EXCLUDE = [
  "Satyanarayana Peetani",
  "Ashish Sharma",
  "Test User",
  "Ramya Maddani",
  "Naane V",
  "Sanjeev Singh",
  "Omkar Adsul",
  "Shaunak Lahiri",
];

const norm = (s) => (s || "").trim().toLowerCase().replace(/\s+/g, " ");
const fullName = (u) => norm(`${u.firstName || ""} ${u.lastName || ""}`);
const firstAndInitial = (u) => `${norm(u.firstName)}|${norm(u.lastName)[0] || ""}`;

admin.initializeApp({ projectId: "agoriya-app" });

(async () => {
  const docs = (await admin.firestore().collection("Users").get()).docs;
  const orgSize = {};
  docs.forEach((d) => {
    const c = d.data().code;
    if (c) orgSize[c] = (orgSize[c] || 0) + 1;
  });

  const excluded = new Set(EXCLUDE.map(norm));
  const inLargerOrg = docs.filter((d) => orgSize[d.data().code] > 1).map((d) => d.data());
  const largerNames = new Set(inLargerOrg.map(fullName));
  const largerInitials = new Set(inLargerOrg.map(firstAndInitial));

  const rows = [];
  const skipped = { excluded: 0, inLargerOrg: 0 };
  for (const d of docs) {
    const u = d.data();
    const alone = !u.code || orgSize[u.code] === 1;
    if (!alone) continue;
    if (excluded.has(fullName(u))) { skipped.excluded++; continue; }
    // Someone else with this name is in a bigger org. (A user in a larger org is never "alone",
    // so these are all different accounts.)
    if (largerNames.has(fullName(u)) || largerInitials.has(firstAndInitial(u))) {
      skipped.inLargerOrg++;
      continue;
    }
    const seen = u.appInfoUpdatedAt && u.appInfoUpdatedAt.toDate();
    rows.push({
      name: `${u.firstName || ""} ${u.lastName || ""}`.trim(),
      phone: u.phoneNumber,
      org: u.code || "none",
      platform: u.platform || "?",
      build: u.appBuild ?? "?",
      seen,
    });
  }
  rows.sort((a, b) => (b.seen || 0) - (a.seen || 0));
  rows.forEach((r) => console.log([
    r.name, r.phone, r.org, r.platform, `build ${r.build}`,
    r.seen ? r.seen.toISOString().slice(0, 10) : "never",
  ].join(" | ")));
  console.log(`\n${rows.length} single-person users | left out: ${skipped.excluded} excluded by name, ` +
    `${skipped.inLargerOrg} also in a larger org`);
})().catch((e) => { console.error(e.message); process.exit(1); });
