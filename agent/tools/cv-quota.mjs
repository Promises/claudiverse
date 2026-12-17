// cv-quota.mjs — a runner slot whose workers run on the Z.ai Coding Plan
// (cv-runner --zai-quota; lorem-fleet's GLM slots, operator 2026-11-06).
//
// The plan has a 5-hour and a weekly credit window. A request past either
// fails with a 429 that says so and when it resets, and a worker that gets one
// can make no model call at all: it cannot write a handoff, so it would sit on
// its claimed task until a human noticed (lorem-admin: "a stranded claim reads
// as a hang"). So the RUNNER reads it:
//
//   quotaGate(keys, …)   before a claim: is there enough left in both windows?
//                        (GET /api/zai/keys, which the server polls every 5 min)
//   quotaHitIn(lines)    while a worker runs: did its last turn end on a spent
//                        plan? Then the runner releases the task to READY, reaps
//                        the worker and claims nothing until the reset.
//
// Pure: no I/O. The error shapes are the plan's own (see the pi seat's
// failover.ts, measured 2026-10-25 and 2026-10-28).

/** Whether an error text means the plan's credits are spent (not a passing rate limit). */
export function planSpent(text) {
  const m = String(text ?? "");
  // 1308: a 5-hour window; 1310: the weekly one. The Anthropic-compatible
  // endpoint may carry the code as "type" rather than "code".
  if (/"(code|type)"\s*:\s*"?13(08|09|10)"?/.test(m)) return true;
  return /\b429\b/.test(m) && /usage limit reached|limit exhausted|limit will reset/i.test(m);
}

/** When the plan comes back: "reset at YYYY-MM-DD HH:MM:SS" is Beijing time (UTC+8); else an hour from now. */
export function resetAt(text, now) {
  const r = String(text ?? "").match(/reset at (\d{4})-(\d{2})-(\d{2})[ T](\d{2}):(\d{2}):(\d{2})/i);
  if (!r) return now + 3_600_000;
  const [, y, mo, d, h, mi, s] = r.map(Number);
  return Date.UTC(y, mo - 1, d, h, mi, s) - 8 * 3_600_000;
}

// The text of a transcript entry's message content.
function textOf(entry) {
  const c = entry?.message?.content;
  if (typeof c === "string") return c;
  if (Array.isArray(c)) return c.map((b) => (typeof b?.text === "string" ? b.text : "")).join(" ");
  return "";
}

/**
 * Whether a worker's transcript (its last JSONL lines, oldest first) ends on a
 * spent plan: the newest assistant entry is an API error that says so.
 * Returns { text, resetAt } or null. An assistant reply after the error (pi
 * or Claude Code retried and got through) means it is not stuck.
 */
export function quotaHitIn(lines, now = Date.now()) {
  for (let i = lines.length - 1; i >= 0; i--) {
    let e;
    try {
      e = JSON.parse(lines[i]);
    } catch {
      continue;
    }
    if (e?.type !== "assistant") continue;
    const text = textOf(e);
    const isError = e.isApiErrorMessage === true || /^API Error/i.test(text);
    if (!isError || !planSpent(text)) return null;
    return { text: text.slice(0, 300), resetAt: resetAt(text, now) };
  }
  return null;
}

/**
 * Before a claim: { ok: true } when every plan key has at least `min` credits
 * left in both its 5-hour and weekly windows; else { ok: false, why, until }
 * (until: the earliest reset that would free a window, or now + 10 min when
 * the answer says none). No keys, or an answer that cannot be read: not ok,
 * because a slot that cannot see its quota should not spend it blind.
 */
export function quotaGate(answer, { min = 1500, now = Date.now() } = {}) {
  const keys = Array.isArray(answer?.keys) ? answer.keys : null;
  if (!keys || keys.length === 0) return { ok: false, why: "no Z.ai plan key on the server (GET /api/zai/keys)", until: now + 600_000 };
  for (const k of keys) {
    for (const w of Array.isArray(k.windows) ? k.windows : []) {
      if (!Number.isFinite(w?.limit) || !Number.isFinite(w?.used)) continue;
      const left = w.limit - w.used;
      if (left < min) {
        const reset = Date.parse(w.resets_at ?? "");
        return {
          ok: false,
          why: `Z.ai ${k.label ?? "plan"} ${w.window} window: ${Math.max(left, 0)} credits left (< ${min})`,
          until: Number.isFinite(reset) && reset > now ? reset : now + 600_000,
        };
      }
    }
  }
  return { ok: true };
}
