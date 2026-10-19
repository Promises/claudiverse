// Claude Code runtimes kept by version, with a `current` link per runtime that
// seats and runners start from, so an upgrade is: install the version, switch
// the link. A runner hands its --bin to every worker it spawns, so with --bin
// on the link each new worker starts on the new version, no runner restart.
//
//   <dir>/versions/<version>/claude   one Claude Code binary per version
//   <dir>/<runtime>/current           -> ../versions/<version>/claude
//
// install takes the version from npm (@anthropic-ai/claude-code-<platform>),
// checks the tarball against the registry's sha512 integrity before anything
// is unpacked, and runs the binary once (--version) before it takes its place.
// A version is never overwritten. Nothing here takes a URL or a command from
// the caller: only a version number and a runtime name.
//
// No imports beyond Node's own: a machine without the host agent runs this
// file alone (node runtimes.mjs install 2.1.301; activate stock+mod 2.1.301).
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFile } from "node:child_process";
import { fileURLToPath } from "node:url";

export const VERSION_RE = /^\d+\.\d+\.\d+$/;
const RUNTIME_RE = /^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$/;
const REGISTRY = "https://registry.npmjs.org";
export const DEFAULT_DIR = path.join(os.homedir(), ".claudiverse/runtimes");

export class RuntimeError extends Error {
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}

function checkVersion(v) {
  if (typeof v !== "string" || !VERSION_RE.test(v)) throw new RuntimeError("bad_request", `version must look like 2.1.300, not ${JSON.stringify(v)}`);
}

function checkRuntime(r) {
  if (typeof r !== "string" || !RUNTIME_RE.test(r)) throw new RuntimeError("bad_request", `bad runtime name ${JSON.stringify(r)}`);
}

// The npm package holding this machine's binary.
export function npmPackage(platform = process.platform, arch = process.arch, musl = isMusl()) {
  const os_ = { darwin: "darwin", linux: "linux", win32: "win32" }[platform];
  if (!os_ || !["x64", "arm64"].includes(arch)) throw new RuntimeError("unsupported", `no Claude Code build for ${platform}-${arch}`);
  return `@anthropic-ai/claude-code-${os_}-${arch}${os_ === "linux" && musl ? "-musl" : ""}`;
}

function isMusl() {
  if (process.platform !== "linux") return false;
  return !process.report?.getReport?.()?.header?.glibcVersionRuntime;
}

export const versionPath = (dir, v) => path.join(dir, "versions", v, "claude");
export const linkPath = (dir, runtime) => path.join(dir, runtime, "current");

function exec(cmd, args, opts = {}) {
  return new Promise((resolve) => {
    execFile(cmd, args, { timeout: 60_000, maxBuffer: 1 << 20, ...opts }, (err, stdout, stderr) =>
      resolve({ code: err ? (typeof err.code === "number" ? err.code : 1) : 0, stdout: String(stdout), stderr: String(stderr) }));
  });
}

// What `claude --version` says, run with the updater off.
async function binaryVersion(bin) {
  const r = await exec(bin, ["--version"], { env: { ...process.env, DISABLE_AUTOUPDATER: "1" } });
  return r.code === 0 ? (r.stdout.trim().match(/^(\d+\.\d+\.\d+)/) || [])[1] ?? null : null;
}

export function sriOf(buf) {
  return "sha512-" + crypto.createHash("sha512").update(buf).digest("base64");
}

