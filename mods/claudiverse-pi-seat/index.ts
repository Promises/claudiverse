// Claudiverse PI SEAT.
//
// Turns a pi session into a Claudiverse seat: the same protocol a Claude Code
// mod seat speaks (claudiverse-seat), so the server and the apps show it with
// no change. pi has its own event language; rows.ts translates it into the
// Claude content-block vocabulary the mirror carries.
//
//   session_start      read env config, register, replay a history the server
//                      has never seen, report idle, start the inbox poll
//   message_start/     assistant: stream_event rows (Claude stream events,
//   message_update     delta-merged by rows.ts's StreamBuilder)
//   message_end        user / assistant / tool_result rows
//   agent_settled      turn_complete + idle (the run's final boundary: pi may
//                      still retry, compact or continue after agent_end)
//   session_compact    compact
//   session_shutdown   session_ended (not on a reload), then stop polling
//   tool_call          repairs a mangled home folder in a file path (below)
//   dynamic thinking   CLAUDIVERSE_PI_ROUTER_URL (+ _MODEL, default qwen3:1.7b):
//                      before each run a tiny model says THINK or DIRECT, and a
//                      DIRECT run's requests carry reasoning_effort "none"
//                      (think.ts). Unset: pi's own thinking setting, unchanged.
//   MCP                the claudiverse tools (agent/tools/cv-mcp.mjs) as MCP
//                      server "claudiverse": the everyday ones declared, the
//                      rest found through tool_search (a local model reads
//                      every declared tool on every request)
//
// Inbox (the apps' Send / Send now, cv_send): an idle seat takes a prompt at
// once. A busy one keeps it in THIS extension's queue and starts it when the
// run has settled, one prompt per run, in arrival order; a prompt flagged
// interrupt ends the running run first, and the queue then runs in order. Not
// pi's own follow-up queue: measured 2026-10-18, an abort moves pi's queued
// follow-ups back into the input box, where they never run. A 205 is the apps'
// Interrupt. The queue is mirrored as prompt_queue rows (the apps' Outbox) once
// the server has answered the inbox in JSON.
//
// Config (env): CLAUDIVERSE_URL, CLAUDIVERSE_TOKEN, CLAUDIVERSE_PI_TITLE, and
// optionally CLAUDIVERSE_HOST / _FLEET / _PI_ORIGIN / _TMUX. Any of the first
// three missing: plain pi, no seat. All of it in one pure, tested place:
// config.ts's readConfig.
//
// The title is CLAUDIVERSE_PI_TITLE, never a Claude seat's CLAUDIVERSE_TITLE:
// every shell inside a Claude seat inherits that one, and on 2026-10-18 ten
// `pi -p` runs from such a shell each registered under the parent's title and
// superseded it, so the parent dropped off the server.

import type {
  ExtensionAPI,
  ExtensionContext,
  SessionStartEvent,
  SessionShutdownEvent,
  MessageStartEvent,
  MessageUpdateEvent,
  MessageEndEvent,
  AgentSettledEvent,
} from "@earendil-works/pi-coding-agent"
import type { AssistantMessage, UserMessage, ToolResultMessage } from "@earendil-works/pi-ai"
import os from "node:os"
import { fileURLToPath } from "node:url"

import { api, enc, whoami, type Cfg } from "./client"
import { assistantRow, userRow, toolResultRow, replayRows, StreamBuilder, type Row } from "./rows"
import { repairHome } from "./paths"
import { readConfig } from "./config"
import { routerVerdict, ruleVerdict, applyVerdict, type Verdict } from "./think"

const VERSION = "0.5.2"
const POLL_WAIT_S = 25 // the server caps a poll at 60 s
const FLUSH_MS = 300 // batch the rows a burst produces into one POST
const MAX_BATCH = 200 // the server's limit per mirror call
const REGISTER_RETRY_MS = 30_000 // doubles, capped
const REGISTER_RETRY_MAX_MS = 300_000
const POLL_RETRY_MS = 5_000 // first inbox retry; doubles
const POLL_RETRY_MAX_MS = 60_000

// The claudiverse tools a pi seat sees declared; the others stay reachable
// through tool_search.
const DIRECT_TOOLS = ["cv_send", "cv_status", "cv_last", "cv_list", "cv_forum_read", "cv_forum_post", "cv_doc_search", "cv_doc_get", "cv_handoff_get", "cv_handoff_set"]

