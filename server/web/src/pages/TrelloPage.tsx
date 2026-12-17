import { useCallback, useEffect, useState } from "react";
import { Link } from "react-router-dom";
import {
  approveWriteRequest,
  assign,
  checkToken,
  denyWriteRequest,
  listBoards,
  listGrants,
  listSubscriptions,
  listTokens,
  listWriteRequests,
  removeToken,
  revokeGrant,
  TrelloApiError,
  unassign,
  type TrelloBoard,
  type TrelloGrant,
  type TrelloSubscription,
  type TrelloToken,
  type TrelloWriteRequest,
} from "../api/trello";
import { listSessions } from "../api/sessions";
import { useDocumentTitle } from "../hooks/useDocumentTitle";
import { useOperatorEvents } from "../hooks/useOperatorEvents";
import { useAuth } from "../contexts/AuthContext";
import FreshSignIn from "../components/FreshSignIn";
import { hasAppPowers, isAppOnlyError } from "../lib/appOnly";
import { relativeTime } from "../lib/relativeTime";
import { byBoard, localTime, runningSeats, staleGrants, titleScope, unreachedText } from "../lib/trello";
import styles from "./TrelloPage.module.css";

const STATUS_CLASS: Record<TrelloToken["status"], string> = {
  ok: styles.available,
  unauthorized: styles.needsReauth,
  error: styles.needsReauth,
};

const DECISION_CLASS: Record<TrelloWriteRequest["status"], string> = {
  open: styles.cooling,
  approved: styles.available,
  denied: styles.needsReauth,
};

// Every change to a request or a grant, from any client, arrives here.
const WRITE_EVENTS = ["trello_write_request", "trello_write_request_decided", "trello_write_grant_revoked"] as const;

/** A refusal as the operator reads it: the status, then the server's own words. */
function errorText(e: unknown): string {
  if (e instanceof TrelloApiError) return `${e.status}: ${e.message}`;
  return e instanceof Error ? e.message : String(e);
}

/** "4m ago", with the full time on hover. */
function When({ iso }: { iso: string }) {
  return <time dateTime={iso} title={localTime(iso)}>{relativeTime(iso)}</time>;
}

/** A board by name, linked to Trello when its URL is known. */
function BoardLink({ name, url }: { name: string; url: string | null | undefined }) {
  return url ? (
    <a className={styles.boardLink} href={url} target="_blank" rel="noreferrer">
      {name}
    </a>
  ) : (
    <span className={styles.boardName}>{name}</span>
  );
}

/** Runs one action at a time for a row: busy while it runs, its refusal kept to show. */
function useAction() {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const run = async (fn: () => Promise<void>) => {
    setBusy(true);
    setError(null);
    try {
      await fn();
    } catch (e) {
      setError(errorText(e));
    } finally {
      setBusy(false);
    }
  };
  return { busy, error, run };
}

// --- write requests ------------------------------------------------------------------------

function RequestCard({ request, onDecided }: { request: TrelloWriteRequest; onDecided: (r: TrelloWriteRequest, g?: TrelloGrant) => void }) {
  const { busy, error, run } = useAction();
  const approve = () => run(async () => {
    const res = await approveWriteRequest(request.id);
    onDecided(res.request, res.grant);
  });
  const deny = () => run(async () => onDecided(await denyWriteRequest(request.id)));

  return (
    <div className={styles.card} aria-label={`${request.seat_title} asks to write to ${request.board_name ?? request.board}`}>
      <div className={styles.cardHeader}>
        <span className={styles.label}>{request.seat_title}</span>
        <BoardLink name={request.board_name ?? request.board} url={request.board_url} />
        <span className={styles.spacer} />
        <span className={styles.time}>
          <When iso={request.updated_at} />
        </span>
      </div>
      {request.reason ? <p className={styles.reason}>{request.reason}</p> : <p className={styles.hint}>No reason given.</p>}
      <div className={styles.actions}>
        <button className={`${styles.button} ${styles.approve}`} onClick={approve} disabled={busy}>
          Approve
        </button>
        <button className={`${styles.button} ${styles.danger}`} onClick={deny} disabled={busy}>
          Deny
        </button>
      </div>
      {error && <div className={styles.error}>{error}</div>}
    </div>
  );
}

