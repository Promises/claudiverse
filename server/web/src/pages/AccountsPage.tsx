import { useCallback, useEffect, useState } from "react";
import {
  addApiKey,
  completeAuthorization,
  deleteAuth,
  listAuths,
  refreshUsage,
  startAuthorization,
  updateApiKeySettings,
  type AnthropicAuth,
  type AuthorizationStart,
  type UsageSnapshot,
  type UsageLimit,
} from "../api/anthropicAuths";
import { addZaiKey, checkZaiKey, deleteZaiKey, listZaiKeys, type ZaiKey, type ZaiWindow } from "../api/zai";
import { zaiAccountWindowLabel, zaiEntries, zaiKind, type ZaiEntry } from "../lib/zaiAccounts";
import { Link } from "react-router-dom";
import { useDocumentTitle } from "../hooks/useDocumentTitle";
import FreshSignIn from "../components/FreshSignIn";
import { isAppOnlyError } from "../lib/appOnly";
import { poolGroups } from "../lib/anthropicPool";
import { getUsageStats, type UsageStats } from "../api/usageStats";
import CapacityBar from "../components/CapacityBar";
import styles from "./AccountsPage.module.css";

const STATUS_CLASS: Record<string, string> = {
  available: styles.available,
  cooling_down: styles.cooling,
  needs_reauth: styles.needsReauth,
};

function formatWhen(iso: string | null): string {
  if (!iso) return "—";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return "—";
  return d.toLocaleString();
}

function formatCountdown(iso: string | null): string {
  if (!iso) return "—";
  const ms = new Date(iso).getTime() - Date.now();
  if (Number.isNaN(ms)) return "—";
  if (ms <= 0) return "now";
  const mins = Math.round(ms / 60000);
  if (mins < 60) return `${mins}m`;
  return `${Math.floor(mins / 60)}h ${mins % 60}m`;
}

/**
 * A usage bar, or nothing.
 *
 * `undefined` renders as "unknown", never as 0%. A poll can fail, and an
 * account that silently reads 0% used is the one you would route work to
 * first — the opposite of what a failed poll should cause.
 */
function UsageBar({ label, percent }: { label: string; percent?: number }) {
  if (typeof percent !== "number") {
    return (
      <div className={styles.usageRow}>
        <span className={styles.usageLabel}>{label}</span>
        <span className={styles.unknown}>unknown</span>
      </div>
    );
  }

  const clamped = Math.max(0, Math.min(100, percent));
  const fillClass =
    clamped >= 90 ? styles.barFillCritical : clamped >= 70 ? styles.barFillHigh : "";

  return (
    <div className={styles.usageRow}>
      <span className={styles.usageLabel}>{label}</span>
      <div className={styles.bar}>
        <div className={`${styles.barFill} ${fillClass}`} style={{ width: `${clamped}%` }} />
      </div>
      <span className={styles.usageValue}>{clamped.toFixed(0)}%</span>
    </div>
  );
}

/** "session" -> "Session", "weekly_all" -> "Weekly", "weekly_scoped" -> the model. */
function limitLabel(l: UsageLimit): string {
  const model = l.scope?.model?.display_name;
  if (model) return `Weekly · ${model}`;
  switch (l.kind) {
    case "session":
      return "Session";
    case "weekly_all":
      return "Weekly";
    default:
      return l.kind || l.group || "Limit";
  }
}

