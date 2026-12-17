// node --test
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { darwinBootTime, linuxBootTime, runnerProcesses, runnerEnv, runnerCommand, envFileText, seatTitle, takeList, contentKey,
         summary, brief, listStore, rollingStep, bootCheck, reopen, reopenReport, offered, MAX_AGE_MS, PREPARED_MAX_AGE_MS } from "../lib/reboot.mjs";
import { paceProblem, capProblem } from "../lib/restart.mjs";

const A = "d7dba841-a246-4186-9c74-da1d8534d610";
const B = "6d9b917b-1779-49d0-b95b-ad36f8a84f8b";
const C = "c276c535-6eac-4ed3-b0bc-fd982d24fae4";
const W = "0b7a3f9e-1c2d-4e5f-8a9b-0c1d2e3f4a5b";
const START = "Mon Nov 10 08:00:00 2026";
const BIN = "/home/me/.claudiverse/runtimes/stock+mod/current";
const SEAT_TOKEN = "cvt_seat_SECRET_ONE";
const CARRIED_SECRET = "SECRET_TWO_carried";
const RUNNER_SECRET = "SECRET_THREE_runner";

const rec = (pid, sessionId, extra = {}) => ({ pid, sessionId, cwd: "/srv/app", procStart: START, startedAt: pid, status: "idle",
                                              configDir: "/home/me/.claude", file: `/home/me/.claude/sessions/${pid}.json`, ...extra });

// The machine as takeList sees it: three seats (one mid-turn, one a profile's,
// one typed in a terminal), a runner's worker, a --print claude, a seat outside
// the roots, a runner slot in tmux, and a pi seat's tmux session.
function machine(overrides = {}) {
  const records = [
    rec(101, A, { tmux: "ipsum-admin:@1.%1", status: "busy" }),
    rec(102, B, { tmux: "client-app:@2.%2" }),
    rec(103, C, { cwd: "/srv/notes" }),
    rec(104, W, { tmux: "ipsum-w5-t39379:@4.%4" }),
    rec(105, "11111111-2222-4333-8444-555555555555", { tmux: "probe:@5.%5" }),
    rec(106, "22222222-3333-4444-8555-666666666666", { tmux: "elsewhere:@6.%6", cwd: "/etc" }),
    // A record its process left behind: pid 107 is another program now.
    rec(107, "33333333-4444-4555-8666-777777777777", { tmux: "ghost:@7.%7", procStart: "Sun Nov  9 01:00:00 2026" }),
  ];
  const launches = {
    101: { argv: [BIN, "--mcp-config", "/c/worker.json", "--permission-mode", "auto", "--model", "claude-opus-5-5[1m]", "--resume", A],
           env: ["CLAUDIVERSE_TITLE=ipsum-admin", "CLAUDIVERSE_ORIGIN=spawn", "CLAUDIVERSE_FLEET=ipsum-fleet", `CLAUDIVERSE_TOKEN=${SEAT_TOKEN}`,
                 `CLAUDE_CODE_SOMETHING=${CARRIED_SECRET}`, "PATH=/usr/bin"] },
    102: { argv: [BIN, "--permission-mode", "plan"],
           env: ["CLAUDIVERSE_TITLE=client-app", "CLAUDIVERSE_ORIGIN=profile", "CLAUDIVERSE_PROFILE=7", "CLAUDIVERSE_PROFILE_REVISION=3",
                 "CLAUDE_CONFIG_DIR=/home/me/.claude-pilot"] },
    103: { argv: ["claude"], env: ["PATH=/usr/bin"] },
    104: { argv: [BIN], env: ["CLAUDIVERSE_ORIGIN=runner"] },
    105: { argv: [BIN, "-p", "hi"], env: [] },
    106: { argv: [BIN], env: [] },
    201: { argv: ["/usr/bin/node", "/x/cv-runner.mjs", "--slot", "ipsum-w5", "--channel", "ipsum-tasks", "--model", "claude-opus-5-5[1m]"],
           env: [`CLAUDIVERSE_TOKEN=${RUNNER_SECRET}`, "CLAUDIVERSE_URL=http://srv:4000", "CV_SPAWN_POOLED=1", "CV_SPAWN_CARRY_ENV=ZAI_KEY",
                 "ZAI_KEY=zk", "PATH=/usr/local/bin:/usr/bin", "TMUX=/tmp/tmux-501/default,1,0", "TMUX_PANE=%9", "TERM=screen",
                 "CLAUDE_CODE_SSE_PORT=1234", "HOME=/home/me"] },
  };
  return {
    records: () => records,
    processStarts: async (pids) => new Map(pids.map((p) => [p, START])),
    alive: () => true,
    ps: async () => [" 201 /usr/bin/node /x/cv-runner.mjs --slot ipsum-w5 --channel ipsum-tasks",
                     " 202 /bin/zsh -c grep cv-runner.mjs --slot ipsum-w5", " 101 " + BIN].join("\n"),
    launch: async (pid) => {
      if (!launches[pid]) throw new Error(`cannot read pid ${pid}`);
      return launches[pid];
    },
    cwd: async (pid) => (pid === 201 ? "/srv/fleet" : null),
    paneSession: async (pane) => (pane === "%9" ? "ipsum-runner-w5" : null),
    tmuxSessions: async () => ["ipsum-admin", "client-app", "ipsum-w5-t39379", "probe", "elsewhere", "ipsum-runner-w5", "panic-pi"],
    inRoots: async (dir) => (dir.startsWith("/srv") ? null : `${dir} is outside this machine's roots`),
    liveMode: (title) => (title === "ipsum-admin" ? "acceptEdits" : null),
    counted: (title) => title === "ipsum-admin",
    tokenFileFor: () => null,
    loginFile: null,
    defaultBin: "/opt/claude/claude",
    host: "m5",
    version: "0.23.0",
    now: () => 1_762_761_600_000,
    bootTime: 1_762_750_000_000,
    ...overrides,
  };
}

