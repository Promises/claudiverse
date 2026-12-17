#!/usr/bin/env node
// claudiverse host agent — one per machine. Connects OUT to the claudiverse
// server (no inbound ports, no ssh) on the "host:<name>" channel with this
// machine's own host token, and answers the server's requests:
//   ls     — the subfolders of a folder inside this machine's roots
//   spawn  — start a seat here with the local cv-spawn.sh
//   resume — start a stopped seat again, continuing its Claude Code session
//   stop   — close a seat's tmux session (only a seat working inside the roots)
//   interrupt — press Escape once in a seat's tmux session (same rule as stop):
//            the patched binary's sidecar has no interrupt handler, so this is
//            how the app's Interrupt reaches those seats
//   start_profile — start a seat from a seat profile (the server's Profiles):
//            folder inside the roots, and runtime, mode and MCP servers only
//            from what THIS machine's config offers (see host-agent.example.json)
//   add_root / remove_root — change the whitelist from the operator's desktop.
//   runtime_list / runtime_install / runtime_activate — Claude Code versions
//            kept here (lib/runtimes.mjs): install one from npm, switch a
//            runtime's `current` link to it. Install and activate only where
//            this machine's config says "allow_remote_updates": true.
//   prepare_reboot / reopen_seats / reboot_status — the safe reboot
//            (lib/reboot.mjs): write down every seat and runner slot, and
//            start them again after a reboot, on their own conversations.
//
// It also runs the LOCAL RELAY when the config sets "relay_port" (lib/relay.mjs):
// a plain `claude` here points at http://127.0.0.1:<port>, a pooled seat
// cv-spawn starts at http://127.0.0.1:<port>/seat/<title>, and their requests
// run on the account pool through the server's proxy, falling back to
// Anthropic directly whenever the server can't serve them: on the pool's own
// access tokens, pulled over this channel (lib/poolsync.mjs; pulled only,
// never refreshed, kept in memory only), else a login of their own.
//            remove is always accepted (it only narrows); add ONLY if this
//            machine's own config says "allow_remote_roots": true.
// This file holds no secrets; everything comes from the per-machine config
// (see host-agent.example.json). Requires Node 22+ (built-in WebSocket).
//
// The roots are a WHITELIST that this machine controls (operator,
// 2026-10-04): `cv-host-agent.mjs add-root <folder>` appends one; the running
// agent notices the config change and re-joins with the new list, so the app
// sees it at once. The desktop may add one remotely only where this machine's
// config opts in with "allow_remote_roots": true — without it, nothing the
// server or app sends can add a root.
//
//   cv-host-agent.mjs                 run the agent (what the service does)
//   cv-host-agent.mjs add-root DIR    append DIR to the whitelist
//   cv-host-agent.mjs list-roots      print the whitelist
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFile } from "node:child_process";
import { createRelay } from "./lib/relay.mjs";
import { createPoolSync } from "./lib/poolsync.mjs";
import { CYCLE, footerMode, dialogOpen } from "./lib/mode.mjs";
import { sessionRecords, matchSeat, runnerSlots, runnerWorker, sameStart, statStart, tmuxSession, tmuxNames } from "./lib/adopt.mjs";
import { idleProblem, unsentPrompt, readClaudeArgv, readClaudeEnv, rebuildArgs, capProblem, paceProblem, resumeCommand } from "./lib/restart.mjs";
import { piRuntime, piFlags, piEnv, realRoots, listDirs, resolveInRoots, checkSpawn, checkResume, checkStopTitle, findTranscript, addRoot, removeRoot, Refusal,
         machineChoices, checkProfile, mcpConfigFor, isTrusted, trustKey, withTrust, setupDone, withSetupDone, spawnRuntime,
         spawnChoices, spawnFlags, listSystemPrompts } from "./lib/rules.mjs";
import { modVersion } from "./lib/modversion.mjs";
import { takeList, rollingStep, bootCheck, reopen as reopenList, reopenReport, summary as rebootSummary, brief as rebootBrief, offered,
         listStore, runnerProcesses, darwinBootTime, linuxBootTime } from "./lib/reboot.mjs";
import { discoverRepos, maintainWorktrees } from "./lib/worktrees.mjs";
import { install as installRuntime, activate as activateRuntime, activeVersion, installed as installedRuntimes, linkPath, DEFAULT_DIR as RUNTIMES_DIR,
         RuntimeError } from "./lib/runtimes.mjs";

const VERSION = "0.23.0";
const CONFIG_PATH = process.env.CLAUDIVERSE_HOST_AGENT_CONFIG || path.join(os.homedir(), ".config/claudiverse/host-agent.json");

function log(...a) {
  console.log(new Date().toISOString(), ...a);
}

const readJson = () => JSON.parse(fs.readFileSync(CONFIG_PATH, "utf8"));

function writeJson(c) {
  fs.writeFileSync(CONFIG_PATH, JSON.stringify(c, null, 2) + "\n", { mode: 0o600 });
  fs.chmodSync(CONFIG_PATH, 0o600);
}

function loadConfig() {
  const c = readJson();
  for (const k of ["server", "host_token", "seat_token", "cv_spawn"])
    if (!c[k]) throw new Error(`config ${CONFIG_PATH}: "${k}" is required`);
  return {
    name: c.name || os.hostname(), // must equal the CLAUDIVERSE_HOST this machine's seats report
    max_seats: 10,
    min_interval_s: 10,
    // Where Claude Code keeps conversations for the seats this agent starts.
    claude_config_dir: process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), ".claude"),
    // Claude Code's global config (folder trust): inside CLAUDE_CONFIG_DIR when set.
    claude_json: process.env.CLAUDE_CONFIG_DIR ? path.join(process.env.CLAUDE_CONFIG_DIR, ".claude.json") : path.join(os.homedir(), ".claude.json"),
    // The MCP servers a profile may name, by name: { "mcpServers": { ... } }.
    mcp_catalog: path.join(os.homedir(), ".config/claudiverse/mcp-catalog.json"),
    // Where the MCP config generated for each profile's seat is written.
    profile_dir: path.join(os.homedir(), ".config/claudiverse/profiles"),
    ...c,
    roots: Array.isArray(c.roots) ? c.roots : [],
  };
}

// --- the whitelist commands (edit the config, then exit) ------------------------

if (process.argv[2] === "list-roots") {
  for (const r of readJson().roots || []) console.log(r);
  process.exit(0);
}

if (process.argv[2] === "add-root") {
  try {
    const r = await addRoot(readJson(), process.argv[3]);
    if (r.changed) writeJson(r.config);
    console.log(r.changed ? `whitelisted ${r.roots.at(-1)} (the running agent picks it up within a few seconds)` : "already whitelisted");
    process.exit(0);
  } catch (e) {
    console.error(`add-root: ${e.message}`);
    process.exit(1);
  }
}

const cfg = loadConfig();
const runtimesDir = typeof cfg.runtimes_dir === "string" && path.isAbsolute(cfg.runtimes_dir) ? cfg.runtimes_dir : RUNTIMES_DIR;

// A runtime that starts from its `current` link (lib/runtimes.mjs) is at the
// version the link points at, whatever its config's "version" says: the link
// is switched without touching the config, by this agent or by hand. Each
// runtime's mod version is read from the checkout its config dir's settings
// name (lib/modversion.mjs), so a git pull shows too. True when either changed.
function refreshRuntimeVersions() {
  let changed = false;
  for (const [name, r] of Object.entries(cfg.runtimes || {})) {
    if (!r || typeof r !== "object") continue;
    if (r.bin === linkPath(runtimesDir, name)) {
      const v = activeVersion(runtimesDir, name);
      if (v && v !== r.version) {
        r.version = v;
        changed = true;
      }
    }
    const configDir = typeof r.config_dir === "string" && path.isAbsolute(r.config_dir) ? r.config_dir : cfg.claude_config_dir;
    const mod = modVersion(configDir) ?? undefined;
    if (mod !== r.mod_version) {
      r.mod_version = mod;
      changed = true;
    }
  }
  return changed;
}
refreshRuntimeVersions();

// Checked at start: a spawn_runtime naming no runtime stops the agent here,
// rather than every New seat failing later.
const SPAWN_RUNTIME = spawnRuntime(cfg);
// The same for pi seats: a malformed `pi` section stops the agent here.
const PI = piRuntime(cfg);
let roots = [];

// Read fresh each time: the flag is the machine's, edited in its config.
function remoteAllowed() {
  try {
    return readJson().allow_remote_roots === true;
  } catch {
    return false;
  }
}

// Resolve the configured roots. Async and timed (see lib/rules.mjs): a root
// the machine will not let the agent resolve is skipped with a warning, never
// waited on, so the agent always comes online and keeps answering.
async function applyRoots(list) {
  const resolved = await realRoots(list);
  for (const r of list) {
    if (!(await realRoots([r])).length) log(`warning: root ${r} does not exist or cannot be read yet; ignored`);
  }
  roots = resolved;
  if (!roots.length) log("the whitelist is empty: no folders are offered until one is added (add-root)");
}

