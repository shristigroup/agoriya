#!/usr/bin/env node
/**
 * Push the AI assistant's text (the repo's assistant/ folder) to Firestore.
 *
 *   node scripts/push_assistant_config.js            # dry run: shows what would change, writes nothing
 *   node scripts/push_assistant_config.js --push     # write it
 *
 * assistant/assistant.json          -> Config/assistant            (systemPrompt, openingMessage, cannotHelp;
 *                                      merged, so the limits, model and kill switches there are untouched)
 * assistant/resources/<name>.json   -> Config/assistant/resources/<name>   (replaced)
 *
 * The app reads these when the assistant opens (lib/features/assistant/assistant_texts.dart).
 * Edit the files, review them in a PR, then run this; no app release is needed.
 * Docs in Firestore with no matching file are listed but never deleted.
 *
 * Auth: Application Default Credentials (`gcloud auth application-default login`),
 * project agoriya-app. Uses firebase-admin from functions/node_modules.
 */
const fs = require("fs");
const path = require("path");
const admin = require(path.join(__dirname, "..", "functions", "node_modules", "firebase-admin"));

const ROOT = path.join(__dirname, "..", "assistant");
const PUSH = process.argv.includes("--push");

const readJson = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const same = (a, b) => JSON.stringify(sortKeys(a)) === JSON.stringify(sortKeys(b));
function sortKeys(v) {
  if (Array.isArray(v)) return v.map(sortKeys);
  if (v && typeof v === "object") {
    return Object.fromEntries(Object.keys(v).sort().map((k) => [k, sortKeys(v[k])]));
  }
  return v;
}

function check(root, resources) {
  const problems = [];
  for (const k of ["systemPrompt", "openingMessage"]) {
    if (typeof root[k] !== "string" || !root[k].trim()) problems.push(`assistant.json: ${k} is missing`);
  }
  if (!root.cannotHelp || !root.cannotHelp.description || !root.cannotHelp.reason) {
    problems.push("assistant.json: cannotHelp needs description and reason");
  }
  for (const [name, r] of Object.entries(resources)) {
    if (typeof r.explanation !== "string" || !r.explanation.trim()) problems.push(`${name}.json: explanation is missing`);
    for (const [a, def] of Object.entries(r.actions || {})) {
      if (typeof def.description !== "string" || !def.description.trim()) problems.push(`${name}.json: action ${a} has no description`);
    }
  }
  return problems;
}

async function main() {
  const root = readJson(path.join(ROOT, "assistant.json"));
  const resources = {};
  for (const f of fs.readdirSync(path.join(ROOT, "resources")).filter((f) => f.endsWith(".json"))) {
    resources[f.replace(/\.json$/, "")] = readJson(path.join(ROOT, "resources", f));
  }
  const problems = check(root, resources);
  if (problems.length) {
    console.error("Not pushing; fix these first:\n  " + problems.join("\n  "));
    process.exit(1);
  }

  admin.initializeApp({ projectId: "agoriya-app" });
  const db = admin.firestore();
  const rootRef = db.doc("Config/assistant");
  const current = (await rootRef.get()).data() || {};
  const wanted = { systemPrompt: root.systemPrompt, openingMessage: root.openingMessage, cannotHelp: root.cannotHelp };

  const writes = [];
  const rootSame = Object.keys(wanted).every((k) => same(wanted[k], current[k]));
  console.log(`Config/assistant: ${rootSame ? "unchanged" : "WILL CHANGE (" + Object.keys(wanted).filter((k) => !same(wanted[k], current[k])).join(", ") + ")"}`);
  if (!rootSame) writes.push(() => rootRef.set(wanted, { merge: true }));

  const existing = await rootRef.collection("resources").get();
  const existingById = Object.fromEntries(existing.docs.map((d) => [d.id, d.data()]));
  for (const [name, r] of Object.entries(resources)) {
    const isSame = existingById[name] && same(existingById[name], r);
    console.log(`Config/assistant/resources/${name}: ${isSame ? "unchanged" : existingById[name] ? "WILL CHANGE" : "NEW"}`);
    if (!isSame) writes.push(() => rootRef.collection("resources").doc(name).set(r));
  }
  for (const id of Object.keys(existingById)) {
    if (!resources[id]) console.log(`Config/assistant/resources/${id}: in Firestore but no file (left as it is)`);
  }

  if (!PUSH) {
    console.log(writes.length ? "\nDry run: nothing written. Run again with --push to write." : "\nNothing to push.");
    return;
  }
  for (const w of writes) await w();
  console.log(`\nPushed ${writes.length} doc(s).`);
}

main().catch((e) => { console.error(e); process.exit(1); });
