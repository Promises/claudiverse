// cv-mcp's cv_forge_subscriptions: one line per watched title, saying how
// each repository is read. Run: node test/forge.test.mjs
import assert from "node:assert/strict";
import { forgeSubscriptionLines } from "../cv-forge.mjs";

assert.equal(forgeSubscriptionLines([]), "(no Forgejo/Gitea subscriptions)");
assert.equal(forgeSubscriptionLines(undefined), "(no Forgejo/Gitea subscriptions)");

const lines = forgeSubscriptionLines([
  { title: "@forge", seats: ["seat-a"], host: null, repo: null, base_url: null, token: null, last_read_at: null },
  { title: "fj:forge.example.com/example-org/example-repo:prs", seats: ["seat-a", "seat-b"], host: "forge.example.com",
    repo: "example-org/example-repo", base_url: "https://forge.example.com", token: { id: 1, label: "personal" },
    last_read_at: "2026-12-20T09:12:02" },
  { title: "fj:git.example.org:3000/a/b#7", seats: ["seat-c"], host: "git.example.org:3000", repo: "a/b",
    base_url: "http://git.example.org:3000", token: null, last_read_at: null },
]).split("\n");

assert.deepEqual(lines, [
  "@forge — seat-a",
  "fj:forge.example.com/example-org/example-repo:prs — seat-a, seat-b — read with personal at https://forge.example.com, last read 2026-12-20T09:12:02Z",
  "fj:git.example.org:3000/a/b#7 — seat-c — read without a token at http://git.example.org:3000 (a public repository only), not read yet",
]);

console.log("forge: ok");
