import { describe, expect, it } from "vitest";
import type { CapacityAccount, UsageSummary, WeekCapacity } from "../api/usageStats";
import { addDays, barLayout, change, formatUsd, netSentence, segmentName, weekRange, workCapacitySentence } from "./usageStats";

const sub = (label: string, paid_by: "work" | "operator", capacity_usd: number | null, extra: Partial<CapacityAccount> = {}): CapacityAccount => ({
  label, paid_by, capacity_usd, method: capacity_usd === null ? "unknown" : "measured", plan: null, plan_units: null,
  utilization: null, current_estimate: false, ...extra,
});

const capacity = (accounts: CapacityAccount[]): WeekCapacity => ({ accounts, work_usd: null, operator_usd: null, total_usd: null });

const used = (work_usd: number, other_usd: number): UsageSummary => ({
  work_usd, other_usd, total_usd: work_usd + other_usd, work_share: null, work_of_capacity: null,
  projected_work_usd: null, api_keys_usd: 0, requests: 0,
});

describe("formatting", () => {
  it("dollars: no decimals from $10 up, two below", () => {
    expect(formatUsd(2768.4)).toBe("$2,768");
    expect(formatUsd(9.5)).toBe("$9.50");
    expect(formatUsd(0)).toBe("$0.00");
    expect(formatUsd(null)).toBe("—");
  });

  it("change against last week", () => {
    expect(change(112, 100)).toEqual({ direction: "up", text: "↑ 12%" });
    expect(change(95, 100)).toEqual({ direction: "down", text: "↓ 5%" });
    expect(change(5, 0)).toEqual({ direction: "new", text: "new" });
    expect(change(0, 0)).toEqual({ direction: "none", text: "—" });
  });

  it("weeks: Monday to Sunday, paged by seven days", () => {
    expect(addDays("2026-12-14", -7)).toBe("2026-12-07");
    expect(addDays("2026-12-28", 7)).toBe("2027-01-04");
    expect(weekRange({ start: "2026-12-14", end: "2026-12-21" })).toBe("14 Dec – 20 Dec 2026");
    expect(segmentName("work-2")).toBe("WORK 2");
  });
});

describe("barLayout", () => {
  const subs = [sub("work", "work", 3000), sub("work-2", "work", 3000), sub("personal", "operator", 1000), sub("temporary", "operator", 1000)];

  it("each subscription as wide as its capacity; the fill work first, then the rest", () => {
    const l = barLayout(capacity(subs), used(1600, 2400));
    expect(l.segments.map((s) => s.widthPct)).toEqual([37.5, 37.5, 12.5, 12.5]);
    expect(l.segments.map((s) => s.operatorStart)).toEqual([false, false, true, false]);
    expect({ work: l.workPct, other: l.otherPct }).toEqual({ work: 20, other: 30 });
    expect({ workCap: l.workCapacityUsd, over: l.workOverUsd, overflow: l.overflowUsd }).toEqual({ workCap: 6000, over: 0, overflow: 0 });
  });

  it("work past its own capacity, and use past every subscription's, runs to the end", () => {
    const l = barLayout(capacity(subs), used(7000, 2000));
    expect(l.workOverUsd).toBe(1000);
    expect(l.overflowUsd).toBe(1000);
    expect(l.workPct + l.otherPct).toBe(100);
    expect(l.workPct).toBe(87.5);
  });

  it("nothing measured: drawn hatched by plan, no fill; no plan either: left out", () => {
    const l = barLayout(
      capacity([
        sub("work", "work", null, { plan: "ultra", plan_units: 10 }),
        sub("personal", "operator", null, { plan: "max", plan_units: 5 }),
        sub("mystery", "operator", null),
      ]),
      used(100, 100),
    );
    expect(l.scaled).toBe(false);
    expect(l.segments.map((s) => [s.label, Math.round(s.widthPct), s.hatched])).toEqual([["work", 67, true], ["personal", 33, true]]);
    expect(l.omitted).toEqual(["mystery"]);
    expect({ work: l.workPct, other: l.otherPct }).toEqual({ work: 0, other: 0 });
    expect(workCapacitySentence(l, used(100, 100))).toBeNull();
  });

  it("the sentence: what work used of its subscriptions", () => {
    const l = barLayout(capacity(subs), used(1500, 0));
    expect(workCapacitySentence(l, used(1500, 0))).toBe("Work used $1,500 of the work subscriptions' $6,000 (25%)");
  });
});

describe("netSentence", () => {
  it("says who covered whom, either way", () => {
    expect(netSentence(2422)).toBe("Work's accounts served $2,422 more than work used");
    expect(netSentence(-803)).toBe("Your accounts covered $803 of work's usage beyond what work's accounts served");
  });
});
