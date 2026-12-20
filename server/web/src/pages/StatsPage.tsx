import { useCallback, useEffect, useMemo, useState } from "react";
import { Link } from "react-router-dom";
import { getUsageStats, type SeatUsage, type SlotUsage, type UsageStats, type WhoPays } from "../api/usageStats";
import CapacityBar from "../components/CapacityBar";
import FreshSignIn from "../components/FreshSignIn";
import { useDocumentTitle } from "../hooks/useDocumentTitle";
import { isAppOnlyError } from "../lib/appOnly";
import { addDays, change, formatPct, formatUsd, netSentence, weekRange } from "../lib/usageStats";
import styles from "./StatsPage.module.css";

type FleetKey = string | null;
type SeatSort = "this" | "previous";

const CHANGE_CLASS: Record<string, string> = {
  up: styles.up,
  down: styles.down,
};

function Change({ current, previous }: { current: number; previous: number }) {
  const c = change(current, previous);
  return <span className={CHANGE_CLASS[c.direction] || styles.muted}>{c.text}</span>;
}

function WorkBadge() {
  return <span className={styles.badge}>Work</span>;
}

function fleetName(fleet: FleetKey): string {
  return fleet ?? "No fleet";
}

/** Work against everything else, this week and last: the numbers behind the bars. */
function SummaryCards({ data }: { data: UsageStats }) {
  const { this: now, previous } = data.summary;
  const cards = [
    { title: "Work", now: formatUsd(now.work_usd), before: formatUsd(previous.work_usd) },
    { title: "Other", now: formatUsd(now.other_usd), before: formatUsd(previous.other_usd) },
    { title: "Work share", now: formatPct(now.work_share), before: formatPct(previous.work_share) },
    {
      title: "Work of its capacity",
      now: formatPct(now.work_of_capacity),
      before: formatPct(previous.work_of_capacity),
    },
  ];

  return (
    <div className={styles.cards}>
      {cards.map((c) => (
        <section key={c.title} className={styles.card} aria-label={c.title}>
          <div className={styles.cardTitle}>{c.title}</div>
          <div className={styles.cardValue}>{c.now}</div>
          <div className={styles.muted}>last week {c.before}</div>
        </section>
      ))}
    </div>
  );
}

