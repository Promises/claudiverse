// node --test failover.test.ts  (Node 22.6+ strips the types)
import { test } from "node:test"
import assert from "node:assert/strict"
import { planSpent, resetAt, decide } from "./failover.ts"

// The plan's own words when its 5-hour credits ran out (wc3-gamelist-glm, 2026-10-25).
const SPENT = '429: {"code":"1308","message":"Usage limit reached for 5 hour. Your limit will reset at 2026-10-26 09:12:34"}'
// And when its weekly credits ran out (2026-10-28).
const WEEKLY = 'Retry failed after 5 attempts: 429: {"code":"1310","message":"Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-11-02 16:08:37"}'
const NOW = Date.UTC(2026, 9, 25, 22, 0, 0)

test("a spent plan is recognised; a passing rate limit and other errors are not", () => {
  assert.equal(planSpent(SPENT), true)
  assert.equal(planSpent(WEEKLY), true)
  assert.equal(planSpent('429: {"code":"1302","message":"Rate limit reached for requests"}'), false)
  assert.equal(planSpent("500: internal error"), false)
  assert.equal(planSpent(undefined), false)
})

test("the reset time is read as Beijing time: 09:12:34 there is 01:12:34 UTC", () => {
  assert.equal(new Date(resetAt(SPENT, NOW)).toISOString(), "2026-10-26T01:12:34.000Z")
  assert.equal(new Date(resetAt(WEEKLY, NOW)).toISOString(), "2026-11-02T08:08:37.000Z", "the weekly reset Z.ai's usage endpoint gave")
  assert.equal(resetAt("429: usage limit reached", NOW), NOW + 3_600_000, "no time given: try the plan again in an hour")
})

test("a retry of a spent plan switches to pay-as-you-go until the reset, then back", () => {
  const first = decide({ reason: "retry", failedError: SPENT, now: NOW, hasPayg: true })
  assert.equal(first.route, "payg")
  assert.equal(first.switched, true)
  const later = decide({ reason: "continuation", state: first.state, now: NOW + 60_000, hasPayg: true })
  assert.deepEqual([later.route, later.switched], ["payg", false])
  const after = decide({ reason: "user", state: first.state, now: Date.UTC(2026, 9, 26, 1, 13, 0), hasPayg: true })
  assert.equal(after.route, "plan")
})

test("normally the plan; a non-quota retry stays on the plan; no pay-as-you-go provider means the plan", () => {
  assert.equal(decide({ reason: "user", now: NOW, hasPayg: true }).route, "plan")
  assert.equal(decide({ reason: "retry", failedError: "500: boom", now: NOW, hasPayg: true }).route, "plan")
  assert.equal(decide({ reason: "retry", failedError: SPENT, now: NOW, hasPayg: false }).route, "plan")
})

test("with no session state (a compaction), the host's shared switch decides; an expired one does not", () => {
  const shared = { paygUntil: Date.UTC(2026, 9, 26, 1, 12, 34) }
  const compaction = decide({ reason: "direct", shared, now: NOW, hasPayg: true })
  assert.deepEqual([compaction.route, compaction.state], ["payg", shared])
  assert.equal(decide({ reason: "direct", shared, now: Date.UTC(2026, 9, 26, 2, 0, 0), hasPayg: true }).route, "plan")
  assert.equal(decide({ reason: "direct", now: NOW, hasPayg: true }).route, "plan", "nothing recorded anywhere: the plan")
})