await applyRoots(cfg.roots);

// --- spawning ----------------------------------------------------------------------

const SURVIVE_MS = 5000;
const spawned = new Set(); // titles this agent started (its cap counts only these)
let lastSpawnAt = 0;

function run(cmd, args, opts = {}) {
  return new Promise((resolve) => {
    execFile(cmd, args, { timeout: 110_000, maxBuffer: 1 << 20, ...opts }, (err, stdout, stderr) =>
      resolve({ code: err ? (err.code ?? 1) : 0, stdout: String(stdout), stderr: String(stderr) }));
  });
}

const tmuxHas = async (title) => (await run("tmux", ["has-session", "-t", `=${title}`])).code === 0;

// The machine's MCP catalog, read fresh (an edit applies to the next start).
// Missing or unreadable: no servers to offer.
function readCatalog() {
  try {
    const c = JSON.parse(fs.readFileSync(cfg.mcp_catalog, "utf8"));
    return c && typeof c.mcpServers === "object" ? c : { mcpServers: {} };
  } catch {
    return { mcpServers: {} };
  }
}

// Write `file` whole or not at all (a rename never leaves half a file).
function writeAtomic(file, text, mode) {
  const tmp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(tmp, text, { mode });
  fs.renameSync(tmp, file);
}

// The git root of `dir` (real path), or null outside a repo.
async function gitRoot(dir) {
  const r = await run("git", ["-C", dir, "rev-parse", "--show-toplevel"]);
  if (r.code !== 0 || !r.stdout.trim()) return null;
  try {
    return fs.realpathSync(r.stdout.trim());
  } catch {
    return null;
  }
}

// Trust `dir` in Claude Code's global config unless Claude Code would already
// (see isTrusted), on the entry its own dialog would set (the repo root), and
// mark its first-run setup done if it never ran (see setupDone): a seat must
// start with no dialog waiting. Only ever adds those flags; Claude Code
// rewrites this file itself, so it is read just before and replaced in one
// rename.
// claudeJson: the .claude.json the seat will read, its runtime's config dir's
// when it has one (CLAUDE_CONFIG_DIR moves it there), else the machine's.
async function ensureTrusted(dir, claudeJson = cfg.claude_json) {
  const root = await gitRoot(dir);
  let json = {};
  try {
    json = JSON.parse(fs.readFileSync(claudeJson, "utf8"));
  } catch (e) {
    if (e.code !== "ENOENT") throw new Refusal("error", `cannot read ${claudeJson} to trust ${dir}: ${e.message}`);
  }
  const trusted = isTrusted(json, dir, root);
  const setUp = setupDone(json);
  if (trusted && setUp) return;
  const key = trustKey(dir, root);
  if (!trusted) json = withTrust(json, key);
  if (!setUp) json = withSetupDone(json);
  writeAtomic(claudeJson, JSON.stringify(json, null, 2), 0o600);
  if (!setUp) log(`marked Claude Code's first-run setup done in ${claudeJson}`);
  if (!trusted) log(`trusted ${key}${root ? ` (the git root of ${dir})` : ""} in ${claudeJson}`);
}

async function startProfile(args, opts) {
  return launchProfile(await profileLaunch(args), opts);
}

// A profile's start, checked and worked out but not done (nothing written):
// a restart checks it before it stops the seat.
async function profileLaunch(args) {
  const catalog = readCatalog();
  const p = await checkProfile(args, roots, cfg, catalog);

  // "latest" is the server's guess from any machine's seats; a conversation
  // that is not on THIS machine starts fresh rather than failing forever. An
  // explicitly chosen one must exist (startSeat refuses).
  // Conversations and trust live in the runtime's own config dir when it has one.
  const configDir = p.configDir || cfg.claude_config_dir;
  let sessionId = p.resume;
  if (sessionId && p.resumePolicy === "latest" && !findTranscript(configDir, p.dir, sessionId)) {
    log(`profile ${p.name}: conversation ${sessionId} is not on this machine; starting a new one`);
    sessionId = null;
  }

  const argv = ["--origin", "profile", "--profile", String(p.profileId), "--revision", String(p.revision), "--host", cfg.name];
  if (p.model) argv.push("--model", p.model);
  if (p.effort) argv.push("--effort", p.effort);
  if (p.fleet) argv.push("--fleet", p.fleet);
  if (p.debug) argv.push("--debug");
  if (p.poolOnly) argv.push("--pool-only");
  else if (p.pooled) argv.push("--pooled");
  if (p.configDir) argv.push("--config-dir", p.configDir);
  if (p.oauthTokenFile) argv.push("--oauth-token-file", p.oauthTokenFile);
  const mcpFile = p.mcp.length ? path.join(cfg.profile_dir, `${p.name}.mcp.json`) : null;
  if (mcpFile) argv.push("--mcp", mcpFile);
  return { p, argv, sessionId, configDir, mcpFile, mcpBody: mcpFile ? JSON.stringify(mcpConfigFor(catalog, p.mcp), null, 2) + "\n" : null };
}

async function launchProfile({ p, argv, sessionId, configDir, mcpFile, mcpBody }, { paced = true, replacing = null } = {}) {
  if (mcpFile) {
    fs.mkdirSync(cfg.profile_dir, { recursive: true, mode: 0o700 });
    writeAtomic(mcpFile, mcpBody, 0o600);
  }
  await ensureTrusted(p.dir, p.configDir ? path.join(p.configDir, ".claude.json") : cfg.claude_json);

  log(`profile ${p.name} r${p.revision}: ${p.runtime}${p.poolOnly ? ", pool only" : p.pooled ? ", pooled" : ""}, mcp [${p.mcp.join(", ")}]`);
  return startSeat({ dir: p.dir, title: p.name, mode: p.mode, sessionId, bin: p.bin, extra: argv, configDir, paced, replacing });
}

// The app's New seat and resume: on `spawn_runtime` when the machine names
// one, launched as a profile on that runtime is (its binary, login token file
// and config dir, the folder trusted so no dialog waits); else on `bin`.
async function startPlain(seat) {
  // A pi seat: cv-spawn --runtime pi on this machine's pi binary and model.
  if (seat.runtime === "pi") return startSeat({ ...seat, bin: PI.bin, extra: piFlags(PI, seat), carryEnv: piEnv(PI, seat.model) });
  const rt = SPAWN_RUNTIME;
  if (!rt) return startSeat({ ...seat, flags: spawnFlags(null, seat) });
  const argv = ["--origin", "spawn"];
  if (cfg.mcp) argv.push("--mcp", cfg.mcp);
  if (rt.configDir) argv.push("--config-dir", rt.configDir);
  if (rt.oauthTokenFile) argv.push("--oauth-token-file", rt.oauthTokenFile);
  argv.push(...spawnFlags(rt, seat));
  await ensureTrusted(seat.dir, rt.configDir ? path.join(rt.configDir, ".claude.json") : cfg.claude_json);
  return startSeat({ ...seat, bin: rt.bin, extra: argv, configDir: rt.configDir || cfg.claude_config_dir });
}

// Everything a start needs, checked without starting. A restart checks it
// BEFORE it stops the seat (`replacing`, counted out of the cap; `freeing`,
// its own tmux session, which the stop closes), so a seat that cannot start
// again is never stopped. max_seats counts the seats THIS agent process
// started (spawn, resume, a profile, a restart) that still run in tmux: not a
// runner's workers, not seats started by hand, and not seats it started
// before it was itself restarted.
// `capped` false: a reboot's reopen, which brings back seats that ran before,
// adds nothing, and must not stop at the tenth (the M5 ran 40).
async function startPreflight({ title, dir, sessionId, configDir = cfg.claude_config_dir, bin = null, paced = true, capped = true, replacing = null, freeing = null, taking = 0 }) {
  if (sessionId && !findTranscript(configDir, dir, sessionId))
    throw new Refusal("not_found", `nothing to resume: conversation ${sessionId} does not exist here (a seat that never had a turn has none)`);
  // A restart is not a new seat: it is not paced (the server runs a bulk
  // restart one seat at a time, each waiting for the last).
  const pace = paceProblem({ paced, last: lastSpawnAt, now: Date.now(), minS: cfg.min_interval_s });
  if (pace) throw new Refusal("limit", pace);
  for (const t of spawned) if (!(await tmuxHas(t))) spawned.delete(t);
  const cap = capped ? capProblem(spawned, replacing, cfg.max_seats, taking) : null;
  if (cap) throw new Refusal("limit", cap);
  if (title !== freeing && (await tmuxHas(title))) throw new Refusal("bad_request", `a seat named ${title} already runs here`);
  if (!fs.existsSync(cfg.cv_spawn)) throw new Refusal("error", `cv-spawn is not at ${cfg.cv_spawn}`);
  if (bin && path.isAbsolute(bin)) {
    try {
      fs.accessSync(bin, fs.constants.X_OK);
    } catch {
      throw new Refusal("not_found", `its binary ${bin} is not there, or cannot run`);
    }
  }
}