test("the boot time: macOS sysctl and Linux /proc/stat", () => {
  assert.equal(darwinBootTime("{ sec = 1762761234, usec = 412000 } Mon Nov 10 08:33:54 2026\n"), 1_762_761_234_000);
  assert.equal(linuxBootTime("cpu  1 2 3\nintr 5\nbtime 1762761234\nprocesses 9\n"), 1_762_761_234_000);
  assert.equal(darwinBootTime("nonsense"), null);
  assert.equal(linuxBootTime("cpu 1 2"), null);
});

test("runner slots: only a node process whose script is cv-runner.mjs, not a line that mentions it", () => {
  assert.deepEqual(runnerProcesses(" 201 /usr/bin/node /x/cv-runner.mjs --slot ipsum-w5 --fleet ipsum-fleet\n 202 /bin/zsh -c grep cv-runner.mjs --slot ipsum-w5\n 203 /x/bun /y/cv-runner.mjs --slot s2"),
    [{ pid: 201, slot: "ipsum-w5" }, { pid: 203, slot: "s2" }]);
});

test("the list: every seat with how it comes back, busy flags, runner slots; workers, --print, outside the roots and dead pids left out", async () => {
  const list = await takeList("rolling", machine());
  assert.deepEqual(list.seats.map((s) => s.title), ["ipsum-admin", "client-app", "notes-c276"]);

  const ceo = list.seats[0];
  assert.equal(ceo.busy, true, "its record said busy: mid-turn");
  assert.equal(ceo.session_id, A);
  assert.equal(ceo.mode, "acceptEdits", "the mode its footer shows wins");
  assert.equal(ceo.bin, BIN, "the binary it ran: a runtime's current link stays the link");
  assert.equal(ceo.counted, true);
  assert.deepEqual(ceo.extra.slice(0, 4), ["--origin", "spawn", "--fleet", "ipsum-fleet"]);
  assert.ok(ceo.extra.includes("claude-opus-5-5[1m]") && ceo.extra.includes("/c/worker.json"));
  assert.equal(ceo.carry_env.CLAUDE_CODE_SOMETHING, CARRIED_SECRET);
  assert.equal(ceo.carry_env.CLAUDIVERSE_TOKEN, undefined, "the seat token is the machine's, set fresh at the start");

  const clientApp = list.seats[1];
  assert.equal(clientApp.busy, false);
  assert.equal(clientApp.origin, "profile");
  assert.deepEqual(clientApp.profile, { id: 7, revision: 3 });
  assert.deepEqual(clientApp.extra.slice(-4), ["--profile", "7", "--revision", "3"], "a profile's seat comes back as itself");
  assert.equal(clientApp.config_dir, "/home/me/.claude-pilot");
  assert.equal(clientApp.mode, "plan");

  const plain = list.seats[2];
  assert.equal(plain.terminal, true, "not in tmux: it comes back in tmux");
  assert.equal(plain.origin, "plain");
  assert.equal(plain.bin, "/opt/claude/claude", "a bare claude gets the machine's binary");
  assert.deepEqual(plain.extra.slice(0, 2), ["--origin", "plain"], "with a plain seat's access, as it had");
  assert.equal(seatTitle({ cwd: "/srv/my notes", sessionId: C }, {}), "my-notes-c276");

  assert.equal(list.workers, 1, "the runner's worker is its runner's");
  assert.deepEqual(list.excluded.map((x) => x.title).sort(), ["elsewhere", "probe"]);
  assert.match(list.excluded.find((x) => x.title === "probe").reason, /print/);
  assert.ok(!JSON.stringify(list).includes("ghost"), "a pid another process now has is not a seat");

  assert.equal(list.runners.length, 1);
  const r = list.runners[0];
  assert.equal(r.slot, "ipsum-w5");
  assert.equal(r.tmux, "ipsum-runner-w5", "the tmux session it ran in");
  assert.equal(r.cwd, "/srv/fleet");
  assert.deepEqual(r.argv, ["/usr/bin/node", "/x/cv-runner.mjs", "--slot", "ipsum-w5", "--channel", "ipsum-tasks", "--model", "claude-opus-5-5[1m]"]);
  assert.deepEqual(r.env_names, ["CLAUDIVERSE_TOKEN", "CLAUDIVERSE_URL", "CV_SPAWN_CARRY_ENV", "CV_SPAWN_POOLED", "PATH", "ZAI_KEY"],
    "CV_SPAWN_CARRY_ENV's names too; not the terminal's (TMUX, TERM) nor its parent's CLAUDE_CODE_SSE_PORT");

  assert.deepEqual(list.others, ["panic-pi"], "a tmux session that will not come back is named");
});

