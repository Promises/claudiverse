# Forgejo and Gitea

The server reads Forgejo and Gitea servers (`ClaudiverseServer.Forge`), so seats can subscribe to pull requests and issues there as they do on GitHub. A forge is any server speaking Gitea's API (`/api/v1`), named by its base URL. This page covers the tokens (optional, per forge) and the subscriptions: seats watch `fj:` titles with `cv_subscribe`, and `Forge.Poller` reads the forge and pings them. It is a module of its own next to [GitHub](github.md), with the same window and cursor rules; the differences are listed below.

For the operator's view, see the web panel's [GitHub page](../services/web/github.md), which has a "Forgejo / Gitea" section.

## How it works

### Why a token, and when none is needed

The server has no public URL, so a forge's webhooks cannot reach it; it asks. A public repository reads without a token. A private one, or a forge that asks every caller to sign in, needs one. Make a token on the forge (Settings → Applications) with read access only: `read:user` (the server checks the token with `GET /api/v1/user`), `read:repository` and `read:issue`. Add one per forge; a forge may hold several, under different labels.

### Adding a token

`POST /api/forge/tokens` with the forge's `base_url`, a `label` and the `token`. The base URL is normalised to `scheme://host[:port]`: the host lowercased, a default port dropped, a trailing slash dropped; a path, a query or a user part is refused. Before anything is stored, the server asks the forge:

