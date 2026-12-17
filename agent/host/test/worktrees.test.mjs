import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { discoverRepos, maintainWorktrees } from "../lib/worktrees.mjs";

const git = (cwd, ...a) => execFileSync("git", a, { cwd, stdio: "ignore" });

function repo(dir, withWorktree) {
  fs.mkdirSync(dir, { recursive: true });
  git(dir, "init", "-q");
  git(dir, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x");
  if (withWorktree) git(dir, "worktree", "add", "-q", "--detach", `${dir}-wt`);
}

test("discoverRepos: repos with linked worktrees, within the depth, outside hidden and dependency folders", () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "hawt-"));
  repo(path.join(root, "a", "b", "with"), true); // depth 2: found
  repo(path.join(root, "a", "without"), false); // no worktrees: not found
  repo(path.join(root, ".hidden", "repo"), true); // hidden: skipped
  repo(path.join(root, "x", "node_modules", "repo"), true); // dependency folder: skipped
  repo(path.join(root, "1", "2", "3", "4", "deep"), true); // depth 4 + 1: beyond the limit
  assert.deepEqual(discoverRepos([root]), [path.join(root, "a", "b", "with")]);
  assert.deepEqual(discoverRepos([root], 5).sort(), [path.join(root, "1", "2", "3", "4", "deep"), path.join(root, "a", "b", "with")].sort());
});

test("maintainWorktrees: one failing repository is reported, the others still run; the report is written", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "hawt-"));
  const reportFile = path.join(dir, "report.json");
  const calls = [];
  const run = async (cmd, args) => {
    calls.push([cmd, ...args].join(" "));
    if (args.includes("/bad")) throw Object.assign(new Error("x"), { stderr: "fatal: not a git repository" });
    const sub = args[1];
    if (sub === "dedupe") return { stdout: JSON.stringify([{ path: "/good-wt", replaced: 5, file_bytes: 9 }]) };
    if (sub === "list") return { stdout: JSON.stringify([{ path: "/good", main: true }, { path: "/good-wt", managed: false, changed: 0, unpushed: 0, busy: [] }]) };
    if (sub === "probe") return { stdout: JSON.stringify({ clone: true, free_bytes: 42 }) };
    return { stdout: "" };
  };
  const lines = [];
  const r = await maintainWorktrees({ tool: "/t/cv-worktree.mjs", repos: ["/bad", "/good"], idleMin: 30, reportFile, run, log: (l) => lines.push(l) });

  assert.equal(r.repos[0].error, "fatal: not a git repository");
  assert.equal(r.repos[1].dedupe[0].replaced, 5);
  assert.equal(r.repos[1].free_bytes, 42);
  assert.ok(calls.includes("node /t/cv-worktree.mjs dedupe --all --repo /good --idle-min 30 --json"));
  assert.ok(lines.some((l) => /\/good: 1 linked \(1 not made by cv-worktree\), 1 deduped \(5 files\), 1 clean and pushed$/.test(l)));
  assert.deepEqual(JSON.parse(fs.readFileSync(reportFile, "utf8")).repos.length, 2);
  assert.ok(!calls.some((c) => / remove /.test(c)), "upkeep never removes a worktree");
});
