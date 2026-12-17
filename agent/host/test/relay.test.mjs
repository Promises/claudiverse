// node --test
import { test, after } from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import fs from "node:fs";
import { createRelay } from "../lib/relay.mjs";
import { createPoolSync } from "../lib/poolsync.mjs";

// A fake claudiverse server (whoami + proxy) and a fake api.anthropic.com.
function fake(handler) {
  const seen = [];
  const s = http.createServer(async (req, res) => {
    const chunks = []; for await (const c of req) chunks.push(c);
    seen.push({ url: req.url, headers: req.headers, body: Buffer.concat(chunks).toString() });
    handler(req, res);
  });
  return new Promise((r) => s.listen(0, "127.0.0.1", () => r({ s, seen, url: `http://127.0.0.1:${s.address().port}` })));
}
const listen = (srv) => new Promise((r) => srv.listen(0, "127.0.0.1", () => r(`http://127.0.0.1:${srv.address().port}`)));
const servers = [];
after(() => servers.forEach((s) => s.close()));

async function call(url, extra = {}, { path = "/v1/messages?beta=true", model = "claude-test-1" } = {}) {
  const r = await fetch(`${url}${path}`, {
    method: "POST",
    headers: { authorization: "Bearer OWN-LOGIN", "x-claude-code-session-id": "sess-1", "content-type": "application/json", ...extra },
    body: JSON.stringify({ model, messages: [] }),
  });
  return { status: r.status, text: await r.text(), headers: r.headers };
}

async function setup(serverBehaviour, opts = {}) {
  let whoami = 0;
  const server = await fake((req, res) => {
    if (req.url === "/api/health") { res.writeHead(200); return res.end("ok"); }
    if (req.url.startsWith("/api/seats/whoami")) {
      whoami += 1;
      if (opts.registeredAfter && whoami <= opts.registeredAfter) { res.writeHead(404); return res.end("{}"); }
      res.writeHead(200, { "content-type": "application/json" }); return res.end('{"title":"proj-ab12"}');
    }
    serverBehaviour(req, res);
  });
  const direct = await fake(opts.direct || ((req, res) => { res.writeHead(200, { "content-type": "text/event-stream" }); res.end("data: direct\n\n"); }));
  servers.push(server.s, direct.s);
  const logs = [];
  const relay = createRelay({ server: opts.serverUrl || server.url, token: "SEAT-TOKEN", machine: "m5", direct: direct.url, skipMs: 1000, connectMs: 500, fallbackToken: () => opts.fallback ?? null, log: (m) => logs.push(m) });
  servers.push(relay);
  return { server, direct, logs, url: await listen(relay) };
}

test("normal path: through the server's proxy with the pool headers, own login kept, stream passed through", async () => {
  const t = await setup((req, res) => { res.writeHead(200, { "content-type": "text/event-stream" }); res.write("data: one\n\n"); res.end("data: two\n\n"); });
  const r = await call(t.url);
  assert.equal(r.status, 200);
  assert.equal(r.text, "data: one\n\ndata: two\n\n");
  const p = t.server.seen.find((x) => x.url.startsWith("/proxy/"));
  assert.equal(p.url, "/proxy/seat/proj-ab12/v1/messages?beta=true");
  assert.equal(p.headers["x-claudiverse-token"], "SEAT-TOKEN");
  assert.equal(p.headers["x-claudiverse-pool"], "1");
  assert.equal(p.headers["x-claudiverse-observe"], "off");
  assert.equal(p.headers.authorization, "Bearer OWN-LOGIN");
  assert.equal(t.direct.seen.length, 0);
});

test("server unreachable: direct with the own login, then the server is skipped for a while", async () => {
  const dead = http.createServer(); const deadUrl = await listen(dead); dead.close();
  const t = await setup(() => {}, { serverUrl: deadUrl });
  const r1 = await call(t.url);
  assert.equal(r1.text, "data: direct\n\n");
  assert.equal(t.direct.seen[0].headers.authorization, "Bearer OWN-LOGIN");
  assert.equal(t.direct.seen[0].headers["x-claudiverse-token"], undefined, "no claudiverse header goes to Anthropic");
  await call(t.url);
  assert.equal(t.direct.seen.length, 2);
  assert.equal(t.logs.filter((m) => m.includes("unreachable")).length, 1, "the second request skipped the server");
});

