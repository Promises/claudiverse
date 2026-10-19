// node --test
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { install, activate, activeVersion, installed, npmPackage, sriOf, versionPath, linkPath, RuntimeError } from "../lib/runtimes.mjs";

const PKG = "@anthropic-ai/claude-code-test-x64";
const REG = "https://registry.npmjs.org";

// A package tarball whose package/claude answers --version with `says`.
function tarball(says) {
  const d = fs.mkdtempSync(path.join(os.tmpdir(), "cvrt-pkg-"));
  fs.mkdirSync(path.join(d, "package"));
  fs.writeFileSync(path.join(d, "package", "claude"), `#!/bin/sh\necho "${says} (Claude Code)"\n`, { mode: 0o755 });
  execFileSync("tar", ["-czf", path.join(d, "p.tgz"), "-C", d, "package/claude"]);
  return fs.readFileSync(path.join(d, "p.tgz"));
}

// npm as the registry answers: metadata for `version`, then its tarball.
function registry(version, tgz, { integrity = sriOf(tgz) } = {}) {
  const calls = [];
  const fetchImpl = async (url) => {
    calls.push(url);
    if (url === `${REG}/${PKG}/${version}`)
      return { ok: true, status: 200, json: async () => ({ dist: { integrity, tarball: `${REG}/${PKG}/-/x-${version}.tgz` } }) };
    if (url === `${REG}/${PKG}/-/x-${version}.tgz`) return { ok: true, status: 200, arrayBuffer: async () => tgz };
    return { ok: false, status: 404 };
  };
  return { fetchImpl, calls };
}

const dir = () => fs.mkdtempSync(path.join(os.tmpdir(), "cvrt-"));
const fails = (p, code) => assert.rejects(p, (e) => e instanceof RuntimeError && e.code === code);

test("install fetches, checks the integrity, runs the binary and puts it under versions/<v>", async () => {
  const d = dir();
  const reg = registry("2.1.900", tarball("2.1.900"));
  const r = await install({ version: "2.1.900", dir: d, fetchImpl: reg.fetchImpl, pkg: PKG });
  assert.deepEqual(r, { version: "2.1.900", path: versionPath(d, "2.1.900"), installed: true });
  assert.equal(execFileSync(versionPath(d, "2.1.900"), ["--version"]).toString().trim(), "2.1.900 (Claude Code)");
  // Again: already there, nothing downloaded.
  const again = await install({ version: "2.1.900", dir: d, fetchImpl: reg.fetchImpl, pkg: PKG });
  assert.equal(again.installed, false);
  assert.equal(reg.calls.length, 2);
  // No scratch folder left behind.
  assert.deepEqual(fs.readdirSync(path.join(d, "versions")), ["2.1.900"]);
});

test("a download that does not match npm's integrity installs nothing", async () => {
  const d = dir();
  const reg = registry("2.1.901", tarball("2.1.901"), { integrity: sriOf(Buffer.from("something else")) });
  await fails(install({ version: "2.1.901", dir: d, fetchImpl: reg.fetchImpl, pkg: PKG }), "integrity");
  assert.equal(fs.existsSync(versionPath(d, "2.1.901")), false);
  assert.deepEqual(installed(d), []);
});

test("a binary that names another version is not installed", async () => {
  const d = dir();
  const reg = registry("2.1.902", tarball("2.1.800"));
  await fails(install({ version: "2.1.902", dir: d, fetchImpl: reg.fetchImpl, pkg: PKG }), "wrong_version");
  assert.equal(fs.existsSync(versionPath(d, "2.1.902")), false);
  assert.deepEqual(fs.readdirSync(path.join(d, "versions")), []);
});

test("only a version number is taken: no URL, path or flag gets through", async () => {
  const d = dir();
  for (const v of ["../../etc", "2.1", "2.1.300; rm -rf /", "https://evil/x", "", undefined])
    await fails(install({ version: v, dir: d, fetchImpl: async () => assert.fail("fetched"), pkg: PKG }), "bad_request");
  assert.throws(() => activate({ runtime: "../x", version: "2.1.900", dir: d }), (e) => e.code === "bad_request");
});

test("activate switches current to an installed version and says which it was", async () => {
  const d = dir();
  for (const v of ["2.1.900", "2.1.910"]) {
    const reg = registry(v, tarball(v));
    await install({ version: v, dir: d, fetchImpl: reg.fetchImpl, pkg: PKG });
  }
  assert.equal(activeVersion(d, "stock+mod"), null);
  assert.deepEqual(activate({ runtime: "stock+mod", version: "2.1.900", dir: d }), { runtime: "stock+mod", version: "2.1.900", previous: null });
  assert.deepEqual(activate({ runtime: "stock+mod", version: "2.1.910", dir: d }), { runtime: "stock+mod", version: "2.1.910", previous: "2.1.900" });
  assert.equal(activeVersion(d, "stock+mod"), "2.1.910");
  // The link runs the binary it names.
  assert.equal(execFileSync(linkPath(d, "stock+mod"), ["--version"]).toString().trim(), "2.1.910 (Claude Code)");
  assert.deepEqual(installed(d), ["2.1.910", "2.1.900"]);
  // Not installed: refused, the link left as it was.
  assert.throws(() => activate({ runtime: "stock+mod", version: "2.1.999", dir: d }), (e) => e.code === "not_installed");
  assert.equal(activeVersion(d, "stock+mod"), "2.1.910");
});

test("npmPackage names this platform's package", () => {
  assert.equal(npmPackage("darwin", "arm64", false), "@anthropic-ai/claude-code-darwin-arm64");
  assert.equal(npmPackage("linux", "x64", false), "@anthropic-ai/claude-code-linux-x64");
  assert.equal(npmPackage("linux", "x64", true), "@anthropic-ai/claude-code-linux-x64-musl");
  assert.throws(() => npmPackage("aix", "ppc64", false), (e) => e.code === "unsupported");
});
