import { useCallback, useEffect, useState } from "react";
import { addForgeToken, checkForgeToken, listForgeTokens, removeForgeToken, type ForgeToken } from "../api/forge";
import styles from "./AccountsPage.module.css";

const STATUS_CLASS: Record<ForgeToken["status"], string> = {
  ok: styles.available,
  unauthorized: styles.needsReauth,
  error: styles.needsReauth,
};

function ForgeTokenCard({ token, onChanged }: { token: ForgeToken; onChanged: () => void }) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const act = (fn: () => Promise<unknown>) => async () => {
    setBusy(true);
    setError(null);
    try {
      await fn();
      onChanged();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className={styles.card}>
      <div className={styles.cardHeader}>
        <span className={styles.label}>{token.host}</span>
        <span className={styles.email}>{token.label}</span>
        <span className={styles.spacer} />
        <span className={`${styles.badge} ${STATUS_CLASS[token.status] ?? ""}`}>{token.status}</span>
      </div>

      <div className={styles.meta}>
        <span>
          Account <span className={styles.metaValue}>{token.login ?? "unknown"}</span>
        </span>
        <span>
          Server <span className={styles.metaValue}>{token.version ?? "unknown"}</span>
        </span>
        <span>
          Checked <span className={styles.metaValue}>{token.checked_at ? new Date(token.checked_at).toLocaleString() : "never"}</span>
        </span>
      </div>

      {token.last_error && <div className={styles.error}>{token.last_error}</div>}

      <div className={styles.actions}>
        <button className={styles.button} onClick={act(() => checkForgeToken(token.id))} disabled={busy}>
          {busy ? "Checking…" : "Check again"}
        </button>
        <button className={`${styles.button} ${styles.danger}`} onClick={act(() => removeForgeToken(token.id))} disabled={busy}>
          Remove
        </button>
      </div>

      {error && <div className={styles.error}>{error}</div>}
    </div>
  );
}

function AddForgeToken({ onAdded }: { onAdded: () => void }) {
  const [baseUrl, setBaseUrl] = useState("");
  const [label, setLabel] = useState("");
  const [secret, setSecret] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const submit = async (e: React.FormEvent) => {
    e.preventDefault();
    setBusy(true);
    setError(null);
    try {
      await addForgeToken(baseUrl.trim(), label.trim(), secret.trim());
      setBaseUrl("");
      setLabel("");
      setSecret("");
      onAdded();
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  };

  const ready = baseUrl.trim() && label.trim() && secret.trim();

  return (
    <form className={styles.enrol} onSubmit={submit}>
      <p className={styles.enrolTitle}>Add a Forgejo or Gitea token</p>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="fj-base-url">
          Base URL
        </label>
        <input
          id="fj-base-url"
          className={styles.input}
          value={baseUrl}
          placeholder="https://forge.example.com"
          onChange={(e) => setBaseUrl(e.target.value)}
          disabled={busy}
        />
      </div>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="fj-label">
          Label
        </label>
        <input id="fj-label" className={styles.input} value={label} placeholder="personal" onChange={(e) => setLabel(e.target.value)} disabled={busy} />
      </div>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="fj-token">
          Forge token
        </label>
        <input
          id="fj-token"
          className={styles.input}
          type="password"
          autoComplete="off"
          spellCheck={false}
          value={secret}
          onChange={(e) => setSecret(e.target.value)}
          disabled={busy}
        />
        <p className={styles.hint}>
          Optional: a public repository is read without one. Make it read-only, with read:user, read:repository and read:issue.
          The server checks it with the forge, then stores it encrypted; it is never shown again.
        </p>
      </div>
      <div className={styles.actions}>
        <button className={styles.button} type="submit" disabled={busy || !ready}>
          {busy ? "Checking with the forge…" : "Add forge token"}
        </button>
      </div>
      {error && <div className={styles.error}>{error}</div>}
    </form>
  );
}

/** Forgejo and Gitea tokens, on the GitHub page: list, add, check again, remove. */
export default function ForgeSection() {
  const [tokens, setTokens] = useState<ForgeToken[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  const load = useCallback(async () => {
    try {
      setTokens((await listForgeTokens()).tokens);
      setError(null);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    load();
  }, [load]);

  return (
    <section className={styles.list} aria-label="Forgejo / Gitea">
      <h2 className={styles.enrolTitle}>Forgejo / Gitea</h2>
      <p className={styles.hint}>
        Seats watch <code>fj:host/owner/repo</code>. A repository on a host with a token here is read with it; any other is
        read without one, so only a public repository.
      </p>
      {loading ? (
        <p className={styles.empty}>Loading…</p>
      ) : error ? (
        <p className={styles.error}>{error}</p>
      ) : tokens.length === 0 ? (
        <p className={styles.empty}>No forge tokens yet.</p>
      ) : (
        tokens.map((t) => <ForgeTokenCard key={t.id} token={t} onChanged={load} />)
      )}
      <AddForgeToken onAdded={load} />
    </section>
  );
}