type Queued = { id: string; text: string; queued_at: string; state: "queued" | "interrupting" }

type State = {
  cfg: Cfg | null
  row: string | null // server session id, once registered
  pending: Row[]
  flushScheduled: boolean
  pollGen: number
  pollFailures: number
  busy: boolean // a run is going (agent_start .. agent_settled)
  builder: StreamBuilder | null
  sessionId: string | null
  queue: Queued[] // prompts waiting for the running run to settle, oldest first
  queueSent: string
  queueAware: boolean // the server answered the inbox in JSON
  localId: number
  log: (msg: string) => void
}

function clean(v: string | undefined | null): string | undefined {
  const t = (v ?? "").trim()
  return t || undefined
}

const nowIso = () => new Date().toISOString()

// ── mirroring ────────────────────────────────────────────────────────────────

function enqueue(s: State, row: Row) {
  if (s.row == null) return
  s.pending.push(row)
}

/** Send what is pending now: a shutdown frame must not wait for a batch window. */
async function flushNow(s: State) {
  while (s.pending.length && s.row != null && s.cfg) {
    const batch = s.pending.splice(0, MAX_BATCH)
    await api(s.cfg, `/api/sessions/${s.row}/mirror`, { method: "POST", body: JSON.stringify({ messages: batch }) })
  }
}

/** Mirror what is pending, batched over FLUSH_MS. A lost batch only thins the
 *  mirror; it never touches the session. */
function flush(s: State) {
  if (s.flushScheduled || s.row == null || !s.cfg) return
  s.flushScheduled = true
  setTimeout(() => {
    s.flushScheduled = false
    void flushNow(s)
  }, FLUSH_MS)
}

function sendQueue(s: State) {
  const queue = s.queue.map((q) => ({ id: q.id, text: q.text, queued_at: q.queued_at, state: q.state }))
  const sig = JSON.stringify(queue)
  if (!s.queueAware || sig === s.queueSent) return
  s.queueSent = sig
  enqueue(s, { type: "prompt_queue", queue })
  flush(s)
}

/** A user prompt entered the conversation: each queued entry with its text leaves. */
function promptEntered(s: State, text: string) {
  const t = text.trim()
  if (!t || !s.queue.length) return
  const before = s.queue.length
  s.queue = s.queue.filter((q) => !(q.state === "queued" && (q.text.trim() === t || t.includes(q.text.trim()))))
  if (s.queue.length !== before) sendQueue(s)
}

const userText = (m: UserMessage) =>
  typeof m.content === "string" ? m.content : (m.content ?? []).map((b: any) => (b?.type === "text" ? b.text ?? "" : "")).join("\n")

// ── registration ─────────────────────────────────────────────────────────────

function registration(s: State, ctx: ExtensionContext) {
  const cfg = s.cfg!
  let name: string | undefined
  try {
    name = clean(ctx.sessionManager.getSessionName())
  } catch {}
  return {
    title: cfg.title,
    claude_session_id: s.sessionId,
    working_directory: ctx.cwd,
    client_version: `pi [claudiverse-pi-seat ${VERSION}]`,
    host: cfg.host,
    fleet: cfg.fleet,
    origin: cfg.origin,
    type: "sidecar",
    ...(cfg.tmux ? { tmux_session: cfg.tmux } : {}),
    ...(name ? { display_title: name } : {}),
  }
}

/** POST the registration; true when the server has the seat. Idempotent: the
 *  server reuses the row with this session id. */
async function register(s: State, ctx: ExtensionContext): Promise<boolean> {
  if (!s.cfg || !s.sessionId) return false
  const r = await api(s.cfg, "/api/sessions", { method: "POST", body: JSON.stringify(registration(s, ctx)) })
  const id = r && r.status >= 200 && r.status < 300 ? (r.body?.id ?? r.body?.session?.id) : null
  if (id == null) {
    s.log(`register: server answered ${r ? `${r.status} ${JSON.stringify(r.body).slice(0, 160)}` : "nothing"}`)
    return false
  }
  s.row = String(id)
  return true
}

// ── inbox ────────────────────────────────────────────────────────────────────
// One long-poll at a time; each answer schedules the next. Only a 409 (another
// poller took the seat) or a newer generation (reload, shutdown) stops it.