function Usage({ usage, checkedAt }: { usage: UsageSnapshot | null; checkedAt: string | null }) {
  if (!usage) {
    return (
      <div className={styles.usage}>
        <span className={styles.unknown}>
          No usage data. Routing falls back to reacting to rate limits.
        </span>
      </div>
    );
  }

  // Render from `limits`: each entry carries its own percent AND reset time, and
  // new limit kinds show up automatically instead of needing a new hardcoded row.
  const limits = (usage.limits || []).filter((l) => typeof l.percent === "number");

  if (limits.length === 0) {
    return (
      <div className={styles.usage}>
        <span className={styles.unknown}>Usage returned no limits.</span>
        <div className={styles.hint}>Checked {formatWhen(checkedAt)}</div>
      </div>
    );
  }

  return (
    <div className={styles.usage}>
      {limits.map((l, i) => (
        <UsageBar key={`${l.kind || l.group}-${i}`} label={limitLabel(l)} percent={l.percent} />
      ))}
      <div className={styles.hint}>
        Checked {formatWhen(checkedAt)}
        {limits[0]?.resets_at && ` · session resets ${formatCountdown(limits[0].resets_at)}`}
        {usage.extra_usage?.is_enabled && " · extra usage enabled"}
      </div>
    </div>
  );
}

/**
 * A billing day as typed: undefined when blank, the day when a whole number
 * 1-31, else NaN (invalid). The server checks it too.
 */
function parseBillingDay(text: string): number | undefined {
  if (text.trim() === "") return undefined;
  const day = Number(text);
  return Number.isInteger(day) && day >= 1 && day <= 31 ? day : NaN;
}

/** How an API key is billed and when its monthly cap resets, in words. */
function apiKeyBillingText(auth: AnthropicAuth): string {
  const day = auth.billing_day;
  if (auth.billing === "free") {
    return day
      ? `Monthly allowance, resets on day ${day} of each month (its billing day). Billed per token; capped by the spend limit set in the Console.`
      : "Monthly allowance; billing day not set, so a spent key is assumed to reset on the 1st. Set it below.";
  }
  const reset = day
    ? `Its monthly spend limit resets on day ${day} of each month (its billing day).`
    : "Billing day not set, so a key that hits its monthly spend limit is assumed to reset on the 1st. Set it below.";
  return `Prepaid credit: real money, used only once every subscription is out. Capped by the spend limit set in the Console. ${reset}`;
}

