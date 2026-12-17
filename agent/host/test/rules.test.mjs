// node --test
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { timed, realRoots, listDirs, checkSpawn, checkResume, checkStopTitle, resolveInRoots, findTranscript, addRoot, removeRoot, defaultTitle, Refusal, MAX_DIRS,
         machineChoices, checkProfile, mcpConfigFor, isTrusted, trustKey, withTrust, setupDone, withSetupDone, spawnRuntime,
         spawnChoices, spawnFlags, piRuntime, piFlags, piEnv, listSystemPrompts, MAX_SYSTEM_PROMPT_BYTES } from "../lib/rules.mjs";

async function tree() {
  const base = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "cvha-")));
  const root = path.join(base, "projects");
  for (const d of ["root/app", "root/lib", "root/.hidden", "outside"]) fs.mkdirSync(path.join(base, d.replace(/^root/, "projects")), { recursive: true });
  fs.writeFileSync(path.join(root, "file.txt"), "x");
  fs.symlinkSync(path.join(base, "outside"), path.join(root, "escape"));
  return { base, root, roots: await realRoots([root, path.join(base, "missing")]) };
}

const refused = (fn, code) => assert.rejects(async () => fn(), (e) => e instanceof Refusal && e.code === code);

test("a missing root is dropped, not trusted as a prefix", async () => {
  const t = await tree();
  assert.deepEqual(t.roots, [t.root]);
});

test("ls of '' lists the roots; ls of a root lists visible subfolders only", async () => {
  const t = await tree();
  assert.deepEqual((await listDirs("", t.roots)).dirs, [t.root]);
  const r = (await listDirs(t.root, t.roots));
  assert.deepEqual(r.dirs, ["app", "lib"], "no files, no dot-folders, no symlink escape");
  assert.equal(r.parent, "", "a root's parent is the root list");
  assert.equal((await listDirs(path.join(t.root, "app"), t.roots)).parent, t.root);
});

test("outside the roots is refused, including via .. and via a symlink", async () => {
  const t = await tree();
  await refused(() => listDirs(path.join(t.base, "outside"), t.roots), "outside_roots");
  await refused(() => listDirs(path.join(t.root, "..", "outside"), t.roots), "outside_roots");
  await refused(() => listDirs(path.join(t.root, "escape"), t.roots), "outside_roots");
  await refused(() => listDirs("/etc", t.roots), "outside_roots");
  await refused(() => listDirs(path.join(t.root, "nope"), t.roots), "not_found");
});

test("a sibling folder sharing the root's prefix is outside", async () => {
  const t = await tree();
  fs.mkdirSync(t.root + "-evil");
  await refused(() => listDirs(t.root + "-evil", t.roots), "outside_roots");
});

test("a long folder is truncated at the cap", async () => {
  const t = await tree();
  const big = path.join(t.root, "big");
  for (let i = 0; i < MAX_DIRS + 3; i++) fs.mkdirSync(path.join(big, `d${String(i).padStart(4, "0")}`), { recursive: true });
  const r = (await listDirs(big, t.roots));
  assert.equal(r.dirs.length, MAX_DIRS);
  assert.equal(r.truncated, true);
});

test("spawn: only the four normal modes; never bypassPermissions or dontAsk", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  assert.equal((await checkSpawn({ path: app }, t.roots)).mode, "auto");
  for (const mode of ["default", "acceptEdits", "plan", "auto"]) assert.equal((await checkSpawn({ path: app, mode }, t.roots)).mode, mode);
  for (const mode of ["bypassPermissions", "dontAsk", "AUTO", ""]) await refused(() => checkSpawn({ path: app, mode }, t.roots), "bad_request");
});

test("spawn: path must be inside the roots; title defaults to the folder and is checked", async () => {
  const t = await tree();
  await refused(() => checkSpawn({ path: path.join(t.base, "outside") }, t.roots), "outside_roots");
  assert.equal((await checkSpawn({ path: path.join(t.root, "app") }, t.roots)).title, "app");
  await refused(() => checkSpawn({ path: path.join(t.root, "app"), title: "x:y" }, t.roots), "bad_request");
  await refused(() => checkSpawn({ path: path.join(t.root, "app"), prompt: "x".repeat(20001) }, t.roots), "bad_request");
});

test("spawn: a model and pooling may be asked for; anything else is refused", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  const plain = await checkSpawn({ path: app }, t.roots);
  assert.equal(plain.model, null);
  assert.equal(plain.pooled, null, "not asked: the machine's default");
  const s = await checkSpawn({ path: app, model: "claude-haiku-4-5", pooled: false }, t.roots);
  assert.equal(s.model, "claude-haiku-4-5");
  assert.equal(s.pooled, false);
  assert.equal((await checkSpawn({ path: app, model: "" }, t.roots)).model, null);
  for (const model of ["haiku; rm -rf /", "x".repeat(101), 7]) await refused(() => checkSpawn({ path: app, model }, t.roots), "bad_request");
  for (const pooled of ["yes", 1]) await refused(() => checkSpawn({ path: app, pooled }, t.roots), "bad_request");
});

