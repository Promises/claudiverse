// The local relay: a claude on this machine sends its API requests here, and
// the relay sends them through the claudiverse server's proxy so they run on
// the account pool with its failover. Two kinds of client:
//   - a plain `claude` typed in a shell (ANTHROPIC_BASE_URL=http://127.0.0.1:<port>,
//     set by claude-relay.sh, never by settings.json: settings env OVERRIDES a
//     seat's own, measured on 2.1.291); its seat title comes from whoami;
//   - a pooled seat cv-spawn started (ANTHROPIC_BASE_URL=http://127.0.0.1:<port>/seat/<title>),
//     which names its title in the path and sends its own x-claudiverse-*
//     headers (token, pool, fleet, glm-provider, ...); they reach the server as sent.
//
// 🔴 A SEAT MUST WORK WITH NO SERVER. 2026-12-08: the server hung ~40 min and
// every seat pointed at its proxy could not make one model call, the ops seat
// meant to fix it included. So every request the server cannot serve goes
// straight to Anthropic: the server unreachable, the proxy refusing (403:
// token), or the pool empty (the proxy's own 429 "no pool account"). After a
// connection failure the server is skipped for `skipMs`, so a dead server
// costs one connect timeout, not one per request.
//
// Going direct, a pooled request (the placeholder login, or x-claudiverse-pool:
// 1) runs on the pool's own tokens: the host agent pulls their CURRENT access
// tokens from the server over its host channel (setPoolTokens) and the relay
// tries them in the server's lease order, then `fallbackToken()` (a long-lived
// `claude setup-token` login), then the session's own login if it has one.
// 🔴 THE RELAY NEVER REFRESHES. Refresh tokens rotate: a refresh here would
// kill the server's copy and lock the whole pool out. It never sees one; the
// server refreshes a token near expiry before handing it out. A token past its
// expiry here is skipped, never renewed. The tokens live in memory only and
// are never logged or answered (/_relay/status gives labels and counts).
//
// A non-Claude model (GLM, DeepSeek, fb-...) is served only through the server
// (its keys never leave it): with the server away it is refused, never sent
// to Anthropic.
//
// Bodies are buffered (a request may be sent several times: server, then each
// direct credential); responses stream through untouched.
import http from "node:http";
import https from "node:https";

const HOP = new Set(["connection", "keep-alive", "proxy-connection", "transfer-encoding", "upgrade", "te", "trailer", "host", "content-length"]);
const TITLE = /^[A-Za-z0-9._-]{1,64}$/;
const CV = "x-claudiverse-";
// A pool token this close to its expiry is not sent: it would die on the wire.
const EXPIRY_SKEW_MS = 60_000;
// A 429 that names no reset time cools the token here this long (the server's
// own default for an unannounced limit).
const DEFAULT_COOL_MS = 15 * 60_000;

export const POOL_PLACEHOLDER = "cv-pool";

// Models only the server serves (its own keys): never sent to Anthropic.
export function serverOnlyModel(model) {
  return typeof model === "string" && !model.startsWith("claude");
}

function modelOf(body) {
  if (!body.length) return null;
  try {
    const m = JSON.parse(body.toString("utf8"))?.model;
    return typeof m === "string" ? m : null;
  } catch {
    return null;
  }
}

const isoMs = (v) => {
  const t = typeof v === "string" ? Date.parse(v) : NaN;
  return Number.isFinite(t) ? t : null;
};

