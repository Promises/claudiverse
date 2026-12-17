import { useEffect, useState } from "react";
import { getSeatSetting, setAcceptAll } from "../api/seatSettings";
import styles from "./AcceptAllSwitch.module.css";

interface Props {
  title: string;
  /** An app or super sign-in: only these may change it. */
  canChange: boolean;
}

/**
 * A seat's ⚠️ accept-all switch: on, the server answers every permission
 * prompt the seat relays with yes and puts it in accept-edits mode; a plan
 * approval still comes here. Turning it on takes a second click, on a button
 * that says what it does. Everyone sees when it is on.
 */
export default function AcceptAllSwitch({ title, canChange }: Props) {
  const [on, setOn] = useState<boolean | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    let live = true;
    getSeatSetting(title)
      .then((s) => live && setOn(s.accept_all))
      .catch(() => live && setOn(null));
    return () => {
      live = false;
    };
  }, [title]);

  async function change(next: boolean) {
    setBusy(true);
    setError(null);
    try {
      setOn((await setAcceptAll(title, next)).accept_all);
      setConfirming(false);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }

  if (on === null) return null;

  if (on) {
    return (
      <div className={styles.switch}>
        <span className={styles.badge}>Accept all: ON</span>
        {canChange && (
          <button className={styles.off} disabled={busy} onClick={() => change(false)}>
            Turn off
          </button>
        )}
        {error && <span className={styles.error}>{error}</span>}
      </div>
    );
  }

  if (!canChange) return null;

  return (
    <div className={styles.switch}>
      {confirming ? (
        <>
          <button className={styles.arm} disabled={busy} onClick={() => change(true)}>
            Yes to every prompt from this seat
          </button>
          <button className={styles.cancel} disabled={busy} onClick={() => setConfirming(false)}>
            Cancel
          </button>
        </>
      ) : (
        <button className={styles.start} onClick={() => setConfirming(true)}>
          Accept all…
        </button>
      )}
      {error && <span className={styles.error}>{error}</span>}
    </div>
  );
}