test("spawn flags: the model asked for; pooling as asked, but a pool-only runtime always uses the pool", () => {
  const login = { poolOnly: false, pooled: false };
  const pool = { poolOnly: true, pooled: true };
  assert.deepEqual(spawnFlags(login, { model: "claude-haiku-4-5", pooled: true }), ["--model", "claude-haiku-4-5", "--pooled"]);
  assert.deepEqual(spawnFlags(login, { model: null, pooled: null }), [], "not asked: the runtime's default, here its own login");
  assert.deepEqual(spawnFlags({ poolOnly: false, pooled: true }, { pooled: null }), ["--pooled"], "spawn_pooled is the default");
  assert.deepEqual(spawnFlags({ poolOnly: false, pooled: true }, { pooled: false }), [], "asked not to: its own login");
  assert.deepEqual(spawnFlags(pool, { pooled: false }), ["--pool-only"], "no login of its own: the pool, whatever was asked");
  assert.deepEqual(spawnFlags(null, { model: "opus", pooled: true }), ["--model", "opus", "--pooled"], "no spawn_runtime: plain cv-spawn");
});

test("spawn choices: what an app may ask this machine's plain spawn for", () => {
  assert.deepEqual(spawnChoices({ name: "stock+mod", poolOnly: true, pooled: true }, "2.1.296"),
    { options: ["model", "pooled"], pool_only: true, pooled: true, runtime: "stock+mod", version: "2.1.296", runtimes: ["claude"] });
  assert.deepEqual(spawnChoices({ name: "x", poolOnly: false, pooled: false }), { options: ["model", "pooled"], pool_only: false, pooled: false, runtime: "x", version: null, runtimes: ["claude"] });
  assert.deepEqual(spawnChoices(null), { options: ["model", "pooled"], pool_only: false, pooled: false, runtime: null, version: null, runtimes: ["claude"] });
  const pi = spawnChoices(null, null, true);
  assert.deepEqual(pi.options, ["model", "pooled", "runtime", "write"]);
  assert.deepEqual(pi.runtimes, ["claude", "pi"]);
});

test("spawn: runtime pi only where offered; its writes inside the roots, default its folder; nothing Claude-only", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  const lib = path.join(t.root, "lib");
  assert.equal((await checkSpawn({ path: app }, t.roots, undefined, true)).runtime, null, "not asked: a Claude seat");
  assert.equal((await checkSpawn({ path: app }, t.roots, undefined, true)).writes, null);
  await refused(() => checkSpawn({ path: app, runtime: "pi" }, t.roots), "not_allowed");
  const s = await checkSpawn({ path: app, runtime: "pi" }, t.roots, undefined, true);
  assert.equal(s.runtime, "pi");
  assert.deepEqual(s.writes, [app], "default: the seat's own folder");
  assert.deepEqual((await checkSpawn({ path: app, runtime: "pi", write: [lib, app] }, t.roots, undefined, true)).writes, [lib, app]);
  await refused(() => checkSpawn({ path: app, runtime: "pi", write: [path.join(t.base, "outside")] }, t.roots, undefined, true), "outside_roots");
  for (const write of [[], "x", [7], Array(9).fill(app)]) await refused(() => checkSpawn({ path: app, runtime: "pi", write }, t.roots, undefined, true), "bad_request");
  await refused(() => checkSpawn({ path: app, write: [app] }, t.roots, undefined, true), "bad_request");
  await refused(() => checkSpawn({ path: app, runtime: "pi", mode: "plan" }, t.roots, undefined, true), "bad_request");
  await refused(() => checkSpawn({ path: app, runtime: "pi", model: "opus" }, t.roots, undefined, true), "bad_request");
  await refused(() => checkSpawn({ path: app, runtime: "pi", pooled: true }, t.roots, undefined, true), "bad_request");
  await refused(() => checkSpawn({ path: app, runtime: "gpt" }, t.roots, undefined, true), "bad_request");
});

