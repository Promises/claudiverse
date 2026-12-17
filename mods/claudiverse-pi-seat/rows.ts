// pi → Claudiverse row translation.
//
// The seat protocol speaks Claude Code content-block vocabulary — that is all
// the web panel and the server know. This module turns pi's messages and
// stream events into the rows a mod seat mirrors:
//
//   { type: "user"      | ..., uuid, timestamp, message: { role, content } }
//   { type: "assistant" | ..., uuid, timestamp, model?, effort?, message: … }
//   { type: "stream_event", event: <claude stream event> }
//   { type: "idle" | "turn_complete" | "session_ended" | "compact", … }
//
// Pure functions, no fetch, no state of their own but the StreamBuilder.

import type {
  AssistantMessage,
  AssistantMessageEvent,
  ImageContent,
  StopReason,
  TextContent,
  ThinkingContent,
  ToolCall,
  ToolResultMessage,
  UserMessage,
} from "@earendil-works/pi-ai"

export type Row = Record<string, unknown>

const uid = (): string =>
  (globalThis.crypto?.randomUUID?.() ??
    Math.random().toString(36).slice(2) + Date.now().toString(36))


/**
 * pi's StopReason → the stop_reason string the Claude vocabulary carries.
 * The web only reads it off stream events, so a loose mapping is fine;
 * anything unknown stays close to its pi name rather than inventing.
 */
export function stopReason(sr: StopReason | string | undefined): string {
  switch (sr) {
    case 'stop':
      return 'end_turn'
    case 'toolUse':
      return 'tool_use'
    case 'length':
      return 'max_tokens'
    case 'aborted':
      return 'stop' // closest Claude analogue: the user ended it
    case 'error':
      return 'stop'
    case 'deferred':
      return 'end_turn'
    default:
      return sr ? String(sr) : 'end_turn'
  }
}

/**
 * A failed request's error message → the `error` kind a Claude seat's
 * turn_complete carries (Claude Code's StopFailure vocabulary). pi puts the
 * HTTP status first: measured 2026-10-25 on Z.ai's 5-hour limit,
 * `429: {"code":"1308","message":"Usage limit reached for 5 hour. ..."}`.
 */
export function errorKind(message: string | undefined): string {
  const m = (message ?? '').trim()
  const status = Number(m.match(/^(\d{3})\b/)?.[1])
  if (status === 429 || /rate.?limit|usage limit|quota/i.test(m)) return 'rate_limit'
  if (status === 401 || status === 403) return 'authentication_failed'
  if (status === 402) return 'billing_error'
  if (status >= 500) return 'server_error'
  return 'unknown'
}

/**
 * The largest image a mirror row carries inline, in base64 characters. The
 * server takes a JSON body of at most 8 MB (Plug's default) and moves each
 * inline image into its file store (SeatFiles), where the apps fetch it; a
 * bigger one is named instead of sent, so its whole batch is not refused.
 */
export const MAX_IMAGE_B64 = 6_000_000

/**
 * pi ImageContent → the Claude image block the apps render (Claude Code's
 * own shape for a Read of a picture). Measured 2026-10-27: a pi seat's Read
 * of a PNG showed in the Android app as "[image image]".
 */
export function imageBlock(b: ImageContent): Record<string, unknown> {
  const mediaType = b.mimeType || 'image/png'
  if (typeof b.data !== 'string' || !b.data) return { type: 'text', text: '[image]' }
  if (b.data.length > MAX_IMAGE_B64)
    return { type: 'text', text: `[image ${mediaType}, ${Math.round((b.data.length * 3) / 4 / 1024)} KB: too large to mirror]` }
  return { type: 'image', source: { type: 'base64', media_type: mediaType, data: b.data } }
}

/** pi AssistantMessage content block → Claude content block. */
function assistantBlock(b: TextContent | ThinkingContent | ToolCall): Record<string, unknown> {
  if (b.type === 'text') return { type: 'text', text: b.text ?? '' }
  if (b.type === 'thinking')
    return b.redacted
      ? { type: 'thinking', thinking: '[redacted]' }
      : { type: 'thinking', thinking: b.thinking ?? '' }
  // toolCall
  return { type: 'tool_use', id: b.id, name: b.name, input: b.arguments ?? {} }
}

/**
 * The finished assistant message as one mirror row. Carries model and the
 * thinking level it ran at, the way a mod's assistant rows do — the web shows
 * both on the seat, and the server extracts the model from its replies.
 *
 * A failed request (stopReason "error") comes from pi with EMPTY content and
 * the reason in errorMessage; mirrored as-is it was a blank row, and a seat
 * that hit its provider's limit looked like one that answered nothing. It is
 * mirrored the way Claude Code writes its own: an "API Error: …" text block
 * and isApiErrorMessage.
 */
