// The id-namespace guards in cv-mcp.mjs (2026-11-27), driven over MCP stdio
// against a stub server that records every forum write.
//
// Task rows and forum posts number separately, and forum-era FACTs of every
// project share one channel, so a wrong number used to be written to silently:
// p0 (stadia-fw) wrote to promotion-grind/3088 with a task id, and stadia-g1's
// cv_fact_relate landed four relations on ipsum-fleet's FACT #19627.
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import { spawn } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const MCP = path.join(HERE, "..", "cv-mcp.mjs");

const POSTS = {
  // ipsum-fleet's forum-era FACT, in the channel every project's FACTs share.
  19627: { id: 19627, channel: "ledger-proto2", title: "FACT: allocation-manage-modal.tsx now opens on an 'overview' step", author: "ipsum-w5-t19626", parent_id: null },
  // An ordinary stadia post with no task row behind its number.
  51000: { id: 51000, channel: "stadia-general", title: "stadia coordination", author: "stadia-orch", parent_id: null },
  // The forum post that shares task row #3088's number (another fleet's).
  3088: { id: 3088, channel: "promotion-grind", title: "unit 0x1a2b grind", author: "lorem-w4", parent_id: null },
};
const TASKS = { 3088: { id: 3088, fleet: "stadia-fw", lane: "stadia-tasks", state: "READY", title: "calib pass 2" } };

let server, base;
let writes = [];

before(async () => {
  server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      const send = (code, obj) => {
        res.writeHead(code, { "content-type": "application/json" });
        res.end(JSON.stringify(obj));
      };
      const u = new URL(req.url, "http://x");
      let m;
      if (req.method !== "GET" && u.pathname.startsWith("/api/forum")) {
        writes.push(`${req.method} ${u.pathname}`);
        return send(200, { ok: true, post: { id: 99999, channel: "x", title: "w" } });
      }
      if ((m = u.pathname.match(/^\/api\/tasks\/(\d+)$/))) {
        const t = TASKS[m[1]];
        return t ? send(200, { ok: true, task: t, events: [] }) : send(404, { ok: false, error: `no task ${m[1]}` });
      }
      if ((m = u.pathname.match(/^\/api\/forum\/posts\/(\d+)$/))) {
        const p = POSTS[m[1]];
        return p ? send(200, { post: p }) : send(404, { error: "no such post" });
      }
      send(200, {});
    });
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  base = `http://127.0.0.1:${server.address().port}`;
});

after(() => server.close());

// One MCP process per call: start it, initialize, call `tool`, return the text.
function call(tool, args) {
  return new Promise((resolve, reject) => {
    const p = spawn(process.execPath, [MCP], {
      stdio: ["pipe", "pipe", "ignore"],
      env: { ...process.env, CLAUDIVERSE_URL: base, CLAUDIVERSE_TOKEN: "t", CLAUDIVERSE_SELF: "tester" },
    });
    let buf = "";
    const send = (m) => p.stdin.write(JSON.stringify(m) + "\n");
    const timer = setTimeout(() => (p.kill(), reject(new Error("timeout"))), 15000);
    p.stdout.on("data", (d) => {
      buf += d;
      for (let i; (i = buf.indexOf("\n")) >= 0; ) {
        const line = buf.slice(0, i);
        buf = buf.slice(i + 1);
        let m;
        try {
          m = JSON.parse(line);
        } catch {
          continue;
        }
        if (m.id === 1) {
          send({ jsonrpc: "2.0", method: "notifications/initialized" });
          send({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: tool, arguments: args } });
        }
        if (m.id === 2) {
          clearTimeout(timer);
          p.kill();
          resolve(m.error ? `ERROR ${JSON.stringify(m.error)}` : m.result.content.map((c) => c.text).join("\n"));
        }
      }
    });
    send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "0" } } });
  });
}

const fresh = () => (writes = []);

test("a forum write given a number that is also a task row is refused, and nothing is written", async () => {
  fresh();
  const out = await call("cv_forum_assign", { id: 3088, owner: "x" });
  assert.match(out, /REFUSED/);
  assert.match(out, /TASK ROW \(fleet stadia-fw, lane stadia-tasks/);
  assert.deepEqual(writes, []);

  for (const [tool, args] of [
    ["cv_forum_set_status", { id: 3088, status: "done" }],
    ["cv_forum_archive", { id: 3088 }],
    ["cv_forum_edit", { id: 3088, body: "x" }],
    ["cv_forum_post", { channel: "stadia-general", body: "reply", parent_id: 3088 }],
  ]) {
    assert.match(await call(tool, args), /REFUSED/, tool);
  }
  assert.deepEqual(writes, [], "none of them wrote");
});

test("the same write goes through when the caller confirms the forum post, or the number is no task row", async () => {
  fresh();
  await call("cv_forum_assign", { id: 3088, owner: "x", forum_post_confirmed: true });
  await call("cv_forum_assign", { id: 51000, owner: "x" });
  assert.deepEqual(writes, ["POST /api/forum/posts/3088/assign", "POST /api/forum/posts/51000/assign"]);
});

test("cv_fact_relate refuses a FACT whose title is not the one the caller names, and writes nothing", async () => {
  fresh();
  const out = await call("cv_fact_relate", { fact_id: 19627, relation: "NARROWS", because: "x", expect_title: "stadia LED map" });
  assert.match(out, /REFUSED/);
  assert.match(out, /allocation-manage-modal/);
  assert.match(out, /ipsum-w5-t19626/);
  assert.deepEqual(writes, []);

  // Control: naming the right title, the correction is written.
  const ok = await call("cv_fact_relate", { fact_id: 19627, relation: "NARROWS", because: "x", expect_title: "allocation-manage-modal" });
  assert.doesNotMatch(ok, /REFUSED/);
  assert.ok(writes.some((w) => w === "POST /api/forum/posts"), `the relation was posted: ${JSON.stringify(writes)}`);
});
