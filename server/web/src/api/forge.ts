const API_BASE = import.meta.env.VITE_API_URL || "http://localhost:4000";

/** A stored Forgejo/Gitea token as the server shows it: what the forge said about it, never the token. */
export interface ForgeToken {
  id: number;
  /** scheme://host[:port], as the server normalised it. */
  base_url: string;
  /** The host a watch title names it by (`fj:<host>/owner/repo`), with its port if it has one. */
  host: string;
  label: string;
  login: string | null;
  /** The forge's version (GET /api/v1/version) at the last check. */
  version: string | null;
  status: "ok" | "unauthorized" | "error";
  last_error: string | null;
  checked_at: string | null;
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
  if (!res.ok) throw new Error(body.error ?? `API error ${res.status}`);
  return body as T;
}

export async function listForgeTokens(): Promise<{ tokens: ForgeToken[]; vault_configured: boolean }> {
  return request("/api/forge/tokens");
}

/** Checked against the forge first (its account and version), then stored encrypted. */
export async function addForgeToken(baseUrl: string, label: string, token: string): Promise<ForgeToken> {
  return (await request<{ token: ForgeToken }>("/api/forge/tokens", { method: "POST", body: JSON.stringify({ base_url: baseUrl, label, token }) })).token;
}

export async function checkForgeToken(id: number): Promise<ForgeToken> {
  return (await request<{ token: ForgeToken }>(`/api/forge/tokens/${id}/check`, { method: "POST" })).token;
}

export async function removeForgeToken(id: number): Promise<void> {
  await request(`/api/forge/tokens/${id}`, { method: "DELETE" });
}
