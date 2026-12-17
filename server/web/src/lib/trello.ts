import type { TrelloGrant, TrelloSubscription } from "../api/trello";
import type { Session } from "./types";

/** What a Trello title watches, in words: the whole board, one list, one card, or neither. */
export function titleScope(title: string): string {
  if (title === "@trello") return "a token Trello refused";
  if (title === "trello:@me") return "what involves a token's member";
  if (title.startsWith("trello:card/")) return `card ${title.slice("trello:card/".length)}`;
  const parts = title.split(":");
  if (parts.length === 3) return `list ${parts[2]}`;
  return "whole board";
}

/** Why a watched board is not read, readably; null when it is read or is not about a board. */
export function unreachedText(s: Pick<TrelloSubscription, "unreached" | "board" | "board_name">): string | null {
  const board = s.board_name ?? s.board;
  switch (s.unreached) {
    case "no_token":
      return `No token reaches ${board}: it is not read.`;
    case "boards_not_loaded":
      return "A token's list of boards is not loaded yet: the server loads it within a minute.";
    case "card_not_resolved":
      return "The card's board is not looked up yet: the server does it on its next read.";
    default:
      return null;
  }
}

/** The titles of the seats running now: the ones that can use a grant or a subscription. */
export function runningSeats(sessions: Pick<Session, "title" | "status">[]): Set<string> {
  return new Set(sessions.filter((s) => s.status === "running").map((s) => s.title));
}

/**
 * Grants held by a seat that is not running: nothing uses them, and a new seat
 * started under the same title would inherit them.
 */
export function staleGrants(grants: TrelloGrant[], running: ReadonlySet<string>): TrelloGrant[] {
  return grants.filter((g) => !running.has(g.seat_title));
}

/** The subscriptions per board, boards by name; titles tied to no board (trello:@me, @trello, a card not looked up) last, under null. */
export function byBoard(subscriptions: TrelloSubscription[]): { board: string | null; name: string | null; subscriptions: TrelloSubscription[] }[] {
  const groups = new Map<string | null, TrelloSubscription[]>();
  for (const s of subscriptions) groups.set(s.board, [...(groups.get(s.board) ?? []), s]);
  return [...groups.entries()]
    .map(([board, subs]) => ({ board, name: subs.find((s) => s.board_name)?.board_name ?? null, subscriptions: subs }))
    .sort((a, b) => (a.board === null ? 1 : b.board === null ? -1 : (a.name ?? a.board).localeCompare(b.name ?? b.board)));
}

/** A server time in the browser's locale; one without a zone is the server's UTC. */
export function localTime(iso: string): string {
  return new Date(/[zZ]|[+-]\d\d:\d\d$/.test(iso) ? iso : iso + "Z").toLocaleString();
}
