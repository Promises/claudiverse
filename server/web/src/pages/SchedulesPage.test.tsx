import { afterEach, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import SchedulesPage from "./SchedulesPage";
import type { Schedule } from "../api/schedules";

const auth = vi.hoisted(() => ({ scope: "app" as string | null, logout: vi.fn() }));
vi.mock("../contexts/AuthContext", () => ({ useAuth: () => auth }));

const wake: Schedule = {
  id: 7, name: "wake-20", target: "wc3-gamelist-glm-3", cron: "*/20 * * * *", tz: "Europe/Oslo", enabled: true,
  created_by: "wc3-gamelist-glm-3", next_fire_at: "2026-10-26T22:00:00Z", next_fire_local: "Mon 2026-10-26 23:00 CET (Europe/Oslo)",
  last_fired_at: "2026-10-26T21:40:00Z", prompt_chars: 31, prompt_preview: "Read README.md and continue.",
};
vi.mock("../api/schedules", () => ({
  listSchedules: vi.fn(async () => ({ schedules: [wake, { ...wake, id: 8, name: "nightly", target: "ipsum-admin", enabled: false }] })),
  getSchedule: vi.fn(async () => ({
    schedule: { ...wake, prompt: "Read README.md and continue.\nIf blocked, say so in one line." },
    runs: [
      { id: 2, due_at: "2026-10-26T21:40:00Z", fired_at: "2026-10-26T21:40:05Z", delivered_at: null, late: false, status: "queued", session_id: 205191 },
      { id: 1, due_at: "2026-10-26T21:20:00Z", fired_at: "2026-10-26T21:20:04Z", delivered_at: "2026-10-26T21:20:04Z", late: false, status: "delivered", session_id: 205191 },
    ],
  })),
  setScheduleEnabled: vi.fn(async () => ({ schedule: { ...wake, enabled: false } })),
  deleteSchedule: vi.fn(async () => ({ deleted: { id: 7, name: "wake-20" } })),
}));
const api = await import("../api/schedules");

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  auth.scope = "app";
});

const page = (at = "/schedules?id=7") => render(<MemoryRouter initialEntries={[at]}><SchedulesPage /></MemoryRouter>);

test("lists every schedule, a paused one marked, with its seat and cron", async () => {
  page("/schedules");
  expect(await screen.findByText("nightly")).toBeTruthy();
  expect(screen.getByText("paused")).toBeTruthy();
  expect(screen.getByText(/next Mon 2026-10-26 23:00 CET/)).toBeTruthy();
  expect(screen.getByText("ipsum-admin", { exact: false })).toBeTruthy();
});

test("a schedule shows its whole prompt and what each run did", async () => {
  page();
  expect(await screen.findByText(/If blocked, say so in one line\./)).toBeTruthy();
  expect(screen.getByText("queued")).toBeTruthy();
  expect(screen.getByText("delivered")).toBeTruthy();
  expect(api.getSchedule).toHaveBeenCalledWith(7);
});

test("Pause pauses it", async () => {
  page();
  fireEvent.click(await screen.findByRole("button", { name: "Pause" }));
  await waitFor(() => expect(api.setScheduleEnabled).toHaveBeenCalledWith(7, false));
  expect(await screen.findByRole("button", { name: "Resume" })).toBeTruthy();
});

test("Delete asks first, in the page; Keep takes it back", async () => {
  page();
  fireEvent.click(await screen.findByRole("button", { name: "Delete" }));
  fireEvent.click(screen.getByRole("button", { name: "Keep" }));
  expect(api.deleteSchedule).not.toHaveBeenCalled();
  fireEvent.click(screen.getByRole("button", { name: "Delete" }));
  fireEvent.click(screen.getByRole("button", { name: "Delete it and its runs" }));
  await waitFor(() => expect(api.deleteSchedule).toHaveBeenCalledWith(7));
});

test("a sign-in without app powers is told why, and nothing is asked of the server", async () => {
  auth.scope = "api";
  page();
  expect(await screen.findByText(/Schedules need an app sign-in/)).toBeTruthy();
  expect(api.listSchedules).not.toHaveBeenCalled();
});