// Titles being started now, between the duplicate-title check and the tmux
// session cv-spawn creates. Two starts of one title can overlap since the
// safe reboot: a reopen starts four seats at once while the server's profile
// autostart asks for the same profile's seat, and both would pass the
// has-session check before either session exists.
const starting = new Set();

// spawn, resume and start_profile share everything but the checks and the
// cv-spawn flags. A profile brings its own binary and flags (`bin`, `extra`)
// in place of the machine's spawn defaults. `count` false: the seat does not
// count under max_seats (a reopened seat this agent had not started).
async function startSeat({ dir, title, mode, prompt, sessionId, bin, extra, flags = [], configDir = cfg.claude_config_dir, carryEnv = {}, paced = true, capped = true, count = true, replacing = null }) {
  await startPreflight({ title, dir, sessionId, configDir, bin: extra ? bin : cfg.bin, paced, capped, replacing });
  // Checked and claimed with no await between: the check above awaited tmux.
  if (starting.has(title)) throw new Refusal("bad_request", `a seat named ${title} already runs here (it is being started)`);
  starting.add(title);
  try {
    return await launchSeat({ dir, title, mode, prompt, sessionId, bin, extra, flags, carryEnv, count });
  } finally {
    starting.delete(title);
  }
}

async function launchSeat({ dir, title, mode, prompt, sessionId, bin, extra, flags, carryEnv, count }) {
  lastSpawnAt = Date.now();

  const argv = [dir, "--title", title, "--mode", mode];
  if (sessionId) argv.push("--resume", sessionId);
  if (prompt) argv.push("--prompt", prompt);
  if (extra) {
    argv.push(...extra, "--bin", bin);
  } else {
    argv.push("--origin", "spawn", ...flags);
    if (cfg.mcp) argv.push("--mcp", cfg.mcp);
    if (cfg.bin) argv.push("--bin", cfg.bin);
  }

  // The seat gets THIS machine's ordinary seat token — never anything the
  // server sent — and none of the agent's own opt-ins (notify, fleet).
  const env = { ...process.env, ...carryEnv, CLAUDIVERSE_URL: cfg.server, CLAUDIVERSE_TOKEN: cfg.seat_token };
  for (const k of ["CLAUDIVERSE_NOTIFY", "CLAUDIVERSE_FLEET", "CLAUDIVERSE_ORIGIN", "CLAUDIVERSE_HOST_AGENT_CONFIG", "CV_SPAWN_RELAY_PORT"]) delete env[k];
  // A pooled seat goes through this agent's relay while it answers (cv-spawn
  // probes it): the config path above is not passed on, the port is.
  if (Number.isInteger(cfg.relay_port) && cfg.relay_port > 0) env.CV_SPAWN_RELAY_PORT = String(cfg.relay_port);

  log(`${sessionId ? `resume ${sessionId} as` : "spawn"} ${title} in ${dir} (mode ${mode})`);
  const r = await run(cfg.cv_spawn, argv, { env });
  if (r.code !== 0) throw new Refusal("spawn_failed", (r.stderr || r.stdout).trim().split("\n").slice(-3).join(" ").slice(0, 500));

  // cv-spawn only sees the command START. A claude that exits at once (a
  // conversation it cannot load, a bad flag) would still be reported as ok, so
  // check it is still running a moment later, and clear away the dead session.
  await new Promise((res) => setTimeout(res, SURVIVE_MS));
  const cmd = (await tmuxHas(title))
    ? (await run("tmux", ["display-message", "-p", "-t", `=${title}:`, "#{pane_current_command}"])).stdout.trim()
    : "";
  if (["", "sh", "bash", "zsh", "fish"].includes(cmd)) {
    await run("tmux", ["kill-session", "-t", `=${title}`]);
    throw new Refusal("spawn_failed", `${title} exited within ${SURVIVE_MS / 1000} s of starting`);
  }
  if (count) spawned.add(title);
  return { title };
}

// Close a seat's tmux session. Only one whose pane works inside the roots, so
// the app reaches no further than it can spawn. The conversation stays on
// disk, so the seat can be resumed.
// A running seat this agent may act on: its tmux session exists and its pane
// works inside the roots. Returns the title.
async function seatInRoots(args) {
  const title = checkStopTitle(args);
  // has-session first: display-message on a missing target exits 0 with empty output.
  if (!(await tmuxHas(title))) throw new Refusal("not_found", `no seat named ${title} runs here`);
  const r = await run("tmux", ["display-message", "-p", "-t", `=${title}:`, "#{pane_current_path}"]);
  const folder = r.stdout.trim();
  if (r.code !== 0 || !folder) throw new Refusal("error", `could not read ${title}'s folder`);
  await resolveInRoots(folder, roots);
  return title;
}

// ONE Escape: Claude Code stops the turn (or dismisses a permission prompt).
// Never two — a second quick Escape opens the rewind menu.
async function interruptSeat(args) {
  const title = await seatInRoots(args);
  const k = await run("tmux", ["send-keys", "-t", `=${title}:`, "Escape"]);
  if (k.code !== 0) throw new Refusal("error", `tmux send-keys failed: ${k.stderr.trim()}`);
  log(`interrupt ${title}`);
  return { title };
}

// The Claude Code session record of the claude running in tmux session
// `title`'s pane (the pane's process or its child), or null.
async function paneSession(title) {
  const pane = Number((await run("tmux", ["display-message", "-p", "-t", `=${title}:`, "#{pane_pid}"])).stdout.trim());
  if (!Number.isInteger(pane) || pane <= 0) return null;
  const children = (await run("pgrep", ["-P", String(pane)])).stdout.split("\n").map(Number).filter(Boolean);
  const pids = new Set([pane, ...children]);
  return sessionRecords(configDirs()).find((r) => pids.has(r.pid)) ?? null;
}

// The tmux sessions with a Claude Code process in their pane, named at each
// join: the server's autostart starts a profile whose row still reads running
// while none lives here (the machine rebooted, the process died). MEASURED
// 2026-10-11: after an unexpected reboot every profile's row read running, so
// autostart skipped them all until the agent was restarted by hand. Null when
// tmux could not say, and the server changes nothing.
async function liveSeats() {
  const titles = tmuxNames(await run("tmux", ["list-sessions", "-F", "#{session_name}"]));
  if (!titles) return null;
  const live = [];
  for (const title of titles) if (await paneSession(title)) live.push(title);
  return live;
}

// Every seat's mode, read from its footer, reported to the server on change
// ("seat_modes"), so the apps show the mode a mod seat is really in: unlike a
// patched seat, it reports none itself. A pane with a dialog open is skipped
// (the dialog hides the footer); `reportedModes` is cleared on each join, as
// the server forgets them on a restart.
let reportedModes = {};
const MODE_SWEEP_MS = 10_000;

async function sweepModes() {
  if (ws?.readyState !== WebSocket.OPEN) return;
  const byPid = new Map(sessionRecords(configDirs()).map((r) => [r.pid, r]));
  const titles = (await run("tmux", ["list-sessions", "-F", "#{session_name}"])).stdout.split("\n").filter(Boolean);
  const changed = {};
  for (const title of titles) {
    const pane = Number((await run("tmux", ["display-message", "-p", "-t", `=${title}:`, "#{pane_pid}"])).stdout.trim());
    if (!Number.isInteger(pane) || pane <= 0) continue;
    const pids = [pane, ...(await run("pgrep", ["-P", String(pane)])).stdout.split("\n").map(Number).filter(Boolean)];
    if (!pids.some((p) => byPid.has(p))) continue;
    // A failed or empty capture says nothing: read as a footer it would be
    // "default", so it is skipped instead.
    const cap = await run("tmux", ["capture-pane", "-p", "-t", `=${title}:`]);
    const text = cap.code === 0 ? cap.stdout : "";
    if (!text.trim() || dialogOpen(text)) continue;
    const mode = footerMode(text);
    if (reportedModes[title] !== mode) changed[title] = reportedModes[title] = mode;
  }
  if (Object.keys(changed).length) send("seat_modes", { modes: changed });
}