export function createRelay({ server, token, machine, direct = "https://api.anthropic.com", skipMs = 30_000, connectMs = 3_000, fallbackToken = () => null, log = () => {}, now = Date.now }) {
  let skipUntil = 0;
  const titles = new Map(); // claude session id -> { title, at }
  const directOrigin = new URL(direct).origin;

  // The pool's tokens (setPoolTokens), in memory only.
  let pool = { accounts: [], order: [], syncedAt: null };
  // What Anthropic told this relay about a token since the server last could:
  // a 429 cools it (label -> until ms); a 401 kills that very token string
  // until a sync brings another.
  const cooledHere = new Map();
  const deadTokens = new Set();
  let lastLabel = null;

  // The seat's title, for the proxy path (its pool assignment is labelled by it).
  async function seatFor(sessionId) {
    const fallback = `plain-${machine}`.replace(/[^A-Za-z0-9._-]+/g, "-").slice(0, 64);
    if (!sessionId) return fallback;
    const hit = titles.get(sessionId);
    if (hit && now() - hit.at < 60_000) return hit.title;
    try {
      const r = await fetch(`${server}/api/seats/whoami?claude_session_id=${encodeURIComponent(sessionId)}`,
        { headers: { authorization: `Bearer ${token}` }, signal: AbortSignal.timeout(connectMs) });
      const t = r.ok ? (await r.json()).title : null;
      if (!validTitle(t)) return fallback;
      // Only a real answer is cached. Claude Code's first requests come before
      // the mod has registered the seat; caching that miss labelled a whole
      // minute of a new session "plain-<machine>" (measured 2026-10-06).
      titles.set(sessionId, { title: t, at: now() });
      return t;
    } catch {
      return fallback;
    }
  }

  // ".." passes TITLE but would climb out of /proxy/seat/ once the URL is normalised.
  function validTitle(t) {
    return typeof t === "string" && TITLE.test(t) && !/^\.+$/.test(t);
  }

  async function serverUp() {
    if (now() < skipUntil) return false;
    try {
      const r = await fetch(`${server}/api/health`, { signal: AbortSignal.timeout(connectMs) });
      return r.ok;
    } catch {
      return false;
    }
  }

  // The host agent's pull (the server's HostChannel "pool_tokens" reply):
  // { accounts: [{label, access_token, expires_at, status, cooldown_until}],
  // order: [label], at }. Returns how many accounts were kept.
  function setPoolTokens(reply) {
    const accounts = [];
    for (const a of Array.isArray(reply?.accounts) ? reply.accounts : []) {
      if (typeof a?.label !== "string" || typeof a.access_token !== "string" || !a.access_token) continue;
      accounts.push({ label: a.label, token: a.access_token, expiresAt: isoMs(a.expires_at), status: String(a.status || ""), cooldownUntil: isoMs(a.cooldown_until) });
    }
    const order = (Array.isArray(reply?.order) ? reply.order : []).filter((l) => typeof l === "string");
    pool = { accounts, order, syncedAt: new Date(now()).toISOString() };
    const live = new Set(accounts.map((a) => a.token));
    for (const t of deadTokens) if (!live.has(t)) deadTokens.delete(t);
    return accounts.length;
  }

  // The pool tokens to try now: the server's lease order first (it already
  // judged those leasable, a margin-cooled last resort included), then any
  // other account whose cooldown has passed since the sync. Never one that
  // expires within EXPIRY_SKEW_MS, nor one Anthropic refused here.
  function poolCandidates() {
    const t = now();
    const byLabel = new Map(pool.accounts.map((a) => [a.label, a]));
    const ordered = pool.order.map((l) => byLabel.get(l)).filter(Boolean);
    const rest = pool.accounts.filter((a) => !pool.order.includes(a.label) && a.status !== "needs_reauth" && (a.cooldownUntil === null || a.cooldownUntil <= t));
    return [...ordered, ...rest].filter((a) =>
      a.expiresAt !== null && a.expiresAt > t + EXPIRY_SKEW_MS && !deadTokens.has(a.token) && !((cooledHere.get(a.label) ?? 0) > t));
  }

  function send(target, method, headers, body, res, onHead) {
    return new Promise((resolve) => {
      const u = new URL(target);
      const lib = u.protocol === "https:" ? https : http;
      const req = lib.request(u, { method, headers: { ...headers, host: u.host, "content-length": body.length } }, (up) => {
        if (onHead && onHead(up) === "retry") {
          up.resume();
          return resolve({ retry: up });
        }
        const out = {};
        for (const [k, v] of Object.entries(up.headers)) if (!HOP.has(k)) out[k] = v;
        res.writeHead(up.statusCode, out);
        up.pipe(res);
        up.on("end", () => resolve("done"));
        up.on("error", () => { res.destroy(); resolve("done"); });
      });
      req.setTimeout(connectMs, () => { if (!req.socket?.connecting) return; req.destroy(new Error("connect timeout")); });
      req.on("error", (e) => resolve({ error: e }));
      req.end(body);
    });
  }

  // Whether the server's answer means "go direct": only a BROKEN server (a
  // gateway error that did not come from Anthropic). A server that REFUSES is
  // policy, and its refusal reaches the session as it is: a 403 (the proxy
  // refusing a revoked or superseded seat's token) and the pool's own 429
  // (every account cooling, the usage margin that protects personal and work
  // included). Going direct on the relay's copy of the tokens would bypass
  // both (failover's review, 2026-12-09). Unreachable/timeout is handled by
  // send() itself.
  function serverDeclined(up) {
    return [502, 503, 504].includes(up.statusCode) && !Object.keys(up.headers).some((k) => k.startsWith("anthropic-"));
  }

  function fail(res, status, message) {
    res.writeHead(status, { "content-type": "application/json" });
    res.end(JSON.stringify({ type: "error", error: { type: "api_error", message: `cv-relay: ${message}` } }));
  }

  // What Anthropic's refusal of a pool token means here.
  function noteRefusal(cred, up) {
    if (up.statusCode === 401) {
      deadTokens.add(cred.token);
      return log(`relay: pool account ${cred.label} answered 401 direct; skipped until the next sync`);
    }
    const reset = Number(up.headers["anthropic-ratelimit-unified-reset"]);
    const until = Number.isFinite(reset) && reset * 1000 > now() ? reset * 1000 : now() + DEFAULT_COOL_MS;
    cooledHere.set(cred.label, until);
    log(`relay: pool account ${cred.label} answered 429 direct; skipped until ${new Date(until).toISOString()}`);
  }

  // The request goes to Anthropic itself. A pooled one runs on the synced pool
  // tokens, then the fallback login, then its own; each refused with 401/429
  // passes to the next, the last one's answer reaches the session.
  async function goDirect(req, res, path, headers, body) {
    const model = modelOf(body);
    if (serverOnlyModel(model)) return fail(res, 503, `the claudiverse server is unavailable and ${model} is only served through it`);

    const own = headers.authorization;
    const placeholder = own === `Bearer ${POOL_PLACEHOLDER}`;
    const pooled = placeholder || req.headers[`${CV}pool`] === "1";
    const attempts = [];
    if (pooled) {
      for (const a of poolCandidates()) attempts.push({ label: a.label, token: a.token, pool: true });
      const fb = fallbackToken();
      if (fb) attempts.push({ label: "the fallback login", token: fb });
    }
    if (own && !placeholder) attempts.push({ label: null, auth: own });
    if (!attempts.length) {
      return fail(res, 503, "the claudiverse server cannot serve this pool-only session and there is no pool token or fallback login; start `claude` again (it uses your own login while the server is away)");
    }

    for (let i = 0; i < attempts.length; i++) {
      const cred = attempts[i];
      const h = { ...headers, authorization: cred.auth || `Bearer ${cred.token}` };
      // A pool or fallback token is a Bearer login: an API key the session sent goes.
      if (cred.token) delete h["x-api-key"];
      const last = i === attempts.length - 1;
      const r = await send(new URL(path, direct).href, req.method, h, body, res, (up) => (!last && (up.statusCode === 401 || up.statusCode === 429) ? "retry" : "ok"));
      if (r === "done") {
        const label = cred.label || "its own login";
        if (label !== lastLabel) log(`relay: direct ${req.method} ${path.split("?")[0]} on ${label}`);
        lastLabel = label;
        return;
      }
      if (r?.error) {
        if (!res.headersSent) fail(res, 502, r.error.message);
        return;
      }
      if (cred.pool) noteRefusal(cred, r.retry);
      else log(`relay: ${cred.label || "its own login"} answered ${r.retry.statusCode} direct; trying the next`);
    }
  }

  async function handle(req, res) {
    // origin-form only: anything else could aim the direct path (and a pool
    // token) at another host.
    if (!req.url.startsWith("/") || req.url.startsWith("//")) return fail(res, 400, "bad request path");
    let title = null;
    let path = req.url;
    const m = /^\/seat\/([^/?]+)(.*)$/.exec(req.url);
    if (m) {
      if (!validTitle(m[1])) return fail(res, 400, "bad seat title in the path");
      title = m[1];
      path = m[2].startsWith("/") ? m[2] : `/${m[2]}`;
    }
    if (new URL(path, direct).origin !== directOrigin) return fail(res, 400, "bad request path");
    // Nor may it climb out of the server's /proxy/seat/<title>/ once the URL
    // is normalised ("/seat/t/../../api/x", or %2e%2e, would reach /api/x).
    if (!new URL(`/proxy/seat/t${path}`, "http://relay.invalid").pathname.startsWith("/proxy/seat/t/")) return fail(res, 400, "bad request path");

    const chunks = [];
    for await (const c of req) chunks.push(c);
    const body = Buffer.concat(chunks);
    const headers = {}; // what may reach Anthropic: no claudiverse header ever
    const cv = {}; // the session's own claudiverse headers, for the server
    for (const [k, v] of Object.entries(req.headers)) {
      if (HOP.has(k)) continue;
      if (k.startsWith(CV)) cv[k] = v;
      else headers[k] = v;
    }

    if (now() >= skipUntil) {
      const seat = title || (await seatFor(req.headers["x-claude-code-session-id"]));
      // The session's own claudiverse headers win; these are only defaults
      // for a plain `claude`, which sends none.
      const viaServer = { ...headers, [`${CV}token`]: token, [`${CV}pool`]: "1", [`${CV}observe`]: "off", ...cv };
      const r = await send(`${server}/proxy/seat/${seat}${path}`, req.method, viaServer, body, res, (up) => (serverDeclined(up) ? "retry" : "ok"));
      if (r === "done") return;
      if (r?.error) {
        skipUntil = now() + skipMs;
        log(`relay: server unreachable (${r.error.code || r.error.message}); direct for ${skipMs / 1000} s`);
      } else {
        log(`relay: server broken (gateway error) on ${req.method} ${path.split("?")[0]}; this request goes direct`);
      }
    }
    return goDirect(req, res, path, headers, body);
  }

  const srv = http.createServer((req, res) => {
    // Answered here, never forwarded: the shell function's "is the relay up?".
    if (req.url === "/_relay") {
      res.writeHead(200, { "content-type": "text/plain" });
      return res.end(now() < skipUntil ? "direct" : "pool");
    }
    // The same, after asking the server now: what claude-relay.sh decides a
    // new session's login by ("pool": start it on the placeholder).
    if (req.url === "/_relay?check=1") {
      serverUp().then((up) => {
        res.writeHead(200, { "content-type": "text/plain" });
        res.end(up ? "pool" : "direct");
      });
      return;
    }
    // Labels and counts only: never a token.
    if (req.url === "/_relay/status") {
      res.writeHead(200, { "content-type": "application/json" });
      return res.end(JSON.stringify({
        server: now() < skipUntil ? "skipped" : "up",
        pool_tokens: pool.accounts.length,
        usable: poolCandidates().map((a) => a.label),
        synced_at: pool.syncedAt,
        labels: pool.accounts.map((a) => a.label),
      }));
    }
    handle(req, res).catch((e) => {
      log(`relay: ${e.message}`);
      if (!res.headersSent) res.writeHead(502);
      res.end();
    });
  });
  srv.setPoolTokens = setPoolTokens;
  return srv;
}
