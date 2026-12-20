import { afterEach, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import AccountsPage from "./AccountsPage";
import { usageStatsFixture } from "../lib/usageStats.fixture";

vi.mock("../api/anthropicAuths", () => ({
  listAuths: vi.fn(async () => ({ auths: [], vault_configured: true })),
  refreshUsage: vi.fn(),
  deleteAuth: vi.fn(),
  startAuthorization: vi.fn(),
  completeAuthorization: vi.fn(),
  addApiKey: vi.fn(async () => ({})),
  updateApiKeySettings: vi.fn(async () => ({})),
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
vi.mock("../api/usageStats", () => ({
  getUsageStats: vi.fn(async () => usageStatsFixture()),
}));
const zai = await import("../api/zai");
const usage = await import("../api/usageStats");
const anthropic = await import("../api/anthropicAuths");

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
  // A test that lists its own accounts must not leak them into the next.
  vi.mocked(anthropic.listAuths).mockResolvedValue({ auths: [], vault_configured: true });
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

test("an Anthropic API key is added from its form: name, key, billing and priority, then the key field is cleared", async () => {
  page();
  await screen.findByText("coding plan");
  const add = screen.getByRole("button", { name: "Add API key" }) as HTMLButtonElement;
  expect(add.disabled).toBe(true);
  fireEvent.change(screen.getByLabelText("Key name"), { target: { value: "console-key" } });
  fireEvent.change(screen.getByLabelText("Anthropic API key"), { target: { value: "sk-ant-api03-test" } });
  fireEvent.change(screen.getByLabelText("Billing"), { target: { value: "free" } });
  fireEvent.change(screen.getByLabelText("Priority (optional)"), { target: { value: "2.5" } });
  expect(add.disabled).toBe(true);
  expect(screen.getByText("Priority must be a whole number.")).toBeTruthy();
  fireEvent.change(screen.getByLabelText("Priority (optional)"), { target: { value: "3" } });
  expect(add.disabled).toBe(false);
  fireEvent.click(add);
  await waitFor(() =>
    expect(anthropic.addApiKey).toHaveBeenCalledWith({ label: "console-key", key: "sk-ant-api03-test", billing: "free", priority: 3 }),
  );
  await waitFor(() => expect((screen.getByLabelText("Anthropic API key") as HTMLInputElement).value).toBe(""));
});

test("an API key without a priority leaves it to the server, and prepaid credit is the default", async () => {
  page();
  await screen.findByText("coding plan");
  fireEvent.change(screen.getByLabelText("Key name"), { target: { value: "credit-key" } });
  fireEvent.change(screen.getByLabelText("Anthropic API key"), { target: { value: "sk-ant-api03-x" } });
  fireEvent.click(screen.getByRole("button", { name: "Add API key" }));
  await waitFor(() =>
    expect(anthropic.addApiKey).toHaveBeenCalledWith({
      label: "credit-key", key: "sk-ant-api03-x", billing: "credit", priority: undefined, billing_day: undefined,
    }),
  );
});

test("an API key's billing day is sent with it, and one out of 1-31 is refused", async () => {
  page();
  await screen.findByText("coding plan");
  const add = screen.getByRole("button", { name: "Add API key" }) as HTMLButtonElement;
  fireEvent.change(screen.getByLabelText("Key name"), { target: { value: "console-key" } });
  fireEvent.change(screen.getByLabelText("Anthropic API key"), { target: { value: "sk-ant-api03-test" } });
  fireEvent.change(screen.getByLabelText("Billing day (1–31, optional)"), { target: { value: "32" } });
  expect(add.disabled).toBe(true);
  expect(screen.getByText("Billing day must be a whole number from 1 to 31.")).toBeTruthy();
  fireEvent.change(screen.getByLabelText("Billing day (1–31, optional)"), { target: { value: "15" } });
  expect(add.disabled).toBe(false);
  fireEvent.click(add);
  await waitFor(() =>
    expect(anthropic.addApiKey).toHaveBeenCalledWith({
      label: "console-key", key: "sk-ant-api03-test", billing: "credit", priority: undefined, billing_day: 15,
    }),
  );
});

const freeKey = (billing_day: number | null) => ({
  id: 7, label: "console-free", kind: "api_key" as const, billing: "free" as const, billing_day, ahead_until: null,
  account_email: null, status: "available" as const, cooldown_until: null, cooldown_reason: null, priority: 20,
  token_valid: true, expires_at: null, last_refreshed_at: null, last_leased_at: null, usage: null, usage_checked_at: null,
});

test("a free key card says its billing day, and the day is saved from the card", async () => {
  vi.mocked(anthropic.listAuths).mockResolvedValue({ auths: [freeKey(15)], vault_configured: true });
  page();
  expect(await screen.findByText(/resets on day 15 of each month/)).toBeTruthy();
  const input = screen.getByLabelText("Billing day") as HTMLInputElement;
  expect(input.value).toBe("15");
  const save = screen.getByRole("button", { name: "Save billing day" }) as HTMLButtonElement;
  expect(save.disabled).toBe(true);
  fireEvent.change(input, { target: { value: "0" } });
  expect(save.disabled).toBe(true);
  fireEvent.change(input, { target: { value: "20" } });
  fireEvent.click(save);
  await waitFor(() =>
    expect(anthropic.updateApiKeySettings).toHaveBeenCalledWith({ label: "console-free", billing_day: 20 }),
  );
});

test("without a billing day the card says the 1st is assumed, and asks for it", async () => {
  vi.mocked(anthropic.listAuths).mockResolvedValue({ auths: [freeKey(null)], vault_configured: true });
  page();
  expect(await screen.findByText(/billing day not set, so a spent key is assumed to reset on the 1st/)).toBeTruthy();
  expect((screen.getByLabelText("Billing day") as HTMLInputElement).value).toBe("");
});

test("this week's capacity bar at the top, from the usage stats, linking to the breakdown", async () => {
  page();
  const glance = await screen.findByRole("region", { name: "Usage this week" });
  expect(usage.getUsageStats).toHaveBeenCalledWith();
  expect(within(glance).getByText("Work used $3,923 of the work subscriptions' $5,424 (72%)")).toBeTruthy();
  expect(within(glance).getAllByText(/^(WORK|WORK 2|PERSONAL|TEMPORARY)$/)).toHaveLength(4);
  expect(within(glance).getByRole("link", { name: /Breakdown/ }).getAttribute("href")).toBe("/stats");
});

test("no usage stats, no bar: the accounts still show", async () => {
  vi.mocked(usage.getUsageStats).mockRejectedValueOnce(new Error("API error 500"));
  page();
  expect(await screen.findByText("coding plan")).toBeTruthy();
  expect(screen.queryByRole("region", { name: "Usage this week" })).toBeNull();
});