test("secrets are only in the 0600 file, never in what the server or a log gets", async () => {
  const list = await takeList("prepared", machine());
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "cvha-reboot-"));
  const st = listStore(path.join(dir, "reboot"));
  st.write("prepared", list);
  const file = st.file("prepared");
  const text = fs.readFileSync(file, "utf8");
  assert.ok(text.includes(CARRIED_SECRET) && text.includes(RUNNER_SECRET), "the file holds what a relaunch needs");
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  assert.equal(fs.statSync(st.dir).mode & 0o777, 0o700);
  assert.deepEqual(fs.readdirSync(st.dir), ["prepared.json"], "written whole: no temp file left");

  const said = JSON.stringify([summary(list), brief(list), reopenReport(list, { seats: [], runners: [] }, Date.now())]);
  for (const secret of [SEAT_TOKEN, CARRIED_SECRET, RUNNER_SECRET, "zk"]) assert.ok(!said.includes(secret), `${secret} must not be sent`);
  assert.ok(said.includes("ipsum-admin") && said.includes("ipsum-w5") && said.includes("CLAUDIVERSE_TOKEN"), "names are");
  assert.deepEqual(brief(list).seats, [{ title: "ipsum-admin", busy: true }, { title: "client-app", busy: false }, { title: "notes-c276", busy: false }]);
});

test("the rolling list is rewritten only when it changed; otherwise only its time is touched", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "cvha-rolling-"));
  const st = listStore(dir);
  const first = await takeList("rolling", machine());
  assert.equal(rollingStep(st, first), true);
  const ino = fs.statSync(st.file("rolling")).ino;
  const before = fs.readFileSync(st.file("rolling"), "utf8");

  const same = await takeList("rolling", machine({ now: () => 1_762_761_660_000 }));
  assert.equal(rollingStep(st, same), false);
  assert.equal(fs.statSync(st.file("rolling")).ino, ino, "not rewritten");
  assert.equal(fs.readFileSync(st.file("rolling"), "utf8"), before);
  assert.equal(st.read("rolling").checked_at, 1_762_761_660_000, "but known true as of now");

  const changed = await takeList("rolling", machine({ liveMode: () => "plan" }));
  assert.notEqual(contentKey(changed), contentKey(first));
  assert.equal(rollingStep(st, changed), true);
});

// A list file as the agent writes it, taken at `takenAt` (ms); its file's
// time `checkedAt` (a rolling pass touches it).
function stored(st, name, kind, takenAt, checkedAt = takenAt) {
  st.write(name, { format: 1, kind, host: "m5", taken_at: takenAt, boot_time: 0, seats: [{ title: "ipsum-admin", busy: true }], runners: [], excluded: [], workers: 0, others: [] });
  st.touch(name, checkedAt);
}