test("a server REFUSAL reaches the session as it is, never direct: the pool's own 429 and the proxy's 403", async () => {
  for (const status of [429, 403]) {
    const t = await setup((req, res) => { res.writeHead(status, { "content-type": "application/json" }); res.end('{"error":"cv-proxy refusal"}'); });
    servers.at(-1).setPoolTokens(POOL); // the relay holds usable tokens, so going direct WOULD succeed
    const r = await call(t.url, { authorization: "Bearer cv-pool" });
    assert.equal(r.status, status, `status ${status} must reach the session`);
    assert.match(r.text, /cv-proxy refusal/);
    assert.equal(t.direct.seen.length, 0, `status ${status}: nothing may go direct (not even with a synced pool token)`);
  }
});

test("a BROKEN server (gateway 502/503/504 without Anthropic headers) does go direct", async () => {
  for (const status of [502, 503, 504]) {
    const t = await setup((req, res) => { res.writeHead(status); res.end("bad gateway"); });
    const r = await call(t.url);
    assert.equal(r.status, 200, `status ${status} should fall back`);
    assert.equal(r.text, "data: direct\n\n");
  }
});

test("Anthropic's own 429 through the proxy reaches the session, not retried direct", async () => {
  const t = await setup((req, res) => { res.writeHead(429, { "anthropic-ratelimit-unified-status": "rejected" }); res.end("limited"); });
  const r = await call(t.url);
  assert.equal(r.status, 429);
  assert.equal(t.direct.seen.length, 0);
});

test("claudiverse headers a session sends itself never reach Anthropic on the direct path", async () => {
  const dead = http.createServer(); const deadUrl = await listen(dead); dead.close();
  const t = await setup(() => {}, { serverUrl: deadUrl });
  await call(t.url, { "x-claudiverse-token": "CLIENT-TOKEN", "x-claudiverse-pool": "1" });
  const h = t.direct.seen[0].headers;
  assert.equal(h["x-claudiverse-token"], undefined);
  assert.equal(h["x-claudiverse-pool"], undefined);
});

test("/_relay answers locally and is never forwarded", async () => {
  const t = await setup(() => { throw new Error("must not reach the server"); });
  const r = await fetch(`${t.url}/_relay`);
  assert.equal(r.status, 200);
  assert.equal(await r.text(), "pool");
  assert.equal(t.server.seen.length, 0);
});

test("a seat not registered yet gets the fallback label once, then its own title (no cached miss)", async () => {
  const t = await setup((req, res) => { res.writeHead(200); res.end("ok"); }, { registeredAfter: 1 });
  await call(t.url);
  await call(t.url);
  const urls = t.server.seen.filter((x) => x.url.startsWith("/proxy/")).map((x) => x.url.split("/")[3]);
  assert.deepEqual(urls, ["plain-m5", "proj-ab12"]);
});

// A port nothing listens on: the server is away.
async function deadUrl() {
  const s = http.createServer(); const u = await listen(s); await new Promise((r) => s.close(r)); return u;
}

test("/_relay?check=1 asks the server now: pool when it answers, direct when it is away", async () => {
  const up = await setup(() => {});
  assert.equal(await (await fetch(`${up.url}/_relay?check=1`)).text(), "pool");
  const down = await setup(() => {}, { serverUrl: await deadUrl() });
  assert.equal(await (await fetch(`${down.url}/_relay?check=1`)).text(), "direct");
});

test("a pool-only session (placeholder login) goes direct with the fallback token when the server is away", async () => {
  const t = await setup(() => {}, { serverUrl: await deadUrl(), fallback: "LONG-LIVED" });
  const r = await call(t.url, { authorization: "Bearer cv-pool" });
  assert.equal(r.status, 200);
  assert.equal(t.direct.seen[0].headers.authorization, "Bearer LONG-LIVED");
});

test("a pool-only session with no fallback token is refused with a clear error, never sent to Anthropic as cv-pool", async () => {
  const t = await setup(() => {}, { serverUrl: await deadUrl() });
  const r = await call(t.url, { authorization: "Bearer cv-pool" });
  assert.equal(r.status, 503);
  assert.match(r.text, /no pool token or fallback login/);
  assert.equal(t.direct.seen.length, 0);
});

