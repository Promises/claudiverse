// The seat's one message queue: every prompt waiting for a busy pi seat, from
// the apps (Send, Send now), cv_send, pings and the seat's own terminal.
//
// pi has two kinds of waiting message, and so does this queue:
//   followUp  runs when the current run has settled, in arrival order
//   steer     enters the RUNNING run at its next turn boundary (after the
//             current tool calls), without aborting it
//
// It is kept here rather than in pi's native queue because pi can neither
// remove one queued message (only clear them all) nor keep them through an
// abort: an abort moves its queued messages into the input box, where on an
// unattended seat they never run (measured 2026-10-18). A steer is handed to
// pi only at a turn boundary (index.ts, turn_end), so until then it can be
// deleted like any other entry.
//
// Pure: no pi, no fetch. index.ts holds the State and calls these.

export type Kind = "steer" | "followUp"
export type Source = "app" | "cv" | "ping" | "terminal"

export type Item = {
  id: string
  text: string
  queued_at: string
  kind: Kind
  source: Source
  /** queued: waiting here, deletable. steering: handed to pi, entering the run. */
  state: "queued" | "steering"
}

/** An inbox item's kind: a Send now (interrupt) or `deliver: "steer"` steers. */
export function kindOf(p: { interrupt?: boolean; deliver?: unknown }): Kind {
  return p.interrupt === true || p.deliver === "steer" ? "steer" : "followUp"
}

export function sourceOf(v: unknown): Source {
  return v === "cv" || v === "ping" || v === "terminal" ? v : "app"
}

export type Removal = "removed" | "entered" | "unknown"

/**
 * Delete one entry. Only a queued one can go: a steering entry is already
 * pi's and enters the run at the current boundary ("entered"), as does one
 * that is no longer listed because it ran.
 */
export function remove(q: Item[], id: string): { queue: Item[]; result: Removal } {
  const i = q.findIndex((x) => x.id === id)
  if (i < 0) return { queue: q, result: "unknown" }
  if (q[i].state !== "queued") return { queue: q, result: "entered" }
  return { queue: [...q.slice(0, i), ...q.slice(i + 1)], result: "removed" }
}

/** A queued follow-up becomes a steer (the terminal's /queue steer, an app's Send now on a queued entry). */
export function promote(q: Item[], id: string): { queue: Item[]; ok: boolean } {
  const it = q.find((x) => x.id === id && x.state === "queued")
  if (!it || it.kind === "steer") return { queue: q, ok: false }
  return { queue: q.map((x) => (x === it ? { ...x, kind: "steer" } : x)), ok: true }
}

/** At a turn boundary: the queued steers, oldest first, now marked steering. */
export function takeSteers(q: Item[]): { queue: Item[]; steers: Item[] } {
  const steers = q.filter((x) => x.kind === "steer" && x.state === "queued")
  if (!steers.length) return { queue: q, steers }
  return { queue: q.map((x) => (steers.includes(x) ? { ...x, state: "steering" } : x)), steers }
}

/**
 * The run settled: the entry to start the next run with. Steers go first (a
 * steer that missed its boundary is still the most urgent), then follow-ups,
 * each in arrival order. Entries still steering are not taken: pi has them.
 */
export function next(q: Item[]): { queue: Item[]; item: Item | null } {
  const queued = q.filter((x) => x.state === "queued")
  const item = queued.find((x) => x.kind === "steer") ?? queued[0] ?? null
  return { queue: item ? q.filter((x) => x !== item) : q, item }
}

/**
 * An abort: pi moved the steers it held into its input box, so they are ours
 * again, queued, ahead of the rest. Returns them, so the caller can take them
 * back out of the input box.
 */
export function reclaim(q: Item[]): { queue: Item[]; reclaimed: Item[] } {
  const reclaimed = q.filter((x) => x.state === "steering")
  if (!reclaimed.length) return { queue: q, reclaimed }
  const back = reclaimed.map((x) => ({ ...x, state: "queued" as const }))
  return { queue: [...back, ...q.filter((x) => x.state !== "steering")], reclaimed }
}

/** A user message entered the conversation: the entry with its text leaves (steering first, then queued). */
export function entered(q: Item[], text: string): Item[] {
  const t = text.trim()
  if (!t) return q
  const same = (x: Item) => x.text.trim() === t || t.includes(x.text.trim())
  const hit = q.find((x) => x.state === "steering" && same(x)) ?? q.find((x) => x.state === "queued" && same(x))
  return hit ? q.filter((x) => x !== hit) : q
}

/** The prompt_queue row's entries (the apps' Outbox). */
export function wire(q: Item[]) {
  return q.map(({ id, text, queued_at, kind, source, state }) => ({ id, text, queued_at, kind, source, state }))
}

/** The widget above pi's input box: one line per entry, numbered as /queue numbers them. */
export function widgetLines(q: Item[], width = 100): string[] | undefined {
  if (!q.length) return undefined
  const head = `claudiverse queue: ${q.length} waiting · /queue to list, rm N, steer N`
  return [
    head,
    ...q.map((x, i) => {
      const tag = x.state === "steering" ? "steering" : x.kind === "steer" ? "steer" : "follow-up"
      const line = `${i + 1}. [${tag} · ${x.source}] ${x.text.replace(/\s+/g, " ")}`
      return line.length > width ? line.slice(0, width - 1) + "…" : line
    }),
  ]
}