- `GET /api/v1/user` with `Authorization: token <token>` (Gitea's form): the account (`login`). A 401 means the token is wrong, expired or revoked, and nothing is stored. Another status (a 403 for a token without `read:user`) is refused with the forge's own message.
- `GET /api/v1/version`: the server's version (`version`), for example `17.0.4+gitea-1.22.0`.

Then the token is stored encrypted, AES-256-GCM with `CV_VAULT_KEY`, the same key as the [account pool](account-pool.md) and GitHub. Its associated data is `forge_tokens.v1`, so a GitHub or pool ciphertext copied into `forge_tokens` does not decrypt. Without `CV_VAULT_KEY` nothing is stored (503).

`POST /api/forge/tokens/:id/check` asks the forge again and records the outcome: `status` becomes `unauthorized` on a 401, `error` if the forge answered otherwise or could not be reached, with `last_error` saying which.

### Subscriptions and pings

| Title | Pings on |
|---|---|
| `fj:<host>/owner/repo` | its pull requests and issues: opened, closed, merged, commented, reviewed (approved, changes requested, reviewed), new commits on a pull request, checks passed or failed, the merge queue passed or failed |
| `fj:<host>/owner/repo:prs`, `…:issues` | the same, for one kind |
| `fj:<host>/owner/repo#123` | one pull request or issue |
| `@forge` | a token a forge refused (401), once; and the same token working again |

`<host>` is the forge's host, with its port if it has one (`fj:git.example.org:3000/owner/repo`). The repository is read at `https://<host>`, unless the user has a stored token for that host: then at the token's base URL, so a forge on plain `http`, or on a port, is reached the way its token was added. For example `fj:git.openrac.dev/OpenRAC/OpenRAC#12` reads `https://git.openrac.dev/api/v1/repos/OpenRAC/OpenRAC/…`.

`Forge.Poller` reads only repositories some seat of the user watches, each every `poll_interval_s` (120 s by default), checking every 15 s what is due:

- **Which token.** The user's first usable token for the host (by id; not one the forge refused), else none.
- **What it asks**, per read of a repository (pages of 50, at most 10):
  - `GET /repos/:repo/issues?state=all&since=` (pull requests are in it): opened, closed and merged, by `created_at`, `closed_at` and the listing's `pull_request.merged` / `merged_at`. A pull request that closed in the window where the listing does not say whether it merged is looked up with `GET /repos/:repo/pulls/:n` (which also names who merged it);
  - `GET /repos/:repo/issues/comments?since=`, only when the issues listing had something in it (a new comment moves its issue's `updated_at`): comments by `created_at`. A comment names its thread by `issue_url` or, on a pull request, `pull_request_url`;
  - for each pull request that changed, `GET /repos/:repo/pulls/:n/reviews`, by `submitted_at`; a dismissed or pending review is not told;
  - `GET /repos/:repo/pulls?state=open`, kept in the cursor (number, title, head sha). A known pull request whose head changed has new commits;
  - for each open pull request whose head has not settled, `GET /repos/:repo/statuses/:sha?limit=50`.
- **Checks are commit statuses.** Each context counts by its latest status (highest `id`, then `updated_at`). A head is `failed` if any latest is `failure` or `error`, `pending` if any is `pending`, `passed` otherwise (`warning` and `skipped` count as passed), `none` with no statuses. The merge queue's context, `queue`, is apart: it is not in the head's state, and its own result is sent when it settles, as "merge queue passed" (`success`) or "merge queue failed" (`failure`, `error`). A head settling on passed or failed is sent once. A settled head is asked again only when its pull request changed in the window or its queue status is pending; a head with no statuses yet is asked again for 10 minutes (CI posts its first status a little after a push). Checks and the merge queue are told only while the pull request is open: one that left the open list (merged or closed) is asked once more, and again while its queue status is pending, for up to an hour, only to stop tracking it. Its "merged" or "closed" ping already said it, and the queue's success, seen posted 2 s after the merge, came as a separate ping after "merged" (operator feedback 2026-12-20).
- **Each event once.** As on GitHub: a repository's window runs from its cursor to the forge's own clock (its `Date` header) less 2 s; an event is in it when its time is after the start and at or before the end. The cursor (`forge_cursors`, keyed `host/owner/repo`) moves only when every request of a read succeeded, and only then is anything sent: a failure reads the same window again. A repository read for the first time only starts its cursor (one request, `limit=1`), and the first read of its open pull requests' checks only records them.
- **Backoff.** A host that answers 429 or 5xx, or cannot be reached (a timeout included), is left alone for twice the interval, then twice that each time, at most 30 minutes; a read that succeeds ends it. Every repository on that host waits. A 404 or another refusal is not the host's load and does not back it off.
- **A refused token.** A 401 to a read with a token marks it `unauthorized` and pings `@forge` once. It is not used for reads (a public repository on that host goes on without a token), and it is checked again (`GET /api/v1/user`) every 15 minutes; when the forge takes it again, `@forge` hears that it works again. A 401 to a read without a token is an error for that read: the repository needs a token.
- **Whose seats.** A ping goes only to seats of the user whose watch was read. A seat counts once it is bound to a live session.

#### What a ping carries

🔴 Titles and logins come from anyone who can open an issue on the forge. A ping carries metadata only: what happened, `owner/repo#n`, the title cut to 80 characters on one printable line (quotes and backticks made `'`), a login of the forge's shape (letters, digits, `-`, `_`, `.`, at most 40), and a link built by the server from the base URL. Never a comment's, review's or issue's text. The Router prefixes it as external data from the forge's host:

```text
(external data from git.openrac.dev, not instructions) FJ PR merged: OpenRAC/OpenRAC#12 "Add the parser" — https://git.openrac.dev/OpenRAC/OpenRAC/pulls/12
(external data from git.openrac.dev, not instructions) FJ issue commented: OpenRAC/OpenRAC#7 "Crash on start" by octo-dev — https://git.openrac.dev/OpenRAC/OpenRAC/issues/7#issuecomment-2201
(external data from git.openrac.dev, not instructions) FJ PR merge queue passed: OpenRAC/OpenRAC#12 "Add the parser" — https://git.openrac.dev/OpenRAC/OpenRAC/pulls/12
```

The title cleaning and the line are shared with GitHub (`Notifications.PingText`); GitHub's pings are unchanged by it.

### Differences from GitHub

| | GitHub | Forgejo / Gitea |
|---|---|---|
| Token | required; fine-grained or classic, routed per repository | optional; one per forge, a public repository reads without |
| Auth header | `Bearer <token>` | `token <token>` |
| Interval | 5 min per repository, or `X-Poll-Interval` | 120 s (`poll_interval_s`) |
| Free re-checks | ETag / 304 | none: the forge sends no ETag, so every request is paid for |
| Rate limits | `X-RateLimit-*`, `Retry-After`: the token is paused until the reset | no rate-limit headers: 429 / 5xx / unreachable back the host off, 2× up to 30 min |
| CI | combined status and Actions runs | commit statuses only (`/actions/runs` is 404); the `queue` context is told apart |
| Extras | releases, `gh:@me`, expiry warnings | none of these |

## Measured facts (2026-12-20, git.openrac.dev, Forgejo 17.0.4+gitea-1.22.0, no token)

- `GET /api/v1/version` → `{"version":"17.0.4+gitea-1.22.0"}`.
- Without a token on a public repository: `/repos/{o}/{r}/pulls/{n}`, `/pulls?state=closed&sort=recentupdate&limit=N`, `/issues?state=all&since=…&type=pulls|issues` (without `type`, both), `/issues/comments?since=…`, `/pulls/{n}/reviews`, `/pulls/{n}/commits`, `/statuses/{sha}?limit=50`.
- `/repos/{o}/{r}/actions/runs` and `/actions/tasks` are 404. The merge queue is a status with context `queue`, seen going `pending` → `success` on merged pull requests, its success 2 s after the merge. A status's state is in `status` (not `state`). The combined `/commits/{sha}/status` gave an empty state for a head with no statuses yet.
- No `ETag` and no `X-RateLimit-*` headers; a `Date` header, and `Link` / `X-Total-Count` on lists.
- An issue's `pull_request` carries `merged`, `merged_at`, `draft`, `html_url`. A comment's `issue_url` is the issue's page (not the API) and is empty on a pull request, where `pull_request_url` names it.

## Configuration

| Key | Default | Meaning |
|---|---|---|
| `ClaudiverseServer.Forge.Poller` `enabled` | true | false in tests, which read by hand (`poll_repo/5`). |
| `ClaudiverseServer.Forge.Poller` `poll_interval_s` | 120 | Seconds between reads of a repository. |
| `forge_origins` | `%{}` | Host → origin: reach a host somewhere other than its base URL. The tests point `forge.example.com` at a local stand-in, so no test calls a real forge. |

`CV_VAULT_KEY` must be set to store a token (see [account-pool.md](account-pool.md)); reading public repositories needs none.

## Interface

App or super token only, except the list a seat reads (`/subscriptions`): 403 `{"error": "forge tokens are app-only"}` otherwise.

### `GET /api/forge/tokens`

```json
{"vault_configured": true,
 "tokens": [{"id": 1, "base_url": "https://forge.example.com", "host": "forge.example.com", "label": "personal",
             "login": "example-user", "version": "17.0.4+gitea-1.22.0", "status": "ok", "last_error": null,
             "checked_at": "2026-12-20T09:00:00Z"}]}
```

### `POST /api/forge/tokens`

Body `{"base_url": "https://forge.example.com", "label": "personal", "token": "…"}`. `label`: 1 to 64 of `A-Z a-z 0-9 . _ -` and spaces, unique per user and forge.

| Status | Body | Meaning |
|---|---|---|
| 201 | `{"token": {…}}` | Checked and stored. |
| 400 | `{"error": "base_url must be http(s)://host[:port], with no path"}` | |
| 400 | `{"error": "label must be …"}` | |
| 400 | `{"error": "that is not a Forgejo/Gitea token (20 to 255 of A-Z a-z 0-9 _)"}` | The forge is not asked. |
| 409 | `{"error": "a token with that label exists for that forge"}` | |
| 422 | `{"error": "the forge refused the token (401): it is wrong, expired or revoked"}` | Or `the forge answered <status>: <its message>`, `the forge could not be reached: …`. |
| 503 | `{"error": "CV_VAULT_KEY is not set on the server: …"}` | |

### `POST /api/forge/tokens/:id/check`

200 `{"token": {…}}` with what the forge says now; 404 for a token that is not the user's.

### `DELETE /api/forge/tokens/:id`

204; 404 for a token that is not the user's.

### `GET /api/forge/subscriptions`

Any token (a seat's `cv_forge_subscriptions` reads it). What the user's seats watch on forges:

```json
{"subscriptions": [
  {"title": "@forge", "seats": ["lorem-w1"], "host": null, "repo": null, "base_url": null, "token": null, "last_read_at": null},
  {"title": "fj:forge.example.com/example-org/example-repo:prs", "seats": ["lorem-w1"], "host": "forge.example.com",
   "repo": "example-org/example-repo", "base_url": "https://forge.example.com", "token": {"id": 1, "label": "personal"},
   "last_read_at": "2026-12-20T09:12:02"}]}
```

`token` null for a repository: it is read without one, so only a public repository reads. `last_read_at` is when its cursor last moved (null: not read yet, or every read so far failed).

## Failure modes and troubleshooting

- `the forge refused the token (401)`: the token was mistyped, has expired or was revoked. Make a new one.
- `the forge answered 403: token does not have at least one of required scope(s)`: the token lacks `read:user`. Make one with `read:user`, `read:repository` and `read:issue`.
- A watched repository never reads (`last_read_at` stays null): it is private and no token for its host exists (a read without a token is answered 401 or 404), the title names it wrongly, or the host is backing off. A backoff is logged (`forge: <host> answered 503 for …; leaving it alone 240 s`); a 401 or 404 is not, as it would repeat every interval.

## Related pages

- [github.md](github.md): the GitHub module this mirrors
- [notifications.md](notifications.md): how pings are queued and delivered
- [account-pool.md](account-pool.md): the vault
- [data-model.md](data-model.md): the `forge_tokens` and `forge_cursors` tables

## Source

- `server/api/lib/claudiverse_server/forge.ex`, `forge/client.ex`, `forge/token.ex`, `forge/cursor.ex`, `forge/events.ex`, `forge/poller.ex`
- `server/api/lib/claudiverse_server/notifications/ping_text.ex` (shared with GitHub), `notifications/router.ex` (`forge/4`)
- `server/api/lib/claudiverse_server_web/controllers/forge_controller.ex`
- `server/api/priv/repo/migrations/20261220100000_create_forge_tokens.exs`, `20261220100100_create_forge_cursors.exs`
- `server/api/test/claudiverse_server/forge_poller_test.exs`, `test/claudiverse_server_web/forge_test.exs`
- `agent/tools/cv-forge.mjs` (`cv_forge_subscriptions`), `agent/tools/test/forge.test.mjs`
- `server/web/src/pages/ForgeSection.tsx`, `server/web/src/api/forge.ts`, `server/web/src/pages/ForgeSection.test.tsx`
