# The Vibe credential (OIDC) through the proxy

The `mistral` credential's upstream (see glm-models.md) is LiteLLM with the
operator's Mistral **API key**: every request to it draws on the $30 API
allowance. The Vibe CLI's OIDC session draws on the **$300 "Vibe & Studio"**
allowance instead. A second credential kind, `vibe`, uses that session.

## Where it lives

`ClaudiverseServer.Proxy.MistralVibe` — port of the operator's
mistral-cc-proxy (~/Documents/projects/mistral-cc-proxy, 2026-11-26):

- The token bundle (Elixir `%MistralVibe{}`-shaped map: issuer, client_id,
  refresh_token, id_token, expires_at, id_token_expires_at, tenant) lives in
  the encrypted Vault per user, not in a macOS keychain — the server has none.
  Row: `zai_keys`, provider `vibe`, kind `vibe`.
- The ID token is refreshed with the refresh-token grant when it is within
  30 s of expiry, and the rotated refresh token is written back in the same
  transaction (the issuer rotates on every grant; losing the new token
  invalidates the session).
- Requests carry `metadata.call_source: "vibe_code"`: **measured
  (mistral-cc-proxy README, 2026-11-23, verified by budget deltas)** the
  routing switch that bills the $300 Vibe allowance instead of the $30 API
  one. WITHOUT it an ID-token request falls back to the $30 API allowance.

## Concurrency: one refresh at a time

The issuer rotates the refresh token on EVERY grant and keeps a grace window
for the previous one. Two refreshes in flight lose one: the loser's rotated
token is dead on arrival. So a refresh is atomic: one process holds a
`:global` lock keyed on the credential id, re-reads the row INSIDE the lock,
refreshes only when the freshly read token is (still) stale, and writes the
new bundle back in the same transaction that clears the refresh marker.
Two servers (blue/green) are two independent processes: the same lock, but
in the database, on the row.

## What the proxy does NOT do

- It never logs a token or a prompt (the same rule as the rest of the proxy).
- It does not run the Vibe CLI; the CLI on a laptop and this server would
  refresh from the same keychain slot and fight over the rotation. The
  operator's own laptop keeps using the Vibe CLI as before.

## What the seat sees

Nothing new: the model names (`glm-5.3`, `glm-5.3-flash`,
`deepseek-v4.1-flash` as served today) are unchanged, the wire format is
unchanged (Anthropic Messages in and out), and the failover order is
unchanged. The only change is WHICH allowance a `mistral`-credential request
draws on when a `vibe` credential exists.
