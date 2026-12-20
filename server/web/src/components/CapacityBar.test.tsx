import { afterEach, expect, test } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";
import CapacityBar from "./CapacityBar";
import { usageStatsFixture } from "../lib/usageStats.fixture";

afterEach(cleanup);

const widths = (container: HTMLElement) =>
  Array.from(container.querySelectorAll<HTMLElement>("[data-segment]")).map((el) => [
    el.dataset.segment,
    parseFloat(el.style.width),
  ]);

test("segments in bar order, each as wide as its weekly capacity", () => {
  const data = usageStatsFixture();
  const { container } = render(<CapacityBar capacity={data.capacity.this} summary={data.summary.this} partial />);
  const total = 2768 + 2656 + 1269 + 1272;
  const got = widths(container);
  expect(got.map(([label]) => label)).toEqual(["work", "work-2", "personal", "temporary"]);
  for (const [[, width], capacity] of got.map((g, i) => [g, [2768, 2656, 1269, 1272][i]] as const)) {
    expect(width).toBeCloseTo((capacity / total) * 100, 6);
  }
  expect(screen.getByText("WORK 2")).toBeTruthy();
  expect(screen.getByText("Work used $3,923 of the work subscriptions' $5,424 (72%)")).toBeTruthy();
  expect(screen.getByText(/Projected full week: \$5,231/)).toBeTruthy();
  expect(screen.getByText("API keys served $38")).toBeTruthy();
});

test("'went into your own subscriptions' only when work used more than its own", () => {
  const data = usageStatsFixture();
  const { rerender } = render(<CapacityBar capacity={data.capacity.this} summary={data.summary.this} />);
  expect(screen.queryByText(/into your own subscriptions/)).toBeNull();

  const over = { ...data.summary.this, work_usd: 6000, other_usd: 2500 };
  rerender(<CapacityBar capacity={data.capacity.this} summary={over} />);
  expect(screen.getByText("Work went $576 into your own subscriptions")).toBeTruthy();
  // 8,500 used of 7,965: the rest was API keys'.
  expect(screen.getByText("$535 beyond every subscription's capacity (API keys covered it)")).toBeTruthy();
});

test("compact: the labels without their figures, and no projection", () => {
  const data = usageStatsFixture();
  render(<CapacityBar compact capacity={data.capacity.this} summary={data.summary.this} partial />);
  expect(screen.getByText("WORK")).toBeTruthy();
  expect(screen.queryByText(/measured/)).toBeNull();
  expect(screen.queryByText(/Projected/)).toBeNull();
});
