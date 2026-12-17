const API_BASE = import.meta.env.VITE_API_URL || "http://localhost:4000";

/** What a plain spawn may ask for on a machine (its agent's join, 0.13+). */
export interface HostSpawn {
  options: string[];
  /** The machine has no Claude login of its own: its seats always use the pool. */
  pool_only: boolean;
  /** Whether its seats use the pool when nothing is asked. */
  pooled: boolean;
  /** The Claude Code version a new seat there runs (0.14+), or null. */
  version?: string | null;
  /** The kinds of seat it starts (0.17+): "claude", and "pi" where it has pi. */
  runtimes?: string[];
  /** What a pi seat may pick there (0.19+): its models, the default first, and thinking levels. */
  pi?: HostPi | null;
}

export interface HostPi {
  models: { id: string; label: string }[];
  default_model: string | null;
  efforts: string[];
}

/** A reboot list as a machine reports it (agent 0.23+): what a Reopen button lists. */
export interface RebootBrief {
  kind: "rolling" | "prepared";
  /** When the list was written, and when it was last known true (ISO). */
  taken_at: string;
  checked_at: string;
  boot_time: string | null;
  seats: { title: string; busy: boolean }[];
  runners: { slot: string }[];
  /** How many seats were mid-turn: they get one "continue" once back. */
  busy: number;
}

/** One seat's or runner's outcome in a reopen. */
export interface ReopenOutcome {
  title?: string;
  slot?: string;
  session_id?: string;
  busy?: boolean;
  resumed?: boolean;
  outcome: "started" | "skipped" | "failed";
  code: string | null;
  reason: string | null;
}

/** A reopen's outcome: the reply to reopen_seats, and `last_reopen`. */
export interface ReopenReport {
  id: string;
  kind: string;
  taken_at: string;
  reopened_at: string;
  seats: ReopenOutcome[];
  runners: ReopenOutcome[];
  counts: { seats: Record<string, number>; runners: Record<string, number> };
}

/** A machine's safe reboot (agent 0.23+); null from an older agent or offline. */
export interface HostReboot {
  /** A list an unexpected reboot left: reopened only when asked. */
  recoverable: RebootBrief | null;
  /** A list Prepare reboot wrote: the machine reopens it by itself after its reboot. */
  prepared: RebootBrief | null;
  last_reopen: ReopenReport | null;
  reopening: RebootBrief | null;
}

/** What Prepare reboot wrote down (names and flags only; no command line or value). */
export interface RebootSummary {
  kind: string;
  taken_at: string;
  seats: { title: string; busy: boolean; dir: string; mode: string; fleet: string | null; origin: string; profile_id: number | null; terminal: boolean }[];
  runners: { slot: string; tmux: string; cwd: string }[];
  excluded: { title: string; reason: string }[];
  /** Runner workers: left to their runners. */
  workers: number;
  /** tmux sessions that will not come back (a pi seat, a shell). */
  others: string[];
}

export interface Host {
  name: string;
  online: boolean;
  /** Running seats on it. */
  seats: number;
  /** The folders seats may work in (empty while offline). */
  roots: string[];
  version: string | null;
  modes: string[];
  /** null: offline, or an agent older than 0.13 (no model or pooling). */
  spawn: HostSpawn | null;
  /** Its agent's last join or leave; null if never seen since the server recorded it. */
  last_seen_at: string | null;
  /** Its safe reboot (agent 0.23+); absent or null otherwise. */
  reboot?: HostReboot | null;
}

export interface FolderListing {
  path: string;
  parent: string | null;
  /** Subfolder names (for path ""; the roots, as full paths). */
  dirs: string[];
  truncated: boolean;
}

export interface SpawnRequest {
  path: string;
  title: string;
  mode: string;
  model?: string;
  pooled?: boolean;
  /** "pi": a pi seat (no permission modes; it writes only in its folder). */
  runtime?: "pi";
  /** A pi seat's thinking level. */
  effort?: string;
}

async function request<T>(path: string, options: RequestInit = {}): Promise<T> {
  const token = localStorage.getItem("token");
  const res = await fetch(`${API_BASE}${path}`, {
    ...options,
    headers: { "Content-Type": "application/json", ...(token ? { Authorization: `Bearer ${token}` } : {}) },
  });
  const body = await res.json().catch(() => ({}));
  // The server's own words: they say what to change ("update it", "one spawn per 10 s").
  if (!res.ok) throw new Error(body.error ?? `API error ${res.status}`);
  return body as T;
}

/** GET /api/hosts: every machine, online or last seen. */
export async function listHosts(): Promise<Host[]> {
  return (await request<{ hosts: Host[] }>("/api/hosts")).hosts;
}

/** GET /api/hosts/:host/ls: the subfolders of `path`, answered by the machine. */
export async function listFolders(host: string, path: string): Promise<FolderListing> {
  return request<FolderListing>(`/api/hosts/${encodeURIComponent(host)}/ls?path=${encodeURIComponent(path)}`);
}

/** POST /api/hosts/:host/spawn: 202 at once; the outcome comes as host_spawn. */
export async function spawnSeat(host: string, body: SpawnRequest): Promise<{ spawn_id: string }> {
  return request<{ spawn_id: string }>(`/api/hosts/${encodeURIComponent(host)}/spawn`, {
    method: "POST",
    body: JSON.stringify(body),
  });
}

/** POST /api/hosts/:host/prepare_reboot (app-only): the machine writes down what runs; its summary. */
export async function prepareReboot(host: string): Promise<RebootSummary> {
  return request<RebootSummary>(`/api/hosts/${encodeURIComponent(host)}/prepare_reboot`, { method: "POST", body: "{}" });
}

/** POST /api/hosts/:host/reopen_seats (app-only): 202 at once; the outcome comes as host_reopen. */
export async function reopenSeats(host: string): Promise<{ reopen_id: string }> {
  return request<{ reopen_id: string }>(`/api/hosts/${encodeURIComponent(host)}/reopen_seats`, { method: "POST", body: "{}" });
}
