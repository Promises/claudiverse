import { useEffect, useState } from "react";
import { getSeatSetting, setKeepOnline } from "../api/seatSettings";
import styles from "./KeepOnlineSwitch.module.css";

interface Props {
  title: string;
  /** The seat's model now: the switch is for GLM seats only. */
  model: string | null;
  /** An app or super sign-in: only these may change it. */
  canChange: boolean;
}

/**
 * "Keep online, semi cheap" for a GLM seat: GLM stays its model, and when no
 * GLM route can serve it the server keeps it working instead of refusing:
 * it compacts on DeepSeek when its conversation is too big for GLM, and runs
 * on Sonnet 5.5 while no GLM is left, moving back to GLM by itself. Not
 * dangerous, so one click either way; everyone sees when it is on.
 */
export default function KeepOnlineSwitch({ title, model, canChange }: Props) {
  const [on, setOn] = useState<boolean | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let live = true;
    getSeatSetting(title)
      .then((s) => live && setOn(s.keep_online ?? false))
      .catch(() => live && setOn(null));
    return () => {
      live = false;
    };
  }, [title]);

  async function change(next: boolean) {
    setBusy(true);
    setError(null);
    try {
      setOn((await setKeepOnline(title, next)).keep_online ?? false);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  // Shown for a GLM seat, or for any seat where it is already on.
  const glm = (model ?? "").startsWith("glm-");
  if (on === null || (!on && !glm) || (!on && !canChange)) return null;

  return (
    <div className={styles.switch}>
      {on ? (
        <>
          <span className={styles.badge} title="GLM first; compacts on DeepSeek when too big, Sonnet 5.5 while no GLM is left">
            Keep online: ON
          </span>
          {canChange && (
            <button className={styles.button} disabled={busy} onClick={() => change(false)}>
              Turn off
            </button>
          )}
        </>
      ) : (
        <button
          className={styles.button}
          disabled={busy}
          onClick={() => change(true)}
          title="When no GLM route can serve this seat: compact on DeepSeek, or run on Sonnet 5.5 until GLM is back"
        >
          Keep online…
        </button>
      )}
      {error && <span className={styles.error}>{error}</span>}
    </div>
  );
}
