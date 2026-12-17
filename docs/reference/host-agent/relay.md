# Local relay

The local relay is a small HTTP listener inside the host agent. Two kinds of `claude` on this machine send their API requests to it:

- a plain `claude` you start in a shell (through `claude-relay.sh`), at `http://127.0.0.1:<relay_port>`;
- a pooled seat started by `cv-spawn` (`--pooled`, `--pool-only`), at `http://127.0.0.1:<relay_port>/seat/<title>`.

The relay sends each request through the Claudiverse server's proxy, so it runs on the server's account pool with its failover. A seat must keep working with no server: on 2026-12-08 the server hung for about 40 minutes, and every seat pointed at its proxy could not make a single model call, including the ops seat meant to fix it. So every request the server cannot serve goes straight to `https://api.anthropic.com`. A pooled request then runs on the pool's own access tokens, which the host agent pulls from the server ahead of time.

```mermaid
flowchart LR
    claude["claude / pooled seat"] --> relay["local relay<br/>127.0.0.1:relay_port"]
    relay -- "server up" --> proxy["server /proxy/seat/&lt;title&gt;"]
    relay -- "server away or broken" --> api["api.anthropic.com<br/>synced pool token,<br/>fallback login, own login"]
    agent["host agent"] -- "pool_tokens every 5 min<br/>(host channel)" --> server["server"]
    agent -- "setPoolTokens (memory)" --> relay
```

## How it works

The relay is opt-in. It starts only when the host agent config sets an integer `relay_port` greater than 0. It listens on `127.0.0.1` only, so nothing on the network can reach it.

### Plain `claude` in a shell

A shell function from `claude-relay.sh` points `claude` at the relay. You source the file from `~/.zshrc` or `~/.bashrc`:

```sh
source /path/to/claudiverse/agent/host/claude-relay.sh
```

The function `claude()` does this on each call:

1. If `ANTHROPIC_BASE_URL` is already set, it runs the binary unchanged.
2. Otherwise it probes `http://127.0.0.1:$CLAUDIVERSE_RELAY_PORT/_relay?check=1` with `curl --max-time 2`. If the probe succeeds, it runs the binary with `ANTHROPIC_BASE_URL=http://127.0.0.1:$CLAUDIVERSE_RELAY_PORT` (and, when the answer is `pool` and the shell has no login override, `CLAUDE_CODE_OAUTH_TOKEN=cv-pool`).
3. If the probe fails (relay not running), it runs the binary unchanged.

The binary is `CLAUDIVERSE_CLAUDE_BIN`, not whatever `claude` PATH resolves to, because an older `claude` can sit earlier on PATH.

Do not set `ANTHROPIC_BASE_URL` in Claude Code's `settings.json`. A settings `env` value overrides the environment a session was started with, so it would also redirect seats that have their own routing. The shell function affects only a `claude` typed in a shell.

### Pooled seats from `cv-spawn`

`cv-spawn` gives a pooled seat `ANTHROPIC_BASE_URL=http://127.0.0.1:<port>/seat/<title>` when the relay answers `/_relay` at launch, and the seat's usual `ANTHROPIC_CUSTOM_HEADERS` (`X-Claudiverse-Token`, `X-Claudiverse-Pool: 1`, `X-Claudiverse-Observe: off`, and `X-Claudiverse-Glm-Provider`, `X-Claudiverse-Fleet` when set). The host agent passes its `relay_port` to `cv-spawn` as `CV_SPAWN_RELAY_PORT`; `cv-spawn` run by anything else reads `relay_port` from this config file. `CV_SPAWN_NO_RELAY=1` sends the seat to the server's proxy as before. See cv-spawn's reference.

A restart (`restart_seat`, `lib/restart.mjs`) recognises `http://127.0.0.1:<port>/seat/<title>` (or `localhost`) as a pooled seat: it comes back `--pooled` (or `--pool-only`), and `cv-spawn` puts it on the relay again while the relay answers.

### How a request flows

The relay buffers the whole request body (a request may be sent several times: to the server, then to Anthropic with each credential in turn). Responses are streamed back untouched.

