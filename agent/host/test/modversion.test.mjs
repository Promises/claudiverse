// node --test
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { modVersion } from "../lib/modversion.mjs";

// A config dir whose settings name a checkout holding the mod at `version`.
function setup({ version = "0.12.1", enabled = true, marketplacePath } = {}) {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), "cvmv-"));
  const repo = path.join(base, "claudiverse");
  fs.mkdirSync(path.join(repo, ".claude-plugin"), { recursive: true });
  fs.mkdirSync(path.join(repo, "mods", "claudiverse-seat", ".claude-plugin"), { recursive: true });
  fs.writeFileSync(path.join(repo, ".claude-plugin", "marketplace.json"),
    JSON.stringify({ name: "claudiverse", plugins: [{ name: "claudiverse-seat", source: "./agent/mod" }] }));
  fs.writeFileSync(path.join(repo, "mods", "claudiverse-seat", ".claude-plugin", "plugin.json"), JSON.stringify({ name: "claudiverse-seat", version }));
  const config = path.join(base, "config");
  fs.mkdirSync(config);
  fs.writeFileSync(path.join(config, "settings.json"), JSON.stringify({
    enabledPlugins: { "claudiverse-seat@claudiverse": enabled },
    extraKnownMarketplaces: { claudiverse: { source: { source: "directory", path: marketplacePath ?? repo } } },
  }));
  return { config, repo };
}

test("reads the version the config dir's marketplace checkout holds, fresh each time", () => {
  const { config, repo } = setup();
  assert.equal(modVersion(config), "0.12.1");
  // A git pull changes it with no config edit.
  fs.writeFileSync(path.join(repo, "mods", "claudiverse-seat", ".claude-plugin", "plugin.json"), JSON.stringify({ version: "0.12.2" }));
  assert.equal(modVersion(config), "0.12.2");
});

test("null where the runtime runs no claudiverse mod or a piece is unreadable", () => {
  assert.equal(modVersion(setup({ enabled: false }).config), null);
  assert.equal(modVersion(setup({ marketplacePath: "relative/path" }).config), null);
  assert.equal(modVersion(setup({ version: "not-a-version" }).config), null);
  assert.equal(modVersion(path.join(os.tmpdir(), "no-such-config-dir")), null);
});
