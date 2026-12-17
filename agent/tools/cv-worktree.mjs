#!/usr/bin/env node
// cv-worktree — git worktrees that cost almost no disk, provisioned the same
// way every time.
//
//   cv-worktree create <path> [--repo DIR] [--base REF] [--branch NAME | --detach] [--json]
//   cv-worktree remove <path> [--force]
//   cv-worktree list   [--repo DIR] [--json]
//   cv-worktree dedupe <path> | --all [--repo DIR] [--idle-min N] [--dry-run] [--json]
//   cv-worktree probe  [DIR]
//
// CLONES, NOT COPIES. `git worktree add` writes every tracked file out fresh,
// and a plain cp/rsync of the gitignored inputs copies them too: a ipsum-fleet worktree
// was ~430 MB, 31 of them 13 GB (measured on the M5, 2026-10-21). Here every
// file is a copy-on-write clone of the main checkout's: clonefile(2) on APFS,
// a reflink on btrfs or XFS (reflink=1). A clone shares the source's blocks
// until either side writes, so it is safe where a hard link is not. Measured:
// `cp -cR` of lorem-fleet's 460 MB build/eu took 6 s and ~27 MB of the volume; `cp -R`
// took 15 s and 474 MB.
//
// ⚠️ `du` CANNOT SEE SHARED BLOCKS: it reports a clone at full size. Every
// disk figure here is the volume's free space (statfs), before and after.
//
// Where the filesystem cannot clone (ext4: the XPS 13 and XPS 15 today) the
// same calls make plain copies and say so: the worktree is still made and
// provisioned, it just costs its full size.
//
// What a worktree of each repo needs beyond its tracked files is in
// worktree-manifests.json (or the repo's own .claudiverse/worktree.json).

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const DARWIN = process.platform === "darwin";
export const MARKER = "cv-worktree.json";

// --- git -------------------------------------------------------------------

function git(cwd, args, opts = {}) {
  return execFileSync("git", args, { cwd, encoding: "utf8", maxBuffer: 1 << 30, stdio: ["pipe", "pipe", opts.quiet ? "ignore" : "pipe"], input: opts.input });
}

function gitOk(cwd, args) {
  try {
    git(cwd, args, { quiet: true });
    return true;
  } catch {
    return false;
  }
}

/** The main working tree of the repository `dir` belongs to (not a linked worktree's). */
export function mainTree(dir) {
  const common = git(dir, ["rev-parse", "--path-format=absolute", "--git-common-dir"]).trim();
  if (path.basename(common) !== ".git") throw new Error(`${dir}: not a non-bare repository (git common dir ${common})`);
  return path.dirname(common);
}

function gitDir(worktree) {
  return git(worktree, ["rev-parse", "--path-format=absolute", "--git-dir"]).trim();
}

function defaultBase(main) {
  // The remote's default branch when there is one (what Claude Code's own
  // worktrees use), else the main checkout's HEAD.
  for (const remote of ["origin", "fleet"]) {
    try {
      return git(main, ["rev-parse", "--abbrev-ref", `${remote}/HEAD`], { quiet: true }).trim();
    } catch {}
  }
  return "HEAD";
}

// --- cloning ---------------------------------------------------------------
//
// ⚠️ NEITHER PLATFORM'S CLONE CALL SAYS WHETHER IT CLONED. MEASURED on the M5
// (APFS, Node 24): fs.copyFileSync with COPYFILE_FICLONE made a FULL copy (a
// 600 MB file took 608 MB of the volume), and COPYFILE_FICLONE_FORCE fails
// ENOSYS: libuv does not clone on macOS. `cp -c` does (the same file: no space
// used), but falls back to a full copy without a word when it cannot (man cp).
// So on macOS a clone is `cp -c`, and whether one is possible is read off the
// filesystem: the same volume, and that volume APFS. On Linux libuv's
// FICLONE_FORCE is the reflink ioctl and fails where there is none (ext4), so
// there the probe really tries one.

function mountOf(dir) {
  const line = execFileSync("df", ["-P", dir], { encoding: "utf8" }).trim().split("\n").at(-1);
  return /\d+%\s+(\/.*)$/.exec(line)?.[1] ?? null;
}