1. Refuse (`400`) a request target that is not a plain path (`/…`, not `//…`), a `/seat/<title>` whose title does not match `^[A-Za-z0-9._-]{1,64}$` or is only dots, and any path that would leave the direct target's host.
2. Split the headers. Hop-by-hop headers (`connection`, `keep-alive`, `proxy-connection`, `transfer-encoding`, `upgrade`, `te`, `trailer`, `host`, `content-length`) are dropped. The session's own `x-claudiverse-*` headers are kept apart: they go to the server, never to Anthropic.
3. If the server is not currently being skipped, work out the seat title:
   - `/seat/<title>/<rest>`: the title is the one in the path, and the request path is `<rest>`.
   - Any other path: read `x-claude-code-session-id`. With no such header the title is `plain-<machine>`. Otherwise call `GET <server>/api/seats/whoami?claude_session_id=<id>` with `Authorization: Bearer <seat token>` (timeout 3 s) and use the returned `title` if it is valid. Any failure or invalid title gives the fallback `plain-<machine>` (characters outside `[A-Za-z0-9._-]` replaced by `-`, cut to 64). Only real answers are cached, per session id, for 60 s: Claude Code's first requests arrive before the mod has registered the seat, and caching that miss would label a new session `plain-<machine>` for a minute.
4. Forward to `<server>/proxy/seat/<title><path>` with the session's headers, its own `x-claudiverse-*` headers as sent (token, pool, observe, glm-provider, fleet, provides), and these defaults only where the session sent none:
   - `x-claudiverse-token: <seat token>`
   - `x-claudiverse-pool: 1`
   - `x-claudiverse-observe: off`
5. If the server answered and is not broken (a refusal included), the response goes back to the session.
6. Otherwise the request goes direct (next section).

### Going direct

No `x-claudiverse-*` header ever reaches Anthropic.