test("pi runtime: from the config's pi section, or none; a malformed one is an error", () => {
  assert.equal(piRuntime({}), null);
  const pi = piRuntime({ pi: { bin: "/x/pi", model: "remote-ollama/org/Qwen3.8-27B:q8_0", router_url: "http://ollama.test:11434", router_model: "qwen3:1.7b" } });
  assert.deepEqual(pi, { bin: "/x/pi", model: "remote-ollama/org/Qwen3.8-27B:q8_0", routerUrl: "http://ollama.test:11434", routerModel: "qwen3:1.7b", fleet: "panic",
                        maxSeats: 1, models: [{ id: "remote-ollama/org/Qwen3.8-27B:q8_0", label: "remote-ollama/org/Qwen3.8-27B:q8_0" }],
                        mcp: [], writes: [], systemPromptsDir: path.join(os.homedir(), ".config/claudiverse/pi/system-prompts") });
  for (const bad of [{ bin: "pi", model: "m" }, { bin: "/x/pi" }, { bin: "/x/pi", model: "m; rm -rf /" },
                     { bin: "/x/pi", model: "m", router_url: "ftp://x" }, { bin: "/x/pi", model: "m", fleet: "a b" }])
    assert.throws(() => piRuntime({ pi: bad }));
  assert.deepEqual(piFlags(pi, { writes: ["/a", "/b"] }),
    ["--runtime", "pi", "--origin", "spawn", "--fleet", "panic", "--model", "remote-ollama/org/Qwen3.8-27B:q8_0", "--write", "/a:/b"]);
  assert.deepEqual(piEnv(pi), { CLAUDIVERSE_PI_ROUTER_URL: "http://ollama.test:11434", CLAUDIVERSE_PI_ROUTER_MODEL: "qwen3:1.7b", CV_SPAWN_PI_MAX: "1" });
  assert.deepEqual(piEnv(piRuntime({ pi: { bin: "/x/pi", model: "m" } })), { CV_SPAWN_PI_MAX: "1" });
});

test("default titles are made safe for tmux", async () => {
  assert.equal(defaultTitle("/a/My Project (v2)"), "My-Project-v2");
  assert.equal(defaultTitle("/a/:::"), "seat");
});

const SID = "6d9b917b-1779-49d0-b95b-ad36f8a84f8b";

test("resume: needs a session uuid, then follows the spawn rules and drops any prompt", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  const r = (await checkResume({ path: app, session_id: SID.toUpperCase(), prompt: "hi" }, t.roots));
  assert.deepEqual(r, { dir: app, title: "app", mode: "auto", sessionId: SID });
  for (const session_id of [undefined, "", "abc", `${SID}; rm -rf /`, `--${SID}`, 42])
    await refused(() => checkResume({ path: app, session_id }, t.roots), "bad_request");
  await refused(() => checkResume({ path: path.join(t.base, "outside"), session_id: SID }, t.roots), "outside_roots");
  await refused(() => checkResume({ path: app, session_id: SID, mode: "bypassPermissions" }, t.roots), "bad_request");
});

test("stop: the title must be a plain tmux name; its folder must be inside the roots", async () => {
  const t = await tree();
  assert.equal(checkStopTitle({ title: "ipsum-admin" }), "ipsum-admin");
  for (const title of [undefined, "", "a:b", "=x", "a b", "x".repeat(65)]) await refused(() => checkStopTitle({ title }), "bad_request");
  // the agent checks the seat's pane folder with resolveInRoots
  assert.equal((await resolveInRoots(path.join(t.root, "app"), t.roots)), path.join(t.root, "app"));
  await refused(() => resolveInRoots(path.join(t.base, "outside"), t.roots), "outside_roots");
});

test("findTranscript: the folder's own slug, else any project; null when the conversation never existed", async () => {
  const t = await tree();
  const conf = path.join(t.base, "claude");
  const app = path.join(t.root, "app");
  const slug = app.replace(/[^A-Za-z0-9]/g, "-");
  fs.mkdirSync(path.join(conf, "projects", slug), { recursive: true });
  fs.mkdirSync(path.join(conf, "projects", "-shortened-hash"), { recursive: true });

  assert.equal(findTranscript(conf, app, SID), null, "no transcript: nothing to resume");
  fs.writeFileSync(path.join(conf, "projects", "-shortened-hash", `${SID}.jsonl`), "{}\n");
  assert.equal(findTranscript(conf, app, SID), path.join(conf, "projects", "-shortened-hash", `${SID}.jsonl`));
  fs.writeFileSync(path.join(conf, "projects", slug, `${SID}.jsonl`), "{}\n");
  assert.equal(findTranscript(conf, app, SID), path.join(conf, "projects", slug, `${SID}.jsonl`));
  assert.equal(findTranscript(path.join(t.base, "no-such-config"), app, SID), null);
});

test("addRoot: an existing folder, stored by real path, once; anything else is refused", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  const r = (await addRoot({ roots: [], other: 1 }, path.join(t.root, "lib", "..", "app")));
  assert.deepEqual(r.roots, [app]);
  assert.equal(r.changed, true);
  assert.equal(r.config.other, 1, "the rest of the config is kept");
  assert.equal((await addRoot(r.config, app)).changed, false);
  await refused(() => addRoot({ roots: [] }, path.join(t.root, "nope")), "not_found");
  await refused(() => addRoot({ roots: [] }, path.join(t.root, "file.txt")), "not_found");
  assert.deepEqual((await addRoot({}, app)).roots, [app], "a config without roots gets one");
});