test("a session on its own login keeps it when going direct (no fallback swap)", async () => {
  const t = await setup(() => {}, { serverUrl: await deadUrl(), fallback: "LONG-LIVED" });
  await call(t.url);
  assert.equal(t.direct.seen[0].headers.authorization, "Bearer OWN-LOGIN");
});

// --- the pool's own tokens, when the server cannot serve ---------------------------

const inMin = (m) => new Date(Date.now() + m * 60_000).toISOString();
const acct = (label, extra = {}) => ({ id: label.length, label, access_token: `TOK-${label}`, expires_at: inMin(120), status: "available", cooldown_until: null, ...extra });
const POOL = { accounts: [acct("Personal"), acct("Work")], order: ["Personal", "Work"], at: new Date().toISOString() };
const bearers = (t) => t.direct.seen.map((x) => x.headers.authorization);
// Anthropic refusing a token: a 429 with its rate-limit headers.
const refusing = (...tokens) => (req, res) => {
  if (tokens.includes(req.headers.authorization)) {
    res.writeHead(429, { "content-type": "application/json", "anthropic-ratelimit-unified-status": "rejected" });
    return res.end('{"type":"error"}');
  }
  res.writeHead(200, { "content-type": "text/event-stream" }); res.end("data: direct\n\n");
};

async function pooledDown(opts = {}, pool = POOL) {
  const t = await setup(() => {}, { serverUrl: await deadUrl(), ...opts });
  const relay = servers.at(-1);
  relay.setPoolTokens(pool);
  return t;
}

test("server down: a pool-only session goes direct on the first synced token, in the server's order", async () => {
  const t = await pooledDown({ fallback: "LONG-LIVED" });
  const r = await call(t.url, { authorization: "Bearer cv-pool" });
  assert.equal(r.status, 200);
  assert.deepEqual(bearers(t), ["Bearer TOK-Personal"]);
  assert.ok(t.logs.some((m) => m.includes("on Personal")), "the label used is logged");
  assert.ok(!t.logs.some((m) => m.includes("TOK-")), "never a token in the log");
});

test("server down: a session on its own login that asks for the pool (x-claudiverse-pool: 1) runs on the synced tokens too", async () => {
  const t = await pooledDown();
  await call(t.url, { "x-claudiverse-pool": "1" });
  assert.deepEqual(bearers(t), ["Bearer TOK-Personal"]);
});

test("Anthropic's 429 on token 1: the same request goes out on token 2, and token 1 is skipped after", async () => {
  const t = await pooledDown({ direct: refusing("Bearer TOK-Personal") });
  const r = await call(t.url, { authorization: "Bearer cv-pool" });
  assert.equal(r.status, 200);
  assert.equal(r.text, "data: direct\n\n");
  assert.deepEqual(bearers(t), ["Bearer TOK-Personal", "Bearer TOK-Work"]);
  await call(t.url, { authorization: "Bearer cv-pool" });
  assert.deepEqual(bearers(t).slice(2), ["Bearer TOK-Work"], "a token Anthropic cooled is not tried again at once");
});

test("a 401 on a token passes to the next, and that token is dead until a sync brings another", async () => {
  const t = await pooledDown({ direct: (req, res) => {
    if (req.headers.authorization === "Bearer TOK-Personal") { res.writeHead(401); return res.end("{}"); }
    res.writeHead(200); res.end("ok");
  } });
  await call(t.url, { authorization: "Bearer cv-pool" });
  await call(t.url, { authorization: "Bearer cv-pool" });
  assert.deepEqual(bearers(t), ["Bearer TOK-Personal", "Bearer TOK-Work", "Bearer TOK-Work"]);
});

test("expired, nearly expired and cooling tokens are skipped; one whose cooldown has passed is used", async () => {
  const pool = {
    accounts: [
      acct("Expired", { expires_at: inMin(-5) }),
      acct("Dying", { expires_at: inMin(0.5) }),
      acct("Hot", { status: "cooling_down", cooldown_until: inMin(60) }),
      acct("Rested", { status: "cooling_down", cooldown_until: inMin(-1) }),
    ],
    order: ["Expired", "Dying"],
  };
  const t = await pooledDown({}, pool);
  await call(t.url, { authorization: "Bearer cv-pool" });
  assert.deepEqual(bearers(t), ["Bearer TOK-Rested"]);
});

