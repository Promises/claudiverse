import { useEffect, useState } from "react";
import { Link, useSearchParams } from "react-router-dom";
import { useAuth } from "../contexts/AuthContext";
import { ApiError } from "../api/auth";
import { getHandoff, listHandoffs, updateHandoff, type Handoff, type HandoffSummary, type HandoffVersion } from "../api/handoffs";
import BrandLogo from "../components/BrandLogo";
import { hasAppPowers } from "../lib/appOnly";
import { useDocumentTitle } from "../hooks/useDocumentTitle";
import styles from "./HandoffsPage.module.css";

// The server sends naive UTC timestamps ("2026-10-22T08:06:37").
const when = (t: string) => new Date(t.endsWith("Z") ? t : `${t}Z`).toLocaleString();

/**
 * Every seat's handoff: the note a seat leaves for whoever resumes its role.
 * Search by role, read the current note and its history, and (app or super
 * sign-in) edit it. An edit is saved over the version it started from: if the
 * seat saved a newer one meanwhile, the save is refused, the newer one shown,
 * and the edit kept to copy from.
 */
export default function HandoffsPage() {
  const { scope } = useAuth();
  const canEdit = hasAppPowers(scope);
  useDocumentTitle("Handoffs");
  const [params, setParams] = useSearchParams();
  const role = params.get("role");

  const [q, setQ] = useState(role ?? "");
  const [list, setList] = useState<HandoffSummary[]>([]);
  const [current, setCurrent] = useState<Handoff | null>(null);
  const [history, setHistory] = useState<HandoffVersion[]>([]);
  const [shown, setShown] = useState<number | null>(null); // a history version, or null for the current
  const [draft, setDraft] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);

  useEffect(() => {
    const t = setTimeout(() => {
      listHandoffs(q)
        .then((r) => setList(r.handoffs))
        .catch(() => setList([]));
    }, 250);
    return () => clearTimeout(t);
  }, [q]);

  useEffect(() => {
    setCurrent(null);
    setHistory([]);
    setShown(null);
    setDraft(null);
    setNotice(null);
    if (!role) return;
    getHandoff(role)
      .then((r) => {
        setCurrent(r.handoff);
        setHistory(r.history);
      })
      .catch(() => setNotice(`No handoff for ${role}.`));
  }, [role]);

  async function save() {
    if (!current || draft === null) return;
    setSaving(true);
    setNotice(null);
    try {
      const r = await updateHandoff(current.role, draft, current.version);
      setCurrent(r.handoff);
      setDraft(null);
      setHistory((await getHandoff(current.role)).history);
    } catch (e) {
      if (e instanceof ApiError && e.status === 409 && e.body.handoff) {
        // Keep the edit; show the newer note it would have replaced.
        setCurrent(e.body.handoff as Handoff);
        setNotice(`The seat saved version ${(e.body.handoff as Handoff).version} while you edited. Your text is still in the editor; save again to replace it.`);
      } else {
        setNotice(e instanceof ApiError ? String(e.body.error ?? e.message) : "Saving failed.");
      }
    } finally {
      setSaving(false);
    }
  }

  const version = shown === null ? null : history.find((h) => h.version === shown) ?? null;
  const body = version ? version.body : current?.body ?? "";

  return (
    <div className={styles.page}>
      <header className={styles.header}>
        <div className={styles.headerLeft}>
          <Link to="/" className={styles.backBtn}>&larr; Dashboard</Link>
          <h1 className={styles.logo}>
            <BrandLogo />
            Handoffs
          </h1>
        </div>
      </header>

      <div className={styles.body}>
        <aside className={styles.sidebar}>
          <input
            className={styles.search}
            placeholder="Search by seat"
            value={q}
            onChange={(e) => setQ(e.target.value)}
            aria-label="Search handoffs by seat"
          />
          <ul className={styles.list}>
            {list.map((h) => (
              <li key={h.role}>
                <button
                  className={`${styles.item} ${h.role === role ? styles.itemActive : ""}`}
                  onClick={() => setParams({ role: h.role })}
                >
                  <span className={styles.itemRole}>{h.role}</span>
                  <span className={styles.itemMeta}>
                    v{h.version} · {when(h.updated_at)} · {(h.size / 1024).toFixed(1)} KB
                  </span>
                  <span className={styles.itemLine}>{h.first_line}</span>
                </button>
              </li>
            ))}
            {list.length === 0 && <li className={styles.muted}>No handoffs match.</li>}
          </ul>
        </aside>

        <main className={styles.main}>
          {!role && <p className={styles.muted}>Pick a seat to read its handoff.</p>}
          {notice && <p className={styles.notice}>{notice}</p>}

          {current && (
            <>
              <div className={styles.toolbar}>
                <div>
                  <h2 className={styles.title}>{current.role}</h2>
                  <span className={styles.meta}>
                    {version ? `version ${version.version} of ${current.version}, saved ${when(version.inserted_at)}` : `version ${current.version}, saved ${when(current.updated_at)}`}
                  </span>
                </div>
                {canEdit && draft === null && shown === null && (
                  <button className={styles.button} onClick={() => setDraft(current.body)}>
                    Edit
                  </button>
                )}
                {canEdit && draft === null && version && (
                  <button className={styles.button} onClick={() => { setShown(null); setDraft(version.body); }}>
                    Restore this version
                  </button>
                )}
              </div>

              {draft !== null ? (
                <div className={styles.editor}>
                  <textarea className={styles.textarea} value={draft} onChange={(e) => setDraft(e.target.value)} aria-label="Handoff text" />
                  <div className={styles.actions}>
                    <button className={styles.primary} disabled={saving || !draft.trim()} onClick={save}>
                      {saving ? "Saving…" : `Save as version ${current.version + 1}`}
                    </button>
                    <button className={styles.button} disabled={saving} onClick={() => { setDraft(null); setNotice(null); }}>
                      Cancel
                    </button>
                  </div>
                </div>
              ) : (
                <pre className={styles.note}>{body}</pre>
              )}

              {history.length > 0 && (
                <section className={styles.history}>
                  <h3 className={styles.historyTitle}>History</h3>
                  <ul className={styles.versions}>
                    {history.map((h) => (
                      <li key={h.version}>
                        <button
                          className={`${styles.version} ${(shown ?? current.version) === h.version ? styles.versionActive : ""}`}
                          onClick={() => setShown(h.version === current.version ? null : h.version)}
                          disabled={draft !== null}
                        >
                          v{h.version} · {when(h.inserted_at)}
                        </button>
                      </li>
                    ))}
                  </ul>
                </section>
              )}
            </>
          )}
        </main>
      </div>
    </div>
  );
}