test("addRoot keeps the list free of duplicates: a covered folder adds nothing, a parent replaces its children", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  const covered = await addRoot({ roots: [t.root] }, app);
  assert.equal(covered.changed, false);
  assert.deepEqual(covered.roots, [t.root]);

  const other = fs.mkdtempSync(path.join(t.base, "other-"));
  const parent = await addRoot({ roots: [app, other] }, t.root);
  assert.deepEqual(parent.roots, [other, t.root], "app is inside the new root; other is not");

  // Whole segments: /x/projects2 is not inside /x/projects.
  const sibling = fs.realpathSync(fs.mkdtempSync(t.root + "-sib"));
  assert.deepEqual((await addRoot({ roots: [t.root] }, sibling)).roots, [t.root, sibling]);
});

test("removeRoot: by stored path or by any path to the same folder; a vanished folder can still go", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  assert.deepEqual((await removeRoot({ roots: [t.root, app] }, path.join(t.root, "lib", "..", "app"))).roots, [t.root]);
  assert.deepEqual((await removeRoot({ roots: ["/gone/folder", app] }, "/gone/folder")).roots, [app]);
  assert.equal((await removeRoot({ roots: [app] }, t.root)).changed, false);
});

test("a filesystem call the machine holds becomes a not_permitted refusal, not a hang", async () => {
  const never = new Promise(() => {});
  const t0 = Date.now();
  await assert.rejects(timed(never, "/Users/x/Documents", 50), (e) => e instanceof Refusal && e.code === "not_permitted" && /privacy/.test(e.message));
  assert.ok(Date.now() - t0 < 1000);
  assert.equal(await timed(Promise.resolve(7), "/x", 50), 7, "a call that finishes in time is passed through");
});

// --- seat profiles ------------------------------------------------------------------

const cfgP = { runtimes: { "stock+mod": { bin: "/usr/local/bin/claude", version: "2.1.289" }, bad: { bin: "relative/claude" } }, modes: ["default", "auto", "bypassPermissions"] };
const catalog = { mcpServers: { claudiverse: { command: "node", args: ["cv-mcp.mjs"] }, ghidra: { command: "ghidra-mcp" } } };
const UUID = "0b5e4c2a-1111-4222-8333-944455556666";

async function profileArgs(t, extra = {}) {
  return { name: "ipsum-admin", profile_id: 7, revision: 3, folder: path.join(t.root, "app"), runtime: "stock+mod", mode: "auto",
           mcp: ["claudiverse"], model: "claude-opus-5-5[1m]", effort: "high", fleet: "ipsum-fleet", resume: null, debug: false, ...extra };
}

test("machine choices: modes never beyond MODES, runtimes only with an absolute binary, catalog names", () => {
  assert.deepEqual(machineChoices(cfgP, catalog), {
    modes: ["default", "auto"],
    runtimes: [{ name: "stock+mod", version: "2.1.289" }],
    mcp: ["claudiverse", "ghidra"],
  });
  assert.deepEqual(machineChoices({}, null).runtimes, [], "no runtimes configured: nothing to start");
});

test("checkProfile accepts a profile within the machine's choices", async () => {
  const t = await tree();
  const p = await checkProfile(await profileArgs(t, { resume: UUID.toUpperCase(), resume_policy: "latest" }), t.roots, cfgP, catalog);
  assert.equal(p.bin, "/usr/local/bin/claude");
  assert.equal(p.dir, path.join(t.root, "app"));
  assert.equal(p.resume, UUID);
  assert.equal(p.resumePolicy, "latest");
  assert.deepEqual(p.mcp, ["claudiverse"]);
  assert.equal(p.pooled, false, "pooled only when the profile says true");
  assert.equal(p.configDir, null, "no config dir unless the runtime names one");
  const withDir = { ...cfgP, runtimes: { ...cfgP.runtimes, "stock+mod": { ...cfgP.runtimes["stock+mod"], config_dir: "/Users/x/.claude-pilot" } } };
  assert.equal((await checkProfile(await profileArgs(t), t.roots, withDir, catalog)).configDir, "/Users/x/.claude-pilot");
  const relDir = { ...cfgP, runtimes: { ...cfgP.runtimes, "stock+mod": { ...cfgP.runtimes["stock+mod"], config_dir: "relative/dir" } } };
  assert.equal((await checkProfile(await profileArgs(t), t.roots, relDir, catalog)).configDir, null, "only an absolute path");
  assert.equal(p.oauthTokenFile, null, "no token file unless the runtime names one");
  const withTok = { ...cfgP, runtimes: { ...cfgP.runtimes, "stock+mod": { ...cfgP.runtimes["stock+mod"], oauth_token_file: "/Users/x/.config/claudiverse/pilot-oauth-token" } } };
  assert.equal((await checkProfile(await profileArgs(t), t.roots, withTok, catalog)).oauthTokenFile, "/Users/x/.config/claudiverse/pilot-oauth-token");
  const relTok = { ...cfgP, runtimes: { ...cfgP.runtimes, "stock+mod": { ...cfgP.runtimes["stock+mod"], oauth_token_file: "token" } } };
  assert.equal((await checkProfile(await profileArgs(t), t.roots, relTok, catalog)).oauthTokenFile, null, "only an absolute path");
  assert.equal((await checkProfile(await profileArgs(t, { pooled: true }), t.roots, cfgP, catalog)).pooled, true);
  assert.equal((await checkProfile(await profileArgs(t, { pooled: "yes" }), t.roots, cfgP, catalog)).pooled, false, "only a real true");
  assert.equal(p.poolOnly, false, "a runtime is pool-only only when it says so");
  const poolOnly = { ...cfgP, runtimes: { ...cfgP.runtimes, "stock+mod": { ...cfgP.runtimes["stock+mod"], pool_only: true } } };
  assert.equal((await checkProfile(await profileArgs(t, { pooled: false }), t.roots, poolOnly, catalog)).poolOnly, true);
});

