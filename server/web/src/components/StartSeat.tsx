import { useEffect, useState, type FormEvent } from "react";
import { listFolders, spawnSeat, type Host } from "../api/hosts";
import {
  modelOptions,
  defaultTitle,
  folderChoices,
  formProblem,
  modesFor,
  piChoices,
  PI_DEFAULT_EFFORT,
  spawnRequest,
  type StartSeatForm,
} from "../lib/startSeat";
import { useModels } from "../hooks/useModels";
import { useAuth } from "../contexts/AuthContext";
import { hasAppPowers, isAppOnlyError } from "../lib/appOnly";
import FreshSignIn from "./FreshSignIn";
import styles from "./StartSeat.module.css";

export interface StartedSpawn {
  spawnId: string;
  host: string;
  title: string;
}

interface Props {
  hosts: Host[];
  /** The machine to start on, when the form was opened from it. */
  initialHost?: string;
  onClose: () => void;
  onStarted: (spawn: StartedSpawn) => void;
}

/**
 * Start a seat on a machine, as the apps' New seat does (the server's spawn):
 * a folder inside the machine's roots, a name (the folder's by default), the
 * permission mode (auto by default), the model (the machine's Claude Code
 * chooses by default) and whether it uses the server's account pool (on by
 * default). Model and pooling are offered only where the machine's agent can
 * apply them. Where the machine has pi (agent 0.19), a pi seat instead: one of
 * its pi models (GLM-5.3 Flash on the M5) at a thinking level, writing only in
 * its folder.
 */
