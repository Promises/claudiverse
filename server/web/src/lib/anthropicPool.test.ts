import { describe, expect, it } from "vitest";
import type { AnthropicAuth } from "../api/anthropicAuths";
import { poolGroups } from "./anthropicPool";

const row = (id: number, label: string, priority: number, extra: Partial<AnthropicAuth> = {}): AnthropicAuth => ({
  id, label, priority, account_email: null, status: "available", cooldown_until: null, cooldown_reason: null,
  token_valid: true, expires_at: null, last_refreshed_at: null, last_leased_at: null, usage: null, usage_checked_at: null,
  ...extra,
});

describe("poolGroups", () => {
  it("splits subscriptions, free keys and credit keys, each in lease order", () => {
    const g = poolGroups([
      row(5, "work", 50, { kind: "oauth" }),
      row(4, "credit-key", 5, { kind: "api_key", billing: "credit" }),
      row(3, "api-key-2", 12, { kind: "api_key", billing: "free" }),
      row(2, "api-key-1", 11, { kind: "api_key", billing: "free" }),
      row(1, "temporary", 10, { kind: "oauth" }),
    ]);
    expect(g.subscriptions.map((a) => a.label)).toEqual(["temporary", "work"]);
    expect(g.free.map((a) => a.label)).toEqual(["api-key-1", "api-key-2"]);
    expect(g.credit.map((a) => a.label)).toEqual(["credit-key"]);
  });

  it("reads an old server's rows as subscriptions, and a key without billing as credit", () => {
    const g = poolGroups([row(1, "personal", 20), row(2, "k", 1000, { kind: "api_key" })]);
    expect(g.subscriptions.map((a) => a.label)).toEqual(["personal"]);
    expect(g.free).toEqual([]);
    expect(g.credit.map((a) => a.label)).toEqual(["k"]);
  });
});