function WriteRequests({ requests, onDecided }: { requests: TrelloWriteRequest[]; onDecided: (r: TrelloWriteRequest, g?: TrelloGrant) => void }) {
  const open = requests.filter((r) => r.status === "open");
  const decided = requests.filter((r) => r.status !== "open");

  return (
    <section className={styles.section} aria-labelledby="trello-requests">
      <div className={styles.sectionHead}>
        <h2 id="trello-requests" className={styles.sectionTitle}>
          Write requests
        </h2>
        {open.length > 0 && <span className={styles.count}>{open.length} open</span>}
      </div>
      {open.length === 0 ? (
        <p className={styles.empty}>No seat is asking to write. A seat asks with <code>cv_trello_request_write</code>.</p>
      ) : (
        <div className={styles.list}>
          {open.map((r) => (
            <RequestCard key={r.id} request={r} onDecided={onDecided} />
          ))}
        </div>
      )}
      {decided.length > 0 && (
        <details className={styles.decided}>
          <summary className={styles.decidedSummary}>Decided in the last 30 days ({decided.length})</summary>
          <ul className={styles.rows}>
            {decided.map((r) => (
              <li key={r.id} className={styles.row} aria-label={`${r.seat_title} on ${r.board_name ?? r.board}: ${r.status}`}>
                <span className={`${styles.badge} ${DECISION_CLASS[r.status]}`}>{r.status}</span>
                <span className={styles.rowSeat}>{r.seat_title}</span>
                <BoardLink name={r.board_name ?? r.board} url={r.board_url} />
                <span className={styles.spacer} />
                {r.decided_at && (
                  <span className={styles.time}>
                    <When iso={r.decided_at} />
                  </span>
                )}
              </li>
            ))}
          </ul>
        </details>
      )}
    </section>
  );
}

// --- write grants --------------------------------------------------------------------------

/**
 * Revokes each grant in turn. A grant the server no longer has (404) is gone
 * all the same, so it leaves the list too; any other refusal keeps it.
 */
async function revokeEach(grants: TrelloGrant[], onRevoked: (id: number) => void): Promise<string[]> {
  const failures: string[] = [];
  for (const g of grants) {
    try {
      await revokeGrant(g.id);
      onRevoked(g.id);
    } catch (e) {
      if (e instanceof TrelloApiError && e.status === 404) onRevoked(g.id);
      else failures.push(`${g.seat_title} on ${g.board_name ?? g.board}: ${errorText(e)}`);
    }
  }
  return failures;
}

function GrantRow({ grant, stale, url, onRevoked }: { grant: TrelloGrant; stale: boolean; url: string | undefined; onRevoked: (id: number) => void }) {
  const [confirming, setConfirming] = useState(false);
  const { busy, error, run } = useAction();
  const board = grant.board_name ?? grant.board;
  const revoke = () => run(async () => {
    const [failure] = await revokeEach([grant], onRevoked);
    if (failure) throw new Error(failure);
  });

  return (
    <li className={`${styles.grant} ${stale ? styles.stale : ""}`} aria-label={`${grant.seat_title} may write to ${board}`}>
      <div className={styles.grantLine}>
        <span className={styles.rowSeat}>{grant.seat_title}</span>
        {stale && <span className={`${styles.badge} ${styles.cooling}`}>not running</span>}
        <BoardLink name={board} url={url} />
        <span className={styles.spacer} />
        <span className={styles.time}>
          granted <When iso={grant.granted_at} />
        </span>
        {!confirming && (
          <button className={`${styles.button} ${styles.danger}`} onClick={() => setConfirming(true)} disabled={busy}>
            Revoke
          </button>
        )}
      </div>
      {confirming && (
        <div className={styles.confirm} role="group" aria-label="Confirm revoke">
          <span>
            Revoke {grant.seat_title}'s write access to {board}?
          </span>
          <div className={styles.actions}>
            <button className={`${styles.button} ${styles.danger}`} onClick={revoke} disabled={busy}>
              {busy ? "Revoking…" : "Revoke access"}
            </button>
            <button className={styles.button} onClick={() => setConfirming(false)} disabled={busy}>
              Cancel
            </button>
          </div>
        </div>
      )}
      {error && <div className={styles.error}>{error}</div>}
    </li>
  );
}