async function poll(s: State, pi: ExtensionAPI, ctx: ExtensionContext, gen: number) {
  const cfg = s.cfg
  if (!cfg || gen !== s.pollGen || s.row == null) return
  const event = s.busy ? "" : "&event=Stop"
  const r = await api(cfg, `/api/seats/${enc(cfg.title)}/inbox?wait=${POLL_WAIT_S}&format=json${event}`, undefined, (POLL_WAIT_S + 10) * 1000)
  if (gen !== s.pollGen) return

  if (!r || r.status >= 500) {
    // Outage. Back off; when the server answers again, register again
    // (idempotent) and report idle: a turn that ended meanwhile sent its idle
    // into the void.
    s.pollFailures++
    const wait = Math.min(POLL_RETRY_MS * 2 ** (s.pollFailures - 1), POLL_RETRY_MAX_MS)
    if (s.pollFailures === 2) ctx.ui.setStatus("claudiverse", "claudiverse offline")
    setTimeout(() => void poll(s, pi, ctx, gen), wait)
    return
  }
  if (r.status === 200) {
    const prompts: { text: string; id?: string; interrupt?: boolean }[] = Array.isArray(r.body?.prompts)
      ? r.body.prompts
      : typeof r.body === "string" && r.body.trim()
        ? [{ text: r.body }]
        : []
    if (Array.isArray(r.body?.prompts)) s.queueAware = true
    for (const p of prompts) if (typeof p?.text === "string" && p.text.trim()) deliver(s, pi, ctx, p)
  } else if (r.status === 205) {
    s.log("inbox: interrupt")
    try {
      ctx.abort()
    } catch (e) {
      s.log(`interrupt failed: ${String((e as Error)?.message ?? e)}`)
    }
  } else if (r.status === 409) {
    s.log("inbox: another poller took this seat over; stopped")
    ctx.ui.setStatus("claudiverse", "claudiverse: seat taken over")
    return
  }

  if (s.pollFailures > 0) {
    s.pollFailures = 0
    ctx.ui.setStatus("claudiverse", `claudiverse · ${cfg.title}`)
    if (await register(s, ctx)) {
      if (!s.busy) enqueue(s, { type: "idle" })
      flush(s)
    }
  }
  void poll(s, pi, ctx, gen)
}

/** An inbox prompt. Idle: run it now. Busy: queue it here until the run
 *  settles (Send), ending the run first when it is flagged interrupt (Send now). */
function deliver(s: State, pi: ExtensionAPI, ctx: ExtensionContext, p: { text: string; id?: string; interrupt?: boolean }) {
  const slash = p.text.trim().match(/^\/([A-Za-z][\w-]*)/)
  if (slash) {
    s.log(`inbox: /${slash[1]} was not run (an inbox prompt is never a command)`)
    if (!s.busy) {
      enqueue(s, { type: "idle" })
      flush(s)
    }
    return
  }
  const item: Queued = { id: p.id ?? `pi-${++s.localId}`, text: p.text, queued_at: nowIso(), state: "queued" }
  if (!s.busy && ctx.isIdle() && !s.queue.length) {
    start(s, pi, item)
    return
  }
  s.queue.push(item)
  if (p.interrupt) {
    item.state = "interrupting"
    try {
      ctx.abort()
    } catch (e) {
      s.log(`inbox: interrupt for a sent prompt failed: ${String((e as Error)?.message ?? e)}`)
    }
  }
  sendQueue(s)
}

/** Start a run with this prompt. A failure is reported idle again: the server
 *  marked the seat busy when it handed the prompt over. */
function start(s: State, pi: ExtensionAPI, item: Queued) {
  try {
    s.busy = true
    pi.sendUserMessage(item.text)
  } catch (e) {
    s.busy = false
    s.log(`inbox: could not deliver: ${String((e as Error)?.message ?? e)}`)
    enqueue(s, { type: "idle" })
    flush(s)
  }
}

/** The run settled: start the oldest queued prompt, if any. True when one started. */
function startNext(s: State, pi: ExtensionAPI): boolean {
  const next = s.queue.shift()
  if (!next) return false
  sendQueue(s)
  start(s, pi, next)
  return true
}

function reportIdle(s: State, ctx: ExtensionContext) {
  if (!s.busy && !ctx.hasPendingMessages()) {
    enqueue(s, { type: "idle" })
    flush(s)
  }
}

// ── startup ──────────────────────────────────────────────────────────────────

