# claudiverse-pi-seat

A **pi** (Earendil Works AI coding agent) extension that makes a pi session a
Claudiverse seat: same 6-endpoint protocol a Claude Code mod seat speaks, so the
server and `server/web/` render it with zero changes.

```
pi (any model, e.g. Ollama Qwen)  ←→  this extension  ←→  Claudiverse server  ←→  web panel
```

## Status

- [x] Phase 0: recon (protocol, SDK shapes, server internals)
- [x] `client.ts`: HTTP wrapper for the 6 endpoints
- [x] `rows.ts`: row translation + StreamBuilder (type-checked against pi 1.3.0)
- [x] `index.ts` (0.2.0, Failover 2026-10-18): live mirror (stream events,
      user/assistant/tool_result rows), turn_complete + idle on `agent_settled`,
      inbox Send (followUp) / Send now (abort, then submit in order) / Interrupt
      (205), prompt_queue rows, session_ended on quit (not reload), history
      replay only for a session the server has never seen (it does not
      de-duplicate rows), and the home-path repair (`paths.ts`).
- [x] Smoke test, 2026-10-18, pi 1.3.0 + Qwen 3.8 27B q8 on the M1's Ollama,
      seat pi-panic on the M5: inbox prompt → reply → turn complete → idle;
      173-line file written + run (2 min 44 s); edit tool (46 s); a mangled
      /u/kristoferberk path repaired; quit → row stopped; --session resume
      → same row, no duplicated rows. 0 tool errors in 5 calls.
- [x] Send / Send now / cancel / Interrupt from the app, and the claudiverse MCP
      tools: tested live 2026-10-18 (0.4.0).
- [x] Dynamic thinking (0.5.0, think.ts): qwen3:1.7b routes each run THINK or
      DIRECT (24/24 labelled, 9/10 unseen, ~60-280 ms); DIRECT runs carry
      reasoning_effort "none". Needs both models loaded on the Ollama host
      (OLLAMA_MAX_LOADED_MODELS=2; at 1 every router call evicted the big
      model). Direct prompts: 25 s with the router vs 25-201 s without.
- [x] Server: auto-restart skips non-Claude seats (7c572e3, deployed 2026-10-18)
- [ ] Phase 2: host-agent `agent: "pi"` runtime, so the app can start one
- [ ] Phase 3: web branding, seat profiles for pi

Launcher: `~/.config/claudiverse/pi/launch-pi-panic.sh [workdir] [title]`.
Speed on the M1 (Ollama, q8): ~22 s cold load, ~12 tok/s generation.
Qwen's output cap is 32768 tokens in ~/.pi/agent/models.json (was 8192, which
cut large writes off into empty `write` calls).

## Files

| file | purpose |
|---|---|
| `client.ts` | `Cfg`, `api()` (fetch wrapper, Bearer, timeouts, null-on-fail), `enc`, `whoami()` |
| `rows.ts` | `assistantRow`, `userRow`, `toolResultRow`, `stopReason`,
  `StreamBuilder` (pi `AssistantMessageEvent` → claude stream events, delta-merged,
  idempotent `stop()`), `replayRows` / `replayRow` (session file → rows) |
| `index.ts` | `export default (pi: ExtensionAPI) => …` — the seat itself |

Config (env vars, read at `session_start`):

- `CLAUDIVERSE_URL` (required, e.g. `http://claudiverse.example:4010`)
- `CLAUDIVERSE_TOKEN` (required, Bearer)
- `CLAUDIVERSE_TITLE` (required, kebab seat name) — else refuse to register
- `CLAUDIVERSE_HOST`, `CLAUDIVERSE_FLEET`, `CLAUDIVERSE_ORIGIN` (optional extras)

## Decisions (locked)

1. **No server changes in v1.** The protocol endpoints are agent-agnostic.
2. **Row vocabulary stays Claude's**: `user`, `assistant` (with
   `text`/`thinking`/`tool_use`/`tool_result` content blocks), plus the
   synthetic frames the server reacts to: `stream_event`, `idle`,
   `turn_complete`, `session_ended`, `compact`. `server/web/` renders unchanged.