function Grants({
  grants,
  running,
  boardUrls,
  onRevoked,
}: {
  grants: TrelloGrant[];
  /** The running seats' titles; null when they could not be read, and then no grant is called stale. */
  running: ReadonlySet<string> | null;
  boardUrls: Map<string, string>;
  onRevoked: (id: number) => void;
}) {
  const [confirming, setConfirming] = useState(false);
  const [busy, setBusy] = useState(false);
  const [failures, setFailures] = useState<string[]>([]);
  const stale = running ? staleGrants(grants, running) : [];
  const staleIds = new Set(stale.map((g) => g.id));

  const revokeStale = async () => {
    setBusy(true);
    setFailures([]);
    // Exactly the grants the confirmation lists.
    const result = await revokeEach(stale, onRevoked);
    setFailures(result);
    setBusy(false);
    setConfirming(false);
  };

  return (
    <section className={styles.section} aria-labelledby="trello-grants">
      <h2 id="trello-grants" className={styles.sectionTitle}>
        Write grants
      </h2>
      {grants.length === 0 ? (
        <p className={styles.empty}>No seat may write to Trello.</p>
      ) : (
        <>
          {stale.length > 0 && !confirming && (
            <div className={styles.cleanup}>
              <span>
                {stale.length} grant{stale.length === 1 ? " is" : "s are"} held by a seat that is not running.
              </span>
              <button className={`${styles.button} ${styles.danger}`} onClick={() => setConfirming(true)}>
                Revoke stale grants
              </button>
            </div>
          )}
          {confirming && (
            <div className={styles.confirm} role="group" aria-label="Confirm revoking stale grants">
              <span>These {stale.length} grants will be revoked:</span>
              <ul className={styles.confirmList}>
                {stale.map((g) => (
                  <li key={g.id}>
                    {g.seat_title} on {g.board_name ?? g.board}
                  </li>
                ))}
              </ul>
              <div className={styles.actions}>
                <button className={`${styles.button} ${styles.danger}`} onClick={revokeStale} disabled={busy || stale.length === 0}>
                  {busy ? "Revoking…" : `Revoke ${stale.length}`}
                </button>
                <button className={styles.button} onClick={() => setConfirming(false)} disabled={busy}>
                  Cancel
                </button>
              </div>
            </div>
          )}
          {failures.length > 0 && (
            <ul className={styles.failures}>
              {failures.map((f) => (
                <li key={f} className={styles.error}>
                  {f}
                </li>
              ))}
            </ul>
          )}
          {!running && <p className={styles.hint}>The running seats could not be read, so no grant is marked stale.</p>}
          <ul className={styles.rows}>
            {grants.map((g) => (
              <GrantRow key={g.id} grant={g} stale={staleIds.has(g.id)} url={boardUrls.get(g.board)} onRevoked={onRevoked} />
            ))}
          </ul>
        </>
      )}
    </section>
  );
}

// --- board subscriptions -------------------------------------------------------------------

function SeatChip({ seat, title, onChanged }: { seat: string; title: string; onChanged: () => void }) {
  const { busy, error, run } = useAction();
  const remove = () => run(async () => {
    await unassign(seat, [title]);
    onChanged();
  });

  return (
    <li className={styles.chip}>
      <span>{seat}</span>
      <button className={styles.chipRemove} onClick={remove} disabled={busy} aria-label={`Remove ${title} from ${seat}`} title={`Remove ${title} from ${seat}`}>
        &times;
      </button>
      {error && <span className={styles.error}>{error}</span>}
    </li>
  );
}

