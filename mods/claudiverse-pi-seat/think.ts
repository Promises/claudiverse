// Dynamic thinking: a tiny local model decides, per run, whether the big one
// should think.
//
// Measured 2026-10-18 on the M1 (Ollama 0.40.5, Qwen 3.8 27B q8): thinking
// costs a lot (the same small function took 9.5 s without it, 45–209 s with
// it), and the levels do not grade it (low thought longest). So it is on or
// off. pi's "off" does nothing for this model: its qwen-chat-template format
// sends chat_template_kwargs.enable_thinking, which Ollama's OpenAI endpoint
// ignores; `reasoning_effort: "none"` is what turns it off.
//
// The router, qwen3:1.7b with a few examples, scored 24/24 on a labelled set
// and 9/10 on unseen prompts, in ~70 ms warm (qwen3:0.6b and gemma3:1b could
// not tell the two kinds apart: 10/24 and 17/24). When it does not answer in
// time, a keyword rule decides.

export type Verdict = "THINK" | "DIRECT"

const SYSTEM =
  "You route requests for a coding agent. Decide if answering well needs careful step-by-step " +
  "reasoning (debugging, design, refactoring, writing substantial code, non-trivial analysis) or not " +
  "(a direct command, a lookup, a status check, a short reply, a small mechanical edit, running a command). " +
  "Reply with exactly one word: THINK or DIRECT."

const SHOTS: [string, Verdict][] = [
  ["Explain why the login sometimes logs users out after a deploy, and fix it.", "THINK"],
  ["Print the contents of config.yaml.", "DIRECT"],
  ["Write a scheduler that retries failed jobs with exponential backoff and tests for it.", "THINK"],
  ["Tell me which branch is checked out and how many files changed.", "DIRECT"],
  ["Speed up the slow search endpoint; it takes 8 seconds on large accounts.", "THINK"],
  ["Delete the file tmp/output.log.", "DIRECT"],
]

/** The fallback when the router cannot be asked: long prompts and the words of
 *  real work think; short commands do not. */
export function ruleVerdict(prompt: string): Verdict {
  const p = prompt.toLowerCase()
  if (p.length > 400) return "THINK"
  return /\b(why|debug|investigate|design|refactor|implement|optimi[sz]e|fix|review|plan|architect|parser|algorithm|race|leak|bug)\b/.test(p) ||
    /\bwrite\b.*\b(module|class|function|tests?|parser|program|script)\b/.test(p)
    ? "THINK"
    : "DIRECT"
}

/** Ask the router model. Null when it does not answer in time or says neither. */
export async function routerVerdict(baseUrl: string, model: string, prompt: string, timeoutMs = 3000): Promise<Verdict | null> {
  const messages: { role: string; content: string }[] = [{ role: "system", content: SYSTEM }]
  for (const [q, a] of SHOTS) messages.push({ role: "user", content: q }, { role: "assistant", content: a })
  messages.push({ role: "user", content: prompt.slice(0, 2000) })
  try {
    const r = await fetch(`${baseUrl.replace(/\/+$/, "")}/api/chat`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ model, messages, stream: false, think: false, keep_alive: "60m", options: { temperature: 0, num_predict: 4 } }),
      signal: AbortSignal.timeout(timeoutMs),
    })
    if (!r.ok) return null
    const out = String(((await r.json()) as any)?.message?.content ?? "").toUpperCase()
    return out.includes("THINK") ? "THINK" : out.includes("DIRECT") ? "DIRECT" : null
  } catch {
    return null
  }
}

/** The request body with thinking switched off (DIRECT) or left as the model
 *  would (THINK). Only an OpenAI-style chat body is touched. */
export function applyVerdict(payload: unknown, verdict: Verdict): unknown {
  if (!payload || typeof payload !== "object" || !Array.isArray((payload as any).messages)) return payload
  if (verdict === "THINK") return payload
  return { ...(payload as object), reasoning_effort: "none" }
}
