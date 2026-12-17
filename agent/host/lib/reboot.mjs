// Safe reboot (operator 2026-11-10): "all seats currently running is queued
// for reopening after reboot, ignoring the 1 seat every 10 seconds, and not
// adopting them into profiles". What runs on this machine is written down —
// every Claude Code seat with what restart_seat would need to start it again
// on its own conversation, and every cv-runner slot with its exact argv,
// folder and environment — so it can come back after a reboot.
//
// Two lists, in ~/.claudiverse/reboot/ (0700; each file 0600 and written
// whole by rename: they hold the runners' environment, a seat token among it):
//   rolling.json  — taken every minute, rewritten only when it changed (its
//                   mtime is touched otherwise, so its age is when it was last
//                   known true): what an UNEXPECTED reboot or a power loss is
//                   recovered from;
//   prepared.json — taken when the operator presses Prepare reboot.
// At the agent's start, a list taken before the machine's boot is a reboot's:
//   - a prepared one at most PREPARED_MAX_AGE_MS old is reopened at once, by
//     the agent, before it even connects (so the server's profile autostart,
//     which runs at the join, finds those seats already running);
//   - otherwise a rolling one at most MAX_AGE_MS old becomes recoverable.json:
//     reported in the join, reopened ONLY on the app's reopen_seats. The
//     machine never guesses that an unexpected reboot's list is still wanted.
// A list is consumed BEFORE it is reopened (renamed reopening.json), so
// nothing is ever reopened twice, even if the agent dies mid-way; what a dead
// reopen left behind is offered again, never reopened by itself. When done,
// reopened.json keeps the outcome, without a secret, and reopening.json goes.
//
// Runner WORKERS (origin "runner", tmux <slot>-t<task>) are left out: their
// runner, relaunched, claims its tasks again. Seats are started unpaced and
// outside max_seats (they ran before; nothing new is added), and a profile's
// seat comes back as itself (its --profile/--revision from its process), so
// no profile is created or changed and none is adopted.
//
// Pure but for the store; cv-host-agent.mjs gives it the machine (`d`).
import fs from "node:fs";
import path from "node:path";
import { tmuxSession, runnerWorker, sameStart } from "./adopt.mjs";
import { readClaudeArgv, readClaudeEnv, rebuildArgs } from "./restart.mjs";
import { TITLE } from "./rules.mjs";

export const FORMAT = 1;
// An unexpected reboot's list a day old says little about what is wanted now.
export const MAX_AGE_MS = 24 * 3600_000;
// Prepare reboot means "I reboot now". A prepared list the machine was not
// rebooted on soon after is not reopened by itself: seats stopped since then
// would come back. It is set aside, and the rolling list is offered instead.
export const PREPARED_MAX_AGE_MS = 2 * 3600_000;
// Seats started at once while reopening: each start waits SURVIVE_MS to see
// that claude is still running, so 40 seats one by one took minutes; all at
// once would start 40 Claude Codes on a machine that has just booted.
export const REOPEN_PARALLEL = 4;
// A relaunched runner is checked this long after its tmux session starts
// (relaunch.sh's `sleep 2`, with room for a slow node start).
export const RUNNER_SURVIVE_MS = 3000;

// --- the machine's boot --------------------------------------------------------------

// `sysctl -n kern.boottime` on macOS: "{ sec = 1762761234, usec = 412000 } Mon
// Nov 10 08:33:54 2026". Milliseconds, or null.
export function darwinBootTime(text) {
  const m = /\bsec\s*=\s*(\d+)/.exec(String(text));
  return m ? Number(m[1]) * 1000 : null;
}

// /proc/stat on Linux: "btime 1762761234". Milliseconds, or null.
export function linuxBootTime(stat) {
  const m = /^btime\s+(\d+)\s*$/m.exec(String(stat));
  return m ? Number(m[1]) * 1000 : null;
}

// --- runners ----------------------------------------------------------------------------

const SCRIPT_RUNNER = /(^|\/)(node|nodejs|bun)$/;

