import type { UsageStats } from "../api/usageStats";

/**
 * A GET /api/usage/stats answer for tests: the week of 2026-12-14 (partial)
 * and the one before, with the live capacities of 2026-12-19.
 */
export function usageStatsFixture(overrides: Partial<UsageStats> = {}): UsageStats {
  const week = (start: string, end: string, partial: boolean) => ({
    start,
    end,
    since: `${start}T00:00:00Z`,
    until: `${end}T00:00:00Z`,
    partial,
    elapsed_fraction: partial ? 0.75 : 1,
  });
  const account = (label: string, paid_by: "work" | "operator", capacity_usd: number, plan: string, units: number) => ({
    label,
    paid_by,
    capacity_usd,
    method: "measured" as const,
    plan,
    plan_units: units,
    utilization: 97,
    current_estimate: false,
  });
  const capacity = {
    accounts: [
      account("work", "work", 2768, "ultra", 10),
      account("work-2", "work", 2656, "ultra", 10),
      account("personal", "operator", 1269, "max", 5),
      account("temporary", "operator", 1272, "max", 5),
    ],
    work_usd: 5424,
    operator_usd: 2541,
    total_usd: 7965,
  };

  return {
    week: week("2026-12-14", "2026-12-21", true),
    previous_week: week("2026-12-07", "2026-12-14", false),
    settings: { work_path: "/Work", work_accounts: ["work", "work-2"], plans: {} },
    work_fleets: ["norgips", "ipsum-fleet"],
    capacity_usd: 5424,
    capacity: { this: capacity, previous: capacity },
    summary: {
      this: {
        work_usd: 3923,
        other_usd: 4279,
        total_usd: 8202,
        work_share: 0.4783,
        work_of_capacity: 0.7233,
        projected_work_usd: 5231,
        api_keys_usd: 38,
        requests: 70214,
      },
      previous: {
        work_usd: 2453,
        other_usd: 4567,
        total_usd: 7020,
        work_share: 0.3494,
        work_of_capacity: 0.4522,
        projected_work_usd: null,
        api_keys_usd: 0,
        requests: 60471,
      },
    },
    who_pays: {
      this: {
        work_on_work_paid_usd: 2493,
        work_on_operator_paid_usd: 1430,
        other_on_work_paid_usd: 2698,
        other_on_operator_paid_usd: 1581,
        work_paid_usd: 5191,
        net_usd: 1268,
      },
      previous: {
        work_on_work_paid_usd: 1000,
        work_on_operator_paid_usd: 1453,
        other_on_work_paid_usd: 400,
        other_on_operator_paid_usd: 4167,
        work_paid_usd: 1400,
        net_usd: -1053,
      },
    },
    fleets: [
      { fleet: "runejs", work: false, this_usd: 2975, previous_usd: 0, this_work_usd: 0, previous_work_usd: 0, this_requests: 19848, previous_requests: 0, seats: 2 },
      { fleet: "norgips", work: true, this_usd: 2971, previous_usd: 2202, this_work_usd: 2971, previous_work_usd: 2202, this_requests: 32001, previous_requests: 22390, seats: 2 },
      { fleet: null, work: false, this_usd: 1155, previous_usd: 1923, this_work_usd: 583, previous_work_usd: 139, this_requests: 13586, previous_requests: 18546, seats: 2 },
    ],
    seats: [
      { slot: null, seat: "norgips-tools-92cb", fleet: "norgips", work: true, this_usd: 655, previous_usd: 345, this_requests: 4664, previous_requests: 2015 },
      { slot: null, seat: "RuneJS-nextgen-quests", fleet: "runejs", work: false, this_usd: 615, previous_usd: 0, this_requests: 3999, previous_requests: 0 },
      { slot: null, seat: "Work", fleet: null, work: true, this_usd: 583, previous_usd: 139, this_requests: 3000, previous_requests: 900 },
      { slot: null, seat: "norgips-ceo", fleet: "norgips", work: true, this_usd: 517, previous_usd: 479, this_requests: 3363, previous_requests: 3391 },
      { slot: null, seat: "rune-js-cache-data", fleet: "runejs", work: false, this_usd: 522, previous_usd: 0, this_requests: 3488, previous_requests: 0 },
      { slot: null, seat: "steamos", fleet: null, work: false, this_usd: 572, previous_usd: 1784, this_requests: 3000, previous_requests: 9000 },
      { slot: "norgips-v2", seat: "norgips-v2-t65416", fleet: "norgips", work: true, this_usd: 300, previous_usd: 100, this_requests: 900, previous_requests: 300 },
      { slot: "norgips-v2", seat: "norgips-v2-t65417", fleet: "norgips", work: true, this_usd: 200, previous_usd: 50, this_requests: 600, previous_requests: 150 },
    ],
    slots: [
      { slot: "norgips-v2", fleet: "norgips", work: true, workers: 2, this_usd: 500, previous_usd: 150, this_requests: 1500, previous_requests: 450 },
    ],
    accounts: [
      { account: "work", work_paid: true, this_usd: 2637, previous_usd: 2321, this_requests: 23250, previous_requests: 19202 },
      { account: "personal", work_paid: false, this_usd: 1256, previous_usd: 1278, this_requests: 9691, previous_requests: 9890 },
    ],
    other_providers: [{ provider: "zai", this_requests: 2000, previous_requests: 4352 }],
    ...overrides,
  };
}
