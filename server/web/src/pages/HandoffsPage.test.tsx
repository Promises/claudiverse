import { afterEach, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import HandoffsPage from "./HandoffsPage";
import { ApiError } from "../api/auth";

const auth = vi.hoisted(() => ({ scope: "app" as string | null, logout: vi.fn() }));
vi.mock("../contexts/AuthContext", () => ({ useAuth: () => auth }));
vi.mock("../api/handoffs", () => ({
  listHandoffs: vi.fn(async () => ({ handoffs: [{ role: "wc3-re", version: 2, updated_at: "2026-10-22T08:00:00", size: 20, first_line: "## State" }] })),
  getHandoff: vi.fn(async () => ({
    handoff: { role: "wc3-re", body: "v2 body", version: 2, updated_at: "2026-10-22T08:00:00" },
    history: [
      { role: "wc3-re", body: "v2 body", version: 2, inserted_at: "2026-10-22T08:00:00" },
      { role: "wc3-re", body: "v1 body", version: 1, inserted_at: "2026-10-21T08:00:00" },
    ],
  })),
  updateHandoff: vi.fn(),
}));
const api = await import("../api/handoffs");

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  auth.scope = "app";
});

const page = () => render(<MemoryRouter initialEntries={["/handoffs?role=wc3-re"]}><HandoffsPage /></MemoryRouter>);

test("a seat's handoff and its history; an older version is shown on a click", async () => {
  page();
  expect(await screen.findByText("v2 body")).toBeTruthy();
  fireEvent.click(screen.getByRole("button", { name: /^v1 · / }));
  expect(await screen.findByText("v1 body")).toBeTruthy();
});

test("an edit is saved over the version it started from", async () => {
  vi.mocked(api.updateHandoff).mockResolvedValueOnce({ ok: true, handoff: { role: "wc3-re", body: "edited", version: 3, updated_at: "2026-10-22T09:00:00" } });
  page();
  fireEvent.click(await screen.findByRole("button", { name: "Edit" }));
  fireEvent.change(screen.getByLabelText("Handoff text"), { target: { value: "edited" } });
  fireEvent.click(screen.getByRole("button", { name: "Save as version 3" }));
  await waitFor(() => expect(api.updateHandoff).toHaveBeenCalledWith("wc3-re", "edited", 2));
  expect(await screen.findByText("edited")).toBeTruthy();
});

test("a seat that saved meanwhile: the save is refused, the newer note shown, the edit kept", async () => {
  vi.mocked(api.updateHandoff).mockRejectedValueOnce(
    new ApiError(409, { error: "changed", handoff: { role: "wc3-re", body: "v3 by the seat", version: 3, updated_at: "2026-10-22T09:00:00" } })
  );
  page();
  fireEvent.click(await screen.findByRole("button", { name: "Edit" }));
  fireEvent.change(screen.getByLabelText("Handoff text"), { target: { value: "my edit" } });
  fireEvent.click(screen.getByRole("button", { name: "Save as version 3" }));
  expect(await screen.findByText(/saved version 3 while you edited/)).toBeTruthy();
  expect((screen.getByLabelText("Handoff text") as HTMLTextAreaElement).value).toBe("my edit");
  expect(screen.getByRole("button", { name: "Save as version 4" })).toBeTruthy();
});

test("a sign-in without app powers reads but cannot edit", async () => {
  auth.scope = "api";
  page();
  expect(await screen.findByText("v2 body")).toBeTruthy();
  expect(screen.queryByRole("button", { name: "Edit" })).toBeNull();
});
