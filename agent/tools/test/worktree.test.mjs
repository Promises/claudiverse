// cv-worktree: worktrees whose files are clones of the main checkout's.
// Correctness is asserted on every platform; the disk saving only where the
// filesystem can clone (APFS here; ext4 makes plain copies by design).
import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { canClone, cloneTree, create, dedupe, remove, MARKER } from "../cv-worktree.mjs";

const git = (cwd, ...args) => execFileSync("git", args, { cwd, encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();

// A main checkout: base commit, a gitignored toolchain, a manifest, and a
// local edit to a tracked file that a worktree must NOT inherit.
function fixture() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "cv-wt-"));
  const main = path.join(root, "main");
  fs.mkdirSync(path.join(main, "dir"), { recursive: true });
  git(root, "init", "-q", "-b", "main", main);
  git(main, "config", "user.email", "t@t");
  git(main, "config", "user.name", "t");
  fs.writeFileSync(path.join(main, "a.txt"), "one\n");
  fs.writeFileSync(path.join(main, "dir", "run.sh"), "#!/bin/sh\necho hi\n", { mode: 0o755 });
  fs.symlinkSync("dir/run.sh", path.join(main, "link"));
  fs.writeFileSync(path.join(main, ".gitignore"), "tools/\ngen/\n.claude/\n");
  git(main, "add", "-A");
  git(main, "commit", "-qm", "base");
  // What a remote holds: worktrees on it have nothing unpushed.
  git(main, "update-ref", "refs/remotes/origin/main", "HEAD");
  fs.mkdirSync(path.join(main, "tools", "cc"), { recursive: true });
  fs.writeFileSync(path.join(main, "tools", "cc", "cc1"), "compiler");
  fs.mkdirSync(path.join(main, "gen"));
  fs.writeFileSync(path.join(main, "gen", "macro.inc"), "macros");
  fs.writeFileSync(path.join(main, "gen", "other.txt"), "not matched");
  fs.mkdirSync(path.join(main, ".claudiverse"));
  fs.writeFileSync(
    path.join(main, ".claudiverse", "worktree.json"),
    JSON.stringify({ clone: ["tools/cc", "gen/*.inc"], write: { ".claude/settings.local.json": { enableAllProjectMcpServers: true } }, verify: ["tools/cc/cc1"] }),
  );
  fs.writeFileSync(path.join(main, "a.txt"), "local edit, not committed\n");
  return { root, main };
}

test("create: tracked files match base, not the main checkout's edits; extras provisioned; marker written", () => {
  const { root, main } = fixture();
  const wt = path.join(root, "wt1");
  const r = create(wt, { repo: main, base: "HEAD" });

  assert.equal(git(wt, "status", "--porcelain", "--untracked-files=no"), "");
  assert.equal(fs.readFileSync(path.join(wt, "a.txt"), "utf8"), "one\n", "the main checkout's local edit must not leak into the worktree");
  // a.txt (edited in main) and the symlink (never cloned; git writes symlinks).
  assert.equal(r.rewritten_from_git, 2, "only the edited file and the symlink come from git");
  assert.ok(fs.statSync(path.join(wt, "dir", "run.sh")).mode & 0o100, "executable bit kept");
  assert.equal(fs.readlinkSync(path.join(wt, "link")), "dir/run.sh", "symlink kept as a symlink");
  assert.equal(fs.readFileSync(path.join(wt, "tools", "cc", "cc1"), "utf8"), "compiler");
  assert.ok(fs.existsSync(path.join(wt, "gen", "macro.inc")));
  assert.ok(!fs.existsSync(path.join(wt, "gen", "other.txt")), "a glob clones only what it matches");
  assert.deepEqual(JSON.parse(fs.readFileSync(path.join(wt, ".claude", "settings.local.json"), "utf8")), { enableAllProjectMcpServers: true });
  assert.equal(r.method, canClone(main, root) ? "clone" : "copy");
  const marker = JSON.parse(fs.readFileSync(path.join(git(wt, "rev-parse", "--path-format=absolute", "--git-dir"), MARKER), "utf8"));
  assert.equal(marker.head, git(main, "rev-parse", "HEAD"));
});

test("create: a provisioning input missing from the main checkout fails loudly", () => {
  const { root, main } = fixture();
  fs.rmSync(path.join(main, "tools"), { recursive: true });
  assert.throws(() => create(path.join(root, "wt2"), { repo: main, base: "HEAD" }), /provisioning FAILED.*tools\/cc\/cc1/);
});

