/**
 * The app send model (claudiverse-seat 0.12.0): an app-powered sign-in's
 * Send goes into Claude's own queue and runs when the current turn ends
 * ("force"); Send now ends the current turn first ("interrupt"). Any other
 * sign-in's send is delivered only to an idle seat ("send"). The seat reports
 * its queue as a prompt_queue row, the whole queue each time: the Outbox.
 *
 * A Send to a busy seat is first HELD by the server for a cancel window (15 s,
 * or until the seat goes idle): it can be taken back, or sent at once with
 * interrupt, until then. The server sends the whole held list each time it
 * changes (a held_messages row) and in the replay.
 */
export type SendHow = "send" | "force" | "interrupt";

/** The channel's answer to send_message, or what the panel makes of a failed push. */
export interface SendResult {
  status: string;
  hint?: string;
  error?: string;
  message_id?: string;
  deliver_at?: string;
}

export interface QueuedPrompt {
  id: string;
  text: string;
  queued_at?: string;
  /** steering: a pi seat has handed it to the running run, too late to delete. */
  state: "queued" | "interrupting" | "steering";
  /**
   * A pi seat's entry (claudiverse-pi-seat 0.6.0) says which of pi's kinds it
   * is: a follow-up runs after the current run, a steer enters the running run
   * at its next step. Only such an entry can be deleted or made to steer.
   */
  kind?: "steer" | "followUp";
  /** Who sent it: app, cv (another seat), ping, terminal (typed at the seat). */
  source?: string;
}

export interface HeldMessage {
  id: string;
  text: string;
  held_at?: string;
  deliver_at: string;
}

/** A held_messages row's list, or a replay's held, oldest first; [] for anything else. */
export function heldMessages(raw: unknown): HeldMessage[] {
  if (!Array.isArray(raw)) return [];
  return raw.flatMap((h) => {
    if (!h || typeof h !== "object") return [];
    const { id, text, held_at, deliver_at } = h as Record<string, unknown>;
    if (typeof id !== "string" || typeof text !== "string" || typeof deliver_at !== "string") return [];
    return [{ id, text, held_at: typeof held_at === "string" ? held_at : undefined, deliver_at }];
  });
}

/** Whole seconds until `deliver_at` (an ISO time), never below 0. */
export function secondsLeft(deliverAt: string, now: number): number {
  return Math.max(0, Math.ceil((Date.parse(deliverAt) - now) / 1000));
}

/** A prompt_queue row's queue, or a replay's prompt_queue, as the Outbox shows it; [] for anything else. */
export function promptQueue(raw: unknown): QueuedPrompt[] {
  if (!Array.isArray(raw)) return [];
  return raw.flatMap((p) => {
    if (!p || typeof p !== "object") return [];
    const { id, text, queued_at, state, kind, source } = p as Record<string, unknown>;
    if (typeof id !== "string" || typeof text !== "string") return [];
    return [{
      id,
      text,
      queued_at: typeof queued_at === "string" ? queued_at : undefined,
      state: state === "interrupting" || state === "steering" ? state : "queued",
      ...(kind === "steer" || kind === "followUp" ? { kind } : {}),
      ...(typeof source === "string" ? { source } : {}),
    }];
  });
}

/** Where an entry of the seat's queue stands, in a few words. */
export function queueLabel(p: QueuedPrompt): string {
  if (p.state === "interrupting") return "interrupting…";
  if (p.state === "steering") return "entering the run";
  if (p.kind === "steer") return "steers at the next step";
  if (p.kind === "followUp") return "after this run";
  return "in Claude's queue";
}

/** Whether the operator can still delete (or make steer) this entry. */
export const editable = (p: QueuedPrompt) => p.kind !== undefined && p.state === "queued";

/** What to tell the operator about a send that did not reach the seat, or null when it did. */
export function sendNotice(r: SendResult): string | null {
  switch (r.status) {
    case "delivered":
    case "held":
    case "queued":
      return null;
    case "busy":
      return `Not sent: the seat is busy${r.hint ? ` (${r.hint})` : ""}. Send it again when it is idle.`;
    case "timeout":
      return "No answer from the server; it may or may not have been sent.";
    default:
      return `Not sent: ${r.error || r.status}`;
  }
}
