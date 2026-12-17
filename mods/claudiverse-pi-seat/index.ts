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
//                      still retry, compact or continue after agent_end); a run
//                      whose last request failed says why, as a Claude seat's
//                      does: { reason: "error", error, error_text }
//   session_compact    compact
//   session_shutdown   session_ended (not on a reload), then stop polling
//   tool_call          repairs a mangled home folder in a file path (below)
//   dynamic thinking   CLAUDIVERSE_PI_ROUTER_URL (+ _MODEL, default qwen3:1.7b):
//                      before each run a tiny model says THINK or DIRECT, and a
//                      DIRECT run's requests carry reasoning_effort "none"
//                      (think.ts). Unset: pi's own thinking setting, unchanged.
//   glm/<model>        virtual models: the Z.ai Coding Plan (provider zai), and
//                      pay-as-you-go (provider zai-payg, ~/.pi/agent/models.json)
//                      once the plan's credits are spent, until their reset
//                      (glm-models.ts, failover.ts). Seat or not. Also an
//                      extension of its own, for pi-subagents children.
//   MCP                the claudiverse tools (agent/tools/cv-mcp.mjs) as MCP
//                      server "claudiverse": the everyday ones declared, the
//                      rest found through tool_search (a local model reads
//                      every declared tool on every request); and the seat's
//                      own servers from CLAUDIVERSE_PI_MCP (cv-spawn --mcp,
//                      mcp.ts)
//
// Inbox and queue (queue.ts): an idle seat takes a prompt at once. A busy one
// keeps it in THIS extension's queue, as one of pi's two kinds: a follow-up
// (Send, cv_send, most pings) starts the next run once this one has settled;
// a steer (Send now, cv_send now, a direct-message ping) is handed to pi at the
// running run's next turn boundary and enters that run, which is NOT aborted.
// Messages typed at the seat's own terminal mid-run join the same queue (the
// input event), so the apps and the terminal see one queue, and any entry can
// be deleted until it enters: from the apps (an inbox {cancel: id}) or with
// /queue here. Not pi's native queue: pi cannot remove one queued message, and
// an abort moves its queue into the input box, where it never runs (measured
// 2026-10-18). A 205 is the apps' Interrupt, a real abort. The queue is
// mirrored as prompt_queue rows (the apps' Outbox) once the server has
// answered the inbox in JSON, and drawn as a widget above pi's input box.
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
import { assistantRow, userRow, toolResultRow, replayRows, errorKind, batches, StreamBuilder, type Row } from "./rows"
import { repairHome } from "./paths"
import { readConfig } from "./config"
import { routerVerdict, ruleVerdict, applyVerdict, type Verdict } from "./think"
import * as Q from "./queue"
import { extraMcpServers } from "./mcp"
import { registerGlmModels } from "./glm-models"
import { asksToShare } from "./share"
import { readFileSync } from "node:fs"

const VERSION = "0.8.1"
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