test("every synced token refused: the fallback login, then the session's own login", async () => {
  const t = await pooledDown({ fallback: "LONG-LIVED", direct: refusing("Bearer TOK-Personal", "Bearer TOK-Work", "Bearer LONG-LIVED") });
  const r = await call(t.url, { "x-claudiverse-pool": "1" });
  assert.equal(r.status, 200);
  assert.deepEqual(bearers(t), ["Bearer TOK-Personal", "Bearer TOK-Work", "Bearer LONG-LIVED", "Bearer OWN-LOGIN"]);
});

test("a pool-only session with every synced token refused gets the fallback login", async () => {
  const t = await pooledDown({ fallback: "LONG-LIVED", direct: refusing("Bearer TOK-Personal", "Bearer TOK-Work") });
  const r = await call(t.url, { authorization: "Bearer cv-pool" });
  assert.equal(r.status, 200);
  assert.deepEqual(bearers(t), ["Bearer TOK-Personal", "Bearer TOK-Work", "Bearer LONG-LIVED"]);
});

test("a plain session on its own login, no pool header: own login direct, never a pool token", async () => {
  const t = await pooledDown();
  await call(t.url);
  assert.deepEqual(bearers(t), ["Bearer OWN-LOGIN"]);
});

test("server down: a GLM / DeepSeek / fb- / non-Claude model is refused with 503 and never sent direct", async () => {
  const t = await pooledDown({ fallback: "LONG-LIVED" });
  for (const model of ["glm-5.3", "deepseek-v4", "fb-sonnet", "gpt-x"]) {
    const r = await call(t.url, { authorization: "Bearer cv-pool" }, { model });
    assert.equal(r.status, 503, model);
    assert.match(r.text, new RegExp(`the claudiverse server is unavailable and ${model} is only served through it`));
  }
  assert.equal(t.direct.seen.length, 0);
});

test("server up: a GLM model goes through the server as before", async () => {
  const t = await setup((req, res) => { res.writeHead(200); res.end("glm"); });
  const r = await call(t.url, {}, { model: "glm-5.3" });
  assert.equal(r.text, "glm");
  assert.equal(t.direct.seen.length, 0);
});

test("/seat/<title>/... forwards to /proxy/seat/<title>/... with no whoami lookup", async () => {
  const t = await setup((req, res) => { res.writeHead(200); res.end("ok"); });
  const r = await call(t.url, {}, { path: "/seat/lorem-w3/v1/messages?beta=true" });
  assert.equal(r.text, "ok");
  assert.deepEqual(t.server.seen.map((x) => x.url), ["/proxy/seat/lorem-w3/v1/messages?beta=true"]);
});

test("a bad seat title or a path aimed at another host is refused, never forwarded", async () => {
  const t = await setup((req, res) => { res.writeHead(200); res.end("forwarded"); });
  // Raw requests: fetch would normalise "/seat/../" away before it is sent.
  const raw = (p) => new Promise((resolve) => {
    const req = http.request(`${t.url}/`, { method: "POST", path: p }, (res) => { res.resume(); resolve(res.statusCode); });
    req.end('{"model":"claude-test-1"}');
  });
  for (const p of ["/seat/../v1/messages", "/seat/../../api/x", "/seat/a%20b/v1/messages", `/seat/${"x".repeat(65)}/v1/messages`, "//evil.example/v1/messages",
    // A valid title, then a climb out of /proxy/seat/<title>/ toward the server's own API.
    "/seat/t1/../../api/x", "/seat/t1/%2e%2e/%2e%2e/api/x", "/v1/../../api/x"]) {
    assert.equal(await raw(p), 400, p);
  }
  assert.equal(t.server.seen.length, 0);
  assert.equal(t.direct.seen.length, 0);
});

