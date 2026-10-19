// The claudiverse-seat mod version a runtime's seats start with: what the
// config dir's settings.json names as the "claudiverse" directory marketplace,
// that marketplace's claudiverse-seat source, its plugin.json version. Read
// fresh: a git pull of the checkout changes it without touching any config.
// Null when the runtime runs no such mod (the patched runtime) or any piece is
// unreadable. The server compares it with what a seat registered
// ("[claudiverse-mod 0.12.1]") to find seats on an older mod.
import fs from "node:fs";
import path from "node:path";

const VERSION = /^\d+\.\d+\.\d+/;

const readJson = (p) => JSON.parse(fs.readFileSync(p, "utf8"));

export function modVersion(configDir) {
  try {
    const settings = readJson(path.join(configDir, "settings.json"));
    if (settings?.enabledPlugins?.["claudiverse-seat@claudiverse"] !== true) return null;
    const root = settings?.extraKnownMarketplaces?.claudiverse?.source?.path;
    if (typeof root !== "string" || !path.isAbsolute(root)) return null;
    const plugin = (readJson(path.join(root, ".claude-plugin", "marketplace.json"))?.plugins || []).find((p) => p?.name === "claudiverse-seat");
    if (typeof plugin?.source !== "string") return null;
    const v = readJson(path.join(path.resolve(root, plugin.source), ".claude-plugin", "plugin.json"))?.version;
    return typeof v === "string" && VERSION.test(v) ? v : null;
  } catch {
    return null;
  }
}