function AssignForm({ seats, boards, onAssigned }: { seats: string[]; boards: TrelloBoard[]; onAssigned: () => void }) {
  const [seat, setSeat] = useState("");
  const [board, setBoard] = useState("");
  const { busy, error, run } = useAction();

  const submit = (e: React.FormEvent) => {
    e.preventDefault();
    run(async () => {
      await assign(seat, [`trello:${board}`]);
      setBoard("");
      onAssigned();
    });
  };

  return (
    <form className={styles.assign} onSubmit={submit}>
      <p className={styles.formTitle}>Add a seat to a board</p>
      <div className={styles.assignFields}>
        <div className={styles.field}>
          <label className={styles.fieldLabel} htmlFor="trello-seat">
            Seat
          </label>
          <select id="trello-seat" className={styles.input} value={seat} onChange={(e) => setSeat(e.target.value)} disabled={busy}>
            <option value="">{seats.length ? "Choose a running seat" : "No seat is running"}</option>
            {seats.map((s) => (
              <option key={s} value={s}>
                {s}
              </option>
            ))}
          </select>
        </div>
        <div className={styles.field}>
          <label className={styles.fieldLabel} htmlFor="trello-board">
            Board
          </label>
          <select id="trello-board" className={styles.input} value={board} onChange={(e) => setBoard(e.target.value)} disabled={busy}>
            <option value="">{boards.length ? "Choose a board" : "No token reaches a board"}</option>
            {boards.map((b) => (
              <option key={b.short_link} value={b.short_link}>
                {b.workspace ? `${b.name} (${b.workspace})` : b.name}
              </option>
            ))}
          </select>
        </div>
        <button className={styles.button} type="submit" disabled={busy || !seat || !board}>
          {busy ? "Adding…" : "Add"}
        </button>
      </div>
      <p className={styles.hint}>The seat watches the whole board. Its other titles stay as they are.</p>
      {error && <div className={styles.error}>{error}</div>}
    </form>
  );
}

function SubscriptionRow({ subscription: s, onChanged }: { subscription: TrelloSubscription; onChanged: () => void }) {
  const notRead = unreachedText(s) ?? (s.reached ? null : "No usable token: it is not read.");
  return (
    <li className={styles.subscription}>
      <div className={styles.grantLine}>
        <code className={styles.titleCode}>{s.title}</code>
        <span className={styles.scope}>{titleScope(s.title)}</span>
      </div>
      <div className={styles.meta}>
        {notRead ? (
          <span className={s.unreached === "no_token" || !s.reached ? styles.error : styles.hint}>{notRead}</span>
        ) : (
          s.token && (
            <span>
              Read with <span className={styles.metaValue}>{s.token.label}</span>
            </span>
          )
        )}
        <span>
          Last read <span className={styles.metaValue}>{s.last_read_at ? <When iso={s.last_read_at} /> : "not yet"}</span>
        </span>
      </div>
      <ul className={styles.chips} aria-label={`Seats watching ${s.title}`}>
        {s.seats.map((seat) => (
          <SeatChip key={seat} seat={seat} title={s.title} onChanged={onChanged} />
        ))}
      </ul>
    </li>
  );
}

function Subscriptions({
  subscriptions,
  boards,
  seats,
  onChanged,
}: {
  subscriptions: TrelloSubscription[];
  boards: TrelloBoard[];
  seats: string[];
  onChanged: () => void;
}) {
  const urls = new Map(boards.map((b) => [b.short_link, b.url]));
  return (
    <section className={styles.section} aria-labelledby="trello-subscriptions">
      <h2 id="trello-subscriptions" className={styles.sectionTitle}>
        Board subscriptions
      </h2>
      <AssignForm seats={seats} boards={boards} onAssigned={onChanged} />
      {subscriptions.length === 0 ? (
        <p className={styles.empty}>
          No seat watches Trello. Add one above, or a seat subscribes with <code>cv_subscribe</code>, for example <code>trello:&lt;board&gt;</code>.
        </p>
      ) : (
        <div className={styles.list}>
          {byBoard(subscriptions).map((group) => (
            <div key={group.board ?? ""} className={styles.card}>
              <div className={styles.cardHeader}>
                {group.board ? (
                  <>
                    <BoardLink name={group.name ?? group.board} url={urls.get(group.board)} />
                    {group.name && <span className={styles.account}>{group.board}</span>}
                  </>
                ) : (
                  <span className={styles.label}>Not tied to a board</span>
                )}
              </div>
              <ul className={styles.rows}>
                {group.subscriptions.map((s) => (
                  <SubscriptionRow key={s.title} subscription={s} onChanged={onChanged} />
                ))}
              </ul>
            </div>
          ))}
        </div>
      )}
    </section>
  );
}

