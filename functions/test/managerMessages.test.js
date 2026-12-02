const test = require("node:test");
const assert = require("node:assert");
const { punchOutMessage, resumeMessage, isAutoResume } = require("../managerMessages");

const ts = (ms) => ({ toMillis: () => ms });

test("a user's own punch-out", () => {
  assert.deepStrictEqual(
    punchOutMessage({ userName: "Asha", autoClosed: false, durationText: "8h 5m" }),
    { title: "Asha punched out", body: "Total time: 8h 5m" });
  assert.strictEqual(
    punchOutMessage({ userName: "Asha", autoClosed: false, durationText: "" }).body,
    "Has ended their work day.");
});

test("an automatic close says so and why", () => {
  assert.deepStrictEqual(
    punchOutMessage({ userName: "Asha", autoClosed: true, durationText: "17m" }),
    { title: "Asha got punched out", body: "Phone stopped sending location · Total time: 17m" });
  assert.strictEqual(
    punchOutMessage({ userName: "Asha", autoClosed: true, durationText: "" }).body,
    "Phone stopped sending location");
});

test("a user's own resume vs an automatic one", () => {
  assert.strictEqual(resumeMessage({ userName: "Asha", autoResumed: false }).title, "Asha resumed session");
  assert.strictEqual(resumeMessage({ userName: "Asha", autoResumed: true }).title, "Asha session is auto resumed");
});

test("isAutoResume: autoResumedAt newly set or changed", () => {
  assert.strictEqual(isAutoResume({}, { autoResumedAt: ts(5) }), true);
  assert.strictEqual(isAutoResume({ autoResumedAt: ts(5) }, { autoResumedAt: ts(9) }), true);
  assert.strictEqual(isAutoResume({ autoResumedAt: ts(5) }, { autoResumedAt: ts(5) }), false);
  assert.strictEqual(isAutoResume({ autoResumedAt: ts(5) }, {}), false);
  assert.strictEqual(isAutoResume({}, {}), false);
});