test("the session's own claudiverse headers reach the server as sent; defaults only fill what it left out", async () => {
  const t = await setup((req, res) => { res.writeHead(200); res.end("ok"); });
  await call(t.url, { "x-claudiverse-token": "SEAT-OWN", "x-claudiverse-pool": "1", "x-claudiverse-glm-provider": "zai", "x-claudiverse-fleet": "lorem-fleet", "x-claudiverse-provides": "mcp" },
    { path: "/seat/lorem-w3/v1/messages" });
  const h = t.server.seen[0].headers;
  assert.equal(h["x-claudiverse-token"], "SEAT-OWN");
  assert.equal(h["x-claudiverse-glm-provider"], "zai");
  assert.equal(h["x-claudiverse-fleet"], "lorem-fleet");
  assert.equal(h["x-claudiverse-provides"], "mcp");
  assert.equal(h["x-claudiverse-observe"], "off", "a default the session did not send");
});

test("no x-claudiverse-* header reaches the direct upstream, on any credential", async () => {
  const t = await pooledDown({ fallback: "LONG-LIVED", direct: refusing("Bearer TOK-Personal") });
  await call(t.url, { "x-claudiverse-token": "SEAT-OWN", "x-claudiverse-pool": "1", "x-claudiverse-glm-provider": "zai", "x-claudiverse-fleet": "lorem-fleet" });
  assert.equal(t.direct.seen.length, 2);
  for (const s of t.direct.seen) assert.deepEqual(Object.keys(s.headers).filter((k) => k.startsWith("x-claudiverse-")), []);
});

test("/_relay/status says what is synced, by label, and never a token", async () => {
  const t = await pooledDown();
  await call(t.url, { authorization: "Bearer cv-pool" });
  const r = await fetch(`${t.url}/_relay/status`);
  const text = await r.text();
  const s = JSON.parse(text);
  assert.equal(s.server, "skipped");
  assert.equal(s.pool_tokens, 2);
  assert.deepEqual(s.labels, ["Personal", "Work"]);
  assert.ok(s.synced_at);
  assert.ok(!text.includes("TOK-"), "a token in /_relay/status");
});

test("the pool sync only asks the channel: no HTTP call, so no refresh, and nothing logged but labels", async () => {
  const realFetch = globalThis.fetch;
  const fetched = [];
  globalThis.fetch = (...a) => { fetched.push(String(a[0])); return realFetch(...a); };
  try {
    const t = await pooledDown();
    const relay = servers.at(-1);
    const pulls = [];
    const logs = [];
    const sync = createPoolSync({ pull: async () => { pulls.push(1); return { ...POOL, accounts: [acct("Personal", { access_token: "TOK-NEW" })], order: ["Personal"] }; },
      relay, everyMs: 60_000, log: (m) => logs.push(m) });
    await sync.syncOnce();
    assert.equal(pulls.length, 1);
    assert.deepEqual(fetched, [], "the sync made an HTTP call");
    assert.ok(logs.some((m) => m.includes("Personal")) && !logs.some((m) => m.includes("TOK-")));
    await call(t.url, { authorization: "Bearer cv-pool" });
    assert.deepEqual(bearers(t), ["Bearer TOK-NEW"], "the relay uses what the sync handed it");
  } finally {
    globalThis.fetch = realFetch;
  }
});

test("a failed pull keeps the last copy", async () => {
  const t = await pooledDown();
  const relay = servers.at(-1);
  const sync = createPoolSync({ pull: async () => { throw new Error("not connected"); }, relay, everyMs: 60_000 });
  await sync.syncOnce();
  await call(t.url, { authorization: "Bearer cv-pool" });
  assert.deepEqual(bearers(t), ["Bearer TOK-Personal"]);
});

test("a REFUSED pull (the server's allowlist) drops the copy: nothing goes direct on a pool token after", async () => {
  const t = await pooledDown();
  const relay = servers.at(-1);
  const sync = createPoolSync({ pull: async () => { throw new Error("refused: pool tokens are not enabled for this host"); }, relay, everyMs: 60_000 });
  await sync.syncOnce();
  await call(t.url, { authorization: "Bearer cv-pool" });
  assert.ok(!bearers(t).some((b) => b.startsWith("Bearer TOK-")), `a dropped copy was used: ${bearers(t)}`);
});

test("no source of the agent names Anthropic's token endpoint or a refresh grant", () => {
  const files = ["../lib/relay.mjs", "../lib/poolsync.mjs", "../cv-host-agent.mjs"].map((f) => new URL(f, import.meta.url));
  for (const f of files) {
    const src = fs.readFileSync(f, "utf8");
    assert.doesNotMatch(src, /oauth\/token|grant_type|refresh_token/, f.pathname);
  }
});