1. **A model only the server serves.** The relay reads `model` from the JSON body. A model that does not start with `claude` (GLM `glm-…`, DeepSeek, `fb-…`, anything else) is answered `503` with `cv-relay: the claudiverse server is unavailable and <model> is only served through it`. Nothing is sent to Anthropic.
2. **A pooled request** (the session's `Authorization` is the placeholder `Bearer cv-pool`, or it sent `x-claudiverse-pool: 1`) is tried with each of these in turn:
   1. the synced pool tokens: first the accounts in the server's `order`, then any other synced account whose `cooldown_until` has passed and is not `needs_reauth`. A token is skipped when it expires within 60 s, when Anthropic answered `429` to it on this relay (until its `anthropic-ratelimit-unified-reset`, else 15 min), or when Anthropic answered `401` to it (until a sync brings a different token for that account);
   2. the fallback login (`relay_fallback_token_file`), if set;
   3. the session's own `Authorization`, if it has one that is not the placeholder.

   The credential goes in as `Authorization: Bearer <token>`. An `x-api-key` the session sent is removed; its `anthropic-beta` header (with the OAuth beta) is kept as sent. A `401` or `429` passes the same request to the next credential; the last one's answer, whatever it is, goes to the session. Each change of the account used is logged by label: `relay: direct POST /v1/messages on <label>`.
3. **A plain session on its own login** that sent no pool header goes direct with its own login, as before.
4. **A pooled request with nothing to try** (no usable pool token, no fallback login, only the placeholder) is answered `503` with `cv-relay: the claudiverse server cannot serve this pool-only session and there is no pool token or fallback login; …`.

```mermaid
flowchart TD
    A[request at 127.0.0.1] --> B{server skipped?<br/>within 30 s of a connection error}
    B -- no --> D[forward to server /proxy/seat/title/path<br/>session's x-claudiverse-* + defaults]
    D --> E{result}
    E -- "connection error or 3 s connect timeout" --> F[skip server for 30 s]
    E -- "broken: 502/503/504<br/>without Anthropic headers" --> G
    E -- anything else --> I[stream response to session]
    F --> G
    B -- yes --> G{model starts with claude?}
    G -- no --> X[503: only served through the server]
    G -- yes --> H{pooled?<br/>cv-pool or x-claudiverse-pool: 1}
    H -- no --> K[direct with own login]
    H -- yes --> P[pool tokens in order<br/>then fallback login<br/>then own login<br/>next on 401/429]
    P --> I
    K --> I
```

### When the server counts as broken

Only a BROKEN server sends a request direct: a connection error or connect timeout, or a `502`, `503` or `504` with no header whose name starts with `anthropic-` (a gateway error that did not come from Anthropic).

A server that REFUSES is policy, and its refusal reaches the session unchanged, never direct:

- `403`: the proxy refused the claudiverse token (a revoked or superseded seat).
- The pool's own `429` (no `anthropic-ratelimit` headers): every account is cooling, including the usage margin that protects the subscription accounts.

Going direct on the relay's copy of the tokens would bypass both, so it doesn't (review 2026-12-09). An Anthropic `429` passed through the proxy also reaches the session unchanged.

A connection error to the server (including the 3 s connect timeout) marks the server as skipped for 30 s: every request in that window goes direct without trying the server, so a dead server costs one connect timeout, not one per request. While the server is skipped, `/_relay` answers `direct`. A gateway error affects only that request.

If a direct request fails with a connection error before any response headers were sent, the relay answers `502` with `{ "type": "error", "error": { "type": "api_error", "message": "cv-relay: <error message>" } }`.

## The pool sync

The host agent keeps a copy of the pool's current access tokens for the relay (`lib/poolsync.mjs`):

- It asks the server over its own host channel: the push `pool_tokens` on `host:<name>`, answered by the server's `HostChannel` with `{accounts: [{id, label, access_token, expires_at, status, cooldown_until}], order: [label], at}`. It asks when the channel joins and every `relay_pool_sync_s` seconds (default 300, at least 30). The pull is the channel push and nothing else: no HTTP call.
- **Opt-in on both ends.** The agent pulls only when its config says `"relay_pool_sync": true` (default off), and the server answers only hosts on its `CV_POOL_TOKEN_HOSTS` allowlist (default nobody). The server's list is the guard: the agent's config is writable by anything running as its user, which on some machines includes GLM/DeepSeek workers. Never allowlist such a machine (the Steam box, the XPS13 lane, the docker host).
- The reply goes to the relay (`relay.setPoolTokens`) and nowhere else. A pull with no answer (disconnect, timeout) keeps the last copy; its tokens are good until they expire, and the relay skips expired ones. A pull the server REFUSES drops the copy at once.
- It is logged by label and count (`relay: pool synced: 2 accounts (Personal, Work); order Personal, Work`), only when the set changes or after a failure.

🔴 **The relay never refreshes.** Refresh tokens rotate: a refresh anywhere but the server would leave the server's stored refresh token dead and lock the whole pool out of that account. The relay never sees a refresh token, never calls Anthropic's token endpoint, and skips a token past its expiry rather than renewing it. The server refreshes any token that expires within 10 minutes before it answers a pull, so a synced copy outlives the sync interval.

### Security boundary

- Pool tokens reach a host only over its own `host:<name>` channel, which only that host's token can join. A host token is refused by the server's HTTP API and proxy, and a seat's or the app's token cannot join a host channel. So the tokens never go over HTTP and never to a seat.
- On the host they live in the agent's memory only: never written to disk, never logged, never answered by any relay endpoint. `/_relay/status` gives labels and counts.
- The relay listens on loopback only. A process on this machine can use the pool through it, as it can through the server's proxy with a seat token; it cannot read a token out of it.

## Configuration

| Setting | Where | Default | Meaning |
|---|---|---|---|
| `relay_port` | host agent config (`~/.config/claudiverse/host-agent.json`) | unset (relay off) | Integer > 0 turns the relay on, listening on `127.0.0.1:<relay_port>`. Also passed to `cv-spawn` as `CV_SPAWN_RELAY_PORT`. |
| `relay_pool_sync` | host agent config | `false` | `true` to pull the pool's tokens (also needs the server's `CV_POOL_TOKEN_HOSTS`). |
| `relay_pool_sync_s` | host agent config | `300` | Seconds between pool syncs (at least 30; any other value gives the default). |
| `relay_fallback_token_file` | host agent config | unset | A long-lived login (`claude setup-token`), read at use, for a pooled request when no synced pool token is usable. |
| `server` | host agent config | none | Where the proxy and `whoami` calls go (trailing `/` removed). |
| `seat_token` | host agent config | none | Sent as `Authorization: Bearer` to `whoami`, and as the default `x-claudiverse-token` to the proxy. |
| `name` | host agent config | the hostname | The `<machine>` in the fallback title `plain-<machine>`, and the channel the pool is pulled on. |
| `CLAUDIVERSE_RELAY_PORT` | shell, read by `claude-relay.sh` | `4097` | Port the shell function probes and points `ANTHROPIC_BASE_URL` at. Must equal `relay_port`. |
| `CLAUDIVERSE_CLAUDE_BIN` | shell, read by `claude-relay.sh` | `~/.local/bin/claude` | The binary the function runs. |

Fixed values in `lib/relay.mjs`: skip window 30 s, connect timeout 3 s, title cache 60 s, token expiry margin 60 s, local cooldown after a `429` with no reset time 15 min, direct target `https://api.anthropic.com`. The host agent does not expose them as config.

