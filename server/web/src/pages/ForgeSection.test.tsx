import { afterEach, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import ForgeSection from "./ForgeSection";
import type { ForgeToken } from "../api/forge";

const token = (extra: Partial<ForgeToken> = {}): ForgeToken => ({
  id: 1, base_url: "https://forge.example.com", host: "forge.example.com", label: "personal", login: "example-user",
  version: "17.0.4+gitea-1.22.0", status: "ok", last_error: null, checked_at: "2026-12-20T09:00:00Z", ...extra,
});

vi.mock("../api/forge", () => ({
  listForgeTokens: vi.fn(async () => ({ tokens: [], vault_configured: true })),
  addForgeToken: vi.fn(async () => token()),
  checkForgeToken: vi.fn(async () => token()),
  removeForgeToken: vi.fn(async () => undefined),
}));
const api = await import("../api/forge");

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  vi.mocked(api.listForgeTokens).mockImplementation(async () => ({ tokens: [], vault_configured: true }));
});

test("each token: its host, label, account, server and status; a refused one says why", async () => {
  vi.mocked(api.listForgeTokens).mockResolvedValueOnce({
    tokens: [
      token(),
      token({ id: 2, host: "git.example.org:3000", base_url: "http://git.example.org:3000", label: "work", status: "unauthorized",
              last_error: "the forge refused the token (401): it is wrong, expired or revoked" }),
    ],
    vault_configured: true,
  });
  render(<ForgeSection />);
  expect(await screen.findByText("forge.example.com")).toBeTruthy();
  expect(screen.getByText("personal")).toBeTruthy();
  expect(screen.getAllByText("example-user")).toHaveLength(2);
  expect(screen.getAllByText("17.0.4+gitea-1.22.0")).toHaveLength(2);
  expect(screen.getByText("git.example.org:3000")).toBeTruthy();
  expect(screen.getByText("unauthorized")).toBeTruthy();
  expect(screen.getByText(/the forge refused the token \(401\)/)).toBeTruthy();
});

test("the token is typed into a password field, sent with its base URL and label, and the form cleared after", async () => {
  render(<ForgeSection />);
  const secret = (await screen.findByLabelText("Forge token")) as HTMLInputElement;
  expect(secret.type).toBe("password");
  const base = screen.getByLabelText("Base URL") as HTMLInputElement;
  const label = screen.getByLabelText("Label") as HTMLInputElement;
  const add = screen.getByRole("button", { name: "Add forge token" }) as HTMLButtonElement;
  expect(add.disabled).toBe(true);

  fireEvent.change(base, { target: { value: " https://forge.example.com " } });
  fireEvent.change(label, { target: { value: "personal" } });
  fireEvent.change(secret, { target: { value: "abcdef0123456789abcdef0123456789abcdef01" } });
  fireEvent.click(add);

  await waitFor(() => expect(api.addForgeToken).toHaveBeenCalledWith("https://forge.example.com", "personal", "abcdef0123456789abcdef0123456789abcdef01"));
  await waitFor(() => expect(secret.value).toBe(""));
  expect(base.value).toBe("");
  expect(label.value).toBe("");
  // Reloaded after the add.
  expect(api.listForgeTokens).toHaveBeenCalledTimes(2);
});

test("the server's refusal is shown, and the typed token stays for a retry", async () => {
  vi.mocked(api.addForgeToken).mockRejectedValueOnce(new Error("the forge refused the token (401): it is wrong, expired or revoked"));
  render(<ForgeSection />);
  const secret = (await screen.findByLabelText("Forge token")) as HTMLInputElement;
  fireEvent.change(screen.getByLabelText("Base URL"), { target: { value: "https://forge.example.com" } });
  fireEvent.change(screen.getByLabelText("Label"), { target: { value: "personal" } });
  fireEvent.change(secret, { target: { value: "dead0123456789abcdef0123456789abcdef0123" } });
  fireEvent.click(screen.getByRole("button", { name: "Add forge token" }));
  expect(await screen.findByText(/the forge refused the token/)).toBeTruthy();
  expect(secret.value).toBe("dead0123456789abcdef0123456789abcdef0123");
});

test("check again and remove act on that token", async () => {
  vi.mocked(api.listForgeTokens).mockResolvedValue({ tokens: [token({ id: 7 })], vault_configured: true });
  render(<ForgeSection />);
  const card = (await screen.findByText("forge.example.com")).closest("div")!.parentElement!;
  fireEvent.click(within(card).getByRole("button", { name: "Check again" }));
  await waitFor(() => expect(api.checkForgeToken).toHaveBeenCalledWith(7));
  fireEvent.click(within(card).getByRole("button", { name: "Remove" }));
  await waitFor(() => expect(api.removeForgeToken).toHaveBeenCalledWith(7));
});
