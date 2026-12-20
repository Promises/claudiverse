// cv-forge — what cv_forge_subscriptions says: the server's list of a seat's
// user's Forgejo/Gitea watches (GET /api/forge/subscriptions), one line each.
// Kept apart from cv-mcp.mjs (which starts an MCP server on import) so a test
// can check it: test/forge.test.mjs.

/** One line per watched title: `<title> — <seats> — <how it is read>[, last read <time>Z]`. */
export function forgeSubscriptionLines(subscriptions) {
  if (!subscriptions?.length) return "(no Forgejo/Gitea subscriptions)";
  return subscriptions
    .map((s) => {
      const via = s.repo
        ? s.token
          ? `read with ${s.token.label} at ${s.base_url}`
          : `read without a token at ${s.base_url} (a public repository only)`
        : "";
      const read = s.last_read_at ? `, last read ${s.last_read_at}Z` : s.repo ? ", not read yet" : "";
      return `${s.title} — ${s.seats.join(", ")}${via ? ` — ${via}` : ""}${read}`;
    })
    .join("\n");
}
