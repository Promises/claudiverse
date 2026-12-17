// Plan first, pay-as-you-go when the plan is spent: the routing decision of the
// pi-seat's `glm/<model>` virtual models (index.ts registers them).
//
// A Z.ai Coding Plan key (provider `zai`, /api/coding/paas/v4) draws on the
// plan's 5-hour and weekly credits; when either is spent every request fails
// with a 429 whose message says so and when it resets. A pay-as-you-go key
// (provider `zai-payg`, /api/paas/v4, ~/.pi/agent/models.json) bills the
// account balance. pi retries a failed request by itself; the retry of a
// plan-spent failure goes to pay-as-you-go, and every request after it does too
// until the reset time Z.ai named, then back to the plan.
//
// Only a SPENT plan switches: an ordinary rate limit (too many requests at
// once) clears by itself, and paying for it would be waste.
//
// Pure: no pi. Measured on the plan:
//   2026-10-25  429: {"code":"1308","message":"Usage limit reached for 5 hour. Your limit will reset at 2026-10-26 09:12:34"}
//   2026-10-28  429: {"code":"1310","message":"Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-11-02 16:08:37"}
// and the reset time is Beijing time (UTC+8): the first lifted at 02:12 CET, and
// the second is the 2026-11-02T08:08:37Z Z.ai's usage endpoint gave.

export type Route = "plan" | "payg"
export type FailoverState = { paygUntil?: number }

/** Whether a failed request's error means the plan's credits are spent (not a passing rate limit). */
export function planSpent(errorMessage: string | undefined): boolean {
  const m = errorMessage ?? ""
  // 1308: a 5-hour window spent; 1310: the weekly one ("Weekly/Monthly Limit Exhausted").
  if (/"code"\s*:\s*"?13(08|09|10)"?/.test(m)) return true
  return /\b429\b/.test(m) && /usage limit reached|limit exhausted|limit will reset/i.test(m)
}

/**
 * When the plan comes back, from "will reset at YYYY-MM-DD HH:MM:SS" (UTC+8),
 * as epoch ms; without one, an hour from `now` (the next check of the plan).
 */
export function resetAt(errorMessage: string | undefined, now: number): number {
  const r = (errorMessage ?? "").match(/reset at (\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})/i)
  if (!r) return now + 3_600_000
  const [, y, mo, d, h, mi, s] = r.map(Number)
  return Date.UTC(y, mo - 1, d, h, mi, s) - 8 * 3_600_000
}

/**
 * Plan or pay-as-you-go for this request. `reason` and `failedError` are
 * pi's (a retry carries the failed request's errorMessage); `state` is what
 * this returned last on the session branch.
 *
 * `shared` is the switch any pi on this host last recorded (the plan is the
 * account's, not the session's). It stands in when pi passes no `state`:
 * pi 1.3.0 routes a compaction or branch summary with reason "direct" and no
 * state, and retries it on that first pick, so without it a compaction went
 * to the spent plan five times and failed (wc3-hostbot-glm, 2026-10-29).
 */
export function decide(
  { reason, failedError, state, shared, now, hasPayg }: { reason: string; failedError?: string; state?: FailoverState; shared?: FailoverState; now: number; hasPayg: boolean },
): { route: Route; state: FailoverState; switched: boolean } {
  if (!hasPayg) return { route: "plan", state: {}, switched: false }
  if (reason === "retry" && planSpent(failedError)) {
    return { route: "payg", state: { paygUntil: resetAt(failedError, now) }, switched: true }
  }
  const known = [state, shared].find((s) => s?.paygUntil && s.paygUntil > now)
  if (known) return { route: "payg", state: known, switched: false }
  return { route: "plan", state: {}, switched: false }
}