export default function StartSeat({ hosts, initialHost, onClose, onStarted }: Props) {
  const online = hosts.filter((h) => h.online);
  const [hostName, setHostName] = useState(initialHost ?? online[0]?.name ?? "");
  const host = online.find((h) => h.name === hostName);
  const [subfolders, setSubfolders] = useState<Record<string, string[]>>({});
  const [form, setForm] = useState<StartSeatForm>({ path: "", title: "", mode: "auto", model: "", pooled: true });
  const [titleEdited, setTitleEdited] = useState(false);
  const models = useModels();
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  // Starting a seat is app-only: an older sign-in is told how to get one.
  const { scope } = useAuth();
  const appOnly = !hasAppPowers(scope) || isAppOnlyError(error);

  // The machine's folders: each root and its subfolders, read from the machine.
  const roots = host?.roots;
  useEffect(() => {
    if (!hostName || !roots) return;
    let gone = false;
    Promise.all(roots.map((r) => listFolders(hostName, r).then((l) => [r, l.dirs] as const).catch(() => [r, []] as const)))
      .then((pairs) => {
        if (!gone) setSubfolders(Object.fromEntries(pairs));
      });
    return () => {
      gone = true;
    };
  }, [hostName, roots]);

  const folders = folderChoices(roots ?? [], subfolders);
  const path = folders.includes(form.path) ? form.path : (folders[0] ?? "");
  const title = titleEdited ? form.title : path ? defaultTitle(path) : "";
  const modes = modesFor(host);
  const mode = modes.some((m) => m.id === form.mode) ? form.mode : modes[0].id;
  const offers = host?.spawn?.options ?? [];
  const poolOnly = host?.spawn?.pool_only === true;
  const pi = piChoices(host);
  const isPi = form.runtime === "pi" && pi !== null;
  const current: StartSeatForm = { ...form, path, title, mode, runtime: isPi ? "pi" : "claude" };
  const problem = host ? formProblem(current) : null;

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!host || problem) return;
    setBusy(true);
    setError(null);
    try {
      const { spawn_id } = await spawnSeat(host.name, spawnRequest(current, host));
      onStarted({ spawnId: spawn_id, host: host.name, title });
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setBusy(false);
    }
  }

  if (online.length === 0) {
    return (
      <section className={styles.panel} aria-label="Start a seat">
        <h3 className={styles.heading}>Start a seat</h3>
        <p className={styles.hint}>
          No machine is online. Add a machine, or start the host agent on one that was set up before.
        </p>
        <div className={styles.actions}>
          <button type="button" className={styles.secondaryBtn} onClick={onClose}>
            Close
          </button>
        </div>
      </section>
    );
  }

  return (
    <form className={styles.panel} aria-label="Start a seat" onSubmit={submit}>
      <h3 className={styles.heading}>Start a seat</h3>
      <div className={styles.fields}>
        <label className={styles.field} htmlFor="start-machine">
          <span className={styles.label}>Machine</span>
          <select id="start-machine" className={styles.input} value={hostName} onChange={(e) => setHostName(e.target.value)}>
            {online.map((h) => (
              <option key={h.name} value={h.name}>
                {h.name}
              </option>
            ))}
          </select>
        </label>

        {pi && (
          <label className={styles.field} htmlFor="start-kind">
            <span className={styles.label}>Kind</span>
            <select
              id="start-kind"
              className={styles.input}
              value={isPi ? "pi" : "claude"}
              onChange={(e) => setForm({ ...form, runtime: e.target.value === "pi" ? "pi" : "claude" })}
            >
              <option value="claude">Claude Code</option>
              <option value="pi">pi</option>
            </select>
          </label>
        )}

        <label className={styles.field} htmlFor="start-folder">
          <span className={styles.label}>Folder</span>
          <select
            id="start-folder"
            className={styles.input}
            value={path}
            onChange={(e) => setForm({ ...form, path: e.target.value })}
            disabled={folders.length === 0}
          >
            {folders.length === 0 && <option value="">This machine allows no folders</option>}
            {folders.map((f) => (
              <option key={f} value={f}>
                {f}
              </option>
            ))}
          </select>
        </label>

        <label className={styles.field} htmlFor="start-name">
          <span className={styles.label}>Name</span>
          <input
            id="start-name"
            className={styles.input}
            value={title}
            onChange={(e) => {
              setTitleEdited(true);
              setForm({ ...form, title: e.target.value });
            }}
            spellCheck={false}
            autoComplete="off"
          />
        </label>

        {isPi && pi ? (
          <>
            <label className={styles.field} htmlFor="start-pi-model">
              <span className={styles.label}>Model</span>
              <select
                id="start-pi-model"
                className={styles.input}
                value={form.piModel || pi.default_model || pi.models[0].id}
                onChange={(e) => setForm({ ...form, piModel: e.target.value })}
              >
                {pi.models.map((m) => (
                  <option key={m.id} value={m.id}>
                    {m.label}
                  </option>
                ))}
              </select>
            </label>

            <label className={styles.field} htmlFor="start-effort">
              <span className={styles.label}>Thinking</span>
              <select
                id="start-effort"
                className={styles.input}
                value={form.effort ?? PI_DEFAULT_EFFORT}
                onChange={(e) => setForm({ ...form, effort: e.target.value })}
                disabled={!offers.includes("effort")}
              >
                {pi.efforts.map((l) => (
                  <option key={l} value={l}>
                    {l}
                  </option>
                ))}
              </select>
            </label>
          </>
        ) : (
          <>
            <label className={styles.field} htmlFor="start-mode">
              <span className={styles.label}>Permission mode</span>
              <select id="start-mode" className={styles.input} value={mode} onChange={(e) => setForm({ ...form, mode: e.target.value })}>
                {modes.map((m) => (
                  <option key={m.id} value={m.id}>
                    {m.label}
                  </option>
                ))}
              </select>
            </label>

            <label className={styles.field} htmlFor="start-model">
              <span className={styles.label}>Model</span>
              <select
                id="start-model"
                className={styles.input}
                value={offers.includes("model") ? form.model : ""}
                onChange={(e) => setForm({ ...form, model: e.target.value })}
                disabled={!offers.includes("model")}
              >
                {modelOptions(models, host?.spawn?.version).map((m) => (
                  <option key={m.id} value={m.id}>
                    {m.label}
                  </option>
                ))}
              </select>
            </label>

            <label className={styles.check} htmlFor="start-pooled">
              <input
                id="start-pooled"
                type="checkbox"
                checked={poolOnly || (offers.includes("pooled") ? form.pooled : host?.spawn?.pooled === true)}
                onChange={(e) => setForm({ ...form, pooled: e.target.checked })}
                disabled={poolOnly || !offers.includes("pooled")}
              />
              <span>Use the server's account pool</span>
            </label>
          </>
        )}
      </div>

      {isPi && (
        <p className={styles.hint}>
          A pi seat has no permission modes: it writes only in its folder, and uses no Anthropic account. pi uses the
          nearest thinking level the model has.
        </p>
      )}
      {!isPi && poolOnly && <p className={styles.hint}>{hostName} has no Claude login of its own, so its seats always use the pool.</p>}
      {host && !host.spawn && (
        <p className={styles.hint}>
          {hostName}'s host agent is older than this form: the model and the pool are its own defaults. Run the installer
          again on {hostName} to choose them here.
        </p>
      )}
      {problem && <p className={styles.problem}>{problem}</p>}
      {appOnly ? (
        <FreshSignIn />
      ) : (
        error && (
          <p className={styles.error} role="alert">
            {error}
          </p>
        )
      )}

      <div className={styles.actions}>
        <button type="submit" className={styles.primaryBtn} disabled={busy || !!problem || appOnly}>
          {busy ? "Starting…" : "Start the seat"}
        </button>
        <button type="button" className={styles.secondaryBtn} onClick={onClose}>
          Cancel
        </button>
      </div>
    </form>
  );
}