// set_mode {title, mode}: switch a running seat's permission mode with
// Shift+Tab until its footer shows `mode`, as a person at its terminal would.
// The pane is addressed by its exact session ("=title:"), only while the seat
// is idle (its own session record says so) with no dialog open, and at most one
// full cycle is pressed: a mode not reached by then is not in its cycle.
async function setMode(args) {
  const title = await seatInRoots(args);
  const mode = args?.mode;
  if (!CYCLE.includes(mode)) throw new Refusal("bad_request", `mode must be one of ${CYCLE.join(", ")}`);
  const record = await paneSession(title);
  if (!record) throw new Refusal("not_found", `cannot find the Claude Code session running in ${title}`);
  if (record.status !== "idle") throw new Refusal("busy", `${title} is mid-turn; switch its mode when it is idle`);
  const pane = async () => (await run("tmux", ["capture-pane", "-p", "-t", `=${title}:`])).stdout;
  let now = await pane();
  if (dialogOpen(now)) throw new Refusal("busy", `${title} has a dialog open; answer it first`);
  for (let presses = 0; footerMode(now) !== mode; presses++) {
    if (presses >= CYCLE.length) throw new Refusal("not_allowed", `${mode} is not in ${title}'s Shift+Tab cycle (it stays ${footerMode(now)})`);
    const k = await run("tmux", ["send-keys", "-t", `=${title}:`, "BTab"]);
    if (k.code !== 0) throw new Refusal("error", `tmux send-keys failed: ${k.stderr.trim()}`);
    await new Promise((res) => setTimeout(res, 400));
    now = await pane();
  }
  log(`mode ${title}: ${mode}`);
  return { title, mode };
}

async function stopSeat(args) {
  const title = await seatInRoots(args);
  log(`stop ${title}`);
  const k = await run("tmux", ["kill-session", "-t", `=${title}`]);
  if (k.code !== 0) throw new Refusal("error", `tmux kill-session failed: ${k.stderr.trim()}`);
  spawned.delete(title);
  return { title };
}

// --- adopt (lib/adopt.mjs) ------------------------------------------------------

// Every config dir a seat on this machine may use: the machine's and each
// runtime's own (CLAUDE_CONFIG_DIR).
const configDirs = () => [cfg.claude_config_dir, ...Object.values(cfg.runtimes || {}).map((r) => r?.config_dir)]
  .filter((d) => typeof d === "string" && path.isAbsolute(d));

const pidAlive = (pid) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return e.code === "EPERM";
  }
};

// A process's start, written the way Claude Code writes procStart here.
async function processStart(pid) {
  if (process.platform === "linux") {
    try {
      return statStart(fs.readFileSync(`/proc/${pid}/stat`, "utf8"));
    } catch {
      return null;
    }
  }
  return (await run("ps", ["-o", "lstart=", "-p", String(pid)], { env: { ...process.env, TZ: "UTC" } })).stdout.trim();
}

// The config dir `runtime` keeps conversations in, or null for a runtime this
// machine does not have.
function runtimeConfigDir(runtime) {
  const r = cfg.runtimes?.[runtime];
  if (!r) return null;
  return typeof r.config_dir === "string" && path.isAbsolute(r.config_dir) ? r.config_dir : cfg.claude_config_dir;
}

// The seat's process, checked: alive, the same process the record was written
// for, inside the roots, not a runner's worker. Throws a Refusal otherwise.
async function adoptable({ session_ids, title, cwd }) {
  const m = matchSeat(sessionRecords(configDirs()), { sessionIds: session_ids || [], title, cwd }, pidAlive);
  if (m.none) throw new Refusal("not_found", m.none);
  if (m.several) throw new Refusal("several", m.several);
  const r = m.record;
  if (!sameStart(r.procStart, await processStart(r.pid)))
    throw new Refusal("process_changed", `pid ${r.pid} is no longer the process its record names; look again`);
  await resolveInRoots(r.cwd, roots);
  if (runnerWorker(title, runnerSlots((await run("ps", ["-axo", "args="])).stdout)))
    throw new Refusal("runner", `${title} is a worker of a cv-runner slot here; its runner stops and starts it`);
  return { record: r, matchedBy: m.matchedBy };
}

// locate_seat {session_ids, title, cwd, runtime}: what adopting would stop.
// `transcript` says whether `runtime` can resume the conversation.
async function locateSeat(args) {
  const { record: r, matchedBy } = await adoptable(args || {});
  const dir = args?.runtime ? runtimeConfigDir(args.runtime) : null;
  return {
    pid: r.pid, proc_start: r.procStart, tmux: r.tmux ?? null, status: r.status ?? null, version: r.version ?? null,
    matched_by: matchedBy, session_id: r.sessionId.toLowerCase(), cwd: r.cwd, name: r.name ?? null,
    transcript: dir ? Boolean(findTranscript(dir, r.cwd, r.sessionId)) : null,
  };
}

// release_seat {pid, proc_start, session_ids, title, cwd, runtime, force}:
// stop the seat's process so its profile can start, re-checking everything the
// preview showed. SIGTERM to that one pid; SIGKILL only with force. Its tmux
// session, if it outlives the process (a shell pane) and has the profile's
// name, is renamed so the profile can take the name. Refusals leave the
// process untouched.
async function releaseSeat(args) {
  const a = args || {};
  const { record: r } = await adoptable(a);
  if (r.pid !== a.pid || !sameStart(r.procStart, a.proc_start))
    throw new Refusal("process_changed", `the seat now runs as pid ${r.pid}, not the pid ${a.pid} the preview showed; look again`);
  const dir = runtimeConfigDir(a.runtime);
  if (!dir) throw new Refusal("not_allowed", `runtime ${a.runtime} is not configured here`);
  if (!findTranscript(dir, r.cwd, r.sessionId))
    throw new Refusal("not_found", `runtime ${a.runtime} keeps conversations in ${dir}, and ${r.sessionId} is not there; it would start a new conversation`);
  if (r.status === "busy" && a.force !== true) throw new Refusal("busy", `${a.title} is mid-turn; wait, or stop it anyway`);

  log(`adopt ${a.title}: stopping pid ${r.pid} (${r.version}, ${r.tmux || "no tmux"})`);
  process.kill(r.pid, "SIGTERM");
  const gone = async (ms) => {
    for (let t = 0; t < ms; t += 200) {
      if (!pidAlive(r.pid)) return true;
      await new Promise((res) => setTimeout(res, 200));
    }
    return !pidAlive(r.pid);
  };
  if (!(await gone(10_000))) {
    if (a.force !== true) throw new Refusal("busy", `pid ${r.pid} did not exit within 10 s of SIGTERM; stop it anyway to kill it`);
    process.kill(r.pid, "SIGKILL");
    if (!(await gone(5_000))) throw new Refusal("error", `pid ${r.pid} survived SIGKILL`);
  }
  // Its record goes with it; a stale one would make the next locate see a ghost.
  for (let t = 0; t < 2000 && fs.existsSync(r.file); t += 200) await new Promise((res) => setTimeout(res, 200));
  if (fs.existsSync(r.file)) fs.rmSync(r.file, { force: true });

  const old = tmuxSession(r.tmux);
  if (old && old === a.title && (await tmuxHas(old))) {
    const moved = `${old}-pre-adopt`;
    await run("tmux", ["rename-session", "-t", `=${old}`, moved]);
    log(`adopt ${a.title}: its old tmux session lives on as ${moved}`);
  }
  return { stopped: r.pid, session_id: r.sessionId.toLowerCase() };
}

// --- restart (lib/restart.mjs) ----------------------------------------------------------
//
// restart_seat {session_id, conversation_id?, title, fleet?, mode?, profile?, force?}:
// a running, idle seat is stopped cleanly and started again on the same
// conversation, in the same folder, under the same title, with what its
// process was started with (model, effort, every MCP config, its other options
// verbatim, its config dir, pooling and carried environment), on the
// machine's CURRENT runtime: picking up a new binary or mod is the point.
// A seat in tmux gets /exit typed into its pane; one in a plain terminal
// (not under tmux) gets SIGTERM, and comes back in tmux: adopted into the
// seats this agent runs. A profile's seat (`profile`: its start_profile
// args) is started by its profile. The seat is found by its conversation id
// only, never by its name. restart_plan is the same without stopping.

const STOP_WAIT_MS = 20_000;
const RETRY_MS = 3_000;
const MIN_IDLE_TMUX_MS = 60_000;
// Unsent text in a plain terminal's prompt cannot be seen: such a seat must
// have been idle longer.
const MIN_IDLE_TERMINAL_MS = 300_000;

// A process's exact argv and environment: /proc on Linux, KERN_PROCARGS2 on
// macOS (ps joins argv with spaces, so a space inside an argument is lost).
async function procLaunch(pid) {
  try {
    if (process.platform === "linux") {
      const split = (f) => fs.readFileSync(`/proc/${pid}/${f}`, "utf8").split("\0").filter(Boolean);
      return { argv: split("cmdline"), env: split("environ") };
    }
    const r = await run("python3", [new URL("./lib/procargs.py", import.meta.url).pathname, String(pid)]);
    if (r.code === 0) return JSON.parse(r.stdout);
  } catch {}
  throw new Refusal("error", `cannot read pid ${pid}'s command line and environment${process.platform === "darwin" ? " (needs python3)" : ""}; restart it by hand`);
}

// The pane a record's "session:@window.%pane" names.
const recordPane = (tmux) => (typeof tmux === "string" && tmux.includes("%") ? tmux.slice(tmux.lastIndexOf("%")) : null);

