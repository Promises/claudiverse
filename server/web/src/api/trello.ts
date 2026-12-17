const API_BASE = import.meta.env.VITE_API_URL || "http://localhost:4000";

/** A stored Trello key and token as the server shows them: what Trello said about them, never the key or the token. */
export interface TrelloToken {
  id: number;
  label: string;
  member_id: string | null;
  username: string | null;
  full_name: string | null;
  can_write: boolean;
  /** "read" or "read, write", as Trello granted the token; null before the first check. */
  permissions: string | null;
  expires_at: string | null;
  boards_count: number | null;
  /** The watched boards this token reads. */
  serving: string[];
  status: "ok" | "unauthorized" | "error";
  last_error: string | null;
  checked_at: string | null;
}

/** An open board a token reaches, with the token that reads it. */
export interface TrelloBoard {
  short_link: string;
  name: string;
  workspace: string | null;
  last_activity: string | null;
  url: string;
  token: { id: number; label: string; can_write: boolean };
  /** A token that can write reaches it. */
  writable: boolean;
}

/** A Trello title the user's seats watch, and how it is read. */
export interface TrelloSubscription {
  title: string;
  seats: string[];
  /** The board's shortLink: the one a board or list title names, a card's once it is looked up; null for trello:@me and @trello. */
  board: string | null;
  board_name: string | null;
  /** The token that reads the board; null if none reaches it (it is then never read). */
  token: { id: number; label: string; can_write: boolean } | null;
  reached: boolean;
  unreached: "no_token" | "boards_not_loaded" | "card_not_resolved" | null;
  last_read_at: string | null;
}

/** A seat asking to write to a board. */
export interface TrelloWriteRequest {
  id: number;
  session_id: number;
  seat_title: string;
  board: string;
  board_name: string | null;
  board_url: string;
  reason: string | null;
  status: "open" | "approved" | "denied";
  decided_at: string | null;
  inserted_at: string;
  updated_at: string;
}

/** A seat's standing permission to write to a board. */
export interface TrelloGrant {
  id: number;
  seat_title: string;
  board: string;
  board_name: string | null;
  request_id: number | null;
  granted_at: string;
}

/** The server refused: its status and its own words (and, for assign, the titles it would not take). */
export class TrelloApiError extends Error {
  status: number;
  badTitles: string[];

  constructor(status: number, message: string, badTitles: string[] = []) {
    super(message);
    this.status = status;
    this.badTitles = badTitles;
  }
}

async function request<T>(path: string, options: RequestInit = {}): Promise<T> {
  const token = localStorage.getItem("token");
  const res = await fetch(`${API_BASE}${path}`, {
    ...options,
    headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) },
  });
  if (res.status === 204) return undefined as T;
  const body = await res.json().catch(() => ({}));
  // The server's own words: they say what to change.
  if (!res.ok) throw new TrelloApiError(res.status, body.error ?? `API error ${res.status}`, body.bad_titles ?? []);
  return body as T;
}

export async function listTokens(): Promise<{ tokens: TrelloToken[]; vault_configured: boolean }> {
  return request("/api/trello/tokens");
}

export async function checkToken(id: number): Promise<TrelloToken> {
  return (await request<{ token: TrelloToken }>(`/api/trello/tokens/${id}/check`, { method: "POST" })).token;
}

export async function removeToken(id: number): Promise<void> {
  await request(`/api/trello/tokens/${id}`, { method: "DELETE" });
}

export async function listBoards(): Promise<TrelloBoard[]> {
  return (await request<{ boards: TrelloBoard[] }>("/api/trello/boards")).boards;
}

export async function listSubscriptions(): Promise<TrelloSubscription[]> {
  return (await request<{ subscriptions: TrelloSubscription[] }>("/api/trello/subscriptions")).subscriptions;
}

/** What a seat watches after an assign or unassign, and before it. */
export interface SeatWatch {
  seat: string;
  watch: string[];
  previous: string[];
}

/** Adds `titles` to the seat's watch list, leaving its other titles alone. */
export async function assign(seat: string, titles: string[]): Promise<SeatWatch> {
  return request("/api/trello/assign", { method: "POST", body: JSON.stringify({ seat, titles }) });
}

/** Takes `titles` off the seat's watch list, leaving its other titles alone. */
export async function unassign(seat: string, titles: string[]): Promise<SeatWatch> {
  return request("/api/trello/unassign", { method: "POST", body: JSON.stringify({ seat, titles }) });
}

/** The open requests newest first, then those decided in the last 30 days. */
export async function listWriteRequests(): Promise<TrelloWriteRequest[]> {
  return (await request<{ requests: TrelloWriteRequest[] }>("/api/trello/write_requests")).requests;
}

/** The request, now approved, and the grant it made. 404 for no such request, 409 for one already decided. */
export async function approveWriteRequest(id: number): Promise<{ request: TrelloWriteRequest; grant?: TrelloGrant }> {
  return request(`/api/trello/write_requests/${id}/approve`, { method: "POST" });
}

/** 404 for no such request, 409 for one already decided. */
export async function denyWriteRequest(id: number): Promise<TrelloWriteRequest> {
  return (await request<{ request: TrelloWriteRequest }>(`/api/trello/write_requests/${id}/deny`, { method: "POST" })).request;
}

export async function listGrants(): Promise<TrelloGrant[]> {
  return (await request<{ grants: TrelloGrant[] }>("/api/trello/grants")).grants;
}

export async function revokeGrant(id: number): Promise<void> {
  await request(`/api/trello/grants/${id}`, { method: "DELETE" });
}