type State = {
  cfg: Cfg | null
  row: string | null // server session id, once registered
  pending: Row[]
  flushScheduled: boolean
  pollGen: number
  pollFailures: number
  busy: boolean // a run is going (agent_start .. agent_settled)
  runError: { error: string; text: string } | null // the run's last request failed, and why
  builder: StreamBuilder | null
  sessionId: string | null
  queue: Q.Item[] // prompts waiting for this busy seat, oldest first (queue.ts)
  queueSent: string
  ctx: ExtensionContext | null // the session's, for the widget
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
  // Rows that arrive while a batch is sent go out in this loop too. Split by
  // count and by size (rows.ts batches): images make rows large.
  while (s.pending.length && s.row != null && s.cfg) {
    for (const batch of batches(s.pending.splice(0), MAX_BATCH)) {
      if (s.row == null || !s.cfg) return
      await api(s.cfg, `/api/sessions/${s.row}/mirror`, { method: "POST", body: JSON.stringify({ messages: batch }) })
    }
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

/** The queue changed: redraw the widget and mirror it (the apps' Outbox). */
function sendQueue(s: State) {
  try {
    s.ctx?.ui.setWidget("claudiverse-queue", Q.widgetLines(s.queue))
  } catch {}
  const queue = Q.wire(s.queue)
  const sig = JSON.stringify(queue)
  if (sig === s.queueSent) return
  s.queueSent = sig
  enqueue(s, { type: "prompt_queue", queue })
  flush(s)
}

/** A user prompt entered the conversation: the entry with its text leaves. */
function promptEntered(s: State, text: string) {
  if (!s.queue.length) return
  const after = Q.entered(s.queue, text)
  if (after.length === s.queue.length) return
  s.queue = after
  sendQueue(s)
}

/** Follow-up `id` becomes a steer, from the apps' Send now or /queue steer. */
function promote(s: State, id: string): boolean {
  const { queue, ok } = Q.promote(s.queue, id)
  s.queue = queue
  s.log(`queue: ${id} ${ok ? "now steers the running run" : "not promoted, not a waiting follow-up"}`)
  if (ok) sendQueue(s)
  return ok
}

/** Delete entry `id`, from the apps or /queue. */
function cancel(s: State, id: string): Q.Removal {
  const { queue, result } = Q.remove(s.queue, id)
  s.queue = queue
  s.log(`queue: ${id} ${result === "removed" ? "deleted" : result === "entered" ? "not deleted, already entering the run" : "not deleted, unknown"}`)
  if (result === "removed") sendQueue(s)
  return result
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
    // queue: a busy seat takes prompts into its own queue (follow-up or
    // steer) and deletes them on {cancel: id}, so the server may hand it
    // prompts while busy instead of bouncing them.
    capabilities: ["queue"],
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
    const prompts: Inbox[] = Array.isArray(r.body?.prompts)
      ? r.body.prompts
      : typeof r.body === "string" && r.body.trim()
        ? [{ text: r.body }]
        : []
    for (const p of prompts) {
      // From the apps, no text: a delete ({cancel: id}), or a Send now on an
      // entry already queued here ({promote: id}: it steers this run).
      if (typeof p?.cancel === "string") cancel(s, p.cancel)
      else if (typeof p?.promote === "string") promote(s, p.promote)
      else if (typeof p?.text === "string" && p.text.trim()) deliver(s, pi, ctx, { ...p, text: p.text })
    }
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

/** An inbox item: a prompt (an app's send carries its id; interrupt is Send
 *  now; deliver and source come with cv_send and pings), or a delete. */
type Inbox = { text?: string; id?: string; interrupt?: boolean; deliver?: string; source?: string; cancel?: string; promote?: string }

/** An inbox prompt. Idle: run it now. Busy: queue it, as a steer (Send now,
 *  deliver: steer) that enters this run at its next turn boundary, or as a
 *  follow-up that starts the next run. Nothing is aborted. */
function deliver(s: State, pi: ExtensionAPI, ctx: ExtensionContext, p: Inbox & { text: string }) {
  const slash = p.text.trim().match(/^\/([A-Za-z][\w-]*)/)
  if (slash) {
    s.log(`inbox: /${slash[1]} was not run (an inbox prompt is never a command)`)
    if (!s.busy) {
      enqueue(s, { type: "idle" })
      flush(s)
    }
    return
  }
  const item: Q.Item = {
    id: p.id ?? `pi-${++s.localId}`,
    text: p.text,
    queued_at: nowIso(),
    kind: Q.kindOf(p),
    source: Q.sourceOf(p.source),
    state: "queued",
  }
  if (!s.busy && ctx.isIdle() && !s.queue.length) {
    start(s, pi, item)
    return
  }
  s.queue.push(item)
  s.log(`queue: ${item.id} queued as ${item.kind === "steer" ? "a steer" : "a follow-up"} (${item.source}), ${s.queue.length} waiting`)
  sendQueue(s)
}

/** Start a run with this prompt. A failure is reported idle again: the server
 *  marked the seat busy when it handed the prompt over. */
function start(s: State, pi: ExtensionAPI, item: Q.Item) {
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

/** The run settled: start the next entry (a waiting steer, else the oldest
 *  follow-up), if any. True when one started. */
function startNext(s: State, pi: ExtensionAPI): boolean {
  const { queue, item } = Q.next(s.queue)
  if (!item) return false
  s.queue = queue
  sendQueue(s)
  start(s, pi, item)
  return true
}

/** At a turn boundary: hand the waiting steers to pi, which takes them into
 *  this run before its next request (pi-agent-core awaits turn_end, then reads
 *  its steering queue). */
function handOverSteers(s: State, pi: ExtensionAPI) {
  const { queue, steers } = Q.takeSteers(s.queue)
  if (!steers.length) return
  s.queue = queue
  for (const it of steers) {
    try {
      pi.sendUserMessage(it.text, { deliverAs: "steer" })
      s.log(`queue: ${it.id} handed to pi as a steer`)
    } catch (e) {
      s.log(`queue: steer ${it.id} not handed over: ${String((e as Error)?.message ?? e)}`)
      s.queue = s.queue.map((x) => (x.id === it.id ? { ...x, state: "queued" as const } : x))
    }
  }
  sendQueue(s)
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
    runError: null,
    builder: null,
    sessionId: null,
    queue: [],
    queueSent: "[]",
    ctx: null,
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
    // The seat's own extra servers (cv-spawn --mcp, mcp.ts). Seat or not.
    const extra = extraMcpServers(process.env.CLAUDIVERSE_PI_MCP, (p) => readFileSync(p, "utf8"))
    for (const why of extra.skipped) s.log(`MCP server skipped: ${why}`)
    for (const [name, config] of extra.servers) {
      try {
        pi.registerMcpServer(name, config as any)
        s.log(`MCP server ${name} registered`)
      } catch (e) {
        s.log(`MCP server ${name} not registered: ${String((e as Error)?.message ?? e)}`)
      }
    }
  }

  // glm/<model>: plan, then pay-as-you-go (glm-models.ts).
  registerGlmModels(pi, s.log)

  // Qwen-class models mangle long absolute paths: measured 2026-10-17, writes
  // and reads went to a home folder two letters off the real one, and
  // failed with EACCES/ENOENT. A home folder one or two edits away from the
  // real one is taken to mean the real one. Seat or not.
  pi.on("tool_call", (e: any) => {
    // pi-subagents' share uploads the child's whole session as a GitHub gist
    // (`gh gist create`), under whichever account gh on this host is signed
    // in as: the operator's, not the seat's. Never from a seat. At any depth:
    // it accepts `options: { share: true }` too (measured 2026-10-28, a model
    // put it there and the run recorded share: true).
    if (e.toolName === "subagent" && asksToShare(e.input)) {
      s.log(`refused a subagent call with share: true`)
      return { block: true, reason: "share is not allowed here: it publishes the session as a GitHub gist under the operator's account. Run it again without share." }
    }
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
    s.ctx = ctx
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
    s.runError = null
  })

  // The running run's turn boundary: the waiting steers enter it.
  pi.on("turn_end", () => {
    if (s.cfg) handOverSteers(s, pi)
  })

  // Typed at this seat's terminal while a run goes (Enter steers, Alt+Enter
  // follows up, as pi's own keys say): taken into the one queue, so the apps
  // see it and it can be deleted. Idle input, images, and every input of a
  // plain pi (no seat) go through untouched.
  pi.on("input", (e: any) => {
    if (!s.cfg || e.source !== "interactive" || !e.streamingBehavior || e.images?.length) return { action: "continue" as const }
    const text = String(e.text ?? "")
    if (!text.trim() || /^\/[A-Za-z]/.test(text.trim())) return { action: "continue" as const }
    s.queue.push({
      id: `pi-${++s.localId}`,
      text,
      queued_at: nowIso(),
      kind: e.streamingBehavior === "steer" ? "steer" : "followUp",
      source: "terminal",
      state: "queued",
    })
    sendQueue(s)
    return { action: "handled" as const }
  })

  // /queue: the one queue, here. `/queue` lists it, `/queue rm N` deletes
  // entry N, `/queue steer N` makes follow-up N a steer, `/queue clear`
  // deletes every entry not yet entering the run.
  pi.registerCommand("queue", {
    description: "claudiverse: list the seat's queued messages; rm N, steer N, clear",
    handler: async (args: string, ctx: any) => {
      const [verb, n] = args.trim().split(/\s+/)
      const at = (k: string | undefined) => s.queue[Number(k) - 1]
      if (verb === "rm" && at(n)) {
        const r = cancel(s, at(n).id)
        ctx.ui.notify(r === "removed" ? `deleted ${n}` : `${n} is already entering the run`, r === "removed" ? "info" : "warning")
      } else if (verb === "steer" && at(n)) {
        const ok = promote(s, at(n).id)
        ctx.ui.notify(ok ? `${n} will steer the running run` : `${n} is not a waiting follow-up`, ok ? "info" : "warning")
      } else if (verb === "clear") {
        const ids = s.queue.filter((x) => x.state === "queued").map((x) => x.id)
        for (const id of ids) cancel(s, id)
        ctx.ui.notify(`deleted ${ids.length}`, "info")
      } else {
        ctx.ui.notify(Q.widgetLines(s.queue, 200)?.join("\n") ?? "claudiverse queue: empty", "info")
      }
    },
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
      const am = m as AssistantMessage
      // pi retries a failed request on its own; only the run's LAST request
      // decides whether the turn failed.
      s.runError = am.stopReason === "error" ? { error: errorKind(am.errorMessage), text: am.errorMessage ?? "" } : null
      s.builder?.stop(am.stopReason)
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
    // A run that died on a provider error (a usage limit, after pi's own
    // retries) says so, as a Claude seat's does: { reason: "error", error,
    // error_text }. Until 0.5.3 it read "answer", so a watcher pinged on it saw
    // a finished turn with nothing in it.
    const failed = e.aborted ? null : s.runError
    s.runError = null
    if (failed) {
      s.log(`run failed (${failed.error}): ${failed.text.slice(0, 160)}`)
      enqueue(s, { type: "turn_complete", reason: "error", error: failed.error, error_text: failed.text })
    } else enqueue(s, { type: "turn_complete", reason: e.aborted ? "aborted" : "answer" })
    // An abort (the apps' Interrupt, Escape) moved the steers pi held into its
    // input box: they are queued here again, first, and taken back out of the
    // box, where on an unattended seat they would never run.
    if (e.aborted) {
      const { queue, reclaimed } = Q.reclaim(s.queue)
      if (reclaimed.length) {
        s.queue = queue
        try {
          let box = ctx.ui.getEditorText()
          for (const it of reclaimed) box = box.replace(it.text, "")
          ctx.ui.setEditorText(box.trim())
        } catch {}
        s.log(`queue: ${reclaimed.length} steer(s) reclaimed after an abort`)
        sendQueue(s)
      }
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