// Why the seat must not be stopped now, or null: its record idle long enough;
// in tmux, no dialog and nothing typed in its prompt.
async function notIdle(r, title) {
  const pane = recordPane(r.tmux);
  const problem = idleProblem(r, Date.now(), pane ? MIN_IDLE_TMUX_MS : MIN_IDLE_TERMINAL_MS);
  if (problem) return `${title}: ${problem}`;
  if (pane) {
    const cap = await run("tmux", ["capture-pane", "-p", "-e", "-t", pane]);
    if (cap.code !== 0) return `${title}: its pane could not be read`;
    if (dialogOpen(cap.stdout.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, ""))) return `${title} has a dialog open`;
    const unsent = unsentPrompt(cap.stdout);
    if (unsent === null) return `${title}'s prompt is not in view`;
    if (unsent) return `${title} has text typed in its prompt, not sent`;
  }
  return null;
}

// Everything restart_seat would do, checked: the seat's record, how it would
// come back, and the names (never values) of what it gets.
async function restartPlan(a) {
  const title = checkStopTitle(a);
  const ids = [a.session_id, a.conversation_id].filter((s) => typeof s === "string");
  if (!ids.length) throw new Refusal("bad_request", "session_id is required: a seat is found by its conversation, never by its name");
  const m = matchSeat(sessionRecords(configDirs()), { sessionIds: ids }, pidAlive);
  if (m.none) throw new Refusal("not_found", `${title}: ${m.none}`);
  if (m.several) throw new Refusal("several", `${title}: ${m.several}`);
  const r = m.record;
  if (!sameStart(r.procStart, await processStart(r.pid))) throw new Refusal("process_changed", `pid ${r.pid} is no longer the process its record names; look again`);
  await resolveInRoots(r.cwd, roots);
  if (runnerWorker(title, runnerSlots((await run("ps", ["-axo", "args="])).stdout)))
    throw new Refusal("runner", `${title} is a worker of a cv-runner slot here; its runner stops and starts it`);
  // force skips this as it skips restart_seat's re-check below: the plan is
  // checked first, so a forced restart of a busy seat (the case "Restart
  // anyway" exists for) was refused here as busy. MEASURED 2026-11-10:
  // norgips-pm, mid-turn, "it is busy" with force set.
  if (a.force !== true) {
    const busy = await notIdle(r, title);
    if (busy) throw new Refusal("busy", busy);
  }

  const inTmux = Boolean(recordPane(r.tmux));
  const rt = SPAWN_RUNTIME;
  const base = { title, record: r, inTmux, action: inTmux ? "restart" : "adopt", old_version: r.version ?? null };
  // Its tmux session, which the stop closes: the new seat may take its name.
  const freeing = inTmux ? tmuxSession(r.tmux) : null;
  // A dry run's count of places taken by the seats planned before this one.
  const taking = Number.isInteger(a.taking) && a.taking > 0 ? a.taking : 0;

  if (a.profile) {
    const configDir = runtimeConfigDir(a.profile.runtime);
    if (!configDir || !findTranscript(configDir, r.cwd, r.sessionId))
      throw new Refusal("not_found", `${title}'s profile runs in a config dir without this conversation; it would start a new one`);
    const l = await profileLaunch({ ...a.profile, resume: r.sessionId, resume_policy: "fixed" });
    await startPreflight({ title: l.p.name, dir: l.p.dir, sessionId: l.sessionId, configDir: l.configDir, bin: l.p.bin, paced: false, replacing: title, freeing, taking });
    return { ...base, via: "profile", target_version: cfg.runtimes?.[a.profile.runtime]?.version ?? null,
             argvNames: [], envNames: [], carried: [], dropped: [],
             manual: resumeCommand({ cwd: l.p.dir, configDir: l.p.configDir, bin: l.p.bin || "claude", sessionId: r.sessionId }),
             start: () => launchProfile(l, { paced: false, replacing: title }) };
  }

  const { argv, env } = await procLaunch(r.pid);
  const cl = readClaudeArgv(argv);
  if (cl.refuse) throw new Refusal("not_allowed", `${title}: ${cl.refuse}`);
  const ce = readClaudeEnv(env);
  const configDir = ce.configDir || r.configDir;
  if (!findTranscript(configDir, r.cwd, r.sessionId))
    throw new Refusal("not_found", `${title}'s conversation is not in ${configDir}; it would start a new one`);
  let tokenFile = null;
  if (ce.oauthToken && rt?.oauthTokenFile) {
    try {
      if (fs.readFileSync(rt.oauthTokenFile, "utf8").trim() === ce.oauthToken.trim()) tokenFile = rt.oauthTokenFile;
    } catch {}
  }
  const b = rebuildArgs(cl, ce, { live: MODE_OK(a.mode) ? a.mode : null, fleet: a.fleet, tokenFile, loginFile: rt?.oauthTokenFile ?? null, poolDefault: rt?.pooled === true });
  const bin = rt?.bin || cfg.bin || "claude";
  await startPreflight({ title, dir: r.cwd, sessionId: r.sessionId, configDir, bin, paced: false, replacing: title, freeing, taking });
  return { ...base, via: "spawn", target_version: rt ? (cfg.runtimes?.[rt.name]?.version ?? null) : null,
           argvNames: b.argvNames, envNames: b.envNames, carried: b.carried, dropped: b.dropped,
           manual: resumeCommand({ cwd: r.cwd, configDir: ce.configDir, bin, sessionId: r.sessionId }),
           start: () => startSeat({ dir: r.cwd, title, mode: b.mode, sessionId: r.sessionId, bin, extra: b.extra, configDir, carryEnv: ce.carry, paced: false, replacing: title }) };
}

const MODE_OK = (m) => typeof m === "string" && CYCLE.includes(m);

// What a plan says to the server (names, never values).
// takes_place: restarted, it takes a new place under max_seats (this agent
// did not start it).
const publicPlan = (p) => ({ title: p.title, action: p.action, via: p.via, pid: p.record.pid, tmux: p.inTmux, old_version: p.old_version,
  takes_place: !spawned.has(p.title),
  target_version: p.target_version, argv: p.argvNames, env: p.envNames, carried: p.carried, dropped: p.dropped });

async function restartSeat(a) {
  const plan = await restartPlan(a);
  const r = plan.record;
  // Re-checked right before the stop, from the record as it is now.
  let now;
  try {
    now = { ...r, ...JSON.parse(fs.readFileSync(r.file, "utf8")) };
  } catch {
    throw new Refusal("process_changed", `${plan.title}'s session record went away; look again`);
  }
  // force (the app's "Restart anyway", one seat, operator 2026-11-05): no idle
  // check. Its running turn, background tasks, an open dialog or unsent prompt
  // text are lost; the conversation comes back all the same.
  const force = a.force === true;
  if (!force) {
    const busy = await notIdle(now, plan.title);
    if (busy) throw new Refusal("busy", busy);
  }

  const gone = async (ms) => {
    for (let t = 0; t < ms; t += 200) {
      if (!pidAlive(r.pid)) return true;
      await new Promise((res) => setTimeout(res, 200));
    }
    return !pidAlive(r.pid);
  };
  log(`restart ${plan.title}: ${force ? "FORCED, " : ""}stopping pid ${r.pid} (${r.version ?? "?"}, ${plan.inTmux ? `tmux ${r.tmux}` : "a plain terminal"})`);
  // A busy prompt does not take a typed /exit; a forced stop is a SIGTERM,
  // which Claude Code ends cleanly on (its conversation is saved).
  if (plan.inTmux && !force) {
    const k = await run("tmux", ["send-keys", "-t", recordPane(r.tmux), "/exit", "Enter"]);
    if (k.code !== 0) throw new Refusal("error", `tmux send-keys failed: ${k.stderr.trim()}`);
  } else {
    process.kill(r.pid, "SIGTERM");
  }
  let killed = false;
  if (!(await gone(STOP_WAIT_MS))) {
    killed = true;
    process.kill(r.pid, plan.inTmux ? "SIGTERM" : "SIGKILL");
    if (!(await gone(10_000))) {
      process.kill(r.pid, "SIGKILL");
      if (!(await gone(5_000))) throw new Refusal("error", `pid ${r.pid} survived SIGKILL; ${plan.title} was not restarted`);
    }
    log(`restart ${plan.title}: pid ${r.pid} did not exit within ${STOP_WAIT_MS / 1000} s, so it was killed`);
  }
  for (let t = 0; t < 2000 && fs.existsSync(r.file); t += 200) await new Promise((res) => setTimeout(res, 200));
  if (fs.existsSync(r.file)) fs.rmSync(r.file, { force: true });
  // Its tmux session may outlive claude as a shell: closed, so the title is free.
  const session = tmuxSession(r.tmux);
  if (session && (await tmuxHas(session)) && !(await paneSession(session))) await run("tmux", ["kill-session", "-t", `=${session}`]);

  // Everything was checked before the stop. Should the start fail anyway, it
  // is tried once more; a seat left down says so, with how to bring it back
  // (not_restarted: the server ends its row).
  let why = null;
  for (let attempt = 1; attempt <= 2; attempt++) {
    try {
      if (await tmuxHas(plan.title)) throw new Refusal("bad_request", `a tmux session named ${plan.title} is still there`);
      await plan.start();
      why = null;
      break;
    } catch (e) {
      why = e instanceof Refusal ? e.message : String(e.message || e);
      log(`restart ${plan.title}: start ${attempt} of 2 failed: ${why}`);
      if (attempt === 1) await new Promise((res) => setTimeout(res, RETRY_MS));
    }
  }
  if (why) throw new Refusal("not_restarted", `${plan.title} was STOPPED, and did not start again (tried twice): ${why}. Bring it back with: ${plan.manual}`);
  const note = [
    killed ? `it did not exit within ${STOP_WAIT_MS / 1000} s and was killed` : null,
    plan.inTmux ? null : "the old terminal window is left showing the exited claude",
  ].filter(Boolean).join("; ") || null;
  log(`restart ${plan.title}: ${plan.action === "adopt" ? "adopted into tmux" : "started again"} on ${plan.target_version ?? "the default runtime"}`);
  return { ...publicPlan(plan), stopped: r.pid, killed, session_id: r.sessionId.toLowerCase(), note };
}

