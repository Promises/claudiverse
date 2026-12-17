import type { ZaiKey, ZaiWindow } from "../api/zai";

/** Mistral credentials: an API key ("mistral") or a signed-in Vibe session ("vibe"). Both read their account's two allowances. */
export const MISTRAL = "mistral";
export const VIBE = "vibe";

/** One entry of the GLM credential list: a credential on its own, or a Mistral account with all its credentials. */
export type ZaiEntry =
  | { kind: "single"; key: ZaiKey }
  | { kind: "account"; account: string; keys: ZaiKey[]; windows: ZaiWindow[]; checkedAt: string | null };

/** What a credential is, in an account's rows: "API key", "Vibe session"; null for any other provider. */
export function zaiKind(key: ZaiKey): string | null {
  if (key.provider === MISTRAL) return "API key";
  if (key.provider === VIBE) return "Vibe session";
  return null;
}

/** The account a credential is grouped under: a Mistral or Vibe one's non-blank account; null keeps it on its own. */
function groupAccount(key: ZaiKey): string | null {
  if (key.provider !== MISTRAL && key.provider !== VIBE) return null;
  const account = key.account?.trim();
  return account ? account : null;
}

const checkedAt = (k: ZaiKey) => (k.checked_at ? Date.parse(k.checked_at) || 0 : 0);

/**
 * The list as shown: Mistral and Vibe credentials sharing an account become one entry, where the first of them
 * was. Every credential of an account reads the same two allowances, so the entry shows them once: from the
 * credential checked last that has any (one added a moment ago has none yet). Its credentials go by priority
 * (none last), then id. Everything else stays as served.
 */
export function zaiEntries(keys: ZaiKey[]): ZaiEntry[] {
  const groups = new Map<string, ZaiKey[]>();
  for (const k of keys) {
    const account = groupAccount(k);
    if (account !== null) groups.set(account, [...(groups.get(account) ?? []), k]);
  }
  const entries: ZaiEntry[] = [];
  const placed = new Set<string>();
  for (const k of keys) {
    const account = groupAccount(k);
    if (account === null) {
      entries.push({ kind: "single", key: k });
      continue;
    }
    if (placed.has(account)) continue;
    placed.add(account);
    const members = [...(groups.get(account) ?? [])].sort(
      (a, b) => (a.priority ?? Number.MAX_SAFE_INTEGER) - (b.priority ?? Number.MAX_SAFE_INTEGER) || a.id - b.id,
    );
    const source = [...members].filter((m) => m.windows.length > 0).sort((a, b) => checkedAt(b) - checkedAt(a))[0];
    entries.push({ kind: "account", account, keys: members, windows: source?.windows ?? [], checkedAt: source?.checked_at ?? null });
  }
  return entries;
}

/** A window's name inside an account: its two allowances by what they are; any other as the card names it. */
export function zaiAccountWindowLabel(w: ZaiWindow, fallback: (w: ZaiWindow) => string): string {
  if (w.window === "month") return "API ($30)";
  if (w.window === "vibe") return "Vibe ($300)";
  return fallback(w);
}
