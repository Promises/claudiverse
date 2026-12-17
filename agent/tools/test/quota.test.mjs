// node --test test/quota.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { planSpent, resetAt, quotaHitIn, quotaGate } from "../cv-quota.mjs";

const NOW = Date.UTC(2026, 10, 6, 10, 0, 0);
// The plan's own words (pi seats, 2026-10-25 and 2026-10-28), as Claude Code
// records an API error in its transcript.
const SPENT_5H = 'API Error: 429 {"type":"error","error":{"type":"1308","message":"Usage limit reached for 5 hour. Your limit will reset at 2026-11-06 21:12:34"}}';
const SPENT_WEEK = 'API Error: 429 {"code":"1310","message":"Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-11-09 16:08:37"}';
const BUSY = 'API Error: 429 {"code":"1302","message":"Rate limit reached for requests"}';

const row = (o) => JSON.stringify(o);
const err = (text) => row({ type: "assistant", isApiErrorMessage: true, message: { role: "assistant", content: [{ type: "text", text }] } });
const reply = (text) => row({ type: "assistant", message: { role: "assistant", content: [{ type: "text", text }] } });
const user = (text) => row({ type: "user", message: { role: "user", content: text } });

test("a spent plan is recognised by code or wording; a passing rate limit is not", () => {
  assert.equal(planSpent(SPENT_5H), true);
  assert.equal(planSpent(SPENT_WEEK), true);
  assert.equal(planSpent(BUSY), false);
  assert.equal(planSpent("API Error: 500"), false);
});

test("the reset time is Beijing time", () => {
  assert.equal(new Date(resetAt(SPENT_WEEK, NOW)).toISOString(), "2026-11-09T08:08:37.000Z");
  assert.equal(resetAt("429 usage limit reached", NOW), NOW + 3_600_000);
});

test("a transcript that ENDS on a spent plan is a hit, with its reset; one that got through after it, or ends on another error, is not", () => {
  const hit = quotaHitIn([user("go"), reply("working"), err(SPENT_5H)], NOW);
  assert.equal(new Date(hit.resetAt).toISOString(), "2026-11-06T13:12:34.000Z");
  assert.equal(quotaHitIn([user("go"), err(SPENT_5H), reply("retried and got through")], NOW), null);
  assert.equal(quotaHitIn([user("go"), err(BUSY)], NOW), null);
  assert.equal(quotaHitIn([user("go"), reply("all fine")], NOW), null);
  // An assistant row that is not flagged but carries "API Error" text counts too; junk lines are skipped.
  assert.ok(quotaHitIn([user("go"), "not json", reply(SPENT_WEEK)], NOW));
});

const keys = (fiveUsed, weekUsed) => ({ keys: [{ label: "coding plan", windows: [
  { window: "5h", used: fiveUsed, limit: 12000, resets_at: "2026-11-06T13:00:00Z" },
  { window: "week", used: weekUsed, limit: 60000, resets_at: "2026-11-09T08:08:37Z" },
] }] });

test("the claim gate: enough in both windows is ok; either below the minimum is not, until that window resets", () => {
  assert.deepEqual(quotaGate(keys(2000, 3000), { now: NOW }), { ok: true });
  const five = quotaGate(keys(11000, 3000), { now: NOW });
  assert.equal(five.ok, false);
  assert.match(five.why, /5h window: 1000 credits left/);
  assert.equal(new Date(five.until).toISOString(), "2026-11-06T13:00:00.000Z");
  const week = quotaGate(keys(0, 59000), { now: NOW });
  assert.equal(new Date(week.until).toISOString(), "2026-11-09T08:08:37.000Z");
  // A window with no reset time given (an unused 5 h window): try again in 10 minutes.
  const noReset = quotaGate({ keys: [{ windows: [{ window: "5h", used: 12000, limit: 12000, resets_at: null }] }] }, { now: NOW });
  assert.equal(noReset.until, NOW + 600_000);
  // Nothing readable: not ok (never spend blind).
  assert.equal(quotaGate({ keys: [] }, { now: NOW }).ok, false);
  assert.equal(quotaGate(null, { now: NOW }).ok, false);
});