function FleetsTable({
  data,
  selected,
  onSelect,
}: {
  data: UsageStats;
  selected: FleetKey | undefined;
  onSelect: (fleet: FleetKey | undefined) => void;
}) {
  return (
    <section className={styles.section} aria-label="Fleets">
      <h2 className={styles.sectionTitle}>Fleets</h2>
      <p className={styles.hint}>Pick a fleet to see its seats.</p>
      <div className={styles.tableWrap}>
        <table className={styles.table}>
          <thead>
            <tr>
              <th>Fleet</th>
              <th className={styles.num}>This week</th>
              <th className={styles.num}>Last week</th>
              <th className={styles.num}>Change</th>
              <th className={styles.num}>Requests</th>
            </tr>
          </thead>
          <tbody>
            {data.fleets.map((f) => {
              const isSelected = selected !== undefined && selected === f.fleet;
              return (
                <tr key={f.fleet ?? "\u0000none"} className={isSelected ? styles.selectedRow : undefined}>
                  <td>
                    <button
                      className={styles.rowButton}
                      aria-pressed={isSelected}
                      onClick={() => onSelect(isSelected ? undefined : f.fleet)}
                    >
                      {fleetName(f.fleet)}
                    </button>{" "}
                    {f.work && <WorkBadge />}
                    {!f.work && f.this_work_usd > 0 && (
                      <span className={styles.muted}>incl. {formatUsd(f.this_work_usd)} work</span>
                    )}
                  </td>
                  <td className={styles.num}>{formatUsd(f.this_usd)}</td>
                  <td className={styles.num}>{formatUsd(f.previous_usd)}</td>
                  <td className={styles.num}>
                    <Change current={f.this_usd} previous={f.previous_usd} />
                  </td>
                  <td className={styles.num}>{f.this_requests.toLocaleString("en-US")}</td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
    </section>
  );
}

/** How many seat rows show before "Show all". */
const TOP_SEATS = 25;

type SeatEntry =
  | { kind: "seat"; key: string; row: SeatUsage }
  | { kind: "slot"; key: string; row: SlotUsage; workers: SeatUsage[] };

/** One seat, or a runner slot's workers as one row. */
function UsageCells({ row }: { row: { fleet: FleetKey; this_usd: number; previous_usd: number } }) {
  return (
    <>
      <td className={styles.muted}>{fleetName(row.fleet)}</td>
      <td className={styles.num}>{formatUsd(row.this_usd)}</td>
      <td className={styles.num}>{formatUsd(row.previous_usd)}</td>
      <td className={styles.num}>
        <Change current={row.this_usd} previous={row.previous_usd} />
      </td>
    </>
  );
}

/**
 * Seats by this or last week. A runner slot's workers (`norgips-v2-t65416`,
 * …) are one row, "norgips-v2 · N workers", that opens to them; the top
 * 25 rows show until "Show all".
 */
function SeatsTable({
  data,
  fleet,
  onClearFleet,
}: {
  data: UsageStats;
  fleet: FleetKey | undefined;
  onClearFleet: () => void;
}) {
  const [sort, setSort] = useState<SeatSort>("this");
  const [workOnly, setWorkOnly] = useState(false);
  const [showAll, setShowAll] = useState(false);
  const [open, setOpen] = useState<Set<string>>(new Set());

  const entries = useMemo(() => {
    const value = (r: { this_usd: number; previous_usd: number }) => (sort === "this" ? r.this_usd : r.previous_usd);
    const keep = (r: { fleet: FleetKey; work: boolean }) =>
      (fleet === undefined || r.fleet === fleet) && (!workOnly || r.work);
    const bySort = (a: { this_usd: number; previous_usd: number }, b: { this_usd: number; previous_usd: number }) =>
      value(b) - value(a);

    const seats: SeatEntry[] = data.seats
      .filter((s) => !s.slot && keep(s))
      .map((s) => ({ kind: "seat", key: `seat\u0000${s.seat}\u0000${s.fleet}`, row: s }));
    const slots: SeatEntry[] = (data.slots ?? []).filter(keep).map((sl) => ({
      kind: "slot",
      key: `slot\u0000${sl.slot}\u0000${sl.fleet}`,
      row: sl,
      workers: data.seats.filter((s) => s.slot === sl.slot && s.fleet === sl.fleet && keep(s)).sort(bySort),
    }));
    return [...seats, ...slots].sort((a, b) => bySort(a.row, b.row));
  }, [data.seats, data.slots, fleet, sort, workOnly]);

  const shown = showAll ? entries : entries.slice(0, TOP_SEATS);
  const toggle = (key: string) =>
    setOpen((o) => {
      const next = new Set(o);
      if (next.has(key)) next.delete(key);
      else next.add(key);
      return next;
    });

  return (
    <section className={styles.section} aria-label="Seats">
      <div className={styles.sectionHeader}>
        <h2 className={styles.sectionTitle}>
          Seats{fleet !== undefined && ` · ${fleetName(fleet)}`}
        </h2>
        {fleet !== undefined && (
          <button className={styles.button} onClick={onClearFleet}>
            All fleets
          </button>
        )}
      </div>
      <div className={styles.controls}>
        <span className={styles.muted}>Sort by</span>
        <button className={styles.button} aria-pressed={sort === "this"} onClick={() => setSort("this")}>
          This week
        </button>
        <button className={styles.button} aria-pressed={sort === "previous"} onClick={() => setSort("previous")}>
          Last week
        </button>
        <span className={styles.spacer} />
        <button className={styles.button} aria-pressed={workOnly} onClick={() => setWorkOnly((w) => !w)}>
          Work only
        </button>
      </div>
      {entries.length === 0 ? (
        <p className={styles.empty}>No seats.</p>
      ) : (
        <div className={styles.tableWrap}>
          <table className={styles.table}>
            <thead>
              <tr>
                <th>Seat</th>
                <th>Fleet</th>
                <th className={styles.num}>This week</th>
                <th className={styles.num}>Last week</th>
                <th className={styles.num}>Change</th>
              </tr>
            </thead>
            <tbody>
              {shown.map((e) =>
                e.kind === "seat" ? (
                  <tr key={e.key}>
                    <td>
                      {e.row.seat ?? "Unknown seat"} {e.row.work && <WorkBadge />}
                    </td>
                    <UsageCells row={e.row} />
                  </tr>
                ) : (
                  <SlotRows key={e.key} entry={e} open={open.has(e.key)} onToggle={() => toggle(e.key)} />
                ),
              )}
            </tbody>
          </table>
        </div>
      )}
      {entries.length > TOP_SEATS && (
        <button className={`${styles.button} ${styles.showAll}`} onClick={() => setShowAll((a) => !a)}>
          {showAll ? `Show top ${TOP_SEATS}` : `Show all (${entries.length})`}
        </button>
      )}
    </section>
  );
}

/** A runner slot's row, and its workers under it when open. */
function SlotRows({
  entry,
  open,
  onToggle,
}: {
  entry: Extract<SeatEntry, { kind: "slot" }>;
  open: boolean;
  onToggle: () => void;
}) {
  const { row, workers } = entry;
  return (
    <>
      <tr>
        <td>
          <button className={styles.rowButton} aria-expanded={open} onClick={onToggle}>
            {row.slot} · {row.workers} {row.workers === 1 ? "worker" : "workers"}
          </button>{" "}
          {row.work && <WorkBadge />}
        </td>
        <UsageCells row={row} />
      </tr>
      {open &&
        workers.map((w) => (
          <tr key={w.seat ?? ""}>
            <td className={styles.workerName}>{w.seat}</td>
            <UsageCells row={w} />
          </tr>
        ))}
    </>
  );
}

function AccountsTable({ data }: { data: UsageStats }) {
  return (
    <section className={styles.section} aria-label="Accounts">
      <h2 className={styles.sectionTitle}>Accounts that served it</h2>
      <div className={styles.tableWrap}>
        <table className={styles.table}>
          <thead>
            <tr>
              <th>Account</th>
              <th className={styles.num}>This week</th>
              <th className={styles.num}>Last week</th>
            </tr>
          </thead>
          <tbody>
            {data.accounts.map((a) => (
              <tr key={a.account ?? "\u0000none"}>
                <td>
                  {a.account ?? "No account"} {a.work_paid && <span className={styles.badge}>Work-paid</span>}
                </td>
                <td className={styles.num}>{formatUsd(a.this_usd)}</td>
                <td className={styles.num}>{formatUsd(a.previous_usd)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}

function ProvidersTable({ data }: { data: UsageStats }) {
  if (data.other_providers.length === 0) return null;
  return (
    <section className={styles.section} aria-label="Other providers">
      <h2 className={styles.sectionTitle}>Other providers</h2>
      <p className={styles.hint}>Not work, and no dollar figure: answered requests only.</p>
      <div className={styles.tableWrap}>
        <table className={styles.table}>
          <thead>
            <tr>
              <th>Provider</th>
              <th className={styles.num}>This week</th>
              <th className={styles.num}>Last week</th>
            </tr>
          </thead>
          <tbody>
            {data.other_providers.map((p) => (
              <tr key={p.provider}>
                <td>{p.provider}</td>
                <td className={styles.num}>{p.this_requests.toLocaleString("en-US")}</td>
                <td className={styles.num}>{p.previous_requests.toLocaleString("en-US")}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}

function WhoPaysWeek({ title, pays }: { title: string; pays: WhoPays }) {
  const rows = [
    ["Work on work's accounts", pays.work_on_work_paid_usd],
    ["Work on your accounts", pays.work_on_operator_paid_usd],
    ["Non-work on work's accounts", pays.other_on_work_paid_usd],
    ["Non-work on your accounts", pays.other_on_operator_paid_usd],
  ] as const;

  return (
    <div className={styles.whoPays}>
      <h3 className={styles.whoPaysTitle}>{title}</h3>
      <dl className={styles.amounts}>
        {rows.map(([label, usd]) => (
          <div key={label} className={styles.amount}>
            <dt className={styles.muted}>{label}</dt>
            <dd className={styles.num}>{formatUsd(usd)}</dd>
          </div>
        ))}
      </dl>
      <p className={styles.net}>{netSentence(pays.net_usd)}</p>
    </div>
  );
}

function Details({ data }: { data: UsageStats }) {
  return (
    <details className={styles.details}>
      <summary className={styles.detailsSummary}>Details: who paid</summary>
      <WhoPaysWeek title="This week" pays={data.who_pays.this} />
      <WhoPaysWeek title="Last week" pays={data.who_pays.previous} />
      <p className={styles.hint}>
        Work: the fleets {data.work_fleets.join(", ") || "(none)"} and every seat that ran under{" "}
        <code>{data.settings.work_path}</code>. Work's accounts: {data.settings.work_accounts.join(", ")}.
      </p>
    </details>
  );
}

/**
 * What the Anthropic usage went to, work or not, this week against last
 * (operator 2026-12-19: "I just need the total bar, to be able to see at a
 * glance"): this week's capacity bar first, last week's under it, then the
 * breakdown by fleet, seat, account and provider.
 */
export default function StatsPage() {
  useDocumentTitle("Usage");
  const [week, setWeek] = useState<string | undefined>(undefined);
  const [data, setData] = useState<UsageStats | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [fleet, setFleet] = useState<FleetKey | undefined>(undefined);

  const load = useCallback(async (w: string | undefined) => {
    setLoading(true);
    try {
      setData(await getUsageStats(w));
      setError(null);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    load(week);
  }, [load, week]);

  const current = data?.week;

  return (
    <div className={styles.page}>
      <Link to="/accounts" className={styles.back}>
        &larr; Accounts
      </Link>
      <div className={styles.header}>
        <h1 className={styles.title}>Usage</h1>
        <nav className={styles.picker} aria-label="Week">
          <button
            className={styles.button}
            aria-label="Previous week"
            disabled={!current || loading}
            onClick={() => current && setWeek(addDays(current.start, -7))}
          >
            ‹
          </button>
          <button className={styles.button} disabled={week === undefined || loading} onClick={() => setWeek(undefined)}>
            This week
          </button>
          <button
            className={styles.button}
            aria-label="Next week"
            disabled={!current || current.partial || loading}
            onClick={() => current && setWeek(addDays(current.start, 7))}
          >
            ›
          </button>
        </nav>
      </div>
      {current && <p className={styles.range}>{weekRange(current)}</p>}

      {error ? (
        isAppOnlyError(error) ? <FreshSignIn /> : <p className={styles.error}>{error}</p>
      ) : !data ? (
        <p className={styles.empty}>Loading…</p>
      ) : (
        <>
          <CapacityBar
            capacity={data.capacity.this}
            summary={data.summary.this}
            partial={data.week.partial}
            heading={data.week.partial ? "This week" : `Week of ${weekRange(data.week)}`}
          />
          <div className={styles.previousBar}>
            <CapacityBar
              size="small"
              capacity={data.capacity.previous}
              summary={data.summary.previous}
              heading={`Week before · ${weekRange(data.previous_week)}`}
            />
          </div>
          <p className={styles.hint}>
            Dollars are the API list-price equivalent of the Claude calls: what they would cost at API prices, not
            what the subscriptions bill. Other providers are not counted.
          </p>

          <SummaryCards data={data} />
          <FleetsTable data={data} selected={fleet} onSelect={setFleet} />
          <SeatsTable data={data} fleet={fleet} onClearFleet={() => setFleet(undefined)} />
          <div className={styles.smallSections}>
            <AccountsTable data={data} />
            <ProvidersTable data={data} />
          </div>
          <Details data={data} />
        </>
      )}
    </div>
  );
}