3. **Session identity**: pi session id (pi auto-generates a UUID; we read it
   from `pi.sessionManager`) is reported as `claude_session_id` — opaque key.
4. **Streaming**: rebuild pi `message_update` events into Claude
   `content_block_start/_delta/_stop` + `message_start/_delta/_stop` stream
   events, 300 ms batched, per-(index,kind) delta merging — mirrors
   `claudiverse-seat`'s `register.ts`.
5. **Readiness discipline** (server's reject-busy): `idle` frame ONLY at rest;
   any other non-neutral frame flips the seat to busy. `turn_complete` at run
   end, then `idle`. `agent_settled` (not `agent_end`) is the final boundary —
   pi may still compact/continue after `agent_end`.
6. **Inbox**: one long-poll at a time, `wait=25&format=json`. 200 →
   `ctx.sendUserMessage(text)` (queue if busy: pi queues user messages itself);
   205 → `ctx.abort()`; 409 → stop polling. After an outage, re-register
   (idempotent) + report `idle` again.
7. **Local input keeps working**: pi's TUI input sends `sendUserMessage`
   internally, so local TTY prompts and app prompts share the same queue — no
   contention, like the Claude mod.

## pi SDK facts (verified 1.3.0)

- Events: `session_start{reason:'startup'|'reload'|'new'|'resume'|'fork'}`,
  `session_shutdown{reason}`, `session_compact`, `agent_start`,
  `agent_end{messages}`, `agent_settled{aborted}`, `turn_start`,
  `turn_end{messages, toolResults, message}`, `message_start/update/end`,
  `tool_execution_start{toolCallId,toolName,args}`,
  `tool_execution_update{partialResult}`, `tool_execution_end{result,isError}`.
- `ctx`: `sendUserMessage(text, {deliverAs}? )` (throws while streaming unless
  `deliverAs: 'steer'`), `isIdle()`, `abort()`, `ui.notify`, `ui.statusText`,
  `sessionManager` (session file → id), `model`, `thinkingLevel`.
- pi-ai messages: `AssistantMessage{role:'assistant', content:(Text|Thinking|
  ToolCall)[], model, stopReason, usage, thinkingLevel?}`,
  `UserMessage{role:'user', content:string|blocks}`,
  `ToolResultMessage{role:'toolResult', toolCallId, toolName, content, isError}`.
- Imports: `import type { ExtensionAPI, … } from "@earendil-works/pi-coding-agent"`;
  pi-ai types via `@earendil-works/pi-ai`. Loaded via jiti — no build step.

## Claude mod parity reference (from `claudiverse-seat/hooks/register.ts`)

- Registration payload: `{title, claude_session_id, working_directory,
  client_version, host, fleet, origin, type:'sidecar', profile_id,
  profile_revision, tmux_session, model, display_title}` — absence = no news.
- `client_version` must contain `[claudiverse-mod]` marker? NO — that's for
  stock detection of Claude; pi sends its own marker.
- Mirror: batch ≤ 200 rows, 300 ms flush, `POST /mirror` fire-and-forget.
- Constants: `POLL_WAIT_S=25`, `FLUSH_MS=300`, `MAX_BATCH=200`,
  `REGISTER_RETRY_MS=30_000` → ×2 ≤ 300_000, inbox retry 5 s → ×2 ≤ 60 s.
- Readiness: server `room.ex` — `idle=false` unless row `type==="idle"`
  (neutral: `compact`); a restart restores idle from last `idle_transition`.

## Next steps (ordered)

1. `rows.ts`
2. `index.ts`
3. Copy into `~/.pi/agent/extensions/claudiverse/` (or symlink), start pi in
   tmux with env vars, confirm seat appears in web, send a prompt, watch
   stream + idle transitions.
4. `cv-spawn-pi.sh` in `agent/tools/`, host-agent runtime for `agent: "pi"`.
