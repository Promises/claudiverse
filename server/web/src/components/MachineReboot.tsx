import { useState } from "react";
import { prepareReboot, reopenSeats, type Host, type RebootBrief, type RebootSummary, type ReopenReport } from "../api/hosts";
import type { OperatorEvent } from "../hooks/useOperatorEvents";
import { useAuth } from "../contexts/AuthContext";
import { hasAppPowers } from "../lib/appOnly";
import { relativeTime } from "../lib/relativeTime";
import styles from "./MachineReboot.module.css";

interface Props {
  host: Host;
  /** "host_reopen" events that are done, by reopen_id (DashboardPage holds them). */
  reopens: Record<string, OperatorEvent>;
}

const plural = (n: number, one: string, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

/** "38 started, 2 skipped" from a report's counts, leaving out zeros. */
function counts(c: Record<string, number> | undefined): string {
  const parts = ["started", "skipped", "failed"].filter((k) => (c?.[k] ?? 0) > 0).map((k) => `${c![k]} ${k}`);
  return parts.join(", ") || "nothing";
}

/** Each seat's and runner's outcome in a reopen. */
function Outcomes({ report }: { report: ReopenReport }) {
  const rows = [...report.seats, ...report.runners];
  return (
    <ul className={styles.outcomes} aria-label="Reopen results">
      {rows.map((o) => {
        const name = o.title ?? `runner ${o.slot}`;
        return (
          <li key={name} className={styles[`outcome_${o.outcome}`]}>
            <span className={styles.outcomeName}>{name}</span> {o.outcome}
            {o.outcome === "started" && o.busy && o.resumed && " (mid-turn: it gets one continue)"}
            {o.reason && <span className={styles.reason}>: {o.reason}</span>}
          </li>
        );
      })}
    </ul>
  );
}

/** The seats and runners a list holds, mid-turn ones marked. */
function ListItems({ list }: { list: RebootBrief }) {
  return (
    <ul className={styles.items}>
      {list.seats.map((s) => (
        <li key={s.title}>
          {s.title}
          {s.busy && <span className={styles.busyTag}>mid-turn</span>}
        </li>
      ))}
      {list.runners.map((r) => (
        <li key={`runner-${r.slot}`}>runner {r.slot}</li>
      ))}
    </ul>
  );
}

/**
 * A machine's safe reboot (host agent 0.23+): Prepare reboot writes down every
 * seat and runner it runs, which it reopens by itself after the reboot; after
 * a reboot nobody prepared, the list it kept is offered here, and reopened
 * only when confirmed. Shown only to a sign-in with app powers.
 */
export default function MachineReboot({ host, reopens }: Props) {
  const { scope } = useAuth();
  const [summary, setSummary] = useState<RebootSummary | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [reopenId, setReopenId] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const reboot = host.reboot;
  if (!host.online || !reboot || !hasAppPowers(scope)) return null;

  const recoverable = reboot.recoverable;
  const done = reopenId ? reopens[reopenId] : undefined;
  const result = done?.ok ? (done.result as ReopenReport) : null;
  const last = reboot.last_reopen;

  async function prepare() {
    setBusy(true);
    setError(null);
    try {
      setSummary(await prepareReboot(host.name));
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  async function reopen() {
    setBusy(true);
    setError(null);
    try {
      setReopenId((await reopenSeats(host.name)).reopen_id);
      setConfirming(false);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  const prepared = summary ?? reboot.prepared;

  return (
    <div className={styles.reboot}>
      <div className={styles.buttons}>
        <button className={styles.btn} onClick={prepare} disabled={busy}>
          Prepare reboot
        </button>
        {recoverable && !reopenId && !confirming && (
          <button className={styles.reopenBtn} onClick={() => setConfirming(true)} disabled={busy}>
            Reopen seats ({recoverable.seats.length})
          </button>
        )}
      </div>

      {prepared && (
        <p className={styles.note} aria-live="polite">
          Ready for a reboot: {plural(prepared.seats.length, "seat")}
          {prepared.seats.some((s) => s.busy) &&
            ` (mid-turn: ${prepared.seats.filter((s) => s.busy).map((s) => s.title).join(", ")})`}
          , {plural(prepared.runners.length, "runner")}, written down {relativeTime(prepared.taken_at)}. After the reboot{" "}
          {host.name} reopens them by itself.
          {summary && summary.others.length > 0 && ` Not coming back (no Claude Code seat in them): ${summary.others.join(", ")}.`}
          {summary && summary.workers > 0 && ` ${plural(summary.workers, "runner worker")} left to their runners.`}
          {summary && summary.excluded.length > 0 && ` Left out: ${summary.excluded.map((x) => `${x.title} (${x.reason})`).join("; ")}.`}
        </p>
      )}

      {recoverable && confirming && (
        <div className={styles.confirm} role="group" aria-label={`Reopen seats on ${host.name}`}>
          <p className={styles.note}>
            {host.name} rebooted without Prepare reboot. As of {relativeTime(recoverable.checked_at)} it ran these. Reopen them,
            each seat on its own conversation?
            {recoverable.busy > 0 && ` The ${plural(recoverable.busy, "seat")} that were mid-turn get one "continue" once back.`}
          </p>
          <ListItems list={recoverable} />
          <div className={styles.buttons}>
            <button className={styles.reopenBtn} onClick={reopen} disabled={busy}>
              Reopen {plural(recoverable.seats.length, "seat")} and {plural(recoverable.runners.length, "runner")}
            </button>
            <button className={styles.btn} onClick={() => setConfirming(false)} disabled={busy}>
              Cancel
            </button>
          </div>
        </div>
      )}

      {reopenId && !done && <p className={styles.note}>Reopening {host.name}'s seats…</p>}
      {done && !done.ok && <p className={styles.error}>The reopen failed: {String(done.error ?? "")}</p>}
      {result && (
        <div aria-live="polite">
          <p className={styles.note}>
            Reopened: seats {counts(result.counts?.seats)}; runners {counts(result.counts?.runners)}.
          </p>
          <Outcomes report={result} />
        </div>
      )}

      {!reopenId && last && (
        <details className={styles.last}>
          <summary>
            Reopened {relativeTime(last.reopened_at)} ({last.kind === "prepared" ? "after a prepared reboot" : "when asked"}): seats{" "}
            {counts(last.counts?.seats)}; runners {counts(last.counts?.runners)}
          </summary>
          <Outcomes report={last} />
        </details>
      )}

      {error && <p className={styles.error}>{error}</p>}
    </div>
  );
}
