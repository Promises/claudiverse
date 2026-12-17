import { useState, useEffect, useRef, useMemo } from "react";
import { useParams, useNavigate, Link } from "react-router-dom";
import { useAuth } from "../contexts/AuthContext";
import { useSession } from "../hooks/useSession";
import { useDocumentTitle } from "../hooks/useDocumentTitle";
import { getSession } from "../api/sessions";
import type { Session } from "../lib/types";
import { modelChoice, modelLabel } from "../lib/models";
import { useModels } from "../hooks/useModels";
import { hasAppPowers } from "../lib/appOnly";
import { sendNotice, type SendHow } from "../lib/outbox";
import { cancelHeld, deleteQueued, sendHeldNow, steerQueued, type HeldResult, type QueueEntryResult } from "../api/notify";
import MessageBubble from "../components/MessageBubble";
import Outbox from "../components/Outbox";
import PermissionDialog from "../components/PermissionDialog";
import AcceptAllSwitch from "../components/AcceptAllSwitch";
import KeepOnlineSwitch from "../components/KeepOnlineSwitch";
import styles from "./SessionPage.module.css";

export default function SessionPage() {
  const { id } = useParams<{ id: string }>();
  const navigate = useNavigate();
  const { token, scope } = useAuth();
  const [session, setSession] = useState<Session | null>(null);
  const [input, setInput] = useState("");
  // Why the last send did not reach the seat; null once one does.
  const [notice, setNotice] = useState<string | null>(null);
  const [sending, setSending] = useState(false);
  // An app-powered sign-in sends into Claude's own queue (Send) or ends the
  // current turn first (Send now); any other only reaches an idle seat.
  const appSend = hasAppPowers(scope);
  const messagesEndRef = useRef<HTMLDivElement>(null);

  const sessionId = Number(id);
  useDocumentTitle(session?.title);

  useEffect(() => {
    if (!id) return;
    getSession(sessionId)
      .then((res) => setSession(res.session))
      .catch(() => navigate("/"));
  }, [id, sessionId, navigate]);

  const {
    messages,
    permissionRequests,
    connected,
    queue,
    held,
    sendMessage,
    respondToPermission,
    interrupt,
  } = useSession({
    sessionId,
    token: token!,
  });

  useEffect(() => {
    messagesEndRef.current?.scrollIntoView({ behavior: "smooth" });
  }, [messages]);

  // The model of the seat's latest reply is the one it runs now. The session
  // row is read once, when the page opens, and may predate the seat's first
  // turn (a Haiku seat showed "Sonnet" until a reload).
  const models = useModels();
  const runningModel = useMemo(() => {
    for (let i = messages.length - 1; i >= 0; i--) {
      const m = messages[i] as { type?: string; message?: { model?: string } };
      if (m.type === "assistant" && m.message?.model) return m.message.model;
    }
    return session?.model ?? null;
  }, [messages, session]);

  /*
   * Which tool calls already have a result.
   *
   * Only AskUserQuestion needs it, and only so its picker knows whether it is
   * still live. A transcript is mostly history: every question ever asked is
   * still rendered, and clickable buttons on a settled one would fire a stray
   * message into a session that moved on hours ago — indistinguishable, from
   * the seat's side, from the operator typing it.
   *
   * Computed here rather than in the bubble because a message cannot see the
   * reply that came after it.
   */
  const answeredToolIds = useMemo(() => {
    const ids = new Set<string>();
    for (const m of messages) {
      const content = (m as { message?: { content?: unknown } })?.message?.content;
      if (!Array.isArray(content)) continue;
      for (const block of content) {
        const b = block as { type?: string; tool_use_id?: string };
        if (b?.type === "tool_result" && b.tool_use_id) ids.add(b.tool_use_id);
      }
    }
    return ids;
  }, [messages]);

  // The text stays in the box until the seat has it: a busy seat or a
  // refusal must not cost the operator what they typed.
  async function send(how: SendHow) {
    const text = input.trim();
    if (!text || sending) return;
    setSending(true);
    const result = await sendMessage(text, how);
    setSending(false);
    const why = sendNotice(result);
    setNotice(why);
    if (!why) setInput("");
  }

  // A held Send taken back or sent now: only a refusal is worth a word.
  async function onHeld(act: (id: string) => Promise<HeldResult>, id: string) {
    const r = await act(id);
    const why: Partial<Record<HeldResult["status"], string>> = {
      too_late: "Too late: it has already gone to the seat.",
      not_found: "That message is no longer held.",
      error: "No answer from the server; try again.",
    };
    setNotice(why[r.status] ?? null);
  }

  // An entry of a pi seat's own queue deleted or made to steer: the seat's
  // next queue row shows the outcome, so only a refusal is worth a word.
  async function onQueued(act: (sessionId: number, id: string) => Promise<QueueEntryResult>, id: string) {
    const r = await act(sessionId, id);
    const why: Partial<Record<QueueEntryResult["status"], string>> = {
      too_late: "Too late: it is already entering the run.",
      not_found: "The seat no longer lists that message; it has run.",
      not_connected: "The seat is not taking messages right now; try again.",
      error: "No answer from the server; try again.",
    };
    setNotice(why[r.status] ?? null);
  }

  function handleSend(e: React.FormEvent) {
    e.preventDefault();
    send(appSend ? "force" : "send");
  }

  if (!session) return null;

  return (
    <div className={styles.page}>
      <header className={styles.header}>
        <Link to="/" className={styles.backBtn}>&larr; Back</Link>
        <div className={styles.sessionInfo}>
          <h2 className={styles.title}>{session.title}</h2>
          {/*
            The name Claude Code's own picker shows, matching the dashboard row.
            Only when it differs, so the header never says the same thing twice.
          */}
          {session.display_title && session.display_title !== session.title && (
            <span className={styles.displayTitle}>{session.display_title}</span>
          )}
          <span className={styles.meta}>
            {/*
              Where the seat runs, in words a person uses. It used to show
              session.type ("sidecar"), which is how the server tracks the
              row, not something a newcomer can read. The model is in the
              Model menu below.
            */}
            {[session.host && `on ${session.host}`, session.working_directory].filter(Boolean).join(" · ")}
          </span>
        </div>
        <Link to={`/handoffs?role=${encodeURIComponent(session.title)}`} className={styles.handoffLink}>
          Handoff
        </Link>
        <AcceptAllSwitch title={session.title} canChange={appSend} />
        <KeepOnlineSwitch title={session.title} model={session.model ?? runningModel} canChange={appSend} />
        <div className={styles.status}>
          <span
            className={`${styles.dot} ${connected ? styles.dotConnected : styles.dotDisconnected}`}
          />
          {connected ? "Connected" : "Disconnected"}
        </div>
      </header>

      <main className={styles.messages}>
        {messages.length === 0 && (
          <div className={styles.empty}>
            <p>Waiting for messages...</p>
            <p className={styles.hint}>
              Connect Claude with: <code>claude --claudiverse-server ws://localhost:4000</code>
            </p>
          </div>
        )}

        {messages.map((msg, i) => (
          <MessageBubble
            key={i}
            message={msg}
            answeredToolIds={answeredToolIds}
            // Nothing can be answered while the channel is down, and an
            // enabled button that silently drops the push is worse than a
            // disabled one.
            onRespond={connected ? sendMessage : undefined}
          />
        ))}

        {permissionRequests.map((req) => (
          <PermissionDialog
            key={req.request_id}
            request={req}
            onRespond={respondToPermission}
          />
        ))}

        <div ref={messagesEndRef} />
      </main>

      <footer className={styles.footer}>
        <Outbox
          queue={queue}
          held={held}
          onCancel={(id) => onHeld(cancelHeld, id)}
          onSendNow={(id) => onHeld(sendHeldNow, id)}
          onDelete={(id) => onQueued(deleteQueued, id)}
          onSteer={(id) => onQueued(steerQueued, id)}
        />
        <form onSubmit={handleSend} className={styles.inputRow}>
          <input
            type="text"
            value={input}
            onChange={(e) => setInput(e.target.value)}
            placeholder="Send a message to Claude..."
            className={styles.input}
            disabled={!connected}
          />
          <button
            type="button"
            onClick={interrupt}
            className={styles.interruptBtn}
            disabled={!connected}
            title="Interrupt"
          >
            Stop
          </button>
          {appSend && (
            <button
              type="button"
              onClick={() => send("interrupt")}
              className={styles.sendNowBtn}
              disabled={!connected || !input.trim() || sending}
              title="End Claude's current turn, then run this"
            >
              Send now
            </button>
          )}
          <button
            type="submit"
            className={styles.sendBtn}
            disabled={!connected || !input.trim() || sending}
            title={appSend ? "While Claude works it is held 15 s (you can cancel it), then goes into its queue" : "Delivered only while the seat is idle"}
          >
            Send
          </button>
        </form>
        {notice && (
          <p className={styles.notice} role="status">
            {notice}
          </p>
        )}

        {/*
          Model switcher. `/model <name>` is a real slash command, so this is
          just a message on the path that already exists — no new plumbing.

          ⚠️ THE SEAT IS THE SOURCE OF TRUTH, NOT THIS CONTROL. It reflects
          the model of the seat's latest reply (runningModel). So the value
          shown is what is RUNNING, not what was last clicked — if a /model
          typed in the terminal changes it, this follows within a turn rather
          than disagreeing silently.
        */}
        <div className={styles.controls}>
          <label className={styles.controlLabel} htmlFor="model-select">
            Model
          </label>
          <select
            id="model-select"
            className={styles.select}
            value={modelChoice(runningModel, models)}
            disabled={!connected}
            onChange={(e) => {
              const id = e.target.value;
              if (id) sendMessage(`/model ${id}`);
            }}
          >
            {/* An unrecognised model still shows, rather than silently
                snapping the control to something the seat is not running. */}
            {/* An id we cannot map is SHOWN, not hidden — the control must not
                claim a model the seat is not running. */}
            {!modelChoice(runningModel, models) && (
              <option value="">{runningModel || "Unknown until it replies"}</option>
            )}
            <optgroup label="Models">
              {models.models.filter((m) => !m.older).map((m) => (
                <option key={m.id} value={m.id}>
                  {modelLabel(m)}
                </option>
              ))}
            </optgroup>
            <optgroup label="Earlier models">
              {models.models.filter((m) => m.older).map((m) => (
                <option key={m.id} value={m.id}>
                  {modelLabel(m)}
                </option>
              ))}
            </optgroup>
            <optgroup label="Aliases">
              {models.aliases.map((m) => (
                <option key={m.id} value={m.id}>
                  {m.label}
                </option>
              ))}
            </optgroup>
          </select>
        </div>
      </footer>
    </div>
  );
}