export function assistantRow(msg: AssistantMessage, uuid?: string, timestamp?: string): Row {
  const content = (msg.content ?? []).map(assistantBlock)
  const failed = msg.stopReason === 'error' && msg.errorMessage ? msg.errorMessage : undefined
  if (failed) content.push({ type: 'text', text: `API Error: ${failed}` })
  const row: Row = {
    type: 'assistant',
    uuid: uuid ?? uid(),
    timestamp: timestamp ?? new Date(msg.timestamp ?? Date.now()).toISOString(),
    message: {
      role: 'assistant',
      content,
    },
  }
  if (failed) {
    row.isApiErrorMessage = true
    row.error = errorKind(failed)
  }
  if (msg.model) (row.message as any).model = msg.model
  const effort = msg.thinkingLevel ?? msg.providerThinkingLevel
  if (effort) row.effort = effort
  return row
}

/** The user's own prompt as a row. pi's content is string or text blocks. */
export function userRow(msg: UserMessage, uuid?: string, timestamp?: string): Row {
  const content: unknown = typeof msg.content === 'string'
    ? msg.content
    : (msg.content ?? []).map((b) => (b.type === 'text' ? { type: 'text', text: b.text ?? '' } : imageBlock(b as ImageContent)))
  return {
    type: 'user',
    uuid: uuid ?? uid(),
    timestamp: timestamp ?? new Date(msg.timestamp ?? Date.now()).toISOString(),
    message: { role: 'user', content },
  }
}

/**
 * Tool results come back on the USER turn in Claude's vocabulary — as
 * tool_result blocks inside one user row per result. The web renders a
 * "Tool result" fold for exactly this shape, keyed by tool_use_id.
 */
export function toolResultRow(msg: ToolResultMessage, uuid?: string): Row {
  const blocks = msg.content ?? []
  const text = blocks
    .filter((b) => b.type === 'text')
    .map((b) => (b as { text?: string }).text ?? '')
    .join('\n')
  const images = blocks.filter((b) => b.type === 'image').map((b) => imageBlock(b as ImageContent))
  // A result with pictures is a list of blocks, as Claude Code records a Read
  // of an image; one without stays a plain string.
  const content: unknown = images.length ? [...(text ? [{ type: 'text', text }] : []), ...images] : text
  return {
    type: 'user',
    uuid: uuid ?? uid(),
    timestamp: new Date(msg.timestamp ?? Date.now()).toISOString(),
    message: {
      role: 'user',
      content: [
        {
          type: 'tool_result',
          tool_use_id: msg.toolCallId,
          content,
          ...(msg.isError ? { is_error: true } : {}),
        },
      ],
    },
  }
}

export interface StreamHooks {
  onEvent: (event: Record<string, unknown>) => void
}

/**
 * Rebuilds pi's incremental AssistantMessageEvents into Claude's raw stream
 * events (the API vocabulary the server's stream_event rows carry):
 *   message → message_start, content_block_start/_delta/_stop,
 *             message_delta, message_stop
 * One instance per assistant message. Deltas of the same (index, kind) are
 * merged into the previous pending row, the way the Claude mod's
 * streamDelta does, so a streamed answer is a few mirror rows, not one per
 * token.
 */
export class StreamBuilder {
  private hooks: StreamHooks
  private started = false
  private stopped = false
  private open = new Set<number>()

  // Merge state for the most recent pending rows, in emission order.
  private last: { type: string; index?: number; delta?: Record<string, unknown> } | null = null

  constructor(model: string | undefined, hooks: StreamHooks) {
    this.model = model
    this.hooks = hooks
  }
  private model: string | undefined

  private emit(e: Record<string, unknown>) {
    // Same-kind delta on the same index: append to the previous row.
    if (
      this.last &&
      this.last.type === 'content_block_delta' &&
      e.type === 'content_block_delta' &&
      this.last.index === (e as any).index &&
      (this.last.delta as any)?.type === (e.delta as any)?.type
    ) {
      const prev = this.last.delta as any
      const next = e.delta as any
      for (const k of Object.keys(next))
        if (k !== 'type' && typeof next[k] === 'string') prev[k] += next[k]
      return
    }
    this.last = { type: e.type as string, index: (e as any).index, delta: e.delta as Record<string, unknown> | undefined }
    this.hooks.onEvent(e)
  }

  private start(model?: string) {
    if (this.started) return
    this.started = true
    this.hooks.onEvent({
      type: 'message_start',
      message: { role: 'assistant', model: model ?? this.model, content: [] },
    })
  }