// cv-runner slot processes in `ps -axo pid=,args=`: [{pid, slot}]. Only a
// node (or bun) process whose script IS cv-runner.mjs, as relaunch.sh matches
// them: a shell or grep whose command line merely mentions the words is not
// one (relaunch.sh's own check once matched itself that way).
export function runnerProcesses(ps) {
  const out = [];
  for (const line of String(ps).split("\n")) {
    const m = line.match(/^\s*(\d+)\s+(\S+)\s+(\S+)(.*)$/);
    if (!m || !SCRIPT_RUNNER.test(m[2]) || !/(^|\/)cv-runner\.mjs$/.test(m[3])) continue;
    const slot = (m[4].match(/(?:^|\s)--slot\s+(\S+)/) || [])[1];
    if (slot) out.push({ pid: Number(m[1]), slot });
  }
  return out;
}

const envMap = (list) => Object.fromEntries((list || []).filter((e) => e.includes("=")).map((e) => [e.slice(0, e.indexOf("=")), e.slice(e.indexOf("=") + 1)]));

// What a runner is relaunched with of its environment: what the relaunch.sh
// files kept (CLAUDIVERSE_*, CV_SPAWN_*, PATH), everything else claudiverse,
// Claude Code or Anthropic, the locale, and every variable its
// CV_SPAWN_CARRY_ENV names (lorem-fleet's GLM slots carry their endpoint's key to
// their workers that way, 2026-11-06). Not what the process that started it
// set for itself (a runner started from a seat's shell has that seat's
// CLAUDE_CODE_SSE_PORT), and not the terminal's (TMUX, TERM): tmux sets those.
const RUNNER_ENV = /^(CLAUDIVERSE_|CV_|CLAUDE_|ANTHROPIC_|LC_)/;
const RUNNER_ENV_NAMES = new Set(["PATH", "LANG", "TZ", "NODE_OPTIONS", "NODE_EXTRA_CA_CERTS"]);
const RUNNER_ENV_FRESH = new Set(["CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SSE_PORT", "CLAUDIVERSE_HOST_AGENT_CONFIG"]);

export function runnerEnv(list) {
  const env = envMap(list);
  const named = new Set((env.CV_SPAWN_CARRY_ENV || "").split(/\s+/).filter((n) => /^[A-Z_][A-Z0-9_]*$/.test(n)));
  const out = {};
  for (const [k, v] of Object.entries(env))
    if ((RUNNER_ENV.test(k) || RUNNER_ENV_NAMES.has(k) || named.has(k)) && !RUNNER_ENV_FRESH.has(k)) out[k] = v;
  return out;
}