// --- safe reboot (lib/reboot.mjs) ------------------------------------------------------
//
// prepare_reboot {}: write down every seat and runner slot as the PREPARED
//   list; answers its summary (names and flags, never a value).
// reopen_seats {taken_at?}: start again what the recoverable list (an
//   unexpected reboot's) holds; `taken_at`, when given, must be the list the
//   app showed. Answers each seat's and runner's outcome.
// reboot_status {}: what the join reports as "reboot".
// After a prepared reboot the agent reopens by itself, before it connects.

const REBOOT_DIR = path.join(os.homedir(), ".claudiverse", "reboot");
const rebootStore = listStore(REBOOT_DIR);
const ROLLING_MS = 60_000;

// The machine's boot, in ms since the epoch, or null.
async function bootTime() {
  if (process.platform === "linux") {
    try {
      return linuxBootTime(fs.readFileSync("/proc/stat", "utf8"));
    } catch {
      return null;
    }
  }
  const r = await run("sysctl", ["-n", "kern.boottime"]);
  return r.code === 0 ? darwinBootTime(r.stdout) : null;
}

// Every pid's start, as processStart reads one, in one `ps` on macOS: the
// rolling list reads them every minute.
async function processStarts(pids) {
  const out = new Map();
  if (process.platform === "linux") {
    for (const pid of pids) out.set(pid, await processStart(pid));
    return out;
  }
  const r = await run("ps", ["-axo", "pid=,lstart="], { env: { ...process.env, TZ: "UTC" } });
  for (const line of r.stdout.split("\n")) {
    const m = line.match(/^\s*(\d+)\s+(.+?)\s*$/);
    if (m) out.set(Number(m[1]), m[2]);
  }
  return out;
}

// A process's argv and environment never change, so they are read once per
// process (pid and start), not every minute: on macOS each read is a python3.
const launchCache = new Map();
async function cachedLaunch(pid, start) {
  const key = `${pid}:${start}`;
  if (!launchCache.has(key)) launchCache.set(key, await procLaunch(pid));
  return launchCache.get(key);
}

// A runner's working folder: /proc on Linux, lsof on macOS.
async function processCwd(pid) {
  if (process.platform === "linux") {
    try {
      return fs.readlinkSync(`/proc/${pid}/cwd`);
    } catch {
      return null;
    }
  }
  const r = await run("lsof", ["-a", "-p", String(pid), "-d", "cwd", "-Fn"]);
  const line = r.stdout.split("\n").find((l) => l.startsWith("n/"));
  return line ? line.slice(1) : null;
}

// The runtime token file holding exactly `token`, as restart_seat matches a
// seat's login: a token in no known file is never written down by the list's
// start (it comes back on its config dir's own login).
function tokenFileFor(token) {
  for (const r of Object.values(cfg.runtimes || {})) {
    const f = r?.oauth_token_file;
    if (typeof f !== "string" || !path.isAbsolute(f)) continue;
    try {
      if (fs.readFileSync(f, "utf8").trim() === token.trim()) return f;
    } catch {}
  }
  return null;
}

async function rebootListOf(kind) {
  const starts = new Map();
  const boot = await bootTime();
  return takeList(kind, {
    records: () => sessionRecords(configDirs()),
    processStarts: async (pids) => {
      const m = await processStarts(pids);
      for (const [k, v] of m) starts.set(k, v);
      return m;
    },
    alive: pidAlive,
    ps: async () => (await run("ps", ["-axo", "pid=,args="])).stdout,
    launch: async (pid) => {
      if (!starts.has(pid)) starts.set(pid, (await processStarts([pid])).get(pid) ?? null);
      return cachedLaunch(pid, starts.get(pid));
    },
    cwd: processCwd,
    paneSession: async (pane) => {
      const r = await run("tmux", ["display-message", "-p", "-t", pane, "#{session_name}"]);
      return r.code === 0 ? r.stdout.trim() : null;
    },
    tmuxSessions: async () => tmuxNames(await run("tmux", ["list-sessions", "-F", "#{session_name}"])),
    inRoots: async (dir) => resolveInRoots(dir, roots).then(() => null, (e) => e.message),
    liveMode: (title) => reportedModes[title] ?? null,
    counted: (title) => spawned.has(title),
    tokenFileFor,
    loginFile: SPAWN_RUNTIME?.oauthTokenFile ?? null,
    defaultBin: SPAWN_RUNTIME?.bin || cfg.bin || "claude",
    host: cfg.name,
    version: VERSION,
    now: () => Date.now(),
    bootTime: boot,
  });
}

// The rolling list: every minute, written only when it changed. Stopped on
// SIGTERM: at a shutdown the seats are being killed around the agent, and a
// list taken then would hold half of them.
let rollingStopped = false;
let rollingBusy = false;
async function rollingPass() {
  if (rollingStopped || rollingBusy) return;
  rollingBusy = true;
  try {
    const list = await rebootListOf("rolling");
    // Pids gone since: their launches are not read again.
    const live = new Set([...list.seats.map((s) => s.pid), ...list.runners.map((r) => r.pid)]);
    for (const k of launchCache.keys()) if (!live.has(Number(k.split(":")[0]))) launchCache.delete(k);
    if (!rollingStopped && rollingStep(rebootStore, list)) log(`reboot list: ${list.seats.length} seats, ${list.runners.length} runners`);
  } catch (e) {
    log("reboot list failed:", e.message);
  } finally {
    rollingBusy = false;
  }
}

let reopening = null; // the list being reopened now (one at a time)

function rebootStatus() {
  const now = Date.now();
  const rec = rebootStore.read("recoverable");
  const prep = rebootStore.read("prepared");
  const last = rebootStore.read("reopened");
  return {
    recoverable: offered(rec, now) ? rebootBrief(rec) : null,
    prepared: prep ? rebootBrief(prep) : null,
    last_reopen: last ? { ...last, format: undefined, checked_at: undefined } : null,
    reopening: reopening ? rebootBrief(reopening) : null,
  };
}

const sendRebootStatus = () => send("reboot_status", rebootStatus());

async function prepareReboot() {
  const list = await rebootListOf("prepared");
  rebootStore.write("prepared", list);
  log(`prepared a reboot: ${list.seats.length} seats (${list.seats.filter((x) => x.busy).length} mid-turn), ${list.runners.length} runners, ${list.workers} runner workers left to their runners`);
  sendRebootStatus();
  return rebootSummary(list);
}

// Reopen `list`, already consumed (in reopening.json): never twice.
async function reopenNow(list) {
  reopening = list;
  log(`reopening the ${list.kind} list from ${new Date(list.taken_at).toISOString()}: ${list.seats.length} seats, ${list.runners.length} runners`);
  try {
    const results = await reopenList(list, {
      tmuxHas,
      inRoots: async (dir) => resolveInRoots(dir, roots).then(() => null, (e) => e.message),
      transcript: (configDir, dir, id) => Boolean(findTranscript(configDir, dir, id)),
      // reopen() asks for it unpaced and outside the cap: these seats ran
      // before. A seat this agent had started counts again; one started by
      // hand does not.
      startSeat,
      runnerRunning: async (slot) => runnerProcesses((await run("ps", ["-axo", "pid=,args="])).stdout).some((p) => p.slot === slot),
      writeEnvFile: (slot, text) => {
        const dir = path.join(REBOOT_DIR, "env");
        fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
        const f = path.join(dir, `${slot}.${process.pid}.env`);
        fs.writeFileSync(f, text, { mode: 0o600 });
        fs.chmodSync(f, 0o600);
        return f;
      },
      removeFile: (f) => fs.rmSync(f, { force: true }),
      run,
      sleep: (ms) => new Promise((res) => setTimeout(res, ms)),
    });
    const report = reopenReport(list, results, Date.now());
    rebootStore.write("reopened", report);
    rebootStore.remove("reopening");
    for (const x of [...results.seats, ...results.runners]) if (x.outcome !== "started") log(`reopen ${x.title || x.slot}: ${x.outcome}: ${x.reason}`);
    log(`reopened: seats ${JSON.stringify(report.counts.seats)}, runners ${JSON.stringify(report.counts.runners)}`);
    return report;
  } finally {
    reopening = null;
  }
}