/** Can files be cloned from `srcDir` into `dstDir`? */
export function canClone(srcDir, dstDir) {
  if (DARWIN) {
    // The same MOUNT, not the same st_dev: every volume of an APFS container
    // reports one device number (measured: the sealed system volume's /usr/bin
    // and the data volume's $HOME both 16777230).
    const mnt = mountOf(dstDir);
    if (!mnt || mountOf(srcDir) !== mnt) return false;
    const line = execFileSync("mount", [], { encoding: "utf8" }).split("\n").find((l) => l.includes(` on ${mnt} (`));
    return !!line && /\(apfs[,)]/.test(line) && !/read-only/.test(line);
  }
  const tag = `.cv-clone-probe-${process.pid}-${Date.now()}`;
  const src = path.join(srcDir, `${tag}-src`);
  const dst = path.join(dstDir, `${tag}-dst`);
  try {
    fs.writeFileSync(src, "probe");
    fs.copyFileSync(src, dst, fs.constants.COPYFILE_FICLONE_FORCE);
    return true;
  } catch {
    return false;
  } finally {
    fs.rmSync(src, { force: true });
    fs.rmSync(dst, { force: true });
  }
}

export function freeBytes(dir) {
  const s = fs.statfsSync(dir);
  return Number(s.bavail) * Number(s.bsize);
}

function cp(args) {
  execFileSync("cp", args, { stdio: ["ignore", "ignore", "pipe"] });
}

/**
 * Clone files that keep their names: `names` in `srcDir` into `dstDir`, which
 * exists. Missing-only. macOS: `cp -c`, a few hundred files per call (one call
 * per file would be ~28k processes for ipsum-fleet). Linux: a reflink where the
 * filesystem has them, else a plain copy.
 */
export function cloneInto(srcDir, names, dstDir) {
  // Filtered here, not with `cp -n`: macOS cp -n EXITS 1 when it skips a file
  // (measured), which is indistinguishable from a real failure.
  names = names.filter((n) => !fs.existsSync(path.join(dstDir, n)) && !isSymlink(path.join(dstDir, n)));
  if (DARWIN) {
    for (let i = 0; i < names.length; i += 400) cp(["-c", ...names.slice(i, i + 400).map((n) => path.join(srcDir, n)), dstDir + "/"]);
    return;
  }
  for (const n of names) {
    try {
      fs.copyFileSync(path.join(srcDir, n), path.join(dstDir, n), fs.constants.COPYFILE_FICLONE | fs.constants.COPYFILE_EXCL);
    } catch (e) {
      if (e.code !== "EEXIST") throw e;
    }
  }
}

/**
 * Clone a file, symlink or whole directory `src` to `dst` with `cp`, symlinks
 * kept as symlinks. Missing-only: what already exists at `dst` is left alone
 * (a slot may be mid-run; clobbering a toolchain under a running build is
 * unrecoverable). Returns whether there was anything to clone.
 */
export function cloneTree(src, dst) {
  let st;
  try {
    st = fs.lstatSync(src);
  } catch {
    return false;
  }
  const absent = !fs.existsSync(dst) && !isSymlink(dst);
  if (absent) {
    // The common case, in one process: nothing there to preserve.
    fs.mkdirSync(path.dirname(dst), { recursive: true });
    cp(DARWIN ? ["-c", "-RP", src, dst] : ["--reflink=auto", "-a", src, dst]);
    return true;
  }
  if (!st.isDirectory() || !fs.lstatSync(dst).isDirectory()) return true; // present: left alone
  // A partly provisioned folder: clone only what is missing, folder by folder.
  const files = [];
  for (const name of fs.readdirSync(src)) {
    const s = path.join(src, name);
    const d = path.join(dst, name);
    if (fs.lstatSync(s).isFile()) files.push(name);
    else cloneTree(s, d);
  }
  cloneInto(src, files, dst);
  return true;
}

function isSymlink(p) {
  try {
    return fs.lstatSync(p).isSymbolicLink();
  } catch {
    return false;
  }
}

// --- manifests -------------------------------------------------------------

/**
 * The provisioning manifest for the repository whose main tree is `main`: its
 * own `.claudiverse/worktree.json` if it has one, else the first entry of
 * worktree-manifests.json whose `detect` path exists in it (paths, not remote
 * URLs: lorem-fleet has no origin, and checkouts sit at different paths per host).
 */