// Install `version` under `dir`. Resolves { version, path, installed }:
// installed false when that version was already there and runs.
// fetchImpl and pkg are for tests.
export async function install({ version, dir = DEFAULT_DIR, fetchImpl = fetch, pkg = npmPackage(), log = () => {} }) {
  checkVersion(version);
  const target = versionPath(dir, version);
  if (fs.existsSync(target)) {
    const v = await binaryVersion(target);
    if (v !== version) throw new RuntimeError("broken", `${target} exists but says ${v ?? "nothing"} to --version; remove it by hand`);
    return { version, path: target, installed: false };
  }

  const meta = await fetchImpl(`${REGISTRY}/${pkg}/${version}`);
  if (!meta.ok) throw new RuntimeError("not_found", `npm has no ${pkg}@${version} (HTTP ${meta.status})`);
  const dist = (await meta.json())?.dist || {};
  if (typeof dist.integrity !== "string" || !dist.integrity.startsWith("sha512-") || typeof dist.tarball !== "string" || !dist.tarball.startsWith(`${REGISTRY}/`))
    throw new RuntimeError("bad_metadata", `npm's metadata for ${pkg}@${version} has no sha512 integrity or registry tarball`);
  log(`runtime ${version}: downloading ${pkg}`);
  const res = await fetchImpl(dist.tarball);
  if (!res.ok) throw new RuntimeError("download_failed", `${dist.tarball}: HTTP ${res.status}`);
  const tgz = Buffer.from(await res.arrayBuffer());
  if (sriOf(tgz) !== dist.integrity) throw new RuntimeError("integrity", `${pkg}@${version}: the download does not match npm's integrity hash; nothing installed`);

  // Unpacked and run in a scratch folder beside the target, then renamed in.
  fs.mkdirSync(path.join(dir, "versions"), { recursive: true });
  const tmp = fs.mkdtempSync(path.join(dir, "versions", `.${version}-`));
  try {
    fs.writeFileSync(path.join(tmp, "pkg.tgz"), tgz);
    const x = await exec("tar", ["-xzf", path.join(tmp, "pkg.tgz"), "-C", tmp, "package/claude"]);
    if (x.code !== 0) throw new RuntimeError("unpack_failed", `tar: ${x.stderr.trim() || `exit ${x.code}`}`);
    const bin = path.join(tmp, "package", "claude");
    fs.chmodSync(bin, 0o755);
    const said = await binaryVersion(bin);
    if (said !== version) throw new RuntimeError("wrong_version", `the ${version} package's binary says ${said ?? "nothing"} to --version`);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.renameSync(bin, target);
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
  log(`runtime ${version}: installed at ${target}`);
  return { version, path: target, installed: true };
}

// The version a runtime's current link points at, or null (no link, or one
// that does not point into versions/<version>/claude).
export function activeVersion(dir, runtime) {
  try {
    const to = fs.readlinkSync(linkPath(dir, runtime));
    const m = to.match(/(?:^|\/)versions\/(\d+\.\d+\.\d+)\/claude$/);
    return m ? m[1] : null;
  } catch {
    return null;
  }
}

// The installed versions, newest first.
export function installed(dir = DEFAULT_DIR) {
  let names = [];
  try {
    names = fs.readdirSync(path.join(dir, "versions"));
  } catch {}
  const key = (v) => v.split(".").map((n) => n.padStart(6, "0")).join(".");
  return names.filter((n) => VERSION_RE.test(n) && fs.existsSync(versionPath(dir, n))).sort((a, b) => (key(a) < key(b) ? 1 : -1));
}

// Point `runtime`'s current link at an installed version, in one rename, so
// a seat starting meanwhile gets the old binary or the new, never no binary.
// Resolves { runtime, version, previous }.
export function activate({ runtime, version, dir = DEFAULT_DIR }) {
  checkRuntime(runtime);
  checkVersion(version);
  if (!fs.existsSync(versionPath(dir, version))) throw new RuntimeError("not_installed", `${version} is not installed in ${dir}; install it first`);
  const link = linkPath(dir, runtime);
  const previous = activeVersion(dir, runtime);
  fs.mkdirSync(path.dirname(link), { recursive: true });
  const tmp = `${link}.${process.pid}.${Date.now()}`;
  fs.symlinkSync(path.join("..", "versions", version, "claude"), tmp);
  fs.renameSync(tmp, link);
  return { runtime, version, previous };
}

// --- run alone ---------------------------------------------------------------------

const usage = `usage: node runtimes.mjs [--dir DIR] list | install VERSION | activate RUNTIME VERSION
  DIR defaults to ${DEFAULT_DIR}`;

async function main(argv) {
  let dir = DEFAULT_DIR;
  if (argv[0] === "--dir") {
    dir = path.resolve(argv[1] ?? "");
    argv = argv.slice(2);
  }
  const [cmd, a, b] = argv;
  if (cmd === "list") {
    for (const v of installed(dir)) console.log(v);
    for (const r of fs.existsSync(dir) ? fs.readdirSync(dir) : []) {
      const v = r !== "versions" ? activeVersion(dir, r) : null;
      if (v) console.log(`${r}/current -> ${v}`);
    }
  } else if (cmd === "install") {
    const r = await install({ version: a, dir, log: console.log });
    console.log(r.installed ? `installed ${r.version} at ${r.path}` : `${r.version} is already installed at ${r.path}`);
  } else if (cmd === "activate") {
    const r = activate({ runtime: a, version: b, dir });
    console.log(`${r.runtime}/current -> ${r.version} (was ${r.previous ?? "nothing"})`);
  } else {
    console.error(usage);
    return 2;
  }
  return 0;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main(process.argv.slice(2)).then((c) => process.exit(c), (e) => {
    console.error(e instanceof RuntimeError ? `${e.code}: ${e.message}` : e.stack);
    process.exit(1);
  });
}