test("checkProfile refuses what the machine does not offer", async () => {
  const t = await tree();
  const bad = async (extra, code) => refused(async () => checkProfile(await profileArgs(t, extra), t.roots, cfgP, catalog), code);
  await bad({ mode: "bypassPermissions" }, "not_allowed");
  await bad({ mode: "acceptEdits" }, "not_allowed");
  await bad({ runtime: "bad" }, "not_allowed");
  await bad({ runtime: "/bin/sh" }, "not_allowed");
  await bad({ mcp: ["evil"] }, "not_allowed");
  await bad({ folder: path.join(t.base, "outside") }, "outside_roots");
  await bad({ folder: path.join(t.root, "escape") }, "outside_roots");
  await bad({ name: "a b" }, "bad_request");
  await bad({ name: "x; rm -rf ~" }, "bad_request");
  await bad({ profile_id: "7" }, "bad_request");
  await bad({ model: "opus --dangerously-skip-permissions" }, "bad_request");
  await bad({ effort: "huge" }, "bad_request");
  await bad({ resume: "../../etc" }, "bad_request");
  await bad({ fleet: "a/b" }, "bad_request");
});

test("the generated MCP config holds only the named catalog entries", () => {
  assert.deepEqual(mcpConfigFor(catalog, ["ghidra"]), { mcpServers: { ghidra: { command: "ghidra-mcp" } } });
  assert.deepEqual(mcpConfigFor(catalog, []), { mcpServers: {} });
});

test("trust: a trusted parent covers a subfolder; withTrust adds only the flag", () => {
  const json = { theme: "dark", projects: { "/srv": { hasTrustDialogAccepted: true }, "/home/a": { allowedTools: ["x"] } } };
  // Only the exact entry counts: inherited trust is not relied on.
  assert.equal(isTrusted(json, "/srv"), true);
  assert.equal(isTrusted(json, "/srv/ipsum/app"), false, "a trusted parent does not count");
  assert.equal(isTrusted(json, "/home/a"), false);
  assert.equal(isTrusted({}, "/x"), false);
  // An explicit false on the folder (claudiverse-forum-dev's case) is untrusted.
  assert.equal(isTrusted({ projects: { "/d": { hasTrustDialogAccepted: false }, "/": { hasTrustDialogAccepted: true } } }, "/d"), false);
  // Inside a git repo the key is the repo root.
  assert.equal(isTrusted(json, "/srv/ipsum/app", "/srv/ipsum"), false);
  assert.equal(isTrusted({ projects: { "/srv/ipsum": { hasTrustDialogAccepted: true } } }, "/srv/ipsum/app", "/srv/ipsum"), true);
  assert.equal(trustKey("/srv/ipsum/app", "/srv/ipsum"), "/srv/ipsum");
  assert.equal(trustKey("/srv/x", null), "/srv/x");
  const t = withTrust(json, "/home/a");
  assert.deepEqual(t.projects["/home/a"], { allowedTools: ["x"], hasTrustDialogAccepted: true });
  assert.equal(t.theme, "dark");
  assert.equal(json.projects["/home/a"].hasTrustDialogAccepted, undefined, "the input is not modified");
});

test("first-run setup: done only with a theme and the onboarding flag; withSetupDone keeps a chosen theme", () => {
  assert.equal(setupDone({}), false, "a machine that never ran claude");
  assert.equal(setupDone({ theme: "dark" }), false);
  assert.equal(setupDone({ hasCompletedOnboarding: true }), false);
  assert.equal(setupDone({ theme: "light", hasCompletedOnboarding: true }), true);
  assert.deepEqual(withSetupDone({}), { theme: "dark", hasCompletedOnboarding: true });
  const mine = { theme: "light-daltonized", projects: { "/a": { hasTrustDialogAccepted: true } } };
  assert.deepEqual(withSetupDone(mine), { ...mine, hasCompletedOnboarding: true });
  assert.equal(setupDone(withSetupDone(mine)), true);
});

