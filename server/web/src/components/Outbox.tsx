import { useEffect, useState } from "react";
import { editable, queueLabel, secondsLeft, type HeldMessage, type QueuedPrompt } from "../lib/outbox";
import styles from "./Outbox.module.css";

interface OutboxProps {
  queue: QueuedPrompt[];
  held: HeldMessage[];
  onCancel: (id: string) => void;
  onSendNow: (id: string) => void;
  /** Delete an entry of a pi seat's own queue. */
  onDelete: (id: string) => void;
  /** Make a waiting follow-up in a pi seat's queue steer the running run. */
  onSteer: (id: string) => void;
}

/**
 * What is on its way to the seat. First the Sends the server still holds (a
 * busy seat's cancel window): each can be taken back, or sent now, ending
 * Claude's turn. Then the prompts in the seat's own queue, as the seat
 * reported them. A Claude seat's run when its turn ends and cannot be taken
 * back; a pi seat's (each says its kind) can be deleted until it enters a
 * run, and a follow-up can be made to steer the running run instead.
 */
export default function Outbox({ queue, held, onCancel, onSendNow, onDelete, onSteer }: OutboxProps) {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (held.length === 0) return;
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, [held.length]);

  if (queue.length === 0 && held.length === 0) return null;
  return (
    <section className={styles.outbox} aria-label="Outbox">
      <h3 className={styles.heading}>Outbox</h3>
      <ol className={styles.list}>
        {held.map((h) => (
          <li key={h.id} className={styles.item}>
            <span className={styles.text}>{h.text}</span>
            <span className={styles.state}>sending in {secondsLeft(h.deliver_at, now)} s</span>
            <button type="button" className={styles.action} onClick={() => onSendNow(h.id)}>
              Send now
            </button>
            <button type="button" className={styles.action} onClick={() => onCancel(h.id)}>
              Cancel
            </button>
          </li>
        ))}
        {queue.map((p) => (
          <li key={p.id} className={styles.item}>
            <span className={styles.text}>{p.text}</span>
            <span className={p.state === "interrupting" ? `${styles.state} ${styles.interrupting}` : styles.state}>
              {queueLabel(p)}
            </span>
            {editable(p) && p.kind === "followUp" && (
              <button type="button" className={styles.action} onClick={() => onSteer(p.id)}>
                Steer
              </button>
            )}
            {editable(p) && (
              <button type="button" className={styles.action} onClick={() => onDelete(p.id)}>
                Delete
              </button>
            )}
          </li>
        ))}
      </ol>
    </section>
  );
}
