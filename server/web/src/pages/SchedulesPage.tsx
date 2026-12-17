import { useEffect, useState } from "react";
import { Link, useSearchParams } from "react-router-dom";
import { useAuth } from "../contexts/AuthContext";
import { ApiError } from "../api/auth";
import { deleteSchedule, getSchedule, listSchedules, setScheduleEnabled, type Schedule, type ScheduleRun } from "../api/schedules";
import BrandLogo from "../components/BrandLogo";
import { hasAppPowers } from "../lib/appOnly";
import { useDocumentTitle } from "../hooks/useDocumentTitle";
import styles from "./SchedulesPage.module.css";

// Schedules carry UTC timestamps with their Z; runs too.
const when = (t: string | null) => (t ? new Date(t.endsWith("Z") ? t : `${t}Z`).toLocaleString() : "—");

// The list follows the scheduler, which ticks every 30 s.
const REFRESH_MS = 30_000;

const errorText = (e: unknown, fallback: string) => (e instanceof ApiError ? String(e.body.error ?? e.message) : fallback);

/**
 * The scheduled prompts the server keeps (cv_schedule_add): which seat each
 * wakes, on what cron, when it fires next, its whole prompt and what each
 * firing did. An app sign-in can pause, resume and delete them; a seat's
 * wakes are its own to set up, so nothing is created here.
 */
