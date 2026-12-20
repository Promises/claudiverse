import type { UsageSummary, UsageWeek, WeekCapacity } from "../api/usageStats";

/** Dollars: no decimals from $10 up, else two. `null` is "—". */
export function formatUsd(n: number | null | undefined): string {
  if (typeof n !== "number" || Number.isNaN(n)) return "—";
  const digits = Math.abs(n) >= 10 ? 0 : 2;
  return n.toLocaleString("en-US", {
    style: "currency",
    currency: "USD",
    minimumFractionDigits: digits,
    maximumFractionDigits: digits,
  });
}

/** A fraction (0.42) as a whole percent ("42%"). `null` is "—". */
export function formatPct(fraction: number | null | undefined): string {
  if (typeof fraction !== "number" || Number.isNaN(fraction)) return "—";
  return `${Math.round(fraction * 100)}%`;
}

export type ChangeDirection = "up" | "down" | "flat" | "new" | "none";

/** This week against last: "↑ 12%", "↓ 5%", "new" (nothing last week), or "—" (nothing either week). */
export function change(current: number, previous: number): { direction: ChangeDirection; text: string } {
  if (previous <= 0) return current > 0 ? { direction: "new", text: "new" } : { direction: "none", text: "—" };
  const pct = Math.round(((current - previous) / previous) * 100);
  if (pct === 0) return { direction: "flat", text: "0%" };
  return pct > 0 ? { direction: "up", text: `↑ ${pct}%` } : { direction: "down", text: `↓ ${-pct}%` };
}

/** `iso` (YYYY-MM-DD) moved by `days`. */
export function addDays(iso: string, days: number): string {
  const d = new Date(`${iso}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + days);
  return d.toISOString().slice(0, 10);
}

/** "14 Dec – 20 Dec 2026": Monday to Sunday (the week's `end` is the next Monday). */
export function weekRange(week: Pick<UsageWeek, "start" | "end">): string {
  const fmt = (iso: string, year: boolean) =>
    new Date(`${iso}T00:00:00Z`).toLocaleDateString("en-GB", {
      day: "numeric",
      month: "short",
      ...(year ? { year: "numeric" } : {}),
      timeZone: "UTC",
    });
  return `${fmt(week.start, false)} – ${fmt(addDays(week.end, -1), true)}`;
}

/** An account label as the bar shows it: "work-2" → "WORK 2". */
export function segmentName(label: string): string {
  return label.replace(/[-_]+/g, " ").toUpperCase();
}

export interface BarSegment {
  label: string;
  name: string;
  paidBy: "work" | "operator";
  method: "measured" | "plan" | "unknown";
  capacityUsd: number | null;
  /** Its share of the bar, 0-100. */
  widthPct: number;
  /** Drawn hatched: its size is only its plan's, with no dollars to it. */
  hatched: boolean;
  currentEstimate: boolean;
  /** The first of the operator's subscriptions: where work's capacity ends. */
  operatorStart: boolean;
}

export interface BarLayout {
  segments: BarSegment[];
  /** Accounts with neither a capacity nor a plan: not drawn. */
  omitted: string[];
  /** Whether the bar has a dollar scale (any account's capacity is known). */
  scaled: boolean;
  totalCapacityUsd: number;
  workCapacityUsd: number;
  /** The fill, 0-100 of the bar: work's use from the left, then the rest. */
  workPct: number;
  otherPct: number;
  /** Use beyond every subscription's capacity (API keys served it). */
  overflowUsd: number;
  /** Work's use beyond the work subscriptions' capacity. */
  workOverUsd: number;
}

/**
 * The capacity bar of a week: the subscriptions end to end, each as wide as
 * its weekly capacity, and the week's use filled from the left, work first.
 * An account of unknown capacity is drawn at its plan's size, hatched, only
 * when no account has a dollar figure (nothing to scale against); without a
 * plan either, it is left out.
 */
export function barLayout(capacity: WeekCapacity, summary: UsageSummary): BarLayout {
  const known = capacity.accounts.filter((a) => typeof a.capacity_usd === "number" && a.capacity_usd > 0);
  const scaled = known.length > 0;
  const drawn = capacity.accounts.filter((a) =>
    scaled ? known.includes(a) : typeof a.plan_units === "number" && a.plan_units > 0,
  );
  const size = (a: (typeof drawn)[number]) => (scaled ? (a.capacity_usd as number) : (a.plan_units as number));
  const total = drawn.reduce((sum, a) => sum + size(a), 0);
  const firstOperator = drawn.find((a) => a.paid_by === "operator");

  const segments = drawn.map((a) => ({
    label: a.label,
    name: segmentName(a.label),
    paidBy: a.paid_by,
    method: a.method,
    capacityUsd: a.capacity_usd,
    widthPct: total > 0 ? (size(a) / total) * 100 : 0,
    hatched: !scaled,
    currentEstimate: a.current_estimate,
    operatorStart: a === firstOperator && a !== drawn[0],
  }));

  const totalCapacityUsd = scaled ? total : 0;
  const workCapacityUsd = scaled
    ? drawn.filter((a) => a.paid_by === "work").reduce((sum, a) => sum + size(a), 0)
    : 0;
  const used = summary.work_usd + summary.other_usd;
  const toPct = (usd: number) => (totalCapacityUsd > 0 ? Math.min(usd / totalCapacityUsd, 1) * 100 : 0);
  const workPct = toPct(summary.work_usd);

  return {
    segments,
    omitted: capacity.accounts.filter((a) => !drawn.includes(a)).map((a) => a.label),
    scaled,
    totalCapacityUsd,
    workCapacityUsd,
    workPct,
    otherPct: toPct(used) - workPct,
    overflowUsd: scaled ? Math.max(0, used - totalCapacityUsd) : 0,
    workOverUsd: scaled && workCapacityUsd > 0 ? Math.max(0, summary.work_usd - workCapacityUsd) : 0,
  };
}

/** The bar's sentence: what work used of its subscriptions; null with none to compare against. */
export function workCapacitySentence(layout: BarLayout, summary: UsageSummary): string | null {
  if (layout.workCapacityUsd <= 0) return null;
  const pct = formatPct(summary.work_usd / layout.workCapacityUsd);
  return `Work used ${formatUsd(summary.work_usd)} of the work subscriptions' ${formatUsd(layout.workCapacityUsd)} (${pct})`;
}

/** Who covered whom, from who-pays' net (work-paid served minus work used). */
export function netSentence(net: number): string {
  if (net > 0) return `Work's accounts served ${formatUsd(net)} more than work used`;
  if (net < 0) return `Your accounts covered ${formatUsd(-net)} of work's usage beyond what work's accounts served`;
  return "Work's accounts served exactly what work used";
}