test("an outside_roots refusal names the folder, so a client can offer to allow it", async () => {
  const t = await tree();
  const outside = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "cvha-out-")));
  await assert.rejects(resolveInRoots(outside, [t.root]), (e) => e instanceof Refusal && e.code === "outside_roots" && e.path === outside);
});

test("spawnRuntime: unset leaves plain spawns on bin; a named runtime brings its binary, token file and config dir", () => {
  const runtimes = {
    "stock+mod": { bin: "/opt/claude/2.1.292", oauth_token_file: "/home/me/.config/claudiverse/token", config_dir: "relative/ignored" },
    patched: { bin: "/opt/claude/claude-rel" },
  };
  assert.equal(spawnRuntime({ runtimes }), null);
  assert.deepEqual(spawnRuntime({ runtimes, spawn_runtime: "stock+mod" }),
    { name: "stock+mod", bin: "/opt/claude/2.1.292", configDir: null, oauthTokenFile: "/home/me/.config/claudiverse/token", poolOnly: false, pooled: false });
  assert.equal(spawnRuntime({ runtimes: { pool: { bin: "/opt/claude/c", pool_only: true } }, spawn_runtime: "pool" }).poolOnly, true);
  assert.equal(spawnRuntime({ runtimes: { pool: { bin: "/opt/claude/c", pool_only: "yes" } }, spawn_runtime: "pool" }).poolOnly, false, "only a real true");
  assert.equal(spawnRuntime({ runtimes, spawn_runtime: "patched" }).bin, "/opt/claude/claude-rel");
});

test("spawnRuntime: a name that is not one of the machine's runtimes is a config error", () => {
  assert.throws(() => spawnRuntime({ runtimes: {}, spawn_runtime: "stock+mod" }), /not one of this machine's runtimes/);
  assert.throws(() => spawnRuntime({ runtimes: { x: { bin: "relative/claude" } }, spawn_runtime: "x" }), /not one of/);
});

test("spawnRuntime: spawn_pooled makes plain seats pooled; pool_only implies it; off by default", () => {
  const runtimes = { "stock+mod": { bin: "/opt/claude/2.1.292" }, pool: { bin: "/opt/claude/2.1.292", pool_only: true } };
  assert.equal(spawnRuntime({ runtimes, spawn_runtime: "stock+mod" }).pooled, false);
  assert.equal(spawnRuntime({ runtimes, spawn_runtime: "stock+mod", spawn_pooled: true }).pooled, true);
  assert.equal(spawnRuntime({ runtimes, spawn_runtime: "pool" }).pooled, true);
});

// The M5's pi section since 2026-10-27: hosted GLM models to pick from.
const GLM = { bin: "/x/pi", model: "zai/glm-5.3-flash", fleet: "glm", max_seats: 8,
              models: [{ id: "zai/glm-5.3", label: "GLM-5.3" }, { id: "zai/glm-5.3-flash", label: "GLM-5.3 Flash" }, "remote-ollama/org/Qwen:q8_0"] };

test("pi models: the default first, labels kept, a bare id is its own label; max_seats reaches cv-spawn", () => {
  const pi = piRuntime({ pi: GLM });
  assert.deepEqual(pi.models.map((m) => m.id), ["zai/glm-5.3-flash", "zai/glm-5.3", "remote-ollama/org/Qwen:q8_0"]);
  assert.equal(pi.models[0].label, "GLM-5.3 Flash");
  assert.equal(pi.models[2].label, "remote-ollama/org/Qwen:q8_0");
  assert.equal(piEnv(pi).CV_SPAWN_PI_MAX, "8");
  const routed = piRuntime({ pi: { ...GLM, router_url: "http://ollama.test:11434", router_model: "qwen3:1.7b" } });
  assert.equal(piEnv(routed, "zai/glm-5.3").CLAUDIVERSE_PI_ROUTER_URL, undefined, "a hosted model keeps its thinking level");
  assert.equal(piEnv(routed, "remote-ollama/org/Qwen:q8_0").CLAUDIVERSE_PI_ROUTER_URL, "http://ollama.test:11434", "the local model gets the router");
  for (const bad of [{ ...GLM, models: "zai/x" }, { ...GLM, models: [{ id: "bad id" }] }, { ...GLM, models: [{ id: "a", label: "x".repeat(61) }] }, { ...GLM, max_seats: 0 }])
    assert.throws(() => piRuntime({ pi: bad }));
  const choices = spawnChoices(null, null, pi);
  assert.deepEqual(choices.pi.models, pi.models);
  assert.equal(choices.pi.default_model, "zai/glm-5.3-flash");
  assert.ok(choices.pi.efforts.includes("high"));
  assert.ok(choices.options.includes("effort"));
  assert.equal(spawnChoices(null, null, true).pi, undefined, "no pi runtime given: no model list");
});

test("spawn: a pi seat may pick one of the machine's pi models and a thinking level; nothing else", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  const pi = piRuntime({ pi: GLM });
  const s = await checkSpawn({ path: app, runtime: "pi", model: "zai/glm-5.3", effort: "high" }, t.roots, undefined, pi);
  assert.equal(s.model, "zai/glm-5.3");
  assert.equal(s.effort, "high");
  assert.deepEqual(piFlags(pi, s), ["--runtime", "pi", "--origin", "spawn", "--fleet", "glm", "--model", "zai/glm-5.3", "--effort", "high", "--write", app]);
  assert.deepEqual(piFlags(pi, await checkSpawn({ path: app, runtime: "pi" }, t.roots, undefined, pi)),
    ["--runtime", "pi", "--origin", "spawn", "--fleet", "glm", "--model", "zai/glm-5.3-flash", "--write", app], "defaults: the default model, no level");
  await refused(() => checkSpawn({ path: app, runtime: "pi", model: "zai/glm-6" }, t.roots, undefined, pi), "bad_request");
  await refused(() => checkSpawn({ path: app, runtime: "pi", effort: "extreme" }, t.roots, undefined, pi), "bad_request");
  await refused(() => checkSpawn({ path: app, effort: "high" }, t.roots, undefined, pi), "bad_request");
});