export default function SchedulesPage() {
  const { scope } = useAuth();
  const canManage = hasAppPowers(scope);
  useDocumentTitle("Schedules");
  const [params, setParams] = useSearchParams();
  const selected = Number(params.get("id")) || null;

  const [q, setQ] = useState("");
  const [list, setList] = useState<Schedule[]>([]);
  const [current, setCurrent] = useState<Schedule | null>(null);
  const [runs, setRuns] = useState<ScheduleRun[]>([]);
  const [notice, setNotice] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    const t = setInterval(() => setTick((n) => n + 1), REFRESH_MS);
    return () => clearInterval(t);
  }, []);

  useEffect(() => {
    if (!canManage) return;
    listSchedules()
      .then((r) => setList(r.schedules))
      .catch((e) => setNotice(errorText(e, "Could not load the schedules.")));
  }, [canManage, tick]);

  useEffect(() => {
    setConfirmDelete(false);
    if (!selected || !canManage) {
      setCurrent(null);
      setRuns([]);
      return;
    }
    getSchedule(selected)
      .then((r) => {
        setCurrent(r.schedule);
        setRuns(r.runs);
      })
      .catch(() => {
        setCurrent(null);
        setRuns([]);
        setNotice(`No schedule ${selected}.`);
      });
  }, [selected, canManage, tick]);

  async function toggle(s: Schedule) {
    setBusy(true);
    setNotice(null);
    try {
      const r = await setScheduleEnabled(s.id, !s.enabled);
      setCurrent((c) => (c ? { ...c, ...r.schedule } : c));
      setList((l) => l.map((x) => (x.id === s.id ? { ...x, ...r.schedule } : x)));
    } catch (e) {
      setNotice(errorText(e, "Saving failed."));
    } finally {
      setBusy(false);
    }
  }

  async function remove(s: Schedule) {
    setBusy(true);
    setNotice(null);
    try {
      await deleteSchedule(s.id);
      setList((l) => l.filter((x) => x.id !== s.id));
      setParams({});
    } catch (e) {
      setNotice(errorText(e, "Deleting failed."));
    } finally {
      setBusy(false);
    }
  }

  const needle = q.trim().toLowerCase();
  const shown = needle ? list.filter((s) => `${s.name} ${s.target}`.toLowerCase().includes(needle)) : list;

  return (
    <div className={styles.page}>
      <header className={styles.header}>
        <div className={styles.headerLeft}>
          <Link to="/" className={styles.backBtn}>&larr; Dashboard</Link>
          <h1 className={styles.logo}>
            <BrandLogo />
            Schedules
          </h1>
        </div>
      </header>

      {!canManage ? (
        <p className={`${styles.notice} ${styles.wide}`}>
          Schedules need an app sign-in: this one is from before the panel asked for it. Sign out and in again.
        </p>
      ) : (
        <div className={styles.body}>
          <aside className={styles.sidebar}>
            <input
              className={styles.search}
              placeholder="Search by name or seat"
              value={q}
              onChange={(e) => setQ(e.target.value)}
              aria-label="Search schedules by name or seat"
            />
            <ul className={styles.list}>
              {shown.map((s) => (
                <li key={s.id}>
                  <button
                    className={`${styles.item} ${s.id === selected ? styles.itemActive : ""}`}
                    onClick={() => setParams({ id: String(s.id) })}
                  >
                    <span className={styles.itemName}>
                      {s.name}
                      {!s.enabled && <span className={styles.paused}>paused</span>}
                    </span>
                    <span className={styles.itemMeta}>
                      {s.target} · <code>{s.cron}</code>
                    </span>
                    <span className={styles.itemMeta}>{s.enabled ? `next ${s.next_fire_local ?? "—"}` : "not firing"}</span>
                  </button>
                </li>
              ))}
              {shown.length === 0 && <li className={styles.muted}>{list.length ? "No schedules match." : "No schedules yet."}</li>}
            </ul>
          </aside>

          <main className={styles.main}>
            {notice && <p className={styles.notice}>{notice}</p>}
            {!selected && <p className={styles.muted}>Pick a schedule to see its prompt and its runs.</p>}

            {current && (
              <>
                <div className={styles.toolbar}>
                  <div>
                    <h2 className={styles.title}>
                      {current.name}
                      {!current.enabled && <span className={styles.paused}>paused</span>}
                    </h2>
                    <span className={styles.meta}>for {current.target}, set up by {current.created_by}</span>
                  </div>
                  <div className={styles.actions}>
                    <button className={styles.button} disabled={busy} onClick={() => toggle(current)}>
                      {current.enabled ? "Pause" : "Resume"}
                    </button>
                    {confirmDelete ? (
                      <>
                        <button className={styles.danger} disabled={busy} onClick={() => remove(current)}>
                          Delete it and its runs
                        </button>
                        <button className={styles.button} disabled={busy} onClick={() => setConfirmDelete(false)}>
                          Keep
                        </button>
                      </>
                    ) : (
                      <button className={styles.button} disabled={busy} onClick={() => setConfirmDelete(true)}>
                        Delete
                      </button>
                    )}
                  </div>
                </div>

                <dl className={styles.facts}>
                  <dt>Cron</dt>
                  <dd>
                    <code>{current.cron}</code> in {current.tz}
                  </dd>
                  <dt>Next</dt>
                  <dd>{current.enabled ? current.next_fire_local ?? "—" : "paused: a resumed schedule fires at its next time from then"}</dd>
                  <dt>Last fired</dt>
                  <dd>{when(current.last_fired_at)}</dd>
                  <dt>Prompt</dt>
                  <dd>{current.prompt_chars} characters</dd>
                </dl>

                <pre className={styles.prompt}>{current.prompt ?? current.prompt_preview}</pre>

                <section className={styles.runs}>
                  <h3 className={styles.sectionTitle}>Runs</h3>
                  {runs.length === 0 ? (
                    <p className={styles.muted}>It has not fired yet.</p>
                  ) : (
                    <div className={styles.tableWrap}>
                      <table className={styles.table}>
                        <thead>
                          <tr>
                            <th>Due</th>
                            <th>Fired</th>
                            <th>Status</th>
                            <th>Delivered</th>
                          </tr>
                        </thead>
                        <tbody>
                          {runs.map((r) => (
                            <tr key={r.id}>
                              <td>{when(r.due_at)}</td>
                              <td>
                                {when(r.fired_at)}
                                {r.late && <span className={styles.late}>late</span>}
                              </td>
                              <td>
                                <span className={`${styles.status} ${styles[`status_${r.status}`] ?? ""}`}>{r.status.replace(/_/g, " ")}</span>
                              </td>
                              <td>{when(r.delivered_at)}</td>
                            </tr>
                          ))}
                        </tbody>
                      </table>
                    </div>
                  )}
                </section>
              </>
            )}
          </main>
        </div>
      )}
    </div>
  );
}