test("cloneTree never overwrites what is already there", () => {
  const { root, main } = fixture();
  const dst = path.join(root, "dst");
  fs.mkdirSync(path.join(dst, "cc"), { recursive: true });
  fs.writeFileSync(path.join(dst, "cc", "cc1"), "in use by a running build");
  cloneTree(path.join(main, "tools", "cc"), path.join(dst, "cc"));
  assert.equal(fs.readFileSync(path.join(dst, "cc", "cc1"), "utf8"), "in use by a running build");
});

test("remove refuses uncommitted changes and unpushed commits, then removes a clean tree", () => {
  const { root, main } = fixture();
  const wt = path.join(root, "wt3");
  create(wt, { repo: main, base: "HEAD" });

  fs.writeFileSync(path.join(wt, "a.txt"), "changed\n");
  assert.throws(() => remove(wt), /uncommitted changes/);
  git(wt, "checkout", "--", "a.txt");

  git(wt, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "work");
  assert.throws(() => remove(wt), /1 commit\(s\) on no remote and no rescue ref/);
  git(main, "update-ref", "refs/rescue/w", git(wt, "rev-parse", "HEAD"));

  remove(wt);
  assert.ok(!fs.existsSync(wt));
  assert.ok(git(main, "rev-parse", "refs/rescue/w"), "refs are never deleted");
});

test("dedupe replaces only files git says are identical, and changes no content", () => {
  const { root, main } = fixture();
  const wt = path.join(root, "wt4");
  git(main, "worktree", "add", "-q", "--detach", wt, "HEAD"); // the old way: plain files
  fs.writeFileSync(path.join(wt, "dir", "run.sh"), "#!/bin/sh\necho mine\n"); // worktree's own edit

  const r = dedupe(wt);
  if (!canClone(main, wt)) {
    assert.equal(r.skipped, "this filesystem cannot clone");
    return;
  }
  // a.txt: edited in main. run.sh: edited here. link: a symlink. Left: .gitignore.
  assert.equal(r.replaced, 1);
  assert.equal(fs.readFileSync(path.join(wt, "a.txt"), "utf8"), "one\n");
  assert.equal(fs.readFileSync(path.join(wt, "dir", "run.sh"), "utf8"), "#!/bin/sh\necho mine\n");
  assert.equal(git(wt, "status", "--porcelain"), "M dir/run.sh"); // trimmed: " M"
});

test("on macOS a different volume cannot clone (the control the probe must pass)", { skip: process.platform !== "darwin" }, () => {
  assert.equal(canClone("/usr/bin", os.tmpdir()), false);
  assert.equal(canClone(os.tmpdir(), os.tmpdir()), true);
});

test("dedupe remembers: it skips a worktree with no git activity since, and one active within --idle-min", () => {
  const { root, main } = fixture();
  const wt = path.join(root, "wt5");
  git(main, "worktree", "add", "-q", "--detach", wt, "HEAD");
  if (!canClone(main, wt)) return;

  assert.equal(dedupe(wt, { idleMin: 60 }).skipped, "active 0 min ago", "just made: a seat may be at work in it");
  assert.ok(dedupe(wt).replaced >= 1);
  assert.equal(dedupe(wt).skipped, "no git activity since it was last made or deduped", "a second run must not re-clone everything");

  // A checkout is git activity: the worktree is due again, but not while fresh.
  fs.utimesSync(path.join(main, ".git", "worktrees", "wt5", "index"), new Date(), new Date(Date.now() + 2000));
  assert.match(dedupe(wt, { idleMin: 60 }).skipped, /^active \d+ min ago$/);
  assert.equal(dedupe(wt).skipped, undefined);
});

test("a manifest path must match the main checkout's case exactly, and a miss is reported", () => {
  const { root, main } = fixture();
  fs.writeFileSync(
    path.join(main, ".claudiverse", "worktree.json"),
    JSON.stringify({ clone: ["tools/cc", "Tools/CC"], verify: ["tools/cc/cc1"] }),
  );
  const r = create(path.join(root, "wt6"), { repo: main, base: "HEAD" });
  assert.deepEqual(r.provisioned, ["tools/cc"]);
  assert.deepEqual(r.missing_in_main, ["Tools/CC"], "a wrong case is a miss on every filesystem, not only ext4");
});
