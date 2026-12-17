import { afterEach, describe, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import type { Host, HostReboot, ReopenReport } from "../api/hosts";
import Machines from "./Machines";

const auth = vi.hoisted(() => ({ scope: "app" as string | null }));
vi.mock("../contexts/AuthContext", () => ({ useAuth: () => auth }));
vi.mock("../api/hosts", () => ({
  prepareReboot: vi.fn(async () => ({
    kind: "prepared", taken_at: new Date().toISOString(),
    seats: [{ title: "ipsum-admin", busy: true }, { title: "client-app", busy: false }], runners: [{ slot: "ipsum-w5", tmux: "ipsum-runner-w5", cwd: "/srv" }],
    excluded: [], workers: 3, others: ["panic-pi"],
  })),
  reopenSeats: vi.fn(async () => ({ reopen_id: "ro-1" })),
}));
const api = await import("../api/hosts");

const noReboot: HostReboot = { recoverable: null, prepared: null, last_reopen: null, reopening: null };
const machine = (reboot: HostReboot | null): Host => ({
  name: "m5", online: true, seats: 2, roots: ["/srv"], version: "0.23.0", modes: [], spawn: null, last_seen_at: null, reboot,
});
const recoverable: HostReboot = {
  ...noReboot,
  recoverable: { kind: "rolling", taken_at: "2026-11-10T08:00:00.000Z", checked_at: "2026-11-10T08:30:00.000Z", boot_time: null,
                 seats: [{ title: "ipsum-admin", busy: true }, { title: "client-app", busy: false }], runners: [{ slot: "ipsum-w5" }], busy: 1 },
};
const report: ReopenReport = {
  id: "m5-1", kind: "rolling", taken_at: "2026-11-10T08:00:00.000Z", reopened_at: "2026-11-10T08:40:00.000Z",
  seats: [
    { title: "ipsum-admin", session_id: "s1", busy: true, resumed: true, outcome: "started", code: null, reason: null },
    { title: "client-app", session_id: "s2", busy: false, resumed: false, outcome: "skipped", code: "running", reason: "a seat named client-app already runs here" },
  ],
  runners: [{ slot: "ipsum-w5", outcome: "failed", code: "spawn_failed", reason: "it exited within 3 s of starting" }],
  counts: { seats: { started: 1, skipped: 1, failed: 0 }, runners: { started: 0, skipped: 0, failed: 1 } },
};

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  auth.scope = "app";
});

describe("a machine's safe reboot", () => {
  test("Prepare reboot asks the machine and shows what it wrote down", async () => {
    render(<Machines hosts={[machine(noReboot)]} onStart={() => {}} />);
    expect(screen.queryByRole("button", { name: /Reopen seats/ })).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Prepare reboot" }));
    await waitFor(() => expect(screen.getByText(/Ready for a reboot: 2 seats \(mid-turn: ipsum-admin\), 1 runner/)).toBeTruthy());
    expect(api.prepareReboot).toHaveBeenCalledWith("m5");
    expect(screen.getByText(/Not coming back \(no Claude Code seat in them\): panic-pi/)).toBeTruthy();
    expect(screen.getByText(/3 runner workers left to their runners/)).toBeTruthy();
  });

  test("Reopen seats asks first, in the page, listing what comes back; Cancel reopens nothing", () => {
    render(<Machines hosts={[machine(recoverable)]} onStart={() => {}} />);
    fireEvent.click(screen.getByRole("button", { name: "Reopen seats (2)" }));
    const confirm = screen.getByRole("group", { name: "Reopen seats on m5" });
    expect(confirm.textContent).toContain("ipsum-admin");
    expect(confirm.textContent).toContain("mid-turn");
    expect(confirm.textContent).toContain("runner ipsum-w5");
    fireEvent.click(screen.getByRole("button", { name: "Cancel" }));
    expect(api.reopenSeats).not.toHaveBeenCalled();
    expect(screen.queryByRole("group", { name: "Reopen seats on m5" })).toBeNull();
  });

  test("confirmed, it reopens, and shows each seat's and runner's outcome when the machine is done", async () => {
    const { rerender } = render(<Machines hosts={[machine(recoverable)]} onStart={() => {}} reopens={{}} />);
    fireEvent.click(screen.getByRole("button", { name: "Reopen seats (2)" }));
    fireEvent.click(screen.getByRole("button", { name: "Reopen 2 seats and 1 runner" }));
    await waitFor(() => expect(screen.getByText("Reopening m5's seats…")).toBeTruthy());
    expect(api.reopenSeats).toHaveBeenCalledWith("m5");

    // Another reopen's outcome is not this one's.
    rerender(<Machines hosts={[machine(recoverable)]} onStart={() => {}} reopens={{ "ro-other": { state: "done", ok: true, result: report } }} />);
    expect(screen.getByText("Reopening m5's seats…")).toBeTruthy();

    rerender(<Machines hosts={[machine(noReboot)]} onStart={() => {}} reopens={{ "ro-1": { reopen_id: "ro-1", state: "done", ok: true, result: report } }} />);
    const results = screen.getByRole("list", { name: "Reopen results" });
    expect(results.textContent).toContain("ipsum-admin started (mid-turn: it gets one continue)");
    expect(results.textContent).toContain("client-app skipped: a seat named client-app already runs here");
    expect(results.textContent).toContain("runner ipsum-w5 failed: it exited within 3 s of starting");
    expect(screen.getByText("Reopened: seats 1 started, 1 skipped; runners 1 failed.")).toBeTruthy();
  });

  test("a reopen the machine refused says why", async () => {
    const { rerender } = render(<Machines hosts={[machine(recoverable)]} onStart={() => {}} />);
    fireEvent.click(screen.getByRole("button", { name: "Reopen seats (2)" }));
    fireEvent.click(screen.getByRole("button", { name: "Reopen 2 seats and 1 runner" }));
    await waitFor(() => expect(api.reopenSeats).toHaveBeenCalled());
    rerender(<Machines hosts={[machine(recoverable)]} onStart={() => {}} reopens={{ "ro-1": { state: "done", ok: false, error: "busy: a reopen is already running here" } }} />);
    expect(screen.getByText("The reopen failed: busy: a reopen is already running here")).toBeTruthy();
  });

  test("the reopen a machine did by itself after a prepared reboot is shown with its outcomes", () => {
    render(<Machines hosts={[machine({ ...noReboot, last_reopen: { ...report, kind: "prepared" } })]} onStart={() => {}} />);
    expect(screen.getByText(/after a prepared reboot\): seats 1 started, 1 skipped; runners 1 failed/)).toBeTruthy();
  });

  test("not offered to a sign-in without app powers, nor for an agent before 0.23", () => {
    auth.scope = "api";
    render(<Machines hosts={[machine(recoverable)]} onStart={() => {}} />);
    expect(screen.queryByRole("button", { name: "Prepare reboot" })).toBeNull();
    cleanup();
    auth.scope = "app";
    render(<Machines hosts={[machine(null)]} onStart={() => {}} />);
    expect(screen.queryByRole("button", { name: "Prepare reboot" })).toBeNull();
  });
});