test("at start: a prepared list from before the boot is reopened, once; a rolling one only offered; a stale one neither", () => {
  const H = 3600_000;
  const now = 1_762_761_600_000;
  const boot = now - 5 * 60_000;
  const fresh = () => listStore(fs.mkdtempSync(path.join(os.tmpdir(), "cvha-boot-")));

  // Prepared, then rebooted: reopened, and consumed before it is.
  let st = fresh();
  stored(st, "prepared", "prepared", boot - 60_000);
  stored(st, "rolling", "rolling", boot - 30_000);
  let c = bootCheck(st, { bootTime: boot, now });
  assert.equal(c.action, "reopen");
  assert.equal(c.list.kind, "prepared");
  assert.equal(st.read("prepared"), null);
  assert.ok(st.read("reopening"), "consumed: it is reopening.json while it runs");
  assert.equal(st.read("recoverable"), null, "the rolling list beside it is not offered as well");
  // The agent died mid-reopen and starts again: what is left is offered, never reopened by itself.
  c = bootCheck(st, { bootTime: boot, now: now + 60_000 });
  assert.notEqual(c.action, "reopen");
  assert.ok(st.read("recoverable"));
  assert.equal(bootCheck(st, { bootTime: boot, now: now + 120_000 }).action, "none", "and a third start does nothing new");

  // No Prepare: the rolling list is offered, nothing reopened.
  st = fresh();
  stored(st, "rolling", "rolling", boot - 30_000);
  c = bootCheck(st, { bootTime: boot, now });
  assert.equal(c.action, "offer");
  assert.equal(st.read("rolling"), null);
  assert.equal(st.read("recoverable").kind, "rolling");
  assert.equal(offered(st.read("recoverable"), now), true);

  // The agent restarted with no reboot: its lists are this boot's, left alone.
  st = fresh();
  stored(st, "prepared", "prepared", boot + 60_000);
  stored(st, "rolling", "rolling", boot + 90_000);
  assert.equal(bootCheck(st, { bootTime: boot, now }).action, "none");
  assert.ok(st.read("prepared") && st.read("rolling"));

  // Stale: a day-old rolling list is not offered.
  st = fresh();
  stored(st, "rolling", "rolling", now - MAX_AGE_MS - H);
  assert.equal(bootCheck(st, { bootTime: boot, now }).action, "none");
  assert.equal(st.read("recoverable"), null);
  assert.equal(offered(st.read("stale"), now), false);
  // But a rolling list taken long ago that was still true a minute before the reboot is.
  st = fresh();
  stored(st, "rolling", "rolling", now - MAX_AGE_MS - H, boot - 60_000);
  assert.equal(bootCheck(st, { bootTime: boot, now }).action, "offer");

  // A prepared list the machine was not rebooted on soon: not reopened, even
  // if its file is newer than its content; the rolling one is offered.
  st = fresh();
  stored(st, "prepared", "prepared", now - PREPARED_MAX_AGE_MS - H, boot - 60_000);
  stored(st, "rolling", "rolling", boot - 30_000);
  c = bootCheck(st, { bootTime: boot, now });
  assert.equal(c.action, "offer");
  assert.equal(c.list.kind, "rolling");
});

// startSeat as cv-host-agent.mjs checks it: pacing and the cap (the real
// rules), then the duplicate title. Starts recorded in `started`.
function fakeAgent({ running = [], refuse = {} } = {}) {
  const started = [];
  const spawned = new Set(["a", "b"]);
  let last = Date.now();
  const tmux = new Set(running);
  return {
    started,
    d: {
      tmuxHas: async (t) => tmux.has(t),
      inRoots: async () => null,
      transcript: (_c, _d, id) => id !== "no-conversation",
      startSeat: async (a) => {
        const pace = paceProblem({ paced: a.paced, last, now: Date.now(), minS: 10 });
        if (pace) throw Object.assign(new Error(pace), { code: "limit" });
        const cap = a.capped === false ? null : capProblem(spawned, null, 2);
        if (cap) throw Object.assign(new Error(cap), { code: "limit" });
        if (refuse[a.title]) throw Object.assign(new Error(refuse[a.title]), { code: "bad_request" });
        last = Date.now();
        tmux.add(a.title);
        started.push(a);
      },
      runnerRunning: async () => false,
      writeEnvFile: () => "/dev/null",
      removeFile: () => {},
      run: async () => ({ code: 0, stdout: "", stderr: "" }),
      sleep: async () => {},
    },
  };
}

const seat = (title, extra = {}) => ({ title, dir: "/srv/" + title, session_id: A, busy: false, mode: "auto", bin: BIN, extra: ["--origin", "spawn"],
                                      config_dir: "/home/me/.claude", carry_env: {}, counted: false, ...extra });