export function manifestFor(main, builtins = loadBuiltins()) {
  const own = path.join(main, ".claudiverse", "worktree.json");
  if (fs.existsSync(own)) return { name: "repo", ...JSON.parse(fs.readFileSync(own, "utf8")) };
  for (const [name, m] of Object.entries(builtins)) {
    if ((m.detect || []).some((p) => fs.existsSync(path.join(main, p)))) return { name, ...m };
  }
  return { name: null, clone: [], write: {}, verify: [] };
}

function loadBuiltins() {
  const f = path.join(HERE, "worktree-manifests.json");
  return fs.existsSync(f) ? JSON.parse(fs.readFileSync(f, "utf8")) : {};
}

/**
 * Does `rel` exist under `main` with exactly this case? APFS finds
 * src/Websocket for src/WebSocket; ext4 does not, so a manifest written on a
 * Mac would provision nothing on the XPS machines (ipsum-admin, 2026-10-21).
 */
function existsExact(main, rel) {
  let dir = main;
  for (const seg of rel.split("/").filter(Boolean)) {
    try {
      if (!fs.readdirSync(dir).includes(seg)) return false;
    } catch {
      return false;
    }
    dir = path.join(dir, seg);
  }
  return true;
}

/** Expand a manifest path; a `*` is allowed in its last segment only. */
export function expand(main, rel) {
  if (!rel.includes("*")) return existsExact(main, rel) ? [rel] : [];
  const dir = path.dirname(rel);
  const re = new RegExp("^" + path.basename(rel).split("*").map((s) => s.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "$");
  try {
    return fs.readdirSync(path.join(main, dir)).filter((n) => re.test(n)).map((n) => path.join(dir, n));
  } catch {
    return [];
  }
}

/** Provision worktree `wt` from main tree `main` per `manifest`. Returns what it did. */
export function provision(main, wt, manifest) {
  const cloned = [];
  const missing = [];
  for (const rel of manifest.clone || []) {
    const hits = expand(main, rel);
    if (hits.length === 0 && !rel.includes("*")) missing.push(rel);
    for (const h of hits) if (cloneTree(path.join(main, h), path.join(wt, h))) cloned.push(h);
  }
  const written = [];
  for (const [rel, content] of Object.entries(manifest.write || {})) {
    const dst = path.join(wt, rel);
    if (fs.existsSync(dst)) continue;
    fs.mkdirSync(path.dirname(dst), { recursive: true });
    fs.writeFileSync(dst, typeof content === "string" ? content : JSON.stringify(content, null, 2) + "\n");
    written.push(rel);
  }
  // VERIFY, do not assume: a copy that half-completed looks like a good one
  // until a worker burns a task on it (cv-fleet-lorem-fleet.sh 9b).
  const bad = (manifest.verify || []).filter((rel) => {
    try {
      return fs.statSync(path.join(wt, rel)).size === 0;
    } catch {
      return true;
    }
  });
  return { cloned, written, missing, bad };
}

// --- create ----------------------------------------------------------------

/**
 * Make a worktree at `dest` whose tracked files are clones of the main
 * checkout's wherever their content is the same as `base`'s:
 *
 *   1. `git worktree add --no-checkout` (HEAD at base, nothing written)
 *   2. clone every file of base's tree that the main checkout has
 *   3. `git reset` + `update-index --refresh`: git hashes each clone
 *   4. check out ONLY the paths that differ from base, or are missing
 *
 * so a file the main checkout has modified, or that changed between its
 * commit and base, is rewritten from git; every other file stays a clone.
 * Then the manifest's gitignored inputs are cloned in, and the result is
 * verified: `git status` shows no tracked file changed.
 */
export function create(dest, opts = {}) {
  const main = mainTree(opts.repo || process.cwd());
  dest = path.resolve(dest);
  if (fs.existsSync(dest) && fs.readdirSync(dest).length > 0) throw new Error(`${dest} exists and is not empty`);
  fs.mkdirSync(path.dirname(dest), { recursive: true });
  const base = opts.base || defaultBase(main);
  const before = freeBytes(path.dirname(dest));
  const clones = canClone(main, path.dirname(dest));

  // 1.
  const add = ["worktree", "add", "--no-checkout"];
  if (opts.branch && gitOk(main, ["rev-parse", "--verify", "--quiet", `refs/heads/${opts.branch}`])) add.push(dest, opts.branch);
  else if (opts.branch) add.push("-b", opts.branch, dest, base);
  else add.push("--detach", dest, base);
  git(main, add, { quiet: true });

  // 2. Clone base's tracked files from the main checkout, a directory at a time.
  let tracked = 0;
  const byDir = new Map();
  for (const e of git(dest, ["ls-tree", "-r", "-z", "HEAD"]).split("\0").filter(Boolean)) {
    const tab = e.indexOf("\t");
    const [mode, type] = e.slice(0, tab).split(" ");
    const rel = e.slice(tab + 1);
    if (type !== "blob" || mode === "120000") continue; // symlinks: few; git writes them in step 4
    try {
      if (!fs.lstatSync(path.join(main, rel)).isFile()) continue;
    } catch {
      continue; // not in the main checkout: git writes it in step 4
    }
    const dir = path.dirname(rel);
    if (!byDir.has(dir)) byDir.set(dir, []);
    byDir.get(dir).push(path.basename(rel));
  }
  for (const [dir, names] of byDir) {
    fs.mkdirSync(path.join(dest, dir), { recursive: true });
    cloneInto(path.join(main, dir), names, path.join(dest, dir));
    tracked += names.length;
  }

  // 3-4. Let git find what differs from base and write only that.
  git(dest, ["reset", "-q"]);
  try {
    git(dest, ["update-index", "-q", "--refresh"], { quiet: true });
  } catch {} // exits 1 when files differ: that is what step 4 is for
  const stale = [...new Set(git(dest, ["ls-files", "-m", "-d", "-z"]).split("\0").filter(Boolean))];
  if (stale.length) git(dest, ["checkout-index", "-f", "-z", "--stdin"], { input: stale.join("\0") + "\0" });
  const dirty = git(dest, ["status", "--porcelain", "--untracked-files=no"]).trim();
  if (dirty) throw new Error(`${dest}: tracked files still differ from ${base} after checkout:\n${dirty}`);

  const manifest = manifestFor(main, opts.builtins);
  const prov = provision(main, dest, manifest);
  const result = {
    path: dest,
    main,
    base,
    branch: opts.branch || null,
    head: git(dest, ["rev-parse", "HEAD"]).trim(),
    method: clones ? "clone" : "copy",
    tracked_cloned: tracked,
    rewritten_from_git: stale.length,
    manifest: manifest.name,
    provisioned: prov.cloned,
    written: prov.written,
    missing_in_main: prov.missing,
    verify_failed: prov.bad,
    disk_used_bytes: Math.max(0, before - freeBytes(path.dirname(dest))),
    created: new Date().toISOString(),
    by: process.env.CLAUDIVERSE_TITLE || null,
  };
  fs.writeFileSync(path.join(gitDir(dest), MARKER), JSON.stringify(result, null, 2) + "\n");
  if (prov.bad.length) throw Object.assign(new Error(`${dest}: provisioning FAILED, missing or empty: ${prov.bad.join(", ")}`), { result });
  return result;
}

// --- inspect / remove ------------------------------------------------------

/** Every worktree of the repository at `main`, the main tree first. */
export function worktrees(main) {
  const out = [];
  let cur = null;
  for (const line of git(main, ["worktree", "list", "--porcelain"]).split("\n")) {
    if (line.startsWith("worktree ")) out.push((cur = { path: line.slice(9) }));
    else if (cur && line.startsWith("HEAD ")) cur.head = line.slice(5);
    else if (cur && line.startsWith("branch ")) cur.branch = line.slice(7).replace(/^refs\/heads\//, "");
    else if (cur && line === "detached") cur.branch = null;
    else if (cur && line.startsWith("prunable")) cur.prunable = true;
    else if (cur && line.startsWith("locked")) cur.locked = true;
  }
  return out;
}

/** Commits on `wt`'s HEAD that no remote-tracking ref and no refs/rescue ref holds. */
export function unpushed(wt) {
  const out = git(wt, ["rev-list", "HEAD", "--not", "--remotes", "--glob=refs/rescue/*"]).trim();
  return out ? out.split("\n").length : 0;
}

// Every process's current directory, read once per 10 s: lsof takes ~1 s, and
// a listing asks it for every worktree (80 on the M5).
let cwds = { at: 0, list: [] };
function processCwds() {
  if (Date.now() - cwds.at < 10_000) return cwds.list;
  const list = [];
  try {
    const out = execFileSync("lsof", ["-a", "-d", "cwd", "-Fpn"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"], maxBuffer: 1 << 26 });
    let pid = null;
    for (const line of out.split("\n")) {
      if (line[0] === "p") pid = Number(line.slice(1));
      else if (line[0] === "n") list.push([pid, line.slice(1)]);
    }
  } catch {}
  cwds = { at: Date.now(), list };
  return list;
}

/** Processes whose current directory is inside `dir` (a seat or build at work there). */
export function busy(dir) {
  const prefix = dir.endsWith(path.sep) ? dir : dir + path.sep;
  return processCwds().filter(([, cwd]) => cwd === dir || cwd.startsWith(prefix)).map(([pid]) => pid);
}

export function describe(wt, isMain = false) {
  const info = { path: wt.path, branch: wt.branch ?? null, head: wt.head, main: isMain };
  if (wt.prunable || !fs.existsSync(wt.path)) return { ...info, prunable: true };
  let marker = null;
  try {
    marker = JSON.parse(fs.readFileSync(path.join(gitDir(wt.path), MARKER), "utf8"));
  } catch {}
  let changed = null;
  try {
    changed = git(wt.path, ["status", "--porcelain"]).split("\n").filter(Boolean).length;
  } catch {}
  return {
    ...info,
    managed: !!marker,
    method: marker?.method ?? null,
    created: marker?.created ?? fs.statSync(wt.path).birthtime.toISOString(),
    changed,
    unpushed: isMain ? null : unpushed(wt.path),
    busy: isMain ? [] : busy(wt.path),
  };
}

/**
 * Remove a worktree. Refuses one with uncommitted changes, with commits that
 * exist nowhere else (no remote-tracking or rescue ref), or with a process
 * working in it, unless `force`. The branch is never deleted: ledger facts
 * cite branch SHAs (ruling #18893).
 */
export function remove(dest, { force = false } = {}) {
  dest = path.resolve(dest);
  const main = mainTree(dest);
  if (dest === main) throw new Error(`${dest} is the main checkout`);
  if (!force) {
    const why = [];
    const changed = git(dest, ["status", "--porcelain"]).trim();
    if (changed) why.push(`uncommitted changes:\n${changed}`);
    const n = unpushed(dest);
    if (n) why.push(`${n} commit(s) on no remote and no rescue ref`);
    const pids = busy(dest);
    if (pids.length) why.push(`in use by pid ${pids.join(", ")}`);
    if (why.length) throw new Error(`refusing to remove ${dest}: ${why.join("; ")}`);
  }
  // --force: git refuses a tree with untracked files; we checked what matters.
  git(main, ["worktree", "remove", "--force", dest]);
  return { removed: dest };
}

// --- dedupe ----------------------------------------------------------------

function indexEntries(dir) {
  const map = new Map();
  for (const e of git(dir, ["ls-files", "-s", "-z"]).split("\0").filter(Boolean)) {
    const tab = e.indexOf("\t");
    const [mode, blob, stage] = e.slice(0, tab).split(" ");
    if (stage === "0") map.set(e.slice(tab + 1), `${mode} ${blob}`);
  }
  return map;
}

function modifiedSet(dir) {
  try {
    git(dir, ["update-index", "-q", "--refresh"], { quiet: true });
  } catch {}
  return new Set(git(dir, ["ls-files", "-m", "-d", "-z"]).split("\0").filter(Boolean));
}

/**
 * Turn an existing worktree's tracked files back into clones of the main
 * checkout's. A file is replaced only when GIT says the two are the same: the
 * same blob and mode in both indexes, and unmodified in both working trees.
 * Clones are made in a scratch folder beside the files and renamed over them,
 * so a file is never missing and a failure leaves the original.
 *
 * ⚠️ A write landing between git's check and the rename would be lost, so a
 * worktree with a process working in it is skipped (`busy`); run it on idle
 * worktrees only.
 */
export function dedupe(wtPath, { dryRun = false, idleMin = 0 } = {}) {
  wtPath = path.resolve(wtPath);
  const main = mainTree(wtPath);
  if (wtPath === main) return { path: wtPath, skipped: "main checkout" };
  // Read BEFORE anything here refreshes the index (which touches it).
  const gd = gitDir(wtPath);
  const markerFile = path.join(gd, MARKER);
  let marker = {};
  try {
    marker = JSON.parse(fs.readFileSync(markerFile, "utf8"));
  } catch {}
  const active = lastGitActivity(gd);
  const done = Date.parse(marker.deduped_at || marker.created || 0);
  // Whole milliseconds: the marker's time is, a file's mtime is finer, and the
  // final refresh can land in the same millisecond as the marker.
  if (done >= Math.floor(active)) return { path: wtPath, skipped: "no git activity since it was last made or deduped" };
  const idleFor = (Date.now() - active) / 60000;
  // A build in a container writes through a bind mount that lsof cannot see;
  // recent git activity is the sign a seat is at work there.
  if (idleMin > 0 && idleFor < idleMin) return { path: wtPath, skipped: `active ${Math.max(0, Math.floor(idleFor))} min ago` };
  const pids = busy(wtPath);
  if (pids.length) return { path: wtPath, skipped: `in use by pid ${pids.join(", ")}` };
  if (!canClone(main, wtPath)) return { path: wtPath, skipped: "this filesystem cannot clone" };

  const mine = indexEntries(wtPath);
  const theirs = indexEntries(main);
  const dirtyHere = modifiedSet(wtPath);
  const dirtyMain = modifiedSet(main);
  const before = freeBytes(wtPath);
  const byDir = new Map();
  let bytes = 0;
  for (const [rel, id] of mine) {
    if (theirs.get(rel) !== id || dirtyHere.has(rel) || dirtyMain.has(rel) || id.startsWith("120000") || id.startsWith("160000")) continue;
    try {
      const s = fs.lstatSync(path.join(wtPath, rel));
      if (!s.isFile() || !fs.lstatSync(path.join(main, rel)).isFile()) continue;
      bytes += s.size;
    } catch {
      continue;
    }
    const dir = path.dirname(rel);
    if (!byDir.has(dir)) byDir.set(dir, []);
    byDir.get(dir).push(path.basename(rel));
  }
  let replaced = 0;
  for (const [dir, names] of byDir) {
    replaced += names.length;
    if (dryRun) continue;
    const tmp = path.join(wtPath, dir, `.cv-dedupe-${process.pid}`);
    fs.mkdirSync(tmp);
    try {
      cloneInto(path.join(main, dir), names, tmp);
      for (const n of names) fs.renameSync(path.join(tmp, n), path.join(wtPath, dir, n));
    } finally {
      fs.rmSync(tmp, { recursive: true, force: true });
    }
  }
  if (!dryRun) {
    try {
      git(wtPath, ["update-index", "-q", "--refresh"], { quiet: true });
    } catch {}
    // After the refresh, which touches the index: the next run skips this
    // worktree until git is used in it again.
    fs.writeFileSync(markerFile, JSON.stringify({ ...marker, deduped_at: new Date().toISOString() }, null, 2) + "\n");
  }
  // ⚠️ MEASURED on the M5: 27,851 files (352 MB) deduped, 0 MB freed at once.
  // Time Machine's hourly local snapshots (kept 24 h) still hold the replaced
  // blocks; the space returns as they expire. A creation frees nothing and so
  // shows its saving at once.
  const held = DARWIN && !dryRun && localSnapshots(wtPath) > 0;
  return {
    path: wtPath,
    replaced,
    file_bytes: bytes,
    disk_freed_bytes: dryRun ? 0 : Math.max(0, freeBytes(wtPath) - before),
    ...(held ? { note: "local Time Machine snapshots hold the old blocks: the space returns as they expire (up to 24 h)" } : {}),
    dry_run: dryRun,
  };
}

/** When git was last used in the worktree whose git dir is `gd`: its index, HEAD or HEAD reflog. */
function lastGitActivity(gd) {
  let t = 0;
  for (const f of ["index", "HEAD", "logs/HEAD"]) {
    try {
      t = Math.max(t, fs.statSync(path.join(gd, f)).mtimeMs);
    } catch {}
  }
  return t;
}

function localSnapshots(dir) {
  try {
    return execFileSync("tmutil", ["listlocalsnapshots", mountOf(dir) || "/"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).split("\n").filter((l) => l.includes(".local")).length;
  } catch {
    return 0;
  }
}

// --- CLI -------------------------------------------------------------------

function parse(argv) {
  const o = { _: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (["--json", "--detach", "--force", "--all", "--dry-run"].includes(a)) o[a.slice(2).replace("-", "_")] = true;
    else if (a.startsWith("--")) o[a.slice(2)] = argv[++i];
    else o._.push(a);
  }
  return o;
}

const mb = (b) => `${(b / 1048576).toFixed(0)} MB`;

function cli(argv) {
  const [cmd, ...rest] = argv;
  const o = parse(rest);
  const out = (v, text) => console.log(o.json ? JSON.stringify(v, null, 2) : text);
  switch (cmd) {
    case "create": {
      if (!o._[0]) throw new Error("usage: cv-worktree create <path> [--repo DIR] [--base REF] [--branch NAME | --detach]");
      const r = create(o._[0], { repo: o.repo, base: o.base, branch: o.branch });
      if (r.method === "copy") console.error(`cv-worktree: ⚠️ ${path.dirname(r.path)} cannot clone from ${r.main}: files were COPIED (full size)`);
      // A manifest path the main checkout does not have is skipped, never
      // silently: a wrong case resolves on APFS and on nothing else (ipsum-fleet's
      // src/WebSocket, reported by ipsum-admin 2026-10-21).
      if (r.missing_in_main.length) console.error(`cv-worktree: ⚠️ not in the main checkout, so not provisioned: ${r.missing_in_main.join(", ")}`);
      return out(r, `${r.path}\n  ${r.method}: ${r.tracked_cloned} tracked files, ${r.rewritten_from_git} rewritten from git; base ${r.base} (${r.head.slice(0, 9)})\n  provisioned (${r.manifest ?? "no manifest"}): ${r.provisioned.join(", ") || "-"}${r.written.length ? `; wrote ${r.written.join(", ")}` : ""}\n  disk used: ${mb(r.disk_used_bytes)}`);
    }
    case "remove":
      return out(remove(o._[0], { force: o.force }), `removed ${path.resolve(o._[0])}`);
    case "list": {
      const m = mainTree(o.repo || process.cwd());
      const rows = worktrees(m).map((w, i) => describe(w, i === 0));
      return out(rows, rows.map((r) => (r.prunable ? `${r.path}  PRUNABLE` : `${r.path}  ${r.branch ?? "(detached)"}  ${r.main ? "main" : r.managed ? r.method : "UNMANAGED"}  changed=${r.changed} unpushed=${r.unpushed ?? "-"}${r.busy?.length ? " BUSY" : ""}`)).join("\n"));
    }
    case "dedupe": {
      const m = mainTree(o.repo || process.cwd());
      const targets = o.all ? worktrees(m).slice(1).filter((w) => !w.prunable).map((w) => w.path) : [o._[0]];
      const rows = targets.map((t) => dedupe(t, { dryRun: o.dry_run, idleMin: Number(o["idle-min"] || 0) }));
      return out(rows, rows.map((r) => (r.skipped ? `${r.path}  skipped: ${r.skipped}` : `${r.path}  ${r.replaced} files (${mb(r.file_bytes)})${r.dry_run ? " would be" : ""} cloned; disk freed ${mb(r.disk_freed_bytes)}${r.note ? ` (${r.note})` : ""}`)).join("\n"));
    }
    case "probe": {
      const dir = path.resolve(o._[0] || process.cwd());
      let main = dir;
      try {
        main = mainTree(dir);
      } catch {}
      const ok = canClone(main, dir);
      return out({ dir, main, clone: ok, free_bytes: freeBytes(dir) }, `${dir}: ${ok ? "can clone" : "CANNOT clone (plain copies)"} from ${main}; ${mb(freeBytes(dir))} free`);
    }
    default:
      throw new Error("usage: cv-worktree create|remove|list|dedupe|probe (see the header of cv-worktree.mjs)");
  }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    cli(process.argv.slice(2));
  } catch (e) {
    console.error(`cv-worktree: ${e.message}`);
    process.exit(1);
  }
}