async function goOnline(s: State, pi: ExtensionAPI, ctx: ExtensionContext, replay: boolean) {
  const cfg = s.cfg!
  ctx.ui.setStatus("claudiverse", `claudiverse · ${cfg.title}`)
  // A resumed session's history, mirrored only when the server has never seen
  // this session: it does not de-duplicate rows, so replaying a session it
  // already mirrored would show every row twice.
  if (replay) {
    try {
      const rows = replayRows(ctx.sessionManager.getBranch() as any[])
      if (rows.length) {
        s.log(`replayed ${rows.length} row(s) from the session file`)
        s.pending.push(...rows)
      }
    } catch (e) {
      s.log(`replay failed: ${String((e as Error)?.message ?? e)}`)
    }
  }
  if (!s.busy) enqueue(s, { type: "idle" })
  await flushNow(s)
  s.log(`seat ${cfg.title} online (row ${s.row})`)
  void poll(s, pi, ctx, ++s.pollGen)
}

function registerUntilUp(s: State, pi: ExtensionAPI, ctx: ExtensionContext, wait: number, gen: number, replay: boolean) {
  setTimeout(async () => {
    if (gen !== s.pollGen) return
    if (await register(s, ctx)) await goOnline(s, pi, ctx, replay)
    else registerUntilUp(s, pi, ctx, Math.min(wait * 2, REGISTER_RETRY_MAX_MS), gen, replay)
  }, wait)
}

// ── the extension ────────────────────────────────────────────────────────────

