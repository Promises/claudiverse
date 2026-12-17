import { describe, expect, it } from "vitest";
import type { ZaiKey, ZaiWindow } from "../api/zai";
import { zaiAccountWindowLabel, zaiEntries, zaiKind } from "./zaiAccounts";

const win = (window: string, percent: number): ZaiWindow => ({ window, used: null, limit: null, remaining: null, percent, resets_at: null });

function key(id: number, provider: string | null, account: string | null, extra: Partial<ZaiKey> = {}): ZaiKey {
  return {
    id, label: `lorem-${id}`, level: null, status: "ok", last_error: null, checked_at: "2026-11-27T08:00:00Z",
    windows: [win("month", 10), win("vibe", 20)], provider, account, priority: null, ...extra,
  };
}

const shape = (keys: ZaiKey[]) =>
  zaiEntries(keys).map((e) => (e.kind === "single" ? e.key.id : `${e.account}:${e.keys.map((k) => k.id).join(",")}`));

describe("one block per Mistral account", () => {
  it("groups Mistral and Vibe credentials of an account into one entry, where the first of them was", () => {
    const keys = [key(1, "zai", null), key(5, "mistral", "ipsum@example.com"), key(3, "opencode-go", null),
      key(8, "vibe", "ipsum@example.com"), key(9, "vibe", "dolor@example.com")];
    expect(shape(keys)).toEqual([1, "ipsum@example.com:5,8", 3, "dolor@example.com:9"]);
  });

  it("keeps a credential with no account, a blank one, or of another provider on its own", () => {
    const keys = [key(5, "mistral", null), key(8, "vibe", "  "), key(3, "opencode-go", "ipsum@example.com"),
      key(4, "zai", "ipsum@example.com"), key(6, "mistral", "ipsum@example.com")];
    expect(shape(keys)).toEqual([5, 8, 3, 4, "ipsum@example.com:6"]);
  });

  it("lists an account's credentials by priority, none last, then id", () => {
    const keys = [key(9, "vibe", "a", { priority: null }), key(8, "vibe", "a", { priority: 5 }),
      key(5, "mistral", "a", { priority: 15 }), key(2, "mistral", "a", { priority: 15 })];
    expect(shape(keys)).toEqual(["a:8,2,5,9"]);
  });

  it("shows the windows of the credential checked last that has any", () => {
    const keys = [
      key(5, "mistral", "a", { checked_at: "2026-11-27T08:00:00Z", windows: [win("month", 11)] }),
      key(8, "vibe", "a", { checked_at: "2026-11-27T08:05:00Z", windows: [win("month", 22)] }),
      key(9, "vibe", "a", { checked_at: "2026-11-27T08:09:00Z", windows: [] }),
    ];
    const [entry] = zaiEntries(keys);
    expect(entry.kind === "account" && entry.windows.map((w) => w.percent)).toEqual([22]);
    expect(entry.kind === "account" && entry.checkedAt).toBe("2026-11-27T08:05:00Z");
    const none = zaiEntries([key(9, "vibe", "a", { windows: [] })])[0];
    expect(none.kind === "account" && none.windows).toEqual([]);
  });

  it("names an account's allowances and its credentials' kinds", () => {
    const plain = (w: ZaiWindow) => `plain ${w.window}`;
    expect([win("month", 1), win("vibe", 1), win("5h", 1)].map((w) => zaiAccountWindowLabel(w, plain)))
      .toEqual(["API ($30)", "Vibe ($300)", "plain 5h"]);
    expect([key(5, "mistral", "a"), key(8, "vibe", "a"), key(1, "zai", null)].map(zaiKind)).toEqual(["API key", "Vibe session", null]);
  });
});
