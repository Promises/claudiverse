import { request } from "./auth";

/** A role's handoff in the list: no body, its size and first line. */
export interface HandoffSummary {
  role: string;
  version: number;
  updated_at: string;
  size: number;
  first_line: string;
}

export interface Handoff {
  role: string;
  body: string;
  version: number;
  updated_at: string;
}

export interface HandoffVersion {
  role: string;
  body: string;
  version: number;
  inserted_at: string;
}

/** Handoffs whose role contains `q`, most recently updated first. */
export function listHandoffs(q: string, limit = 200) {
  const qs = new URLSearchParams({ summary: "1", limit: String(limit) });
  if (q.trim()) qs.set("q", q.trim());
  return request<{ handoffs: HandoffSummary[] }>(`/api/forum/handoffs?${qs}`);
}

/** A role's current handoff and its last `history` versions, newest first. */
export function getHandoff(role: string, history = 20) {
  return request<{ handoff: Handoff; history: HandoffVersion[] }>(
    `/api/forum/handoff/${encodeURIComponent(role)}?history=${history}`
  );
}

/**
 * Save `body` as `role`'s handoff over version `ifVersion`. App or super
 * sign-in only. A seat that saved meanwhile makes this fail with 409, whose
 * body carries the newer handoff (ApiError.body.handoff).
 */
export function updateHandoff(role: string, body: string, ifVersion: number) {
  return request<{ ok: true; handoff: Handoff }>(`/api/forum/handoff/${encodeURIComponent(role)}`, {
    method: "PUT",
    body: JSON.stringify({ body, if_version: ifVersion }),
  });
}