export default function (pi: ExtensionAPI) {
  const s: State = {
    cfg: null,
    row: null,
    pending: [],
    flushScheduled: false,
    pollGen: 0,
    pollFailures: 0,
    busy: false,
    builder: null,
    sessionId: null,
    queue: [],
    queueSent: "[]",
    queueAware: false,
    localId: 0,
    log: (msg) => process.stderr.write(`[claudiverse-pi-seat] ${msg}\n`),
  }
  const home = os.homedir()

  // Dynamic thinking (think.ts): decided once per run, applied to every
  // request of that run. A seat or not.
  const routerUrl = clean(process.env.CLAUDIVERSE_PI_ROUTER_URL)
  const routerModel = clean(process.env.CLAUDIVERSE_PI_ROUTER_MODEL) ?? "qwen3:1.7b"
  let verdict: Verdict | null = null
  if (routerUrl) {
    pi.on("before_agent_start", async (e: any, ctx: ExtensionContext) => {
      if (e.messageType !== "user" || typeof e.prompt !== "string") return undefined
      const t = Date.now()
      const asked = await routerVerdict(routerUrl, routerModel, e.prompt)
      verdict = asked ?? ruleVerdict(e.prompt)
      s.log(`thinking ${verdict === "THINK" ? "on" : "off"} (${asked ? `router ${Date.now() - t} ms` : "rule"}): ${e.prompt.slice(0, 60).replace(/\s+/g, " ")}`)
      try {
        ctx.ui.setStatus("claudiverse-think", verdict === "THINK" ? "thinking: on" : "thinking: off")
      } catch {}
      return undefined
    })
    pi.on("before_provider_request", (e: any) => (verdict ? applyVerdict(e.payload, verdict) : undefined))
  }

  // The claudiverse tools, as a Claude seat has them through its MCP config.
  // Registered while the extension loads, so pi connects it at session start.
  {
    const cfg = readConfig(process.env, os.hostname())
    const server = clean(process.env.CLAUDIVERSE_MCP) ?? fileURLToPath(new URL("../../agent/tools/cv-mcp.mjs", import.meta.url))
    if (cfg) {
      try {
        pi.registerMcpServer("claudiverse", {
          command: clean(process.env.CLAUDIVERSE_MCP_NODE) ?? "node",
          args: [server],
          env: { CLAUDIVERSE_URL: cfg.url, CLAUDIVERSE_TOKEN: cfg.token, CLAUDIVERSE_TITLE: cfg.title },
          description: "Claudiverse: message other seats, read and post on the forum, search and record knowledge docs, hand off state.",
          exposure: "deferred",
          toolExposure: Object.fromEntries(DIRECT_TOOLS.map((t) => [t, "direct"])),
        } as any)
      } catch (e) {
        s.log(`claudiverse MCP not registered: ${String((e as Error)?.message ?? e)}`)
      }
    }
  }

  // Qwen-class models mangle long absolute paths: measured 2026-10-17, writes
  // and reads went to a home folder two letters off the real one, and
  // failed with EACCES/ENOENT. A home folder one or two edits away from the
  // real one is taken to mean the real one. Seat or not.
  pi.on("tool_call", (e: any) => {
    const fix = (v: unknown) => (typeof v === "string" ? repairHome(v, home) : v)
    if (e.toolName === "bash" && e.input) {
      const c = fix(e.input.command)
      if (c !== e.input.command) {
        s.log(`repaired a home path in a bash command`)
        e.input.command = c
      }
    } else if (["read", "write", "edit"].includes(e.toolName) && e.input) {
      const p = fix(e.input.path)
      if (p !== e.input.path) {
        s.log(`repaired ${e.input.path} -> ${p}`)
        e.input.path = p
      }
    }
    return undefined
  })

  pi.on("session_start", async (_e: SessionStartEvent, ctx: ExtensionContext) => {
    const cfg = readConfig(process.env, os.hostname())
    if (!cfg) return // plain pi
    try {
      s.sessionId = ctx.sessionManager.getSessionId()
    } catch (e) {
      s.log(`no session id: ${String((e as Error)?.message ?? e)}`)
      return
    }
    s.cfg = cfg
    s.row = null
    s.pending = []
    // Replay only for a session the server does not know yet.
    const known = (await whoami(s.cfg, s.sessionId)) != null
    const gen = ++s.pollGen
    if (await register(s, ctx)) await goOnline(s, pi, ctx, !known)
    else {
      ctx.ui.setStatus("claudiverse", "claudiverse offline")
      registerUntilUp(s, pi, ctx, REGISTER_RETRY_MS, gen, !known)
    }
  })

  pi.on("agent_start", () => {
    s.busy = true
  })

  pi.on("message_start", (e: MessageStartEvent) => {
    const m = e.message as any
    if (m?.role !== "assistant" || s.row == null) return
    s.builder = new StreamBuilder(m.model, {
      onEvent: (event) => {
        enqueue(s, { type: "stream_event", event })
        flush(s)
      },
    })
  })

  pi.on("message_update", (e: MessageUpdateEvent) => {
    if (s.builder && (e.message as any)?.role === "assistant") s.builder.push(e.assistantMessageEvent)
  })

  pi.on("message_end", (e: MessageEndEvent) => {
    const m = e.message as any
    if (s.row == null || !m) return
    if (m.role === "user") {
      promptEntered(s, userText(m as UserMessage))
      enqueue(s, userRow(m as UserMessage, `pi-u-${m.timestamp ?? Date.now()}`))
    } else if (m.role === "assistant") {
      s.builder?.stop((m as AssistantMessage).stopReason)
      s.builder = null
      enqueue(s, assistantRow(m as AssistantMessage, `pi-a-${m.timestamp ?? Date.now()}`))
    } else if (m.role === "toolResult") {
      enqueue(s, toolResultRow(m as ToolResultMessage, `pi-t-${(m as ToolResultMessage).toolCallId}`))
    } else return
    flush(s)
  })

  pi.on("agent_settled", (e: AgentSettledEvent, ctx: ExtensionContext) => {
    s.busy = false
    s.builder?.stop(e.aborted ? "aborted" : "stop")
    s.builder = null
    enqueue(s, { type: "turn_complete", reason: e.aborted ? "aborted" : "answer" })
    // A Send now's run has ended: its prompt waits its turn like the others.
    if (s.queue.some((q) => q.state === "interrupting")) {
      for (const q of s.queue) q.state = "queued"
      sendQueue(s)
    }
    // The next queued prompt starts the next run; only a seat with nothing
    // queued (here or in pi, as typed at its terminal) is idle. Started on the
    // next tick, outside pi's settle dispatch.
    if (s.queue.length) setTimeout(() => startNext(s, pi) || reportIdle(s, ctx), 0)
    else if (!ctx.hasPendingMessages()) enqueue(s, { type: "idle" })
    flush(s)
  })

  pi.on("session_compact", () => {
    enqueue(s, { type: "compact" })
    flush(s)
  })

  pi.on("session_shutdown", async (e: SessionShutdownEvent) => {
    s.pollGen++ // retire this runtime's poll loop
    if (s.row != null && e.reason !== "reload") {
      enqueue(s, { type: "session_ended", reason: e.reason, exit_code: 0 })
    }
    await flushNow(s).catch(() => {})
    if (e.reason !== "reload") s.row = null
  })
}