// --- tokens --------------------------------------------------------------------------------

function TokenCard({ token, onChanged }: { token: TrelloToken; onChanged: () => void }) {
  const [confirming, setConfirming] = useState(false);
  const { busy, error, run } = useAction();
  const act = (fn: () => Promise<unknown>) => () => run(async () => {
    await fn();
    onChanged();
  });
  const account = [token.full_name, token.username && `@${token.username}`].filter(Boolean).join(" ");

  return (
    <div className={styles.card} aria-label={`Token ${token.label}`}>
      <div className={styles.cardHeader}>
        <span className={styles.label}>{token.label}</span>
        {account && <span className={styles.account}>{account}</span>}
        <span className={styles.spacer} />
        <span className={`${styles.badge} ${STATUS_CLASS[token.status] ?? ""}`}>{token.status}</span>
      </div>

      <div className={styles.meta}>
        <span>
          Access <span className={styles.metaValue}>{token.permissions ?? (token.can_write ? "read, write" : "read")}</span>
        </span>
        <span>
          Boards <span className={styles.metaValue}>{token.boards_count ?? "unknown"}</span>
        </span>
        <span>
          Serving <span className={styles.metaValue}>{token.serving.length ? token.serving.join(", ") : "no subscription"}</span>
        </span>
        <span>
          Checked <span className={styles.metaValue}>{token.checked_at ? <When iso={token.checked_at} /> : "never"}</span>
        </span>
        {token.expires_at && (
          <span>
            Expires <span className={styles.metaValue}>{localTime(token.expires_at)}</span>
          </span>
        )}
      </div>

      {token.last_error && <div className={styles.error}>{token.last_error}</div>}

      {confirming ? (
        <div className={styles.confirm} role="group" aria-label="Confirm delete">
          <span>
            Delete {token.label}? Boards only it reaches stop being read{token.can_write ? ", and seats can no longer write with it" : ""}.
          </span>
          <div className={styles.actions}>
            <button className={`${styles.button} ${styles.danger}`} onClick={act(() => removeToken(token.id))} disabled={busy}>
              {busy ? "Deleting…" : "Delete token"}
            </button>
            <button className={styles.button} onClick={() => setConfirming(false)} disabled={busy}>
              Cancel
            </button>
          </div>
        </div>
      ) : (
        <div className={styles.actions}>
          <button className={styles.button} onClick={act(() => checkToken(token.id))} disabled={busy}>
            {busy ? "Checking…" : "Check"}
          </button>
          <button className={`${styles.button} ${styles.danger}`} onClick={() => setConfirming(true)} disabled={busy}>
            Delete
          </button>
        </div>
      )}

      {error && <div className={styles.error}>{error}</div>}
    </div>
  );
}

function Tokens({ tokens, onChanged }: { tokens: TrelloToken[]; onChanged: () => void }) {
  return (
    <section className={styles.section} aria-labelledby="trello-tokens">
      <h2 id="trello-tokens" className={styles.sectionTitle}>
        Tokens
      </h2>
      {tokens.length === 0 ? (
        <p className={styles.empty}>No Trello token yet: nothing is read, and no seat can write.</p>
      ) : (
        <div className={styles.list}>
          {tokens.map((t) => (
            <TokenCard key={t.id} token={t} onChanged={onChanged} />
          ))}
        </div>
      )}
    </section>
  );
}

// --- the page ------------------------------------------------------------------------------