test("pi mcp and writes from the config: every pi seat gets them, after its own folder", async () => {
  const pi = piRuntime({ pi: { ...GLM, mcp: ["/cfg/playwright.mcp.json"], writes: ["/home/me/Library/Caches/ms-playwright/b"] } });
  assert.deepEqual(piFlags(pi, { writes: ["/w/tv"] }),
    ["--runtime", "pi", "--origin", "spawn", "--fleet", "glm", "--model", "zai/glm-5.3-flash",
     "--mcp", "/cfg/playwright.mcp.json", "--write", "/w/tv:/home/me/Library/Caches/ms-playwright/b"]);
  for (const bad of [{ ...GLM, mcp: "x" }, { ...GLM, mcp: ["relative.json"] }, { ...GLM, writes: ["/a:b"] }])
    assert.throws(() => piRuntime({ pi: bad }));
});

// --- pi system prompts --------------------------------------------------------------

// A prompts folder: two good prompts, and one of everything that must be left out.
function promptsFolder() {
  const base = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "cvha-prompts-")));
  const dir = path.join(base, "system-prompts");
  fs.mkdirSync(path.join(dir, "sub"), { recursive: true });
  fs.writeFileSync(path.join(dir, "reviewer.md"), "You review code.\n");
  fs.writeFileSync(path.join(dir, "Plain_Writer-2.v1.md"), "You write plainly.\n");
  fs.writeFileSync(path.join(dir, ".hidden.md"), "dotfile");
  fs.writeFileSync(path.join(dir, "notes.txt"), "not markdown");
  fs.writeFileSync(path.join(dir, "README"), "no extension");
  fs.writeFileSync(path.join(dir, "bad name.md"), "a space in its name");
  fs.writeFileSync(path.join(dir, `${"x".repeat(65)}.md`), "a name over 64");
  fs.writeFileSync(path.join(dir, "empty.md"), "");
  fs.writeFileSync(path.join(dir, "huge.md"), "x".repeat(MAX_SYSTEM_PROMPT_BYTES + 1));
  fs.writeFileSync(path.join(dir, "edge.md"), "x".repeat(MAX_SYSTEM_PROMPT_BYTES));
  fs.writeFileSync(path.join(dir, "sub", "nested.md"), "in a subfolder");
  fs.mkdirSync(path.join(dir, "folder.md"));
  fs.writeFileSync(path.join(base, "outside.md"), "outside the folder");
  fs.symlinkSync(path.join(base, "outside.md"), path.join(dir, "escape.md"));
  fs.symlinkSync(path.join(dir, "reviewer.md"), path.join(dir, "alias.md"));
  fs.symlinkSync(path.join(dir, "gone.md"), path.join(dir, "dangling.md"));
  return { base, dir };
}

test("system prompts: <name>.md files directly in the folder, sorted; everything else left out; no folder, none", async () => {
  const { base, dir } = promptsFolder();
  assert.deepEqual(await listSystemPrompts(dir), ["Plain_Writer-2.v1", "alias", "edge", "reviewer"]);
  assert.deepEqual(await listSystemPrompts(path.join(base, "missing")), []);
  assert.deepEqual(await listSystemPrompts(path.join(dir, "reviewer.md")), [], "a file where the folder should be");
  // Read fresh each time: a prompt added or removed shows at the next call.
  fs.writeFileSync(path.join(dir, "added.md"), "new");
  fs.rmSync(path.join(dir, "edge.md"));
  assert.deepEqual(await listSystemPrompts(dir), ["Plain_Writer-2.v1", "added", "alias", "reviewer"]);
});

