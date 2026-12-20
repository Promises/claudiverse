import type { AnthropicAuth } from "../api/anthropicAuths";

/**
 * The pool's accounts in the order the server leases them, split by how they
 * are paid for (operator 2026-11-27):
 *
 * - `subscriptions`: Claude logins (kind "oauth").
 * - `free`: API keys spending a monthly allowance that resets on the
 *   account's billing day (`billing_day`; the 1st is assumed when unset).
 *   Leased by priority among the subscriptions.
 * - `credit`: API keys spending a prepaid balance, i.e. real money. Leased
 *   only after every subscription.
 *
 * A row from a server older than the split has no `kind`, and is a
 * subscription; an API key without `billing` is credit, the server's default.
 */
export interface PoolGroups {
  subscriptions: AnthropicAuth[];
  free: AnthropicAuth[];
  credit: AnthropicAuth[];
}

export function poolGroups(auths: AnthropicAuth[]): PoolGroups {
  const byPriority = [...auths].sort((a, b) => a.priority - b.priority || a.id - b.id);
  const isKey = (a: AnthropicAuth) => a.kind === "api_key";
  return {
    subscriptions: byPriority.filter((a) => !isKey(a)),
    free: byPriority.filter((a) => isKey(a) && a.billing === "free"),
    credit: byPriority.filter((a) => isKey(a) && a.billing !== "free"),
  };
}