export default function TrelloPage() {
  useDocumentTitle("Trello");
  // The credentials, the assignments and the write decisions are app-only: an older sign-in is told how to get one.
  const { scope, token } = useAuth();
  const [requests, setRequests] = useState<TrelloWriteRequest[]>([]);
  const [grants, setGrants] = useState<TrelloGrant[]>([]);
  const [subscriptions, setSubscriptions] = useState<TrelloSubscription[]>([]);
  const [boards, setBoards] = useState<TrelloBoard[]>([]);
  const [tokens, setTokens] = useState<TrelloToken[]>([]);
  const [vaultConfigured, setVaultConfigured] = useState(true);
  // null: the seats could not be read, and nothing is judged by them.
  const [running, setRunning] = useState<Set<string> | null>(null);
  const [loading, setLoading] = useState(true);
  // Once anything has loaded, a later refusal is shown above it, not in its place.
  const [loaded, setLoaded] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const loadWrites = useCallback(async () => {
    const [reqs, grs] = await Promise.all([listWriteRequests(), listGrants()]);
    setRequests(reqs);
    setGrants(grs);
  }, []);

  const loadSubscriptions = useCallback(async () => {
    setSubscriptions(await listSubscriptions());
  }, []);

  const load = useCallback(async () => {
    if (!hasAppPowers(scope)) return setLoading(false);
    try {
      const [, , res, brds, sessions] = await Promise.all([
        loadWrites(),
        loadSubscriptions(),
        listTokens(),
        listBoards(),
        // A seat list that fails leaves the rest of the page; no grant is then called stale.
        listSessions().catch(() => null),
      ]);
      setTokens(res.tokens);
      setVaultConfigured(res.vault_configured);
      setBoards(brds);
      setRunning(sessions ? runningSeats(sessions.sessions) : null);
      setLoaded(true);
      setError(null);
    } catch (e) {
      setError(errorText(e));
    } finally {
      setLoading(false);
    }
  }, [scope, loadWrites, loadSubscriptions]);

  useEffect(() => {
    load();
  }, [load]);

  // A seat asked, or the operator decided elsewhere (the app): read the requests and grants again.
  useOperatorEvents(
    hasAppPowers(scope) ? token : null,
    WRITE_EVENTS,
    () => {
      loadWrites().catch((e) => setError(errorText(e)));
    },
    "operator:human_requests",
  );

  const decided = (request: TrelloWriteRequest, grant?: TrelloGrant) => {
    setRequests((prev) => prev.map((r) => (r.id === request.id ? request : r)));
    if (grant) setGrants((prev) => [grant, ...prev.filter((g) => g.id !== grant.id)]);
  };

  const revoked = (id: number) => setGrants((prev) => prev.filter((g) => g.id !== id));

  const subscriptionsChanged = () => {
    loadSubscriptions().catch((e) => setError(errorText(e)));
  };

  const appOnly = !hasAppPowers(scope) || isAppOnlyError(error);
  const boardUrls = new Map(boards.map((b) => [b.short_link, b.url]));
  const seats = running ? [...running].sort() : [];

  return (
    <div className={styles.page}>
      <Link to="/" className={styles.back}>
        &larr; Dashboard
      </Link>
      <div className={styles.header}>
        <h1 className={styles.title}>Trello</h1>
        {!appOnly && (
          <button className={styles.button} onClick={() => load()} disabled={loading}>
            Refresh
          </button>
        )}
      </div>
      <p className={styles.subtitle}>
        Seats asking to write to a board, the ones that may, what each seat watches, and the tokens the server reads Trello
        with.
      </p>

      {!vaultConfigured && (
        <div className={styles.warning}>
          <div className={styles.warningTitle}>Vault key not configured</div>
          Set <code>CV_VAULT_KEY</code> to base64 of 32 random bytes on the server. Until then tokens cannot be stored —
          they are never written unencrypted.
        </div>
      )}

      {appOnly ? (
        <FreshSignIn />
      ) : loading ? (
        <p className={styles.empty}>Loading…</p>
      ) : (
        <>
          {error && (
            <p className={styles.error} role="alert">
              {error}
            </p>
          )}
          {loaded && (
            <>
              <WriteRequests requests={requests} onDecided={decided} />
              <Grants grants={grants} running={running} boardUrls={boardUrls} onRevoked={revoked} />
              <Subscriptions subscriptions={subscriptions} boards={boards} seats={seats} onChanged={subscriptionsChanged} />
              <Tokens tokens={tokens} onChanged={load} />
            </>
          )}
        </>
      )}
    </div>
  );
}
