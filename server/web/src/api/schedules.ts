import { request } from "./auth";

/** A scheduled prompt (ClaudiverseServer.Schedules), as /api/schedules lists it. */
export interface Schedule {
  id: number;
  name: string;
  /** The seat title it is delivered to. */
  target: string;
  cron: string;
  tz: string;
  enabled: boolean;
  /** "app", or the seat that scheduled itself. */
  created_by: string;
  next_fire_at: string | null;
  /** next_fire_at in the schedule's own zone, as the server words it. */
  next_fire_local: string | null;
  last_fired_at: string | null;
  prompt_chars: number;
  prompt_preview: string;
  /** Only when fetched one at a time. */
  prompt?: string;
}

/** One firing: delivered, queued (for a busy seat), waiting_for_seat, or superseded. */
export interface ScheduleRun {
  id: number;
  due_at: string;
  fired_at: string;
  delivered_at: string | null;
  late: boolean;
  status: string;
  session_id: number | null;
}

/** Every schedule of the user's, by name. App or super sign-in. */
export const listSchedules = () => request<{ schedules: Schedule[] }>("/api/schedules");

/** One schedule with its whole prompt, and its last `limit` runs, newest first. */
export async function getSchedule(id: number, limit = 50) {
  const [{ schedule }, { runs }] = await Promise.all([
    request<{ schedule: Schedule }>(`/api/schedules/${id}`),
    request<{ runs: ScheduleRun[] }>(`/api/schedules/${id}/runs?limit=${limit}`),
  ]);
  return { schedule, runs };
}

/** Pause (false) or resume (true) a schedule. A resumed one fires next at its next time from now. */
export const setScheduleEnabled = (id: number, enabled: boolean) =>
  request<{ schedule: Schedule }>(`/api/schedules/${id}`, { method: "PATCH", body: JSON.stringify({ enabled }) });

/** Delete a schedule and its run history. */
export const deleteSchedule = (id: number) => request<{ deleted: { id: number; name: string } }>(`/api/schedules/${id}`, { method: "DELETE" });