test("pi system_prompts_dir: default under the agent's home, ~/ expanded, else absolute", () => {
  assert.equal(piRuntime({ pi: GLM }, "/home/me").systemPromptsDir, "/home/me/.config/claudiverse/pi/system-prompts");
  assert.equal(piRuntime({ pi: { ...GLM, system_prompts_dir: "~/prompts" } }, "/home/me").systemPromptsDir, "/home/me/prompts");
  assert.equal(piRuntime({ pi: { ...GLM, system_prompts_dir: "/srv/prompts/" } }, "/home/me").systemPromptsDir, "/srv/prompts/");
  for (const bad of ["prompts", "", 7, ["/a"]]) assert.throws(() => piRuntime({ pi: { ...GLM, system_prompts_dir: bad } }), /system_prompts_dir/);
});

test("spawn choices: a pi machine advertises its system prompts and the option", async () => {
  const { dir } = promptsFolder();
  const pi = piRuntime({ pi: { ...GLM, system_prompts_dir: dir } });
  const choices = spawnChoices(null, null, pi, await listSystemPrompts(pi.systemPromptsDir));
  assert.deepEqual(choices.pi.system_prompts, ["Plain_Writer-2.v1", "alias", "edge", "reviewer"]);
  assert.ok(choices.options.includes("system_prompt"));
  assert.deepEqual(spawnChoices(null, null, pi).pi.system_prompts, [], "none given: an empty list, still offered as an option");
  assert.ok(!spawnChoices(null).options.includes("system_prompt"), "no pi: no system_prompt");
});

test("spawn: a pi seat may pick a system prompt the folder holds NOW; never another, never a Claude seat", async () => {
  const t = await tree();
  const app = path.join(t.root, "app");
  const { dir } = promptsFolder();
  const pi = piRuntime({ pi: { ...GLM, system_prompts_dir: dir } });
  const s = await checkSpawn({ path: app, runtime: "pi", system_prompt: "reviewer" }, t.roots, undefined, pi);
  assert.equal(s.systemPrompt, path.join(dir, "reviewer.md"));
  assert.deepEqual(piFlags(pi, s),
    ["--runtime", "pi", "--origin", "spawn", "--fleet", "glm", "--model", "zai/glm-5.3-flash", "--system-prompt-file", path.join(dir, "reviewer.md"), "--write", app]);
  for (const none of [null, ""]) {
    const d = await checkSpawn({ path: app, runtime: "pi", system_prompt: none }, t.roots, undefined, pi);
    assert.equal(d.systemPrompt, null);
    assert.ok(!piFlags(pi, d).includes("--system-prompt-file"), "none chosen: pi's own prompt");
  }
  // Every name left out of the list is refused, and the message names the choices.
  for (const name of ["unknown", "huge", "empty", ".hidden", "escape", "dangling", "sub/nested", "../outside", "folder", "reviewer.md", 7, ["reviewer"]])
    await assert.rejects(checkSpawn({ path: app, runtime: "pi", system_prompt: name }, t.roots, undefined, pi),
      (e) => e instanceof Refusal && e.code === "bad_request" && e.message.includes("Plain_Writer-2.v1, alias, edge, reviewer"), String(name));
  // Checked against the folder as it is now, not as it was at the start.
  fs.writeFileSync(path.join(dir, "later.md"), "added while running");
  assert.equal((await checkSpawn({ path: app, runtime: "pi", system_prompt: "later" }, t.roots, undefined, pi)).systemPrompt, path.join(dir, "later.md"));
  fs.rmSync(path.join(dir, "reviewer.md"));
  await refused(() => checkSpawn({ path: app, runtime: "pi", system_prompt: "reviewer" }, t.roots, undefined, pi), "bad_request");
  // Only for runtime pi.
  await assert.rejects(checkSpawn({ path: app, system_prompt: "later" }, t.roots, undefined, pi),
    (e) => e instanceof Refusal && e.code === "bad_request" && /system_prompt is for runtime pi/.test(e.message));
  await refused(() => checkSpawn({ path: app, runtime: "claude", system_prompt: "later" }, t.roots, undefined, pi), "bad_request");
  // A machine with no prompts folder refuses any name; one with pi offered but no runtime (true) too.
  const bare = piRuntime({ pi: { ...GLM, system_prompts_dir: path.join(dir, "missing") } });
  await assert.rejects(checkSpawn({ path: app, runtime: "pi", system_prompt: "later" }, t.roots, undefined, bare),
    (e) => e instanceof Refusal && e.code === "bad_request" && /\(none\)/.test(e.message));
  await refused(() => checkSpawn({ path: app, runtime: "pi", system_prompt: "later" }, t.roots, undefined, true), "bad_request");
});
