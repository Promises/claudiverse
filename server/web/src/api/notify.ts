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
