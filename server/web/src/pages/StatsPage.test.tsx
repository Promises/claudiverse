import { afterEach, expect, test, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import { MemoryRouter } from "react-router-dom";
import StatsPage from "./StatsPage";
import { usageStatsFixture } from "../lib/usageStats.fixture";

vi.mock("../api/usageStats", () => ({
  getUsageStats: vi.fn(async () => usageStatsFixture()),
}));
const api = await import("../api/usageStats");

afterEach(() => {
  cleanup();
  vi.clearAllMocks();
});

const page = () => render(<MemoryRouter><StatsPage /></MemoryRouter>);

// Loaded: this week's sentence is on the page.
const loaded = () => screen.findByText("Work used $3,923 of the work subscriptions' $5,424 (72%)");

const rowNames = (section: string) =>
  within(screen.getByRole("region", { name: section }))
    .getAllByRole("row")
    .slice(1)
    .map((r) => within(r).getAllByRole("cell")[0].textContent?.trim());

test("this week's bar first, with its sentence, last week's under it, and the summary", async () => {
  page();
  await loaded();
  expect(api.getUsageStats).toHaveBeenCalledWith(undefined);
  expect(screen.getByText("This week", { selector: "figcaption" })).toBeTruthy();
  expect(screen.getByText("14 Dec – 20 Dec 2026")).toBeTruthy();
  expect(screen.getByText("Work used $2,453 of the work subscriptions' $5,424 (45%)")).toBeTruthy();
  expect(screen.getAllByRole("img")).toHaveLength(2);

  const work = screen.getByRole("region", { name: "Work" });
  expect(within(work).getByText("$3,923")).toBeTruthy();
  expect(within(work).getByText("last week $2,453")).toBeTruthy();
  expect(within(screen.getByRole("region", { name: "Work share" })).getByText("48%")).toBeTruthy();
});

test("fleets by this week; picking one shows its seats", async () => {
  page();
  await loaded();
  expect(rowNames("Fleets")).toEqual(["runejs", "norgips Work", "No fleet incl. $583 work"]);

  fireEvent.click(screen.getByRole("button", { name: "norgips" }));
  expect(screen.getByRole("heading", { name: "Seats · norgips" })).toBeTruthy();
  expect(rowNames("Seats")).toEqual(["norgips-tools-92cb Work", "norgips-ceo Work", "norgips-v2 · 2 workers Work"]);

  fireEvent.click(screen.getByRole("button", { name: "No fleet" }));
  expect(rowNames("Seats")).toEqual(["Work Work", "steamos"]);

  fireEvent.click(screen.getByRole("button", { name: "All fleets" }));
  expect(rowNames("Seats")).toHaveLength(7);
});

test("seats sort by this week or last, and filter to work only", async () => {
  page();
  await loaded();
  const seats = () => rowNames("Seats").map((n) => n?.replace(/ Work$/, ""));
  expect(seats()).toEqual([
    "norgips-tools-92cb", "RuneJS-nextgen-quests", "Work", "steamos", "rune-js-cache-data", "norgips-ceo",
    "norgips-v2 · 2 workers",
  ]);

  const controls = within(screen.getByRole("region", { name: "Seats" }));
  fireEvent.click(controls.getByRole("button", { name: "Last week" }));
  expect(seats().slice(0, 3)).toEqual(["steamos", "norgips-ceo", "norgips-tools-92cb"]);

  fireEvent.click(controls.getByRole("button", { name: "Work only" }));
  expect(seats()).toEqual(["norgips-ceo", "norgips-tools-92cb", "norgips-v2 · 2 workers", "Work"]);
});

test("the previous week arrow asks for the Monday before; This week goes back", async () => {
  page();
  await loaded();
  expect((screen.getByRole("button", { name: "Next week" }) as HTMLButtonElement).disabled).toBe(true);

  vi.mocked(api.getUsageStats).mockResolvedValueOnce(
    usageStatsFixture({
      week: { start: "2026-12-07", end: "2026-12-14", since: "", until: "", partial: false, elapsed_fraction: 1 },
      previous_week: { start: "2026-11-30", end: "2026-12-07", since: "", until: "", partial: false, elapsed_fraction: 1 },
    }),
  );
  fireEvent.click(screen.getByRole("button", { name: "Previous week" }));
  await waitFor(() => expect(api.getUsageStats).toHaveBeenLastCalledWith("2026-12-07"));
  expect(await screen.findByText("7 Dec – 13 Dec 2026")).toBeTruthy();

  fireEvent.click(within(screen.getByRole("navigation", { name: "Week" })).getByRole("button", { name: "This week" }));
  await waitFor(() => expect(api.getUsageStats).toHaveBeenLastCalledWith(undefined));
});

test("who paid is in the details, with the net either way", async () => {
  page();
  await loaded();
  expect(screen.getByText("Details: who paid")).toBeTruthy();
  expect(screen.getByText("Work's accounts served $1,268 more than work used")).toBeTruthy();
  expect(
    screen.getByText("Your accounts covered $1,053 of work's usage beyond what work's accounts served"),
  ).toBeTruthy();
});

test("a failed read says why", async () => {
  vi.mocked(api.getUsageStats).mockRejectedValueOnce(new Error("week is a date, YYYY-MM-DD (HTTP 400)"));
  page();
  expect(await screen.findByText("week is a date, YYYY-MM-DD (HTTP 400)")).toBeTruthy();
});

test("a runner slot is one row that opens to its workers", async () => {
  page();
  await loaded();
  const slot = screen.getByRole("button", { name: "norgips-v2 · 2 workers" });
  expect(slot.getAttribute("aria-expanded")).toBe("false");
  expect(screen.queryByText("norgips-v2-t65416")).toBeNull();

  fireEvent.click(slot);
  expect(slot.getAttribute("aria-expanded")).toBe("true");
  const names = rowNames("Seats");
  const at = names.indexOf("norgips-v2 · 2 workers Work");
  expect(names.slice(at + 1, at + 3)).toEqual(["norgips-v2-t65416", "norgips-v2-t65417"]);

  fireEvent.click(slot);
  expect(screen.queryByText("norgips-v2-t65416")).toBeNull();
});

test("the top 25 seats, then Show all", async () => {
  const base = usageStatsFixture();
  const many = Array.from({ length: 30 }, (_, i) => ({
    slot: null, seat: `seat-${i}`, fleet: "lorem-fleet", work: false, this_usd: 100 - i, previous_usd: 0, this_requests: 1, previous_requests: 0,
  }));
  vi.mocked(api.getUsageStats).mockResolvedValueOnce({ ...base, seats: many, slots: [] });
  page();
  await loaded();
  expect(rowNames("Seats")).toHaveLength(25);
  expect(rowNames("Seats")[24]).toBe("seat-24");

  fireEvent.click(screen.getByRole("button", { name: "Show all (30)" }));
  expect(rowNames("Seats")).toHaveLength(30);
  fireEvent.click(screen.getByRole("button", { name: "Show top 25" }));
  expect(rowNames("Seats")).toHaveLength(25);
});
