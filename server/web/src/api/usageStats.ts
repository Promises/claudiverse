const API_BASE = import.meta.env.VITE_API_URL || "http://localhost:4000";

function authHeaders(): Record<string, string> {
  const token = localStorage.getItem("token");
  return {
    "Content-Type": "application/json",
    ...(token ? { Authorization: `Bearer ${token}` } : {}),
  };
}

async function request<T>(path: string, options: RequestInit = {}): Promise<T> {
  const res = await fetch(`${API_BASE}${path}`, {
    ...options,
    headers: { ...authHeaders(), ...((options.headers as Record<string, string>) || {}) },
  });

  if (!res.ok) {
    let detail = "";
    try {
      const body = await res.json();
      detail = body.detail || body.error || "";
    } catch {
      /* non-JSON error body */
    }
    throw new Error(detail ? `${detail} (HTTP ${res.status})` : `API error ${res.status}`);
  }

  return res.json() as Promise<T>;
}

/** A week: Monday to the next Monday (`end`, exclusive) in the operator's zone. */
export interface UsageWeek {
  start: string;
  end: string;
  since: string;
  until: string;
  /** Not over yet. */
  partial: boolean;
  /** How much of it has passed, 0-1. */
  elapsed_fraction: number;
}

/**
 * Anthropic use of a week, in API list-price dollars (what the calls would
 * cost at API prices; not what a subscription bills).
 */
export interface UsageSummary {
  work_usd: number;
  other_usd: number;
  total_usd: number;
  /** Work's part of the total; null with no use. */
  work_share: number | null;
  /** Work's use over the work subscriptions' capacity; null when that is unknown. */
  work_of_capacity: number | null;
  /** A partial week's work use at its pace so far, for the whole week. */
  projected_work_usd: number | null;
  /** What API keys (no weekly capacity) served. */
  api_keys_usd: number;
  requests: number;
}

/** Who paid for a week's use: the work-paid accounts, or the operator's. */
export interface WhoPays {
  work_on_work_paid_usd: number;
  work_on_operator_paid_usd: number;
  other_on_work_paid_usd: number;
  other_on_operator_paid_usd: number;
  work_paid_usd: number;
  /** What work's accounts served minus what work used: positive, they covered more. */
  net_usd: number;
}

/**
 * A subscription account's weekly capacity in dollars. "measured": from its
 * own use over its utilization; "plan": sized from the measured accounts by
 * its plan (pro 1, max 5, ultra 10); "unknown": neither.
 */
export interface CapacityAccount {
  label: string;
  paid_by: "work" | "operator";
  capacity_usd: number | null;
  method: "measured" | "plan" | "unknown";
  plan: string | null;
  plan_units: number | null;
  utilization: number | null;
  /** A past week without a reading of its own, shown with today's value. */
  current_estimate: boolean;
}

/** The subscriptions of a week, in bar order: work's first, then the operator's. */
export interface WeekCapacity {
  accounts: CapacityAccount[];
  work_usd: number | null;
  operator_usd: number | null;
  total_usd: number | null;
}

export interface FleetUsage {
  fleet: string | null;
  work: boolean;
  this_usd: number;
  previous_usd: number;
  /** Of it, work seats' (a fleet that is not work can hold a work seat). */
  this_work_usd: number;
  previous_work_usd: number;
  this_requests: number;
  previous_requests: number;
  seats: number;
}

export interface SeatUsage {
  seat: string | null;
  /** Recorded without one: the fleet of the seat's newest session that has one. */
  fleet: string | null;
  /** A runner worker's slot (`norgips-v2` of `norgips-v2-t65416`); null for any other seat. */
  slot: string | null;
  work: boolean;
  this_usd: number;
  previous_usd: number;
  this_requests: number;
  previous_requests: number;
}

/** A runner slot's workers (seats `<slot>-t<digits>` of one fleet), summed. */
export interface SlotUsage {
  slot: string;
  fleet: string | null;
  work: boolean;
  workers: number;
  this_usd: number;
  previous_usd: number;
  this_requests: number;
  previous_requests: number;
}

export interface AccountUsage {
  account: string | null;
  work_paid: boolean;
  this_usd: number;
  previous_usd: number;
  this_requests: number;
  previous_requests: number;
}

export interface ProviderUsage {
  provider: string;
  this_requests: number;
  previous_requests: number;
}

export interface UsageStatsSettings {
  work_path: string;
  work_accounts: string[];
  plans: Record<string, string>;
}

/** GET /api/usage/stats: a week and the one before it, side by side. */
export interface UsageStats {
  week: UsageWeek;
  previous_week: UsageWeek;
  settings: UsageStatsSettings;
  work_fleets: string[];
  capacity_usd: number | null;
  capacity: { this: WeekCapacity; previous: WeekCapacity };
  summary: { this: UsageSummary; previous: UsageSummary };
  who_pays: { this: WhoPays; previous: WhoPays };
  fleets: FleetUsage[];
  /** Every seat; a runner worker's carries its `slot`. */
  seats: SeatUsage[];
  /** The runner slots, their workers summed: show these instead of the workers. */
  slots: SlotUsage[];
  accounts: AccountUsage[];
  other_providers: ProviderUsage[];
}

/** The week holding `week` (YYYY-MM-DD; omitted: this week) and the week before. */
export function getUsageStats(week?: string): Promise<UsageStats> {
  const query = week ? `?week=${encodeURIComponent(week)}` : "";
  return request<UsageStats>(`/api/usage/stats${query}`);
}