  /** Feed one pi assistant-message stream event. */
  push(ev: AssistantMessageEvent) {
    const idx = (ev as any).contentIndex as number | undefined
    const partial = (ev as any).partial as AssistantMessage | undefined
    switch (ev.type) {
      case 'start':
        this.start(partial?.model)
        break
      case 'text_start':
      case 'thinking_start': {
        this.start(partial?.model)
        if (idx === undefined || this.open.has(idx)) break
        this.open.add(idx)
        this.emit(
          ev.type === 'text_start'
            ? { type: 'content_block_start', index: idx, content_block: { type: 'text', text: '' } }
            : { type: 'content_block_start', index: idx, content_block: { type: 'thinking', thinking: '' } },
        )
        break
      }
      case 'text_delta':
        if (idx !== undefined)
          this.emit({ type: 'content_block_delta', index: idx, delta: { type: 'text_delta', text: ev.delta ?? '' } })
        break
      case 'thinking_delta':
        if (idx !== undefined)
          this.emit({
            type: 'content_block_delta',
            index: idx,
            delta: { type: 'thinking_delta', thinking: ev.delta ?? '' },
          })
        break
      case 'text_end':
      case 'thinking_end':
      case 'toolcall_end':
        if (idx !== undefined) {
          this.open.delete(idx)
          this.emit({ type: 'content_block_stop', index: idx })
        }
        break
      case 'toolcall_start': {
        this.start(partial?.model)
        if (idx === undefined || this.open.has(idx)) break
        this.open.add(idx)
        const tc = (partial?.content?.[idx] as ToolCall | undefined)
        this.emit({
          type: 'content_block_start',
          index: idx,
          content_block: { type: 'tool_use', id: tc?.id, name: tc?.name, input: {} },
        })
        break
      }
      case 'toolcall_delta':
        if (idx !== undefined)
          this.emit({
            type: 'content_block_delta',
            index: idx,
            delta: { type: 'input_json_delta', partial_json: ev.delta ?? '' },
          })
        break
      case 'done':
        this.stop(ev.reason)
        break
      case 'error':
        this.stop('stop', ev.error?.errorMessage)
        break
    }
  }

  /** message_delta + message_stop; safe to call when 'done' already fired. */
  stop(reason: StopReason | string | undefined, error?: string) {
    if (this.stopped) return
    this.stopped = true
    for (const i of this.open) this.emit({ type: 'content_block_stop', index: i })
    this.open.clear()
    const d: Record<string, unknown> = { stop_reason: stopReason(reason) }
    if (error) d.error_message = error
    this.emit({ type: 'message_delta', delta: d })
    this.emit({ type: 'message_stop' })
    this.last = null
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Replay: mirror the transcript a resumed/forked session already has.
//
// The web renders only the rows that arrive; a pi session that resumes with a
// history would otherwise open in the panel empty. We walk the session
// manager's entries in file order and turn each stored message into the same
// rows the live path emits. Uuids are derived from the entry id (deterministic
// across reconnects of the same session file), so a replay never produces a
// SECOND copy under a different key if the server replays its own buffer.
// ─────────────────────────────────────────────────────────────────────────────

export interface EntryLike {
  type: string
  id: string
  timestamp: string
  parentId: string | null
  // Only present on "message" entries; kept loose on purpose — index.ts holds
  // the real ReadonlySessionManager and passes entries through as-is.
  message?: UserMessage | AssistantMessage | ToolResultMessage | Record<string, unknown>
}

/** Session entry → zero or one mirror rows. Order: file order. */
export function replayRow(e: EntryLike): Row | null {
  if (e.type !== 'message' || !e.message) return null
  const m = e.message as { role?: string }
  const ts = e.timestamp ? new Date(e.timestamp).toISOString() : undefined
  try {
    if (m.role === 'user') {
      const msg = m as UserMessage
      if (typeof msg.content !== 'string' && Array.isArray(msg.content)
          && (msg.content as any[]).some((b) => b?.type === 'toolResult'))
        return null // not the actual vocabulary here; guard, then fall through
      return userRow(msg, `pi-${e.id}`, ts)
    }
    if (m.role === 'assistant') return assistantRow(m as AssistantMessage, `pi-${e.id}`, ts)
    if (m.role === 'toolResult') return toolResultRow(m as unknown as ToolResultMessage, `pi-${e.id}`)
  } catch {
    // A malformed entry must not kill the replay — skip it like the TUI does.
    return null
  }
  return null
}

/**
 * Rows split into mirror batches of at most `maxRows` rows and about
 * `maxBytes` of JSON each, in order: a batch with a few screenshots would
 * otherwise pass the server's 8 MB body limit and be refused whole. A single
 * row over `maxBytes` goes alone.
 */
export function batches(rows: Row[], maxRows = 200, maxBytes = 6_500_000): Row[][] {
  const out: Row[][] = []
  let cur: Row[] = []
  let size = 0
  for (const r of rows) {
    const n = JSON.stringify(r).length
    if (cur.length && (cur.length >= maxRows || size + n > maxBytes)) {
      out.push(cur)
      cur = []
      size = 0
    }
    cur.push(r)
    size += n
  }
  if (cur.length) out.push(cur)
  return out
}

/** All replay rows for a session, in file order. */
export function replayRows(entries: EntryLike[]): Row[] {
  return entries.map(replayRow).filter((r): r is Row => r != null)
}
