import { authHeaders, API_BASE } from "./sessions";

/** What the server says to a cancel or a Send now of a held message. */
export interface HeldResult {
  status: "cancelled" | "too_late" | "delivered" | "not_found" | "error";
  message_id?: string;
}

async function held(path: string, method: string): Promise<HeldResult> {
  try {
    const res = await fetch(`${API_BASE}/api/notify/held/${encodeURIComponent(path)}`, { method, headers: authHeaders() });
    if (res.status === 404) return { status: "not_found" };
    if (!res.ok) return { status: "error" };
    return (await res.json()) as HeldResult;
  } catch {
    return { status: "error" };
  }
}

/** Take a held Send back before it goes out. */
export const cancelHeld = (id: string) => held(id, "DELETE");

/** Send a held message now, ending the seat's current turn first. */
export const sendHeldNow = (id: string) => held(`${id}/now`, "POST");

/** What the server says to a delete or steer of an entry in a pi seat's own queue. */
export interface QueueEntryResult {
  status: "requested" | "already" | "too_late" | "not_found" | "not_connected" | "error";
}

async function queueEntry(sessionId: number, id: string, method: string, suffix: string): Promise<QueueEntryResult> {
  try {
    const res = await fetch(`${API_BASE}/api/sessions/${sessionId}/queue/${encodeURIComponent(id)}${suffix}`, { method, headers: authHeaders() });
    if (res.status === 404) return { status: "not_found" };
    if (res.status === 409) return { status: "not_connected" };
    if (!res.ok) return { status: "error" };
    return (await res.json()) as QueueEntryResult;
  } catch {
    return { status: "error" };
  }
}

/** Delete an entry of a pi seat's own queue before it enters a run. */
export const deleteQueued = (sessionId: number, id: string) => queueEntry(sessionId, id, "DELETE", "");

/** Make a waiting follow-up in a pi seat's queue steer the running run instead. */
export const steerQueued = (sessionId: number, id: string) => queueEntry(sessionId, id, "POST", "/steer");