// One shell word, whatever it holds: single-quoted, which bash, sh and zsh all
// read literally (no glob, no $, no backslash).
export const sq = (s) => `'${String(s).replace(/'/g, `'\\''`)}'`;

// The environment file a relaunched runner sources (`set -a`): NAME='value'.
export const envFileText = (env) => Object.entries(env).map(([k, v]) => `${k}=${sq(v)}`).join("\n") + "\n";

// The command tmux runs for a relaunched runner, as relaunch.sh runs it.
// EVERY ARGUMENT QUOTED: tmux hands the command to the user's login shell
// (zsh), which read the [1m] in --model claude-opus-5-5[1m] as a glob and
// exited at once ("no matches found"; relaunch.sh, 2026-10-08). The
// environment comes from a 0600 file that is read and deleted before the
// runner starts: no value is on a command line (`ps`) or left on disk.
export function runnerCommand({ argv, cwd, envFile }) {
  const inner = `set -a; . ${sq(envFile)}; set +a; rm -f ${sq(envFile)}; cd ${sq(cwd)} && exec ${argv.map(sq).join(" ")}`;
  return `/bin/bash -c ${sq(inner)}`;
}

// --- seats ------------------------------------------------------------------------------

const ORIGINS = ["manual", "spawn", "profile", "plain"];
const DIGITS = /^\d{1,12}$/;

// The title a seat registered with, as the mod picks it: its tmux session's
// name (cv-spawn's --title), else CLAUDIVERSE_TITLE, else "<folder>-<first 4
// of its session id>" (a `claude` typed in a terminal).
export function seatTitle(record, env) {
  const tmux = tmuxSession(record.tmux);
  if (tmux) return tmux;
  if (TITLE.test(env.CLAUDIVERSE_TITLE || "")) return env.CLAUDIVERSE_TITLE;
  const folder = (String(record.cwd).split("/").filter(Boolean).pop() || "seat").replace(/[^A-Za-z0-9._-]+/g, "-");
  return `${folder}-${record.sessionId.slice(0, 4)}`;
}

// One seat's entry, from its session record and its process's exact argv and
// environment, built as restart_seat builds its start (lib/restart.mjs), or
// why it is left out: { worker: true } or { excluded: reason }.
// ctx: slots (running cv-runner slots), liveMode(title) (the mode its footer
// shows, or null), counted(title) (this agent started it: it counts under
// max_seats), tokenFileFor(token) (the runtime token file holding exactly
// that login, or null), loginFile, defaultBin.
export function seatEntry(record, { argv, env }, ctx) {
  const e = envMap(env);
  const title = seatTitle(record, e);
  if (e.CLAUDIVERSE_ORIGIN === "runner" || runnerWorker(title, ctx.slots)) return { title, worker: true };
  if (!TITLE.test(title)) return { title, excluded: `its title ${title} is not a seat name` };
  const cl = readClaudeArgv(argv);
  if (cl.refuse) return { title, excluded: cl.refuse };
  const ce = readClaudeEnv(env);
  const profile = DIGITS.test(e.CLAUDIVERSE_PROFILE || "") && DIGITS.test(e.CLAUDIVERSE_PROFILE_REVISION || "")
    ? { id: Number(e.CLAUDIVERSE_PROFILE), revision: Number(e.CLAUDIVERSE_PROFILE_REVISION) } : null;
  // As the mod registers it: a launcher's origin, else "manual" for a pinned
  // title, else "plain" (a typed `claude`, with a plain seat's access).
  const origin = profile ? "profile" : ORIGINS.includes(e.CLAUDIVERSE_ORIGIN) ? e.CLAUDIVERSE_ORIGIN : e.CLAUDIVERSE_TITLE ? "manual" : "plain";
  const fleet = TITLE.test(e.CLAUDIVERSE_FLEET || "") ? e.CLAUDIVERSE_FLEET : null;
  const b = rebuildArgs(cl, ce, { live: ctx.liveMode(title), fleet, tokenFile: ce.oauthToken ? ctx.tokenFileFor(ce.oauthToken) : null,
                                  loginFile: ctx.loginFile, poolDefault: false, origin });
  // The binary it ran: a runtime's `current` link stays the link (cv-spawn
  // execs the path it is given), so it comes back on what the link points at
  // now. A node-run claude or a bare `claude` gets the machine's.
  const bin = typeof argv[0] === "string" && path.isAbsolute(argv[0]) && !SCRIPT_RUNNER.test(argv[0]) ? argv[0] : ctx.defaultBin;
  return {
    title, dir: record.cwd, session_id: record.sessionId.toLowerCase(), pid: record.pid,
    // Mid-turn as restart_seat's idle check reads it: its own record not "idle".
    busy: record.status !== "idle", status: record.status ?? null,
    mode: b.mode, fleet, origin, profile, terminal: !(typeof record.tmux === "string" && record.tmux.includes("%")),
    counted: ctx.counted(title), bin, config_dir: ce.configDir || record.configDir,
    extra: [...b.extra, ...(profile ? ["--profile", String(profile.id), "--revision", String(profile.revision)] : [])],
    carry_env: ce.carry, argv_names: b.argvNames, env_names: b.envNames, dropped: b.dropped,
  };
}

// --- the list ------------------------------------------------------------------------------

// Everything on the machine now. `d`: records() (session records, newest
// first), processStarts(pids) (Map pid -> start, as processStart reads it),
// alive(pid), ps() (`ps -axo pid=,args=`), launch(pid) ({argv, env}; throws
// when it cannot be read), cwd(pid), paneSession(pane) (a tmux pane's session
// name), tmuxSessions() (names, or null when tmux cannot say), inRoots(dir)
// (null, or why not), liveMode, counted, tokenFileFor, loginFile,
// defaultBin, host, version, now(), bootTime.
export async function takeList(kind, d) {
  const records = d.records();
  const starts = await d.processStarts(records.map((r) => r.pid));
  const procs = runnerProcesses(await d.ps());
  const slots = new Set(procs.map((p) => p.slot));
  const ctx = { slots, liveMode: d.liveMode, counted: d.counted, tokenFileFor: d.tokenFileFor, loginFile: d.loginFile, defaultBin: d.defaultBin };
  const seats = [];
  const excluded = [];
  let workers = 0;
  const pids = new Set();
  for (const r of records) {
    // A record outlives a crashed process, and its pid may be another's now.
    if (pids.has(r.pid) || !d.alive(r.pid) || !sameStart(r.procStart, starts.get(r.pid))) continue;
    pids.add(r.pid);
    let launch;
    try {
      launch = await d.launch(r.pid);
    } catch (e) {
      excluded.push({ title: tmuxSession(r.tmux) ?? r.sessionId, reason: e.message });
      continue;
    }
    const s = seatEntry(r, launch, ctx);
    if (s.worker) {
      workers++;
      continue;
    }
    if (s.excluded) {
      excluded.push({ title: s.title, reason: s.excluded });
      continue;
    }
    if (seats.some((x) => x.title === s.title)) {
      excluded.push({ title: s.title, reason: `another seat here has the title ${s.title} (pid ${seats.find((x) => x.title === s.title).pid})` });
      continue;
    }
    // Only a seat the agent could start: inside the roots.
    const outside = await d.inRoots(s.dir);
    if (outside) {
      excluded.push({ title: s.title, reason: outside });
      continue;
    }
    seats.push(s);
  }

  const runners = [];
  for (const p of procs) {
    let launch;
    try {
      launch = await d.launch(p.pid);
    } catch (e) {
      excluded.push({ title: p.slot, reason: e.message });
      continue;
    }
    const at = launch.argv.indexOf("--slot");
    const slot = at >= 0 && launch.argv[at + 1] ? launch.argv[at + 1] : p.slot;
    const cwd = await d.cwd(p.pid);
    if (!TITLE.test(slot) || !cwd) {
      excluded.push({ title: slot, reason: !cwd ? "its folder could not be read" : `its slot ${slot} is not a name` });
      continue;
    }
    const pane = envMap(launch.env).TMUX_PANE;
    const tmux = /^%\d+$/.test(pane || "") ? await d.paneSession(pane) : null;
    const env = runnerEnv(launch.env);
    runners.push({ slot, pid: p.pid, tmux: TITLE.test(tmux || "") ? tmux : `runner-${slot}`, cwd, argv: launch.argv, env, env_names: Object.keys(env).sort() });
  }

  // tmux sessions that will not come back (a pi seat, a shell): named, so the
  // operator knows. Not a runner's own session, nor its workers'.
  const names = (await d.tmuxSessions()) || [];
  const known = new Set([...seats.map((s) => s.title), ...excluded.map((x) => x.title), ...runners.map((r) => r.tmux)]);
  const others = names.filter((n) => !known.has(n) && !runnerWorker(n, slots)).sort();

  return { format: FORMAT, kind, host: d.host, agent_version: d.version, taken_at: d.now(), boot_time: d.bootTime,
           seats, runners, excluded, workers, others };
}

// What the list says, apart from when: a rolling list is rewritten only when this changed.
export const contentKey = (list) => JSON.stringify([list.seats, list.runners, list.excluded, list.workers, list.others]);

const iso = (ms) => (Number.isFinite(ms) ? new Date(ms).toISOString() : null);

// The list as the server and the apps get it: names and flags, never a value
// of the environment or a command line (the server is never sent a secret).
export function summary(list) {
  return {
    kind: list.kind, taken_at: iso(list.taken_at), checked_at: iso(list.checked_at ?? list.taken_at), boot_time: iso(list.boot_time),
    seats: list.seats.map((s) => ({ title: s.title, busy: s.busy, dir: s.dir, session_id: s.session_id, mode: s.mode, fleet: s.fleet,
                                    origin: s.origin, profile_id: s.profile?.id ?? null, terminal: s.terminal,
                                    argv: s.argv_names, env: s.env_names, dropped: s.dropped })),
    runners: list.runners.map((r) => ({ slot: r.slot, tmux: r.tmux, cwd: r.cwd, env: r.env_names })),
    excluded: list.excluded, workers: list.workers, others: list.others,
  };
}

// The short form the join carries: what a Reopen button lists.
export function brief(list) {
  return { kind: list.kind, taken_at: iso(list.taken_at), checked_at: iso(list.checked_at ?? list.taken_at), boot_time: iso(list.boot_time),
           seats: list.seats.map((s) => ({ title: s.title, busy: s.busy })), runners: list.runners.map((r) => ({ slot: r.slot })),
           busy: list.seats.filter((s) => s.busy).length };
}

// --- the store ---------------------------------------------------------------------------------

// The lists in `dir`. read() adds checked_at, the file's mtime: when the list
// was last known true (a rolling pass that finds nothing changed touches it).
export function listStore(dir) {
  const file = (name) => path.join(dir, `${name}.json`);
  return {
    dir,
    file,
    read(name) {
      try {
        const list = JSON.parse(fs.readFileSync(file(name), "utf8"));
        if (list?.format !== FORMAT) return null;
        return { ...list, checked_at: fs.statSync(file(name)).mtimeMs };
      } catch {
        return null;
      }
    },
    write(name, data) {
      fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
      fs.chmodSync(dir, 0o700);
      const { checked_at, ...rest } = data;
      const tmp = `${file(name)}.${process.pid}.tmp`;
      fs.writeFileSync(tmp, JSON.stringify(rest, null, 2) + "\n", { mode: 0o600 });
      fs.chmodSync(tmp, 0o600);
      fs.renameSync(tmp, file(name));
    },
    touch(name, ms = Date.now()) {
      try {
        fs.utimesSync(file(name), ms / 1000, ms / 1000);
        return true;
      } catch {
        return false;
      }
    },
    move(from, to) {
      try {
        fs.renameSync(file(from), file(to));
        return true;
      } catch (e) {
        if (e.code === "ENOENT") return false;
        throw e;
      }
    },
    remove(name) {
      fs.rmSync(file(name), { force: true });
    },
  };
}

// One rolling pass: write `list` only when it differs from what the file
// holds; else only touch it. Returns whether it wrote.
export function rollingStep(st, list) {
  const prev = st.read("rolling");
  if (prev && contentKey(prev) === contentKey(list)) {
    st.touch("rolling", list.taken_at);
    return false;
  }
  st.write("rolling", list);
  return true;
}

// Offered only while fresh enough.
export const offered = (list, now, maxAge = MAX_AGE_MS) => Boolean(list) && now - (list.checked_at ?? list.taken_at) <= maxAge;

// At the agent's start: what the lists say happened. Moves them as it decides,
// so a list is acted on once. Returns { action: "reopen" | "offer" | "none",
// list, notes }: "reopen" is a prepared list, already moved to reopening.json
// (consumed); "offer" one now in recoverable.json.
export function bootCheck(st, { bootTime, now, maxAge = MAX_AGE_MS, preparedMaxAge = PREPARED_MAX_AGE_MS }) {
  const notes = [];
  // A reopen that did not finish (the agent stopped mid-way): never resumed
  // by itself; what is left is offered (reopen_seats skips what runs).
  const cut = st.read("reopening");
  if (cut) {
    st.move("reopening", "recoverable");
    notes.push(`a reopen of the ${cut.kind} list from ${iso(cut.taken_at)} did not finish; what is left of it is offered`);
  }
  const before = (l) => l && Number.isFinite(bootTime) && l.taken_at < bootTime;
  const prepared = st.read("prepared");
  const rolling = st.read("rolling");
  if (before(prepared)) {
    // By when it was TAKEN: a prepared list is never touched, and its file's
    // time could be newer than its content (a copy, a restore).
    if (now - prepared.taken_at <= preparedMaxAge) {
      st.move("prepared", "reopening");
      if (before(rolling)) st.move("rolling", "superseded");
      return { action: "reopen", list: prepared, notes: [...notes, `rebooted after Prepare reboot (${iso(prepared.taken_at)}): reopening its ${prepared.seats.length} seats and ${prepared.runners.length} runners`] };
    }
    st.move("prepared", "stale-prepared");
    notes.push(`a prepared list from ${iso(prepared.taken_at)} is older than ${Math.round(preparedMaxAge / 60_000)} min at this boot; not reopened`);
  }
  if (before(rolling)) {
    if (offered(rolling, now, maxAge)) {
      st.move("rolling", "recoverable");
      return { action: "offer", list: rolling, notes: [...notes, `rebooted without Prepare reboot: ${rolling.seats.length} seats and ${rolling.runners.length} runners from ${iso(rolling.checked_at)} are offered (reopen_seats); nothing is reopened by itself`] };
    }
    st.move("rolling", "stale");
    notes.push(`the list from before this boot is older than ${Math.round(maxAge / 3600_000)} h; not offered`);
  }
  return { action: cut ? "offer" : "none", list: cut ? st.read("recoverable") : null, notes };
}

// --- reopening --------------------------------------------------------------------------------

async function inParallel(items, n, fn) {
  const out = new Array(items.length);
  let next = 0;
  const worker = async () => {
    while (next < items.length) {
      const k = next++;
      out[k] = await fn(items[k]);
    }
  };
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, worker));
  return out;
}

const ALREADY = /already runs here|already exists/;

// Start everything in `list` again. `d`: tmuxHas(title), inRoots(dir) (null
// or why not), transcript(configDir, dir, id) (it can be resumed),
// startSeat(args) (cv-host-agent's, unpaced and outside the cap),
// runnerRunning(slot), writeEnvFile(slot, text) (a 0600 file's path),
// removeFile(path), run(cmd, args), sleep(ms).
// Returns per seat {title, session_id, busy, resumed, outcome: started |
// skipped | failed, code, reason} and per runner {slot, tmux, outcome, ...}.
export async function reopen(list, d, { parallel = REOPEN_PARALLEL, survive = RUNNER_SURVIVE_MS } = {}) {
  const seats = await inParallel(list.seats, parallel, async (s) => {
    const base = { title: s.title, session_id: s.session_id, busy: s.busy, resumed: false };
    const skipped = (code, reason) => ({ ...base, outcome: "skipped", code, reason });
    try {
      // The duplicate-title rule: a seat by this name came back another way
      // (a profile's autostart, the operator) and is left alone.
      if (await d.tmuxHas(s.title)) return skipped("running", `a seat named ${s.title} already runs here`);
      const outside = await d.inRoots(s.dir);
      if (outside) return skipped("outside_roots", outside);
      // A seat that never had a turn has no conversation to resume: it comes
      // back fresh under its name (cv-spawn's --resume of it exits at once).
      const resumed = d.transcript(s.config_dir, s.dir, s.session_id);
      // Unpaced and outside max_seats: these seats ran before; nothing is added.
      await d.startSeat({ dir: s.dir, title: s.title, mode: s.mode, sessionId: resumed ? s.session_id : null, bin: s.bin, extra: s.extra,
                          configDir: s.config_dir, carryEnv: s.carry_env, count: s.counted, paced: false, capped: false });
      return { ...base, resumed, outcome: "started", code: null, reason: resumed ? null : "it had no conversation yet; it started fresh" };
    } catch (e) {
      if (ALREADY.test(e.message || "")) return skipped("running", e.message);
      return { ...base, outcome: "failed", code: e.code || "error", reason: e.message || String(e) };
    }
  });

  // One at a time, as relaunch.sh does: each is checked a moment after.
  const runners = [];
  for (const r of list.runners) {
    const base = { slot: r.slot, tmux: r.tmux };
    try {
      if (await d.runnerRunning(r.slot)) {
        runners.push({ ...base, outcome: "skipped", code: "running", reason: `a runner for slot ${r.slot} already runs` });
        continue;
      }
      if (await d.tmuxHas(r.tmux)) {
        runners.push({ ...base, outcome: "skipped", code: "running", reason: `tmux session ${r.tmux} exists` });
        continue;
      }
      const envFile = d.writeEnvFile(r.slot, envFileText(r.env));
      const k = await d.run("tmux", ["new-session", "-d", "-s", r.tmux, "-x", "220", "-y", "50", runnerCommand({ argv: r.argv, cwd: r.cwd, envFile })]);
      if (k.code !== 0) {
        d.removeFile(envFile);
        runners.push({ ...base, outcome: "failed", code: "error", reason: `tmux new-session failed: ${(k.stderr || "").trim()}` });
        continue;
      }
      await d.sleep(survive);
      if (!(await d.tmuxHas(r.tmux)) || !(await d.runnerRunning(r.slot))) {
        d.removeFile(envFile);
        runners.push({ ...base, outcome: "failed", code: "spawn_failed", reason: `it exited within ${survive / 1000} s of starting` });
        continue;
      }
      runners.push({ ...base, outcome: "started", code: null, reason: null });
    } catch (e) {
      runners.push({ ...base, outcome: "failed", code: e.code || "error", reason: e.message || String(e) });
    }
  }
  return { seats, runners };
}

// What a finished reopen leaves in reopened.json and reports: no secret.
export function reopenReport(list, results, at) {
  const count = (xs) => xs.reduce((c, x) => ({ ...c, [x.outcome]: (c[x.outcome] || 0) + 1 }), { started: 0, skipped: 0, failed: 0 });
  return { format: FORMAT, id: `${list.host || "host"}-${at}`, kind: list.kind, taken_at: iso(list.taken_at), reopened_at: iso(at),
           seats: results.seats, runners: results.runners, counts: { seats: count(results.seats), runners: count(results.runners) } };
}