/** An API key's billing day, edited in place: blank clears it. */
function BillingDayEditor({ auth, onChanged }: { auth: AnthropicAuth; onChanged: () => void }) {
  const [text, setText] = useState(auth.billing_day ? String(auth.billing_day) : "");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const day = parseBillingDay(text);
  const valid = !Number.isNaN(day);
  const id = `billing-day-${auth.id}`;

  const save = async () => {
    setBusy(true);
    setError(null);
    try {
      await updateApiKeySettings({ label: auth.label, billing_day: day ?? null });
      onChanged();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className={styles.billingDay}>
      <label className={styles.stepLabel} htmlFor={id}>
        Billing day
      </label>
      <div className={styles.inlineEditor}>
        <input
          id={id}
          className={styles.input}
          inputMode="numeric"
          value={text}
          placeholder="1–31"
          onChange={(e) => setText(e.target.value)}
          disabled={busy}
        />
        <button
          className={styles.button}
          onClick={save}
          disabled={busy || !valid || (day ?? null) === (auth.billing_day ?? null)}
        >
          {busy ? "Saving…" : "Save billing day"}
        </button>
      </div>
      {!valid && <p className={styles.hint}>Billing day must be a whole number from 1 to 31.</p>}
      {error && (isAppOnlyError(error) ? <FreshSignIn /> : <div className={styles.error}>{error}</div>)}
    </div>
  );
}

function AuthCard({
  auth,
  onChanged,
}: {
  auth: AnthropicAuth;
  onChanged: () => void;
}) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const isKey = auth.kind === "api_key";

  const poll = async () => {
    setBusy(true);
    setError(null);
    try {
      await refreshUsage(auth.id);
      onChanged();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const remove = async () => {
    if (!confirm(`Remove "${auth.label}"? Seats using it will fail over to another account.`)) {
      return;
    }
    setBusy(true);
    try {
      await deleteAuth(auth.id);
      onChanged();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
      setBusy(false);
    }
  };

  return (
    <div className={styles.card}>
      <div className={styles.cardHeader}>
        <span className={styles.label}>{auth.label}</span>
        {auth.account_email && <span className={styles.email}>{auth.account_email}</span>}
        <span className={styles.spacer} />
        <span className={`${styles.badge} ${STATUS_CLASS[auth.status] || ""}`}>
          {auth.status.replace("_", " ")}
        </span>
      </div>

      <div className={styles.meta}>
        {!isKey && (
          <span>
            Token{" "}
            <span className={styles.metaValue}>{auth.token_valid ? "valid" : "stale"}</span>
          </span>
        )}
        <span>
          Priority <span className={styles.metaValue}>{auth.priority}</span>
        </span>
        <span>
          Last leased <span className={styles.metaValue}>{formatWhen(auth.last_leased_at)}</span>
        </span>
        {auth.status === "cooling_down" && (
          <span>
            Available in{" "}
            <span className={styles.metaValue}>{formatCountdown(auth.cooldown_until)}</span>
          </span>
        )}
      </div>

      {auth.cooldown_reason && auth.status !== "available" && (
        <div className={styles.hint}>{auth.cooldown_reason}</div>
      )}

      {isKey ? (
        <>
          <div className={styles.hint}>{apiKeyBillingText(auth)}</div>
          <BillingDayEditor key={auth.billing_day ?? ""} auth={auth} onChanged={onChanged} />
        </>
      ) : (
        <Usage usage={auth.usage} checkedAt={auth.usage_checked_at} />
      )}

      <div className={styles.actions}>
        {!isKey && (
          <button className={styles.button} onClick={poll} disabled={busy}>
            {busy ? "Checking…" : "Check usage"}
          </button>
        )}
        <button className={`${styles.button} ${styles.danger}`} onClick={remove} disabled={busy}>
          Remove
        </button>
      </div>

      {error && (isAppOnlyError(error) ? <FreshSignIn /> : <div className={styles.error}>{error}</div>)}
    </div>
  );
}

function EnrolForm({ onAdded }: { onAdded: () => void }) {
  const [label, setLabel] = useState("");
  const [start, setStart] = useState<AuthorizationStart | null>(null);
  const [code, setCode] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const begin = async () => {
    setBusy(true);
    setError(null);
    try {
      setStart(await startAuthorization());
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const finish = async () => {
    if (!start) return;
    setBusy(true);
    setError(null);
    try {
      await completeAuthorization({
        label: label.trim(),
        code: code.trim(),
        verifier: start.verifier,
        state: start.state,
      });
      setLabel("");
      setCode("");
      setStart(null);
      onAdded();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className={styles.enrol}>
      <p className={styles.enrolTitle}>Add an account</p>

      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="auth-label">
          1 · Name it
        </label>
        <input
          id="auth-label"
          className={styles.input}
          value={label}
          placeholder="max-primary"
          onChange={(e) => setLabel(e.target.value)}
          disabled={busy || !!start}
        />
      </div>

      {!start ? (
        <button className={styles.button} onClick={begin} disabled={busy || !label.trim()}>
          {busy ? "Preparing…" : "2 · Get authorization link"}
        </button>
      ) : (
        <>
          <div className={styles.step}>
            <span className={styles.stepLabel}>2 · Open this and sign in as the target account</span>
            <a className={styles.authLink} href={start.url} target="_blank" rel="noreferrer">
              {start.url}
            </a>
            <p className={styles.hint}>
              Sign out of Anthropic first, or you will silently enrol the account you are already
              signed in as — the flow gives no indication which one it used.
            </p>
          </div>

          <div className={styles.step}>
            <label className={styles.stepLabel} htmlFor="auth-code">
              3 · Paste the whole code from the callback page
            </label>
            <input
              id="auth-code"
              className={styles.input}
              value={code}
              placeholder="abc123…#state"
              onChange={(e) => setCode(e.target.value)}
              disabled={busy}
            />
            <p className={styles.hint}>
              Paste it verbatim, including anything after the <code>#</code>. That part is the state
              value and is checked against this attempt.
            </p>
          </div>

          <div className={styles.actions}>
            <button className={styles.button} onClick={finish} disabled={busy || !code.trim()}>
              {busy ? "Exchanging…" : "Add account"}
            </button>
            <button className={styles.button} onClick={() => setStart(null)} disabled={busy}>
              Cancel
            </button>
          </div>
        </>
      )}

      {error && (isAppOnlyError(error) ? <FreshSignIn /> : <div className={styles.error}>{error}</div>)}
    </div>
  );
}

/**
 * Add an Anthropic API key (billed per token) to the pool. The server checks
 * it with Anthropic before storing it, encrypted, and never sends it back, so
 * the field is cleared once it is added.
 */
function ApiKeyForm({ onAdded }: { onAdded: () => void }) {
  const [label, setLabel] = useState("");
  const [key, setKey] = useState("");
  const [billing, setBilling] = useState<"credit" | "free">("credit");
  const [priority, setPriority] = useState("");
  const [billingDay, setBillingDay] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const priorityValue = priority.trim() === "" ? undefined : Number(priority);
  const priorityValid = priorityValue === undefined || Number.isInteger(priorityValue);
  const billingDayValue = parseBillingDay(billingDay);
  const billingDayValid = !Number.isNaN(billingDayValue);

  const add = async () => {
    setBusy(true);
    setError(null);
    try {
      await addApiKey({
        label: label.trim(),
        key: key.trim(),
        billing,
        priority: priorityValue,
        billing_day: billingDayValue,
      });
      setLabel("");
      setKey("");
      setPriority("");
      setBillingDay("");
      setBilling("credit");
      onAdded();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className={styles.enrol}>
      <p className={styles.enrolTitle}>Add an API key</p>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="anthropic-key-label">
          Key name
        </label>
        <input
          id="anthropic-key-label"
          className={styles.input}
          value={label}
          placeholder="api-key-console"
          onChange={(e) => setLabel(e.target.value)}
          disabled={busy}
        />
      </div>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="anthropic-key">
          Anthropic API key
        </label>
        <input
          id="anthropic-key"
          type="password"
          autoComplete="off"
          className={styles.input}
          value={key}
          placeholder="sk-ant-…"
          onChange={(e) => setKey(e.target.value)}
          disabled={busy}
        />
      </div>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="anthropic-key-billing">
          Billing
        </label>
        <select
          id="anthropic-key-billing"
          className={styles.input}
          value={billing}
          onChange={(e) => setBilling(e.target.value as "credit" | "free")}
          disabled={busy}
        >
          <option value="credit">Prepaid credit: used only when every subscription is out</option>
          <option value="free">Free monthly allowance: used by priority among the subscriptions</option>
        </select>
      </div>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="anthropic-key-priority">
          Priority (optional)
        </label>
        <input
          id="anthropic-key-priority"
          className={styles.input}
          inputMode="numeric"
          value={priority}
          placeholder="the server's default"
          onChange={(e) => setPriority(e.target.value)}
          disabled={busy}
        />
        {!priorityValid && <p className={styles.hint}>Priority must be a whole number.</p>}
      </div>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="anthropic-key-billing-day">
          Billing day (1–31, optional)
        </label>
        <input
          id="anthropic-key-billing-day"
          className={styles.input}
          inputMode="numeric"
          value={billingDay}
          placeholder="the day of the month its spend limit resets"
          onChange={(e) => setBillingDay(e.target.value)}
          disabled={busy}
        />
        {!billingDayValid && <p className={styles.hint}>Billing day must be a whole number from 1 to 31.</p>}
      </div>
      <p className={styles.hint}>
        Checked with Anthropic before it is stored, encrypted. It is never shown again; to change
        the key, add it again under the same name.
      </p>
      <div className={styles.actions}>
        <button
          className={styles.button}
          onClick={add}
          disabled={busy || !label.trim() || !key.trim() || !priorityValid || !billingDayValid}
        >
          {busy ? "Checking…" : "Add API key"}
        </button>
      </div>
      {error && (isAppOnlyError(error) ? <FreshSignIn /> : <div className={styles.error}>{error}</div>)}
    </div>
  );
}

/** "5h" -> "5 hours", "week" -> "Week"; any other window by its own name. */
function zaiWindowLabel(w: ZaiWindow): string {
  if (w.window === "5h") return "5 hours";
  if (w.window === "week") return "Week";
  if (w.window === "month") return "Month";
  return w.window;
}

/** Quota windows as bars: credits used of the limit where the plan gives them, and when each resets. */
function ZaiWindows({ windows, checkedAt, label }: { windows: ZaiWindow[]; checkedAt: string | null; label: (w: ZaiWindow) => string }) {
  return (
    <div className={styles.usage}>
      {windows.length === 0 && <span className={styles.unknown}>No quota read yet.</span>}
      {windows.map((w) => (
        <div key={w.window}>
          <UsageBar label={label(w)} percent={w.percent ?? undefined} />
          <div className={styles.meta}>
            {(w.used !== null || w.limit !== null) && (
              <span>
                Credits <span className={styles.metaValue}>{w.used ?? "?"} of {w.limit ?? "?"}</span>
              </span>
            )}
            <span>
              Resets in <span className={styles.metaValue}>{formatCountdown(w.resets_at)}</span>
            </span>
          </div>
        </div>
      ))}
      <div className={styles.meta}>
        <span>
          Checked <span className={styles.metaValue}>{formatWhen(checkedAt)}</span>
        </span>
      </div>
    </div>
  );
}

/**
 * A Z.ai Coding Plan key: its plan, each quota window (credits used of the
 * limit, and when it resets), and why the last check failed if it did. The
 * server reads it every 5 minutes; the key itself never reaches the page.
 */
function ZaiCard({ zai, onChanged }: { zai: ZaiKey; onChanged: () => void }) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const act = async (run: () => Promise<unknown>) => {
    setBusy(true);
    setError(null);
    try {
      await run();
      onChanged();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const remove = () => {
    if (!confirm(`Remove the Z.ai key "${zai.label}"? Its seats keep running; only the quota display goes.`)) return;
    act(() => deleteZaiKey(zai.id));
  };

  return (
    <div className={styles.card}>
      <div className={styles.cardHeader}>
        <span className={styles.label}>{zai.label}</span>
        {zai.level && <span className={styles.email}>{zai.level} plan</span>}
        <span className={styles.spacer} />
        <span className={`${styles.badge} ${zai.status === "ok" ? styles.available : styles.needsReauth}`}>{zai.status}</span>
      </div>

      {zai.last_error && <div className={styles.hint}>{zai.last_error}</div>}

      <ZaiWindows windows={zai.windows} checkedAt={zai.checked_at} label={zaiWindowLabel} />

      <div className={styles.actions}>
        <button className={styles.button} onClick={() => act(() => checkZaiKey(zai.id))} disabled={busy}>
          {busy ? "Checking…" : "Check usage"}
        </button>
        <button className={`${styles.button} ${styles.danger}`} onClick={remove} disabled={busy}>
          Remove
        </button>
      </div>

      {error && (isAppOnlyError(error) ? <FreshSignIn /> : <div className={styles.error}>{error}</div>)}
    </div>
  );
}

/**
 * A Mistral account: its API and Vibe allowances once (every credential of it reads the same two), then each
 * credential (an API key or a Vibe session) as a row with its status, priority and its own actions.
 */
function ZaiAccountCard({ entry, onChanged }: { entry: Extract<ZaiEntry, { kind: "account" }>; onChanged: () => void }) {
  return (
    <div className={styles.card}>
      <div className={styles.cardHeader}>
        <span className={styles.label}>{entry.account}</span>
        <span className={styles.email}>Mistral</span>
      </div>
      <ZaiWindows windows={entry.windows} checkedAt={entry.checkedAt} label={(w) => zaiAccountWindowLabel(w, zaiWindowLabel)} />
      {entry.keys.map((k) => (
        <ZaiCredentialRow key={k.id} zai={k} onChanged={onChanged} />
      ))}
    </div>
  );
}

/** One credential of an account: label, kind, status and priority, with Check usage and Remove. */
function ZaiCredentialRow({ zai, onChanged }: { zai: ZaiKey; onChanged: () => void }) {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const act = async (run: () => Promise<unknown>) => {
    setBusy(true);
    setError(null);
    try {
      await run();
      onChanged();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  const kind = zaiKind(zai) ?? "Credential";
  const remove = () => {
    if (!confirm(`Remove the ${kind.toLowerCase()} "${zai.label}"? Its seats keep running; only the quota display goes.`)) return;
    act(() => deleteZaiKey(zai.id));
  };

  return (
    <div className={styles.credentialRow}>
      <div className={styles.cardHeader}>
        <span className={styles.label}>{zai.label}</span>
        <span className={styles.email}>{kind}</span>
        {typeof zai.priority === "number" && <span className={styles.email}>priority {zai.priority}</span>}
        <span className={styles.spacer} />
        <span className={`${styles.badge} ${zai.status === "ok" ? styles.available : styles.needsReauth}`}>{zai.status}</span>
      </div>
      {zai.last_error && <div className={styles.hint}>{zai.last_error}</div>}
      <div className={styles.actions}>
        <button className={styles.button} onClick={() => act(() => checkZaiKey(zai.id))} disabled={busy}>
          {busy ? "Checking…" : "Check usage"}
        </button>
        <button className={`${styles.button} ${styles.danger}`} onClick={remove} disabled={busy}>
          Remove
        </button>
      </div>
      {error && (isAppOnlyError(error) ? <FreshSignIn /> : <div className={styles.error}>{error}</div>)}
    </div>
  );
}

/** Add a Z.ai key: the server checks it against Z.ai before it stores it, encrypted. */
function ZaiForm({ onAdded }: { onAdded: () => void }) {
  const [label, setLabel] = useState("");
  const [key, setKey] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const add = async () => {
    setBusy(true);
    setError(null);
    try {
      await addZaiKey(label.trim(), key.trim());
      setLabel("");
      setKey("");
      onAdded();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className={styles.enrol}>
      <p className={styles.enrolTitle}>Add a Z.ai key</p>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="zai-label">
          Name
        </label>
        <input id="zai-label" className={styles.input} value={label} placeholder="coding plan" onChange={(e) => setLabel(e.target.value)} disabled={busy} />
      </div>
      <div className={styles.step}>
        <label className={styles.stepLabel} htmlFor="zai-key">
          API key
        </label>
        <input id="zai-key" type="password" autoComplete="off" className={styles.input} value={key} onChange={(e) => setKey(e.target.value)} disabled={busy} />
      </div>
      <div className={styles.actions}>
        <button className={styles.button} onClick={add} disabled={busy || !label.trim() || !key.trim()}>
          {busy ? "Checking…" : "Add key"}
        </button>
      </div>
      {error && (isAppOnlyError(error) ? <FreshSignIn /> : <div className={styles.error}>{error}</div>)}
    </div>
  );
}

/**
 * The pool in lease order, split by how each account is paid for: Claude
 * subscriptions, API keys on a free monthly allowance, API keys on prepaid
 * credit. An empty group is not shown.
 */
function AuthGroups({ auths, onChanged }: { auths: AnthropicAuth[]; onChanged: () => void }) {
  const groups = poolGroups(auths);
  const sections = [
    { key: "subscriptions", title: "Subscriptions", rows: groups.subscriptions, note: null },
    {
      key: "free",
      title: "API keys · free allowance",
      rows: groups.free,
      note: "Used by priority among the subscriptions, so the allowance is spent before it resets.",
    },
    {
      key: "credit",
      title: "API keys · prepaid credit",
      rows: groups.credit,
      note: "Used only when every subscription and free key is out.",
    },
  ].filter((s) => s.rows.length > 0);

  return (
    <>
      {sections.map((s) => (
        <section key={s.key} aria-label={s.title}>
          <h2 className={styles.groupTitle}>{s.title}</h2>
          {s.note && <p className={styles.hint}>{s.note}</p>}
          <div className={styles.list}>
            {s.rows.map((a) => (
              <AuthCard key={a.id} auth={a} onChanged={onChanged} />
            ))}
          </div>
        </section>
      ))}
    </>
  );
}

/**
 * This week's capacity bar at a glance, linking to the usage page. Says
 * nothing when the stats cannot be read: the accounts below still matter.
 */
function UsageGlance() {
  const [stats, setStats] = useState<UsageStats | null>(null);

  useEffect(() => {
    let live = true;
    getUsageStats()
      .then((s) => live && setStats(s))
      .catch(() => live && setStats(null));
    return () => {
      live = false;
    };
  }, []);

  if (!stats) return null;

  return (
    <section className={styles.glance} aria-label="Usage this week">
      <div className={styles.glanceHeader}>
        <span className={styles.glanceTitle}>Usage this week</span>
        <Link to="/stats" className={styles.glanceLink}>
          Breakdown &rarr;
        </Link>
      </div>
      <CapacityBar compact size="small" capacity={stats.capacity.this} summary={stats.summary.this} />
    </section>
  );
}

export default function AccountsPage() {
  useDocumentTitle("Accounts");
  const [auths, setAuths] = useState<AnthropicAuth[]>([]);
  const [vaultConfigured, setVaultConfigured] = useState(true);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [zai, setZai] = useState<ZaiKey[]>([]);

  const loadZai = useCallback(async () => {
    try {
      setZai((await listZaiKeys()).keys);
    } catch {
      setZai([]);
    }
  }, []);

  const load = useCallback(async () => {
    try {
      const res = await listAuths();
      setAuths(res.auths);
      setVaultConfigured(res.vault_configured);
      setError(null);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    load();
    loadZai();
  }, [load, loadZai]);

  return (
    <div className={styles.page}>
      <Link to="/" className={styles.back}>
        &larr; Dashboard
      </Link>
      <div className={styles.header}>
        <h1 className={styles.title}>Anthropic accounts</h1>
        <Link to="/stats" className={styles.headerLink}>
          Usage stats
        </Link>
      </div>
      <UsageGlance />
      <p className={styles.subtitle}>
        Seats lease a token from this pool. Rate limits are per account, so a second account is
        headroom during a busy window — not unlimited capacity.
      </p>

      {!vaultConfigured && (
        <div className={styles.warning}>
          <div className={styles.warningTitle}>Vault key not configured</div>
          Set <code>CV_VAULT_KEY</code> to base64 of 32 random bytes on the server. Until then
          accounts cannot be stored — credentials are never written unencrypted.
        </div>
      )}

      {loading ? (
        <p className={styles.empty}>Loading…</p>
      ) : error ? (
        isAppOnlyError(error) ? <FreshSignIn /> : <p className={styles.error}>{error}</p>
      ) : auths.length === 0 ? (
        <p className={styles.empty}>No accounts yet.</p>
      ) : (
        <AuthGroups auths={auths} onChanged={load} />
      )}

      <EnrolForm onAdded={load} />
      <ApiKeyForm onAdded={load} />

      <div className={styles.header}>
        <h2 className={styles.title}>Z.ai Coding Plan</h2>
      </div>
      <p className={styles.subtitle}>
        The GLM seats (pi) run on this plan. Every seat shares its 5-hour and weekly credits; when either runs out, all
        of them stop until it resets.
      </p>
      {zai.length === 0 ? (
        <p className={styles.empty}>No Z.ai key yet.</p>
      ) : (
        <div className={styles.list}>
          {zaiEntries(zai).map((e) =>
            e.kind === "single" ? (
              <ZaiCard key={e.key.id} zai={e.key} onChanged={loadZai} />
            ) : (
              <ZaiAccountCard key={`account:${e.account}`} entry={e} onChanged={loadZai} />
            ),
          )}
        </div>
      )}
      <ZaiForm onAdded={loadZai} />
    </div>
  );
}
