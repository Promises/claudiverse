import { afterEach, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import AccountsPage from "./AccountsPage";

vi.mock("../api/anthropicAuths", () => ({
  listAuths: vi.fn(async () => ({ auths: [], vault_configured: true })),
  refreshUsage: vi.fn(),
  deleteAuth: vi.fn(),
  startAuthorization: vi.fn(),
  completeAuthorization: vi.fn(),
}));
// The plan as Z.ai reported it on 2026-10-27.
vi.mock("../api/zai", () => ({
  listZaiKeys: vi.fn(async () => ({
    keys: [{
      id: 1, label: "coding plan", level: "pro", status: "ok", last_error: null, checked_at: "2026-10-27T21:00:00Z",
      windows: [
        { window: "5h", used: 840, limit: 12000, remaining: 11159, percent: 7, resets_at: "2026-10-28T01:18:35Z" },
        { window: "week", used: 52509, limit: 60000, remaining: 7490, percent: 87, resets_at: "2026-11-02T08:08:37Z" },
      ],
    }],
  })),
  addZaiKey: vi.fn(async () => ({ key: {} })),
  checkZaiKey: vi.fn(async () => ({ key: {} })),
  deleteZaiKey: vi.fn(),
}));
const zai = await import("../api/zai");

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

const page = () => render(<MemoryRouter><AccountsPage /></MemoryRouter>);

test("a Z.ai key shows its plan and each window: percent, credits used of the limit", async () => {
  page();
  expect(await screen.findByText("coding plan")).toBeTruthy();
  expect(screen.getByText("pro plan")).toBeTruthy();
  expect(screen.getByText("5 hours")).toBeTruthy();
  expect(screen.getByText("87%")).toBeTruthy();
  expect(screen.getByText("52509 of 60000")).toBeTruthy();
});

test("Check usage reads the key again; a key is added from the form", async () => {
  page();
  fireEvent.click((await screen.findAllByRole("button", { name: "Check usage" }))[0]);
  await waitFor(() => expect(zai.checkZaiKey).toHaveBeenCalledWith(1));
  fireEvent.change(screen.getByLabelText("Name"), { target: { value: "second" } });
  fireEvent.change(screen.getByLabelText("API key"), { target: { value: "abc.def" } });
  fireEvent.click(screen.getByRole("button", { name: "Add key" }));
  await waitFor(() => expect(zai.addZaiKey).toHaveBeenCalledWith("second", "abc.def"));
});
