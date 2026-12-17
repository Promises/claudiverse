import { request } from "./auth";

/**
 * One quota window of a GLM credential: "5h", "week", or "<number>x<unit>" for one the server does not name
 * (a Z.ai Coding Plan key, with credits); "5h", "week" or "month" for OpenCode Go, a percent only (used/limit null).
 */
export interface ZaiWindow {
  window: string;
  used: number | null;
  limit: number | null;
  remaining: number | null;
  percent: number | null;
  resets_at: string | null;
}

/** A stored Z.ai key as the server shows it: its plan and quota, never the key. */
export interface ZaiKey {
  id: number;
  label: string;
  /** The plan ("lite", "pro", "max"). */
  level: string | null;
  windows: ZaiWindow[];
  status: string;
  last_error: string | null;
  checked_at: string | null;
  /** Whose credential: "zai", "opencode-go", "mistral" (an API key), "vibe" (a Vibe session); absent from an older server. */
  provider?: string | null;
  /** The provider account it belongs to, as the operator named it ("name@example.com"); null when not set. */
  account?: string | null;
  /** The order the proxy tries credentials in: lower first. */
  priority?: number | null;
}

export const listZaiKeys = () => request<{ keys: ZaiKey[] }>("/api/zai/keys");

/** Check the key against Z.ai and store it, encrypted. App or super sign-in. */
export const addZaiKey = (label: string, key: string) =>
  request<{ key: ZaiKey }>("/api/zai/keys", { method: "POST", body: JSON.stringify({ label, key }) });

/** Read the key's quota now. */
export const checkZaiKey = (id: number) => request<{ key: ZaiKey }>(`/api/zai/keys/${id}/check`, { method: "POST" });

export const deleteZaiKey = (id: number) => request<{ deleted: number }>(`/api/zai/keys/${id}`, { method: "DELETE" });