test("reopening is unpaced and outside max_seats: three seats within a second, on a machine at its cap", async () => {
  const f = fakeAgent();
  const r = await reopen({ seats: [seat("x"), seat("y", { busy: true }), seat("z", { session_id: "no-conversation" })], runners: [] }, f.d, { parallel: 1 });
  assert.deepEqual(r.seats.map((s) => s.outcome), ["started", "started", "started"]);
  assert.ok(f.started.every((a) => a.paced === false && a.capped === false));
  assert.equal(f.started[0].sessionId, A, "on its own conversation");
  assert.deepEqual(r.seats[1], { title: "y", session_id: A, busy: true, resumed: true, outcome: "started", code: null, reason: null });
  assert.equal(f.started[2].sessionId, null, "no conversation to resume: it starts fresh under its name");
  assert.equal(r.seats[2].resumed, false);
});

test("a title already running is skipped, not started twice, however the agent says so", async () => {
  const f = fakeAgent({ running: ["client-app"], refuse: { late: "a seat named late already runs here (it is being started)" } });
  const r = await reopen({ seats: [seat("client-app"), seat("late"), seat("fresh")], runners: [] }, f.d);
  assert.deepEqual(r.seats.map((s) => [s.title, s.outcome, s.code]), [["client-app", "skipped", "running"], ["late", "skipped", "running"], ["fresh", "started", null]]);
  assert.deepEqual(f.started.map((a) => a.title), ["fresh"]);
});

test("a runner is relaunched in its tmux session; one already running is skipped", async () => {
  const f = fakeAgent();
  const calls = [];
  let up = false;
  f.d.run = async (cmd, args) => {
    calls.push([cmd, ...args]);
    up = true;
    return { code: 0, stdout: "", stderr: "" };
  };
  f.d.tmuxHas = async (t) => up && t === "ipsum-runner-w5";
  f.d.runnerRunning = async (slot) => slot === "ipsum-w6" || (up && slot === "ipsum-w5");
  f.d.writeEnvFile = (slot, text) => {
    assert.match(text, /^CLAUDIVERSE_TOKEN='sec'$/m);
    return `/tmp/${slot}.env`;
  };
  const runner = (slot, tmux) => ({ slot, tmux, cwd: "/srv/fleet", argv: ["/usr/bin/node", "/x/cv-runner.mjs", "--slot", slot], env: { CLAUDIVERSE_TOKEN: "sec" } });
  const r = await reopen({ seats: [], runners: [runner("ipsum-w6", "ipsum-runner-w6"), runner("ipsum-w5", "ipsum-runner-w5")] }, f.d);
  assert.deepEqual(r.runners.map((x) => [x.slot, x.outcome]), [["ipsum-w6", "skipped"], ["ipsum-w5", "started"]]);
  assert.equal(calls.length, 1);
  assert.deepEqual(calls[0].slice(0, 9), ["tmux", "new-session", "-d", "-s", "ipsum-runner-w5", "-x", "220", "-y", "50"]);
  assert.ok(!calls[0].join(" ").includes("sec"), "no value on the command line");
});

// The command tmux hands to the login shell, run by real shells: the
// arguments, the folder and the environment must arrive exactly.
test("the runner's command survives bash, sh and zsh: [1m], quotes, $ and spaces", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "cvha relaunch "));
  const script = path.join(dir, "show.mjs");
  fs.writeFileSync(script, "console.log(JSON.stringify({ argv: process.argv.slice(2), cwd: process.cwd(), tok: process.env.CLAUDIVERSE_TOKEN, odd: process.env.ODD }));");
  const argv = [process.execPath, script, "--model", "claude-opus-5-5[1m]", "--note", "it's $HOME and `x` *"];
  const shells = ["/bin/sh", "/bin/bash", "/bin/zsh"].filter((s) => fs.existsSync(s));
  assert.ok(shells.includes("/bin/sh"));
  for (const shell of shells) {
    const envFile = path.join(dir, `${path.basename(shell)}.env`);
    fs.writeFileSync(envFile, envFileText({ CLAUDIVERSE_TOKEN: "t'o k$en", ODD: "a\nb" }), { mode: 0o600 });
    const out = execFileSync(shell, ["-c", runnerCommand({ argv, cwd: dir, envFile })], { encoding: "utf8" });
    assert.deepEqual(JSON.parse(out), { argv: argv.slice(2), cwd: fs.realpathSync(dir), tok: "t'o k$en", odd: "a\nb" }, shell);
    assert.equal(fs.existsSync(envFile), false, `${shell}: the env file is deleted once read`);
  }
});
