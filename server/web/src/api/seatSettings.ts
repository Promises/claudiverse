import { API_BASE, authHeaders } from "./sessions";

/** A seat's settings, keyed by its title (they outlive its restarts). */
export interface SeatSetting {
  title: string;
  /** ⚠️ Every permission prompt the seat relays is answered yes, in accept-edits mode. */
  accept_all: boolean;
  /**
   * "Keep online, semi cheap" for a GLM seat: when no GLM route can serve it,
   * it compacts on DeepSeek, or runs on Sonnet 5.5 while no GLM is left, and
   * goes back to GLM by itself. Absent on older servers.
   */
  keep_online?: boolean;
}

async function call(path: string, init: RequestInit = {}): Promise<SeatSetting> {
  const res = await fetch(`${API_BASE}${path}`, { ...init, headers: authHeaders() });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(body.error || `API error ${res.status}`);
  return body as SeatSetting;
}

export function getSeatSetting(title: string) {
  return call(`/api/seat_settings/${encodeURIComponent(title)}`);
}

/** App or super sign-in only: the server refuses any other ("… is app-only"). */
export function setAcceptAll(title: string, on: boolean) {
  return call(`/api/seat_settings/${encodeURIComponent(title)}`, {
    method: "PUT",
    body: JSON.stringify({ accept_all: on }),
  });
}

/** App or super sign-in only. */
export function setKeepOnline(title: string, on: boolean) {
  return call(`/api/seat_settings/${encodeURIComponent(title)}`, {
    method: "PUT",
    body: JSON.stringify({ keep_online: on }),
  });
}