See [configuration.md](configuration.md) for the rest of the config file.

## Interface

The relay answers these itself and never forwards them:

```
GET http://127.0.0.1:4097/_relay
200 text/plain
pool        (server in use)
direct      (server currently skipped)

GET http://127.0.0.1:4097/_relay?check=1
200 text/plain    pool | direct, after asking the server's /api/health now

GET http://127.0.0.1:4097/_relay/status
200 application/json
{ "server": "up" | "skipped", "pool_tokens": 2, "usable": ["Personal", "Work"],
  "synced_at": "2026-12-08T12:00:00.000Z", "labels": ["Personal", "Work"] }
```

`/_relay/status` never carries a token. Every other path is proxied as described above, with method, query string and body preserved; `/seat/<title>/<path>` names the seat.

## Failure modes and troubleshooting

Log lines go through the host agent's logger (ISO timestamp prefix).

| Log line | Meaning and action |
|---|---|
| `relay: listening on 127.0.0.1:<port>` | Relay is up. |
| `relay: cannot listen on 127.0.0.1:<port>: <message>` | The port is taken or not allowed. Pick another `relay_port` and set `CLAUDIVERSE_RELAY_PORT` to match. The rest of the host agent keeps running. |
| `relay: server unreachable (<code or message>); direct for 30 s` | Connection to the server failed. Requests go direct for 30 s. Check `server` and the network. |
| `relay: server broken (gateway error) on <METHOD> <path>; this request goes direct` | The server answered a bare 502/503/504. A 403 or the pool's own 429 is NOT sent direct: the session sees it. |
| `relay: pool sync off (relay_pool_sync is not true): …` | This machine does not pull pool tokens; its direct path uses the fallback token or the session's own login. |
| `relay: pool sync refused: …; copy dropped` | The server's allowlist does not include this host. |
| `relay: direct <METHOD> <path> on <label>` | A request went direct on that pool account (or `the fallback login`, `its own login`). Logged when the account changes. |
| `relay: pool account <label> answered 429 direct; skipped until <time>` | Anthropic refused that pool token here; the next one took the request. |
| `relay: pool account <label> answered 401 direct; skipped until the next sync` | That token is dead; the server will refresh it, and the next sync brings the new one. |
| `relay: pool synced: <n> accounts (<labels>); order <labels>` | A pull from the server changed the copy. |
| `relay: pool sync failed (<reason>); keeping the last copy` | The pull failed (not connected, timeout, refused). Requests going direct use the last copy until its tokens expire. |
| `relay: <message>` | An unexpected error inside the handler; the relay answers `502` if headers were not yet sent. |

Other symptoms:

- `claude` does not use the relay: `ANTHROPIC_BASE_URL` is already set in that shell, or the function is not sourced, or the `/_relay` probe failed (relay not running, or `CLAUDIVERSE_RELAY_PORT` differs from `relay_port`).
- Sessions labelled `plain-<machine>` in the proxy: the session id was missing, the seat was not registered yet, or `whoami` failed. The label corrects itself once a real answer is returned and cached.
- `502` with `cv-relay: ...` in the session: neither the server nor Anthropic could be reached.
- `503` `... is only served through it`: a GLM, DeepSeek or other non-Claude model while the server is away. Switch the seat to a Claude model until it is back.
- `503` `... no pool token or fallback login`: the server is away, no synced token is usable (none synced, all expired, all refused) and the session has no login of its own. Check `/_relay/status`; set `relay_fallback_token_file`.
- A pooled seat still goes to the server's proxy: it was started before the relay ran, with `CV_SPAWN_NO_RELAY=1`, or with a title the relay refuses. `cv-spawn` decides at launch.

## Related pages

- [Host agent reference](README.md)
- [Configuration reference](configuration.md)
- [Installing and running the host agent as a service](install-and-service.md)
- [Starting seats](starting-seats.md)
- Server: [The Anthropic account pool](../server/account-pool.md), [The API proxy](../server/api-proxy.md)
- Runners and tools: [cv-spawn.sh: starting a seat](../runners/cv-spawn.md)

## Source

- `lib/relay.mjs`
- `lib/poolsync.mjs`
- `lib/restart.mjs` (a relayed seat on restart)
- `claude-relay.sh`
- `cv-host-agent.mjs` (creates the relay and the pool sync when `relay_port` is set; `ask()` for the channel push)
- `test/relay.test.mjs`, `test/restart.test.mjs`
- `host-agent.example.json`