async function reopenSeats(a) {
  if (reopening) throw new Refusal("busy", "a reopen is already running here");
  const list = rebootStore.read("recoverable");
  if (!offered(list, Date.now())) throw new Refusal("not_found", "there is no recoverable list here (none, or older than a day)");
  if (a?.taken_at != null && a.taken_at !== new Date(list.taken_at).toISOString())
    throw new Refusal("process_changed", "the recoverable list is not the one you saw; look again");
  rebootStore.move("recoverable", "reopening");
  try {
    return await reopenNow(list);
  } finally {
    sendRebootStatus();
  }
}

// At start: was the machine rebooted since a list was taken? A prepared
// list is reopened here, before the agent connects; an unexpected reboot's
// is only offered. Then the rolling list starts.
async function rebootAtStart() {
  const boot = await bootTime();
  if (!boot) log("cannot read this machine's boot time: no reboot list is reopened or offered");
  try {
    const c = boot ? bootCheck(rebootStore, { bootTime: boot, now: Date.now() }) : { action: "none", notes: [] };
    for (const n of c.notes) log(`reboot: ${n}`);
    if (c.action === "reopen") await reopenNow(c.list);
  } catch (e) {
    log("reboot check failed:", e.message);
  }
  setInterval(rollingPass, ROLLING_MS);
  setTimeout(rollingPass, 5_000);
}

process.on("SIGTERM", () => {
  rollingStopped = true;
  process.exit(0);
});

// The desktop's whitelist edits. The config file is the record, and the
// watcher below re-joins with the new list, so the app sees the change.
async function remoteRoots(op, args) {
  const c = readJson();
  if (op === "add_root" && c.allow_remote_roots !== true)
    throw new Refusal("not_allowed", `${cfg.name} does not accept folders from the desktop (set "allow_remote_roots": true in its config)`);
  if (typeof args?.path !== "string" || !path.isAbsolute(args.path)) throw new Refusal("bad_request", "path must be an absolute folder path");
  const r = op === "add_root" ? await addRoot(c, args.path) : await removeRoot(c, args.path);
  if (r.changed) {
    writeJson(r.config);
    log(`${op} ${args.path} (from the desktop)`);
    await applyRoots(r.roots);
    rejoinSoon(); // after this reply is sent, so the server's list updates
  }
  return { roots };
}

// --- Claude Code versions (runtime_*) ------------------------------------------------

// Read fresh each time, like allow_remote_roots: the flag is the machine's.
function updatesAllowed() {
  try {
    return readJson().allow_remote_updates === true;
  } catch {
    return false;
  }
}

function runtimeList() {
  refreshRuntimeVersions();
  const links = Object.entries(cfg.runtimes || {})
    .filter(([name, r]) => r?.bin === linkPath(runtimesDir, name))
    .map(([name, r]) => ({ name, version: r.version ?? null }));
  return { dir: runtimesDir, installed: installedRuntimes(runtimesDir), linked: links, allow_remote_updates: updatesAllowed() };
}

let installing = null; // one install at a time: each is a ~120 MB download
async function runtimeInstall(a) {
  if (!updatesAllowed()) throw new Refusal("not_allowed", `this machine's config does not allow remote updates ("allow_remote_updates")`);
  if (installing) throw new Refusal("busy", `already installing ${installing}`);
  installing = String(a?.version);
  try {
    return await installRuntime({ version: a?.version, dir: runtimesDir, log });
  } catch (e) {
    throw e instanceof RuntimeError ? new Refusal(e.code, e.message) : e;
  } finally {
    installing = null;
  }
}

// Only a runtime whose bin IS its current link: switching a link nothing
// starts from would report a version no seat gets.
function runtimeActivate(a) {
  if (!updatesAllowed()) throw new Refusal("not_allowed", `this machine's config does not allow remote updates ("allow_remote_updates")`);
  const name = a?.runtime;
  if (cfg.runtimes?.[name]?.bin !== linkPath(runtimesDir, name))
    throw new Refusal("not_allowed", `runtime ${name} does not start from ${linkPath(runtimesDir, name)}; switching that link would change nothing`);
  let r;
  try {
    r = activateRuntime({ runtime: name, version: a?.version, dir: runtimesDir });
  } catch (e) {
    throw e instanceof RuntimeError ? new Refusal(e.code, e.message) : e;
  }
  log(`runtime ${name}: current -> ${r.version} (was ${r.previous ?? "nothing"})`);
  if (refreshRuntimeVersions()) rejoinSoon(); // the server's target version
  return r;
}

async function handle(op, args) {
  if (op === "add_root" || op === "remove_root") return remoteRoots(op, args);
  if (op === "runtime_list") return runtimeList();
  if (op === "runtime_install") return runtimeInstall(args);
  if (op === "runtime_activate") return runtimeActivate(args);
  if (op === "ls") return listDirs(args?.path || "", roots);
  if (op === "spawn") return startPlain(await checkSpawn(args || {}, roots, undefined, PI));
  if (op === "resume") return startPlain(await checkResume(args || {}, roots));
  if (op === "start_profile") return startProfile(args || {});
  if (op === "stop") return stopSeat(args || {});
  if (op === "set_mode") return setMode(args);
  if (op === "locate_seat") return locateSeat(args);
  if (op === "release_seat") return releaseSeat(args);
  if (op === "interrupt") return interruptSeat(args || {});
  if (op === "restart_plan") return publicPlan(await restartPlan(args || {}));
  if (op === "restart_seat") return restartSeat(args || {});
  if (op === "prepare_reboot") return prepareReboot();
  if (op === "reopen_seats") return reopenSeats(args || {});
  if (op === "reboot_status") return rebootStatus();
  throw new Refusal("bad_request", `unknown op ${op}`);
}

// --- the channel (Phoenix V2 protocol: [join_ref, ref, topic, event, payload]) ---

const topic = `host:${cfg.name}`;

// Re-join (close; "close" reconnects) so the server gets the current roots
// and remote_roots flag in the join payload.
function rejoinSoon() {
  setTimeout(() => ws?.close(), 200);
}
let ws = null;
let ref = 0;
let joinRef = null;
let heartbeat = null;
let backoff = 2000;

function send(event, payload, jr = joinRef, t = topic) {
  if (ws?.readyState === WebSocket.OPEN) ws.send(JSON.stringify([jr, String(++ref), t, event, payload]));
}

// A push the server replies to (phx_reply with the push's ref): its response,
// or a rejection on refusal, timeout or disconnect. The reply is handed back
// as is and never logged (pool_tokens carries access tokens).
const awaiting = new Map(); // ref -> { resolve, reject, timer }
function ask(event, payload, timeoutMs = 30_000) {
  if (ws?.readyState !== WebSocket.OPEN || !joinRef) return Promise.reject(new Error("not connected"));
  const r = String(++ref);
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      awaiting.delete(r);
      reject(new Error(`no reply to ${event} in ${timeoutMs / 1000} s`));
    }, timeoutMs);
    awaiting.set(r, { resolve, reject, timer });
    ws.send(JSON.stringify([joinRef, r, topic, event, payload]));
  });
}

