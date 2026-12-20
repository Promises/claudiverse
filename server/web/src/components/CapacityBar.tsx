import type { UsageSummary, WeekCapacity } from "../api/usageStats";
import { barLayout, formatPct, formatUsd, workCapacitySentence, type BarSegment } from "../lib/usageStats";
import styles from "./CapacityBar.module.css";

const METHOD_HINT: Record<BarSegment["method"], string> = {
  measured: "measured",
  plan: "by plan",
  unknown: "unknown",
};

function segmentHint(s: BarSegment): string {
  const parts = [s.capacityUsd !== null ? formatUsd(s.capacityUsd) : null, METHOD_HINT[s.method]];
  if (s.currentEstimate) parts.push("current estimate");
  return parts.filter(Boolean).join(" · ");
}

/**
 * A week's subscriptions as one bar, each account as wide as its weekly
 * capacity (API list-price dollars), work's first; filled from the left with
 * the week's work use, then everything else. Work's fill reaching past the
 * first of the operator's accounts means work used more than its own
 * subscriptions provide.
 *
 * `size` "small" is last week's, under this week's; `compact` is the glance
 * on the Accounts page: labels without their figures, no projection.
 */
export default function CapacityBar({
  capacity,
  summary,
  partial = false,
  size = "large",
  compact = false,
  heading,
}: {
  capacity: WeekCapacity;
  summary: UsageSummary;
  /** The week is not over: show the projection. */
  partial?: boolean;
  size?: "large" | "small";
  compact?: boolean;
  heading?: string;
}) {
  const layout = barLayout(capacity, summary);
  const sentence = workCapacitySentence(layout, summary);
  const rootClass = [styles.bar, size === "small" ? styles.small : styles.large, compact ? styles.compact : ""]
    .filter(Boolean)
    .join(" ");

  return (
    <figure className={rootClass}>
      {heading && <figcaption className={styles.heading}>{heading}</figcaption>}

      {layout.segments.length === 0 ? (
        <p className={styles.note}>No subscription has a known capacity this week.</p>
      ) : (
        <>
          <div className={styles.labels} aria-hidden="true">
            {layout.segments.map((s) => (
              <span
                key={s.label}
                className={`${styles.segmentLabel} ${s.operatorStart ? styles.labelOperatorStart : ""}`}
                style={{ width: `${s.widthPct}%` }}
              >
                <span className={styles.segmentName} title={s.name}>{s.name}</span>
                {!compact && <span className={styles.segmentHint}>{segmentHint(s)}</span>}
              </span>
            ))}
          </div>

          <div
            className={styles.track}
            role="img"
            aria-label={`Work ${formatUsd(summary.work_usd)}, non-work ${formatUsd(summary.other_usd)}, of ${formatUsd(layout.totalCapacityUsd)} subscription capacity`}
          >
            <div className={styles.workFill} style={{ width: `${layout.workPct}%` }} />
            <div className={styles.otherFill} style={{ left: `${layout.workPct}%`, width: `${layout.otherPct}%` }} />
            <div className={styles.segments}>
              {layout.segments.map((s) => (
                <div
                  key={s.label}
                  data-segment={s.label}
                  className={[styles.segment, s.operatorStart ? styles.operatorStart : "", s.hatched ? styles.hatched : ""]
                    .filter(Boolean)
                    .join(" ")}
                  style={{ width: `${s.widthPct}%` }}
                  title={`${s.name}: ${segmentHint(s)}`}
                />
              ))}
            </div>
          </div>
        </>
      )}

      {!layout.scaled && layout.segments.length > 0 && (
        <p className={styles.note}>
          Capacity unknown this week: no account has used enough of its week to measure. Drawn by plan.
        </p>
      )}

      {sentence && <p className={styles.sentence}>{sentence}</p>}
      {layout.workOverUsd > 0 && (
        <p className={styles.over}>Work went {formatUsd(layout.workOverUsd)} into your own subscriptions</p>
      )}
      {layout.overflowUsd > 0 && (
        <p className={styles.note}>
          {formatUsd(layout.overflowUsd)} beyond every subscription's capacity (API keys covered it)
        </p>
      )}
      {!compact && partial && summary.projected_work_usd !== null && layout.workCapacityUsd > 0 && (
        <p className={styles.note}>
          Projected full week: {formatUsd(summary.projected_work_usd)} (
          {formatPct(summary.projected_work_usd / layout.workCapacityUsd)})
        </p>
      )}
      {!compact && summary.api_keys_usd > 0 && (
        <p className={styles.note}>API keys served {formatUsd(summary.api_keys_usd)}</p>
      )}
      {!compact && layout.omitted.length > 0 && (
        <p className={styles.note}>Not drawn (capacity and plan unknown): {layout.omitted.join(", ")}</p>
      )}

      <ul className={styles.legend}>
        <li className={styles.legendItem}>
          <span className={`${styles.swatch} ${styles.swatchWork}`} />
          Work {formatUsd(summary.work_usd)}
        </li>
        <li className={styles.legendItem}>
          <span className={`${styles.swatch} ${styles.swatchOther}`} />
          Non-work {formatUsd(summary.other_usd)}
        </li>
      </ul>
    </figure>
  );
}
