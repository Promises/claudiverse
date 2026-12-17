// Worktree upkeep: keeps this machine's git worktrees cheap without anyone
// remembering to. Every `every_min` minutes (default 60), for each repository
// under the roots that has linked worktrees:
//
//   - `git worktree prune` (drops entries whose folder is gone; never a folder)
//   - `cv-worktree dedupe --all --idle-min N`: an idle worktree's tracked
//     files become clones of the main checkout's again, where git says they
//     are identical (only on a filesystem that can clone; a worktree with a
//     process in it, or git activity in the last N minutes, is left alone)
//   - a report of every worktree: owner branch, changes, unpushed commits,
//     whether cv-worktree made it, and the volume's free space
//
// Nothing is ever removed: a finished worktree is reported, and removing it is
// a person's (or its fleet's) decision. Refs are never touched (ruling #18893).
//
// Config (all optional): "worktrees": { "enabled": true, "every_min": 60,
// "idle_min": 30, "repos": ["/abs/main/checkout", ...] }. Without "repos" the
// roots are searched, 4 folders deep.

import { execFile } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { promisify } from "node:util";

const execFileP = promisify(execFile);
const SKIP = new Set(["node_modules", "vendor", "Library", "build", "dist", "target"]);

/**
 * Main checkouts under `roots` that have at least one linked worktree: a
 * `.git` FOLDER with a non-empty `worktrees` inside. A repository is not
 * descended into (its worktrees are git's to list), nor are hidden folders.
 */
export function discoverRepos(roots, maxDepth = 4) {
  const found = [];
  const walk = (dir, depth) => {
    let entries;
    try {
      entries = fs.readdirSync(dir, { withFileTypes: true });
    } catch {
      return;
    }
    if (entries.some((e) => e.name === ".git" && e.isDirectory())) {
      try {
        if (fs.readdirSync(path.join(dir, ".git", "worktrees")).length > 0) found.push(dir);
      } catch {}
      return;
    }
    if (depth >= maxDepth) return;
    for (const e of entries) {
      if (e.isDirectory() && !e.name.startsWith(".") && !SKIP.has(e.name)) walk(path.join(dir, e.name), depth + 1);
    }
  };
  for (const r of roots || []) walk(r, 0);
  return found;
}

/**
 * One upkeep pass. `tool`: cv-worktree.mjs. Resolves the report and writes it
 * to `reportFile`. A repository that fails is reported with its error; the
 * others still run.
 */
export async function maintainWorktrees({ tool, repos, idleMin = 30, reportFile, log = () => {}, run = execFileP }) {
  const report = { at: new Date().toISOString(), tool, repos: [] };
  for (const repo of repos) {
    const entry = { repo };
    try {
      await run("git", ["-C", repo, "worktree", "prune"]);
      const d = await run("node", [tool, "dedupe", "--all", "--repo", repo, "--idle-min", String(idleMin), "--json"], { maxBuffer: 1 << 26 });
      entry.dedupe = JSON.parse(d.stdout);
      const l = await run("node", [tool, "list", "--repo", repo, "--json"], { maxBuffer: 1 << 26 });
      entry.worktrees = JSON.parse(l.stdout);
      const p = await run("node", [tool, "probe", repo, "--json"]);
      Object.assign(entry, { clone: JSON.parse(p.stdout).clone, free_bytes: JSON.parse(p.stdout).free_bytes });
      const done = entry.dedupe.filter((r) => r.replaced > 0);
      const linked = entry.worktrees.filter((w) => !w.main);
      log(
        `worktrees: ${repo}: ${linked.length} linked (${linked.filter((w) => !w.managed).length} not made by cv-worktree), ` +
          `${done.length} deduped (${done.reduce((n, r) => n + r.replaced, 0)} files), ` +
          `${linked.filter((w) => w.changed === 0 && w.unpushed === 0 && !w.busy?.length).length} clean and pushed` +
          `${entry.clone ? "" : "; this filesystem CANNOT clone"}`,
      );
    } catch (e) {
      entry.error = String(e.stderr || e.message || e).trim().split("\n").at(-1);
      log(`worktrees: ${repo}: ${entry.error}`);
    }
    report.repos.push(entry);
  }
  if (reportFile) {
    fs.mkdirSync(path.dirname(reportFile), { recursive: true });
    fs.writeFileSync(reportFile, JSON.stringify(report, null, 2) + "\n");
  }
  return report;
}