function connect() {
  const url = cfg.server.replace(/^http/, "ws").replace(/\/$/, "") + `/socket/websocket?vsn=2.0.0&token=${encodeURIComponent(cfg.host_token)}`;
  ws = new WebSocket(url);

  ws.addEventListener("open", async () => {
    backoff = 2000;
    joinRef = String(++ref);
    const jr = joinRef;
    const live = await liveSeats().catch(() => null);
    const prompts = await piSystemPrompts();
    // A socket that closed or rejoined meanwhile is not this join's.
    if (jr !== joinRef || ws?.readyState !== WebSocket.OPEN) return;
    joinedPrompts = JSON.stringify(prompts);
    ws.send(JSON.stringify([joinRef, joinRef, topic, "phx_join", { roots, version: VERSION, remote_roots: remoteAllowed(), ...machineChoices(cfg, readCatalog()), spawn: spawnChoices(SPAWN_RUNTIME, cfg.runtimes?.[SPAWN_RUNTIME?.name]?.version, PI, prompts ?? []), ...(live ? { live_seats: live } : {}), reboot: rebootStatus() }]));
    clearInterval(heartbeat);
    heartbeat = setInterval(() => send("heartbeat", {}, null, "phoenix"), 30_000);
  });

  ws.addEventListener("message", async (msg) => {
    let frame;
    try {
      frame = JSON.parse(msg.data);
    } catch {
      return;
    }
    const [, , t, event, payload] = frame;
    if (t !== topic) return;

    // A reply to ask(): before the join's own, whose error branch logs the payload.
    if (event === "phx_reply" && awaiting.has(frame[1])) {
      const w = awaiting.get(frame[1]);
      awaiting.delete(frame[1]);
      clearTimeout(w.timer);
      if (payload?.status === "ok") w.resolve(payload.response);
      else w.reject(new Error(`refused: ${payload?.response?.reason || payload?.status || "no status"}`));
    } else if (event === "phx_reply" && payload?.status === "ok" && frame[1] === joinRef) {
      log(`online as ${topic} (roots: ${roots.join(", ")})`);
      reportedModes = {};
      poolSync?.syncOnce();
    } else if (event === "phx_reply" && payload?.status === "error") {
      log(`join refused: ${JSON.stringify(payload.response)} — check host_token and name`);
    } else if (event === "phx_close" || event === "phx_error") {
      ws.close();
    } else if (event === "request") {
      const { request_id, op, args } = payload || {};
      try {
        send("reply", { request_id, ok: true, result: await handle(op, args) });
      } catch (e) {
        const code = e instanceof Refusal ? e.code : "error";
        if (!(e instanceof Refusal)) log(`error in ${op}:`, e);
        send("reply", { request_id, ok: false, code, error: e.message, ...(e?.path ? { path: e.path } : {}) });
      }
    }
  });

  ws.addEventListener("close", () => {
    clearInterval(heartbeat);
    for (const [r, w] of awaiting) {
      clearTimeout(w.timer);
      w.reject(new Error("disconnected"));
      awaiting.delete(r);
    }
    log(`disconnected; reconnecting in ${backoff / 1000} s`);
    setTimeout(connect, backoff);
    backoff = Math.min(backoff * 2, 30_000);
  });

  ws.addEventListener("error", () => {}); // "close" follows and reconnects
}

// The whitelist can grow while running: re-read it, and on a change re-join
// so the server (and the app) get the new list. Polling, not fs.watch: an
// editor's save-by-rename would silently end an fs.watch watcher.
let joinedRemote = remoteAllowed();
fs.watchFile(CONFIG_PATH, { interval: 2000 }, async () => {
  let list;
  try {
    list = readJson().roots || [];
  } catch (e) {
    log(`config unreadable, keeping the current whitelist: ${e.message}`);
    return;
  }
  const before = JSON.stringify(roots);
  await applyRoots(list);
  const remote = remoteAllowed();
  if (JSON.stringify(roots) !== before || remote !== joinedRemote) {
    joinedRemote = remote;
    log(`whitelist changed: ${roots.join(", ") || "(empty)"}; remote folders ${remote ? "allowed" : "not allowed"}; re-joining`);
    ws?.close();
  }
});

// A current link switched by hand (node lib/runtimes.mjs activate ...): re-join
// so the server's target version for restarts follows it.
setInterval(() => {
  if (refreshRuntimeVersions()) {
    log(`runtime versions now ${Object.entries(cfg.runtimes || {}).map(([n, r]) => `${n} ${r?.version ?? "?"}${r?.mod_version ? ` (mod ${r.mod_version})` : ""}`).join(", ")}; re-joining`);
    ws?.close();
  }
}, 5000);

// The pi system prompts a New seat may pick (pi.system_prompts_dir), read
// fresh; null when the folder could not be read (logged): the join then
// offers none, and the re-scan below keeps what was offered until a read
// succeeds. A spawn checks its choice against the folder itself (checkSpawn).
async function piSystemPrompts() {
  if (!PI) return [];
  try {
    return await listSystemPrompts(PI.systemPromptsDir);
  } catch (e) {
    log(`cannot list pi system prompts in ${PI.systemPromptsDir}: ${e.message}`);
    return null;
  }
}

// Prompts added or removed while the agent runs: re-join so the app's
// New-seat list follows the folder. Polling, as for the config above.
let joinedPrompts = null;
let scanningPrompts = false;
if (PI) {
  setInterval(async () => {
    if (scanningPrompts || joinedPrompts === null || ws?.readyState !== WebSocket.OPEN) return;
    scanningPrompts = true;
    try {
      const now = await piSystemPrompts();
      if (now && JSON.stringify(now) !== joinedPrompts) {
        log(`pi system prompts now ${now.join(", ") || "(none)"}; re-joining`);
        joinedPrompts = null; // once: the next join sets it again
        ws?.close();
      }
    } finally {
      scanningPrompts = false;
    }
  }, 10_000);
}

// A catalog edit changes what profiles may choose here: re-join so the
// server's host list (the desktop's menus) shows it.
fs.watchFile(cfg.mcp_catalog, { interval: 2000 }, () => {
  log(`MCP catalog changed: ${machineChoices(cfg, readCatalog()).mcp.join(", ") || "(none)"}; re-joining`);
  ws?.close();
});

// The local relay (opt-in): loopback only, so nothing on the network reaches it.
let poolSync = null;
if (Number.isInteger(cfg.relay_port) && cfg.relay_port > 0) {
  // A pool-only plain session's login when a request must go direct (relay.mjs):
  // the config's "relay_fallback_token_file", read at use so a renewed token counts.
  const fallbackToken = () => {
    if (!cfg.relay_fallback_token_file) return null;
    try {
      return fs.readFileSync(cfg.relay_fallback_token_file.replace(/^~(?=\/)/, os.homedir()), "utf8").trim() || null;
    } catch {
      return null;
    }
  };
  const relay = createRelay({ server: cfg.server.replace(/\/$/, ""), token: cfg.seat_token, machine: cfg.name, fallbackToken, log });
  relay.on("error", (e) => log(`relay: cannot listen on 127.0.0.1:${cfg.relay_port}: ${e.message}`));
  relay.listen(cfg.relay_port, "127.0.0.1", () => log(`relay: listening on 127.0.0.1:${cfg.relay_port}`));
  // The pool's current access tokens, for when the server cannot serve a
  // request: pulled on every join (above) and every "relay_pool_sync_s".
  // 🔴 EXPLICIT OPT-IN, "relay_pool_sync": true, and the server's own
  // CV_POOL_TOKEN_HOSTS allowlist decides as well (this file is writable by
  // anything running as this user, so the server's check is the guard; this
  // flag keeps an un-chosen host from even asking). Without it the relay still
  // relays, and falls back to the fallback token or the session's own login.
  if (cfg.relay_pool_sync === true) {
    const everyS = Number.isFinite(cfg.relay_pool_sync_s) && cfg.relay_pool_sync_s >= 30 ? cfg.relay_pool_sync_s : 300;
    poolSync = createPoolSync({ pull: () => ask("pool_tokens", {}), relay, everyMs: everyS * 1000, log });
    poolSync.start();
  } else {
    log("relay: pool sync off (relay_pool_sync is not true): no pool tokens are pulled to this machine");
  }
}

// Worktree upkeep (lib/worktrees.mjs): on unless "worktrees": {"enabled": false}.
// cv-worktree lives beside cv-spawn; without it there is nothing to run.
const wtCfg = { enabled: true, every_min: 60, idle_min: 30, ...(cfg.worktrees || {}) };
const wtTool = path.join(path.dirname(cfg.cv_spawn), "cv-worktree.mjs");
if (wtCfg.enabled && fs.existsSync(wtTool)) {
  let upkeep = false;
  const pass = async () => {
    if (upkeep) return;
    upkeep = true;
    try {
      const repos = wtCfg.repos || discoverRepos(cfg.roots);
      await maintainWorktrees({ tool: wtTool, repos, idleMin: wtCfg.idle_min, reportFile: path.join(os.homedir(), ".claudiverse", "worktrees.json"), log });
    } catch (e) {
      log("worktree upkeep failed:", e.message);
    } finally {
      upkeep = false;
    }
  };
  // First pass a few minutes in: never on top of a restart's own work.
  setTimeout(pass, 5 * 60_000);
  setInterval(pass, wtCfg.every_min * 60_000);
} else if (wtCfg.enabled) {
  log(`worktree upkeep off: ${wtTool} not found`);
}

log(`claudiverse host agent ${VERSION}: ${cfg.name} -> ${cfg.server}`);
await rebootAtStart();
connect();
// One sweep at a time: a slow tmux never stacks them.
let sweeping = false;
setInterval(async () => {
  if (sweeping) return;
  sweeping = true;
  try {
    await sweepModes();
  } catch (e) {
    log("mode sweep failed:", e.message);
  } finally {
    sweeping = false;
  }
}, MODE_SWEEP_MS);
