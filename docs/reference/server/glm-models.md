# GLM models through the API proxy

A seat that goes through the [API proxy](api-proxy.md) can use GLM models by
name. A request whose model is `glm-5.3` or `glm-5.3-flash` goes to one of two
providers, with a credential the server stores
([`ClaudiverseServer.Zai`](configuration.md)):

- **Z.ai**, its Anthropic-compatible endpoint, with a Z.ai API key (billed to
  the Coding Plan, or to the prepaid balance);
- **OpenCode Go**, OpenCode's Anthropic-compatible endpoint, with an OpenCode
  Go subscription's OAuth credential, which the server keeps refreshed.

Which one is [chosen per request](#which-credential), by priority. Every other
request takes the Anthropic path exactly as before. No key or token is ever on
a machine, and nothing about the seat's launch changes: it keeps
`ANTHROPIC_BASE_URL` pointed at the proxy and its `cv-pool` placeholder (or its
own login).

There is no tier mapping. Nothing turns `sonnet` or `haiku` into a GLM model;
a GLM model is used only where someone names it:

- `/model glm-5.3`, or a [model picker row](#the-model-picker) on the machine;
- `claude --model glm-5.3-flash`;
- `CLAUDE_CODE_SUBAGENT_MODEL=glm-5.3-flash` for subagents;
- an agent's frontmatter, `model: glm-5.3-flash`.

## Which requests are GLM

`Proxy.Glm.model/2`: a request on a `/v1/` path whose **top-level** `model`
starts with `glm-` (lower case, as Z.ai names them), with or without a `[1m]`
suffix. Everything else is not GLM:

| Model | Goes to |
|---|---|
| `glm-5.3`, `glm-5.3-flash`, `glm-5.3[1m]` | Z.ai or OpenCode Go |
| `claude-…`, aliases, anything else | Anthropic, as before |
| `GLM-5.3` (upper case) | Anthropic, which refuses it as an unknown model |
| a Claude request whose history holds an Agent call with `"model":"glm-5.3-flash"` | Anthropic: only the top level counts |

The model is read without decoding the body when it is the body's first key,
which is how Claude Code writes it (2.1.316). Any other body is decoded only
if `"glm-` occurs in it at all, so a Claude request that never mentions a GLM
model costs one binary search.

`/v1/messages`, `/v1/messages/count_tokens` and any other `/v1/` request with
a GLM model go to the chosen provider. A request with no body (`GET
/v1/models`) goes to Anthropic.

## What Z.ai receives

| | |
|---|---|
| Method | as sent |
| URL | `<zai_api_url>/api/anthropic` + the path after `/proxy[/seat/<title>]` + the query string, e.g. `https://api.z.ai/api/anthropic/v1/messages?beta=true` |
| Body | as sent, byte for byte, except the top-level model: a `[1m]` suffix comes off (`glm-5.3-flash[1m]` → `glm-5.3-flash`; Claude Code 2.1.316 appears to strip it before sending, so this is a safeguard), and **`glm-5.3` is sent as `glm-5.4`** (since 2026-12-02: the same price on Z.ai, operator's call; Z.ai lists `glm-5.4` for both our keys and no `glm-5.4-flash`, so `glm-5.3-flash` is unchanged). Only Z.ai renames: Mistral, Vibe and OpenCode Go still get `glm-5.3`. The usage statistics record `glm-5.4` for those Z.ai calls (the model that answered); size-aware routing keeps learning under the requested `glm-5.3`. To turn it off without a deploy: `Application.put_env(:claudiverse_server, :zai_model_aliases, %{})` in the live node (`Proxy.Glm.zai_model/1`). |
| `authorization` | **replaced** with `Bearer <plan key>`, as the XPS 13 GLM runners send it (`ANTHROPIC_AUTH_TOKEN`) |
| `x-api-key` | **dropped** |
| `anthropic-beta` | `oauth-*` flags **dropped** (a seat sends them because it logs in by OAuth); the rest kept |
| `x-claudiverse-*`, `accept-encoding`, hop-by-hop headers | dropped, as on the Anthropic path |
| everything else (`anthropic-version`, `content-type`, `x-app`, `user-agent`, `x-stainless-*`, `x-claude-code-*`) | kept, as Claude Code sends them to Z.ai when it talks to it directly |

The seat's own `Authorization` (its OAuth token, or `cv-pool`) never reaches
Z.ai.

## What OpenCode Go receives

`Proxy.OpencodeGo`, as measured by hand against the live endpoint on
2026-11-18:

| | |
|---|---|
| Method | as sent |
| URL | `<opencode_go_url>/inference/anthropic` + the path + the query string, e.g. `https://opencode.ai/inference/anthropic/v1/messages?beta=true` |
| Body | as sent, except the top-level model: `glm-5.3` → `opencode-go/glm-5.3` (a `[1m]` suffix comes off first). The `opencode-go/` ids are the Go subscription's; a bare `glm-5.3` there may bill per token, so it is never sent bare. |
| `authorization` | **replaced** with `Bearer <access token>` |
| `x-api-key` | **replaced** with `<access token>` (Claude Code's apiKeyHelper sends both; both worked) |
| `x-opencode-plugin` | **set** to `claudiverse/1.0` (OpenCode's own setup sends `opencode-console/0.1.14`) |
| `x-opencode-session` | **added** when the seat sent none: Claude Code's `x-claude-code-session-id`, else `cv-` + 32 hex of a hash of the user and the seat (stable per seat; the seat's title does not go to OpenCode) |
| `anthropic-beta` | `oauth-*` flags **dropped**; the rest kept |
| `x-claudiverse-*`, `accept-encoding`, hop-by-hop headers | dropped |
| everything else (`user-agent`, `x-claude-code-*`, `anthropic-version` …) | kept, Claude Code's User-Agent included |

## Which credential

`Proxy.ZaiKeys` picks from the credentials of the user whose
`X-Claudiverse-Token` the seat sent (the name is older than OpenCode Go and
kept). In order:

1. those whose status is `ok` before the rest (a failed check, an OpenCode Go
   credential whose refresh was refused);
2. by **priority**, lower first;
3. by label;

skipping any that does not **serve the model** or is **spent**. A credential
this server cannot decrypt is skipped.

### Priority

Unset, a credential takes its kind's default, the operator's order
(2026-11-18): what is already paid for, then the flat subscription, then money
per token.

| Kind | Default priority |
|---|---|
| Z.ai key, billing `plan` | 10 |
| OpenCode Go | 20 |
| Z.ai key, billing `balance` | 30 |

A stored `priority` (0–1000) replaces the default; with a `priority_until` it
does so only until that time, after which the default applies again (a
promotion with an end date). The order is read when the credentials are
cached, so a `priority_until` takes effect within 30 seconds. A balance key
stays exempt from the plan's windows whatever its priority.

### Models

A credential may be limited to some GLM models with `models`, a list of base
ids (`["glm-5.3"]`). It serves a request whose model, less any `[1m]`, is in
the list: `glm-5.3[1m]` is `glm-5.3`, `glm-5.3-flash` is not. A credential
that does not serve the model is skipped as if it were not stored; when none
serves it the seat gets the no-credential 403. Null or `[]` serves every GLM
model (and OpenCode Go then gets `opencode-go/<model>` for whatever was
asked).

### Spent

- A Z.ai **plan** key: `Zai.QuotaPoller`'s last reading shows a window with
  fewer than `zai_proxy_min_credits` left (default 20, about one prompt) and a
  reset still ahead. The reading is up to five minutes old; a window whose
  reset has passed counts as available again. A balance key and an OpenCode Go
  credential have no windows the poller reads;
- or the provider answered a request with "spent" (below). The credential is
  then not used until the time named, or a default.

When a credential is spent mid-request, the same request is retried on the
user's next credential, whichever provider (at most 3 per request).

The credentials are read and decrypted at most once every 30 seconds per user,
so a GLM turn does not read SQLite per request; one added or changed in the
app is used within 30 seconds, and one the server has just refreshed is read
again at once.

### Z.ai's spent answers

Z.ai answered a spent plan (`1308` five-hour, `1310` weekly, `1309`, or a 429
that says "usage limit reached" / "limit exhausted" / "limit will reset"), or
an empty balance (`1113`): the key is not used until the reset Z.ai named (its
time is Beijing time, UTC+8), or for an hour when it named none.

A **passing request-rate limit** (`1302`, "Rate limit reached for requests",
since 2026-12-03) marks nothing, and sends just that request on to the next
credential that can serve the model (with Z.ai first, usually a Mistral one);
the next request tries Z.ai first again. With no other credential it reaches
the seat as it came, for Claude Code to retry. Measured the day all GLM moved
onto the one coding-plan key: 37% of glm-5.4 requests came back 1302, in
bursts. Any other 429 from Z.ai is relayed as it came and marks nothing.

### OpenCode Go's spent answers (provisional)

**Not seen yet**: what OpenCode Go answers when the subscription's allowance
is used up. Until a real answer is captured, `Proxy.OpencodeGo.spent/3` reads
**every** 429 from OpenCode Go as spent and falls through to the next
credential:

| 429 body | Credential left alone for |
|---|---|
| mentions limit, quota, allowance, usage, exceeded, exhausted, insufficient or subscription | 1 hour (window `allowance`) |
| anything else | 15 minutes (window `rate`), conservative: a passing rate limit costs the next request a provider, not a failed turn |

Either way a reset the answer names wins: a `retry-after` in seconds, or an
ISO 8601 time with its offset in the body; never less than a minute. The 429
body is logged (`[proxy] OpenCode Go credential "<label>": 429 …`, tokens
scrubbed) so the real shape can be read off the server log and the parser
tightened.

## OpenCode Go credentials

### Adding one

OpenCode Go has no static API key: the credential is the console CLI's OAuth
sign-in (`npx @opencode/console login`), which writes
`~/.local/share/opencode-console/credential.json`:

```json
{"type": "oauth", "server": "https://opencode.ai/console", "access": "st_…", "refresh": "rt_…",
 "expires": 1797586489000, "accountID": "…", "email": "…", "orgID": "…", "orgName": "…"}
```

Post that object as it is, with an app token, without printing it:

```bash
jq '{label: "opencode-go", credential: .}' ~/.local/share/opencode-console/credential.json \
  | curl -sS -X POST "$CV_URL/api/zai/keys/opencode-go" \
      -H "authorization: Bearer $CV_APP_TOKEN" -H 'content-type: application/json' --data-binary @- \
  | jq '.key | {id, provider, status, priority, expires_at}'
```

`POST /api/zai/keys/opencode-go` `{label, credential}` (app-only) answers 201
with the credential as the apps see it, never a token. The credential must
have `access`, `refresh` (tokens), `expires` (milliseconds since the epoch),
and `type` `"oauth"` if given; `server` defaults to `opencode_console_url` and
must be https; `client_id` defaults to `opencode-console-cli`. A malformed one
is refused with 400 naming the field, never its value; a taken label with 409.
The server keeps `access`, `refresh`, `expires`, `server`, `client_id` and
`orgID` (as `org_id`), encrypted under their own AAD (`zai_keys.opencode-go.v1`);
email and account id are dropped. The access token's expiry is also kept in
clear, for the apps and the refresh check.

The credential is **not tried** when added: a try is a model request or a
refresh, and either costs something. The first GLM request on it tries it.

After the server has it, the local file's refresh token is spent at the
server's first refresh. Do not use the same sign-in on a machine as well; sign
in separately there.

### Listing, ordering, removing

`GET /api/zai/keys` lists both kinds. Each entry has `provider` (`zai` |
`opencode-go`), `priority` (the one in force), `priority_set` (the stored one,
null for the default), `priority_until`, `models` (`[]`: all), `status`,
`last_error`, `checked_at`, `windows`; a Z.ai key also `billing`, `level`; an
OpenCode Go credential `expires_at` (its access token's expiry).

An OpenCode Go credential's `windows` are its subscription's usage, read on
each check (every five minutes, and `POST /api/zai/keys/:id/check`) from
`GET https://opencode.ai/zen/go/v1/usage` with its access token (measured
2026-11-18: the console OAuth token works there, as a Go API key does for
other tools; the read costs no allowance). Three windows, `5h` (OpenCode's
rolling 5 hours), `week` and `month`, each with `percent`, `resets_at` and
OpenCode's `status` (`ok`); `used`, `limit` and `remaining` are null, since
OpenCode reports a percent only. A read that fails keeps the last windows and
is logged; it changes nothing about the credential. The proxy does not route
by these windows (yet): it learns a Go limit from OpenCode's refusal.

`PATCH /api/zai/keys/:id` (app-only) changes any of:

- `account`: the provider account the credential belongs to, as the operator
  names it (1–128 printable characters, `@` allowed, so an email works; null
  clears it). Unlike `label` it need not be unique: the apps show one block
  per account, e.g. one Mistral account's API key and Vibe session together,
  each allowance once (2026-11-27).

```json
{"priority": 5, "priority_until": "2026-11-22T23:59:59Z", "models": ["glm-5.3"], "billing": "balance"}
```

`priority` 0–1000 or null (the default); `priority_until` an ISO 8601 time
with its offset, or null (no end); `models` a list of `glm-…` ids (a `[1m]`
suffix is taken off) or null / `[]` (every model); `billing` `plan` |
`balance`, Z.ai keys only. Fields left out are unchanged; any invalid one is a
400 and nothing changes. `POST /api/zai/keys/:id/billing` still works.
`DELETE /api/zai/keys/:id` removes either kind.

### Refresh

An access token lives ~30 days (measured 2026-11-18). `ClaudiverseServer.OpencodeGo`
refreshes it when it has less than `opencode_go_refresh_before_s` (24 h) left:

- **before the proxy uses it**, when the cached lease says it is due (a fresh
  token never puts the database on the request's path);
- **every five minutes**, from `Zai.QuotaPoller` (live copy only), so an idle
  credential does not lapse past its refresh window; `POST
  /api/zai/keys/:id/check` does the same on demand;
- **after OpenCode answered 401 or 403**: once, whatever the clock says, then
  the request is retried once with the new token. A second refusal reaches the
  seat as a 403.

The refresh is the console CLI's own (`ConsoleClient.refresh`, read from
@opencode/console 2026-11-18): `POST {server}/auth/device/token` with JSON
`{"grant_type": "refresh_token", "refresh_token": <refresh>, "client_id":
"opencode-console-cli"}`, answered `{access_token, refresh_token, expires_in
(s), org_id?}`.

The refresh token **rotates**. So every refresh runs under
`AnthropicAuths.RefreshLock` (per credential), re-reads the row inside the lock
(a request that waited finds it fresh and refreshes nothing) and stores the
rotated credential in one UPDATE before the new access token is used.
Concurrent requests on a due token make one refresh. The lock is per node;
blue/green is safe because only the live copy serves the proxy and runs the
poller.

If the console refuses the refresh token (400 `invalid_grant`): the credential
goes `unauthorized` with `last_error`, it sorts after every `ok` credential,
nothing tries to refresh it again, and **`@glm`** hears of it once (a reserved
watch title, `cv_subscribe watch=["@glm"]`, like `@github`). Its access token
is still used, last, until it expires; then a request that reaches it gets a
403 saying to sign in again. To recover: sign in again, delete the credential
and add the new one. Any other refresh failure (console down, 5xx) is recorded
in `last_error` and tried again on the next use or tick; the current token is
used while it lasts.

## Mistral through LiteLLM (Vibe Pro)

Not offered in any picker since 2026-11-26 (the operator: "we don't need the
mistral name brand models"): `mistral-medium-3.5` and `mistral-small` are gone
from `priv/models.json`, the Claude Code model picker and the pi model lists.
The proxy still routes a `mistral-*` request as below, and Mistral's hosted
GLM and DeepSeek stay in the fallback chain.

`mistral-*` and `codestral-*` models go to a LiteLLM gateway beside the
server (`Proxy.Mistral`; compose service `litellm`, image
`ghcr.io/berriai/litellm:v1.108.6-lts`, config `deploy/litellm.yaml`), because
Mistral has no Anthropic-compatible endpoint. LiteLLM takes the Anthropic
Messages request at `/v1/messages`, translates it to Mistral's chat
completions and the answer back, and drops parameters Mistral rejects
(`drop_params`). It publishes no port; the servers reach it at
`http://litellm:4000` (`CV_LITELLM_URL`) with its master key
(`CV_LITELLM_KEY` = `LITELLM_MASTER_KEY` in `/opt/claudiverse/.env`, beside
`MISTRAL_API_KEY`).

The key is the one Mistral's Vibe CLI made at sign-in (2026-11-23), which
draws on the Vibe Pro plan; a key made in the console under API Keys is billed
per token. The models offered (`mistral-medium-3.5`, `mistral-small`) map to
the plan's own ids `mistral-vibe-cli-latest` / `mistral-vibe-cli-fast`.
Answers and errors are relayed as LiteLLM gives them; nothing is held or
retried. With LiteLLM not configured a Mistral request gets a 403 saying so.

### Mistral as a fallback credential

**A Mistral credential with its own API key (2026-11-27).** `POST
/api/zai/keys/mistral {label, key}` stores the key (encrypted, never shown).
Such a credential goes straight to Mistral, not through LiteLLM: the Vibe
credential's translator (Proxy.MistralVibe) with `Authorization: Bearer <key>`
and no `call_source`, since an API key always draws on its account's $30 API
allowance. Its windows are read with its own key, so a second account's
allowance is its own. A 402 marks its `month` window. Without `key`, a
credential works as above, through LiteLLM with the server's key. Added so a
second Mistral account's $30 can be used beside the first's.

Mistral hosts GLM-5.3, GLM-5.3 Flash and DeepSeek V4.1 Flash (`zai-glm-5-3`,
`zai-glm-5-3-flash`, `deepseek-v4-1-flash-1017`; all answered the Vibe key
2026-11-23). A credential with provider `mistral` (`POST
/api/zai/keys/mistral {label}`, app-only) puts them in the credential list
for `glm-5.3`, `glm-5.3-flash` and `deepseek-v4.1-flash`, at default priority
**25**: after the Z.ai plan (10) and OpenCode Go (20), before a Z.ai balance
(30). It holds no key; the request goes to LiteLLM as `mistral-<model>`
(`mistral-glm-5.3`, …, deploy/litellm.yaml). A 429 from it marks it and the
request goes on to the next credential.

**Which allowance it spends.** A Mistral account has two monthly allowances,
and which one a request draws on depends on the MODEL, not the key. MEASURED
2026-11-25 21:45Z with the Vibe key: one ~30k-token `zai-glm-5-3` request
(LiteLLM's cost $0.042) moved `api_budget` from 2.615% to 2.755% of $30 and
left `vibe_budget` unchanged. Then, the same evening, `mistral-vibe-cli-latest`, `mistral-large-4-0` and
`zai-glm-5-3` sent exactly as the Vibe CLI 3.1.4 sends them (captured:
`user-agent: Mistral-Vibe/3.1.4`, an `x-affinity` session id, plain
`/v1/chat/completions`) ALL moved `api_budget` and none moved `vibe_budget`.
So everything sent with an API key, whatever the model or headers, spends the
**$30 API allowance**, the Vibe-type key included. The `vibe_budget` usage
seen so far was the operator's own browser session (said 2026-11-25); the
2026-11-23 note that our traffic counted against it was wrong. What spends
the $300 Vibe allowance is, as far as we can tell, a signed-in Vibe session
(the Vibe CLI's browser/OIDC sign-in, or Mistral's web app), not an API key;
not yet measured. Both have pay-as-you-go off, so at 100% Mistral
refuses (402) and nothing is billed beyond the allowance. Revoking a console
API key changes nothing here: the server holds only the Vibe key.

Every check (the poller's five minutes, and the apps' Check) reads `GET
https://api.mistral.ai/v1/billing/budget` with the Vibe key
(`CV_MISTRAL_API_KEY`) and stores two windows, each a whole `percent` (any use
at least 1) and `resets_at`, no used/limit: **`month`**, the API allowance,
which stops the credential at 100% until its reset; and **`vibe`**, the Vibe
allowance, shown only (it never stops the credential).

LiteLLM's estimate for `zai-glm-5-3` is about $1.40 per million input tokens
and $4.40 per million output; LiteLLM's estimate counts no prompt caching, so
read it as an upper bound: $30 is at most roughly 21 million input tokens,
about 40 turns at 500k. Mistral DOES report cached prompt tokens
(`usage.prompt_tokens_details.cached_tokens`, which the Vibe CLI 3.1.4 reads
and prices at its own cached rate). The Vibe credential passes them on as
Anthropic's `cache_read_input_tokens` and logs them ("N in, M cached"), and
sends one stable `x-affinity` id per conversation so its turns can reach the
backend holding its cache (until 2026-11-26 it minted a new id per request).
How much Mistral actually caches for a seat is not yet measured.

## DeepSeek on the OpenCode Go subscription

Since 2026-11-28 `deepseek-v4.1-flash` goes to OpenCode Go like GLM: the
prefixed id `opencode-go/deepseek-v4.1-flash`, to the OpenCode Go credentials
whose `models` list names it. MEASURED that day: that id answered 400 "This
OpenCode Go model is hosted outside Europe and the United States. Select Global
at https://opencode.ai/console/<org>/settings/privacy#regions" on both
accounts; after the operator selected Global on one (upgraded to Go Plus), 200
with `usage.opencode.billing_source: "go-plus"`. The other account still
answers the region 400. Whether plain Go (not Plus) carries DeepSeek is not
measured.

- An empty or absent `models` list means every **GLM** model, never DeepSeek
  (`Zai.serves?/2`): Z.ai serves only GLM, and the Z.ai "coding plan" key has
  an empty list. A DeepSeek id goes only to a credential that names it.
- `models` entries may be `glm-*` or `deepseek-*` ids.

## Billing mode: models on OpenCode credits (none by default)

A model listed in `:opencode_billing_models` (base ids; empty by default since
2026-11-28) goes to OpenCode's Anthropic endpoint with its **bare** model id,
which bills the account's OpenCode Models credits instead of the Go
subscription. DeepSeek went this way until 2026-11-28; neither account has
credits, so it only ever answered 402. Measured 2026-11-22: bare
`deepseek-v4.1-flash` answered 200 with `usage.opencode.billing_source:
"balance"` on an account with credits and 402 "Insufficient balance… billed
to OpenCode Models credits" on one without; `opencode/deepseek-v4.1-flash`
is "Model is unavailable". Zen price that day: $0.12/M input, $0.48/M output,
$0.0024/M cache read; context 1M, output 384k.

- Any OpenCode Go credential serves it, whatever its `models` list (that list
  limits the Go lane); Z.ai keys never do.
- A 402 marks that credential's **billing lane** spent for an hour (asked again
  after a top-up) and the request goes to the next OpenCode credential. Its Go
  lane is not marked, nor the reverse: a used-up Go week does not stop credits.
- With none left the seat is told the OpenCode credits are used up.

## Size-aware routing and the hang guard (2026-11-29)

`Proxy.GlmRoutes` records every GLM/DeepSeek exchange, and the chooser uses
what each provider has delivered.

**Recorded** (table `glm_route_samples`, 14 days): provider, credential label,
model (without `[1m]`), seat, the prompt size estimated before sending, the
real one from the answer's usage (input + cache read + cache creation), body
bytes, the outcome and the time to the first byte. Outcomes: `ok`,
`no_first_byte`, `invalid` (OpenCode Go's opaque 400), `aborted` (the seat
hung up), `error`. The `GlmRoutes` process does the writes, so no request
waits on them. `GET /api/zai/routes` summarises them per provider and model:
outcome counts, the largest prompt served, the slowest first byte, and the
limit in force.

**The estimate:** this request's body bytes, scaled by the tokens per byte of
the seat's last answered request (a conversation grows slowly). With none,
bytes / 6 (~537k tokens were 3.4-3.6 MB, 2026-11-19).

**The limit per provider and model:** the size above which it is known not to
answer.
- Successes count by their real size; `largest_ok` is the biggest.
- Size failures (`no_first_byte`, `invalid`) count by their estimate, and only
  above `largest_ok`. A failure below a served size is noise.
- With two or more such failures the limit is the second smallest of them, so
  one odd failure never sets it. One seat's failures within the same minute (a
  request and its own retry) count as one.
- Otherwise a seed applies (`:glm_route_seeds`, default OpenCode Go glm-5.3 at
  530k, from the measurements below) until a success above it.

**Routing:** a credential whose provider's limit is below the estimate goes
last, highest limit first, and this is logged (`[glm-route]`). It is an order,
not a filter: when every credential that fits is spent, one over its limit is
still tried rather than refusing the seat. MEASURED 2026-11-29 17:09Z: as a
filter, it refused a ~531k prompt for an hour because OpenCode Go was over its
530k seed and every Vibe/Mistral credential was spent.

**The hang guard:** a GLM/DeepSeek relay waits for the first response at most
90 s, plus 20 s per 100k tokens above 200k, capped at 5 minutes
(`GlmRoutes.first_byte_ms/1`; `:glm_first_byte_ms` sets the base). After the
first byte, the usual 600 s between chunks applies. Until 2026-11-29 the first
byte had the same 600 s, and OpenCode Go held stadia-flasher-glm 6-10 minutes
per attempt on a 725k-token prompt. With no first byte in time, the next
credential is asked (for OpenCode Go, another provider's: its accounts share
routes), and the silent one is not marked spent. With none left, the seat gets
503 `overloaded_error`, naming the provider and size and suggesting
`/compact`. Vibe and the Mistral API keys are asked without streaming, so
their first byte is the whole answer; they are timed, never cut short.

Measured limits behind the seeds: Z.ai served a 726k-token `/compact` in 94 s
(first byte 1.1 s, 2026-11-28); OpenCode Go answered the opaque 400 at ~537k
(2026-11-19) and nothing at ~725k (2026-11-28); Vibe/Mistral served up to
~282k. DeepSeek on OpenCode Go is unmeasured at long context.

## Keep online, semi cheap (per seat, 2026-11-29)

A GLM seat with the seat setting `keep_online` (`PUT /api/seat_settings/:seat`
`{"keep_online": true}`, app or super token; the "Keep online…" switch on the
web session page; a runner slot's setting covers its workers) keeps working
when no GLM route can serve it, instead of being refused. Operator: "GLM main,
fail to deepseek if needed to compact, fail to sonnet5.5 if no glm service
available, automigrate back when it can". Every request is decided anew, GLM
first, so the seat is back on GLM as soon as a GLM route can take it.

- **Too big for every GLM route.** That means every GLM credential that fits
  the size is spent, so the best one left is over its limit (above), or the
  GLM routes sent nothing past the hang guard.
  - A normal turn gets `400 invalid_request_error` "prompt is too long: N
    tokens > M maximum". These are Anthropic's own words, which Claude Code
    matches exactly and answers by compacting on its own (2.1.329:
    `compact_after_prompt_too_long`).
  - The compaction request is recognised by Claude Code's instruction "Your
    task is to create a detailed summary of the conversation so far", or by
    `x-claude-code-request-class: compaction`. It is answered by
    `deepseek-v4.1-flash`. MEASURED 2026-11-29: DeepSeek on OpenCode Go Plus
    compacted stadia-flasher-glm's 534k tokens in 57 s, where GLM sent nothing.
  - If the seat sends the same turn again within 15 minutes instead of
    compacting, DeepSeek answers it.
- **No GLM credential left** (all spent), or DeepSeek gone too: the request
  goes to `claude-sonnet-5` on the Anthropic pool (`:keep_online_sonnet`; its
  window is 1M natively). The proxy drops the GLM turns' thinking blocks (they
  carry no Anthropic signature), drops the `thinking` field, and drops
  `context_management`.
  Until 2026-12-01 it was `claude-sonnet-5-5`. MEASURED 2026-11-30: Sonnet 5.5
  answered 26/26 converted turns at first, but its real-time cyber safeguards
  then refused stadia-flasher-glm's firmware reverse-engineering turns
  (`stop_reason: "refusal"`, shown by Claude Code as "GLM-5.3's safeguards
  flagged this message"). Sonnet 5 had run 187 turns of the same conversation
  with no refusal. A refusal is a 200 whose stop reason arrives at the end of
  the stream, so the 400 safety net below cannot catch it.
- If Sonnet refuses the converted request with a 400, the answer is held (the
  seat has seen nothing yet) and DeepSeek answers instead. The refusal is
  recorded in the usage statistics with Anthropic's words. MEASURED
  2026-11-30: the converted history was accepted (Sonnet 5.5 26/26), while a
  direct `/model claude-sonnet-5-5` on an unconverted GLM history got 400
  "Invalid `signature` in `thinking` block".
- Logged as `[keep-online] <seat>: …`. DeepSeek exchanges are recorded like any
  other (`/api/zai/routes`); Sonnet ones are pool traffic.

## OpenCode Go's opaque 400

MEASURED 2026-11-19 (oneplus-6-ghost-glm): with its conversation at about
537k tokens (Claude Code's own pre-compact count), OpenCode answered every
request `400 [invalid_request] the request is invalid` for seven hours, a
`/compact` at 07:41Z included, though nothing unusual had entered the
conversation; requests of 3.4-3.6 MB. A retry under a new session (below)
failed too, on six different gateway request ids. A `/compact` at 08:13Z of
the same conversation passed first time, and the seat resumed at ~46k.
oneplus-6-ghost-2 failed the same way at 517k-572k on 2026-11-18, passing
in between at the same sizes. GLM-5.3's published limit is 1,000,000 tokens.
Claude Code compacts only on Anthropic's own "prompt is too long", so a seat
stuck this way does not recover by itself: send it `/compact` (it may take
more than one).

OpenCode's tracker explains it ([#50761](https://github.com/anomalyco/opencode/issues/50761),
[#50446](https://github.com/anomalyco/opencode/issues/50446), open, no
maintainer answer as of 2026-11-19): the Go gateway routes a session to one of
several upstreams whose real context limits differ (reported from ~148k to
~1,048,576 tokens, against the 1M advertised) and answers one that is too long
with this opaque 400. The same bytes can pass on another route.

So the proxy tries such a request once more on OpenCode Go under a new
`x-opencode-session` (`<session>-r<random>`, another route), then once on the
user's next credential (for glm-5.3, a Z.ai key once its plan has quota),
without marking OpenCode Go spent. The request's size is logged
(`[proxy] OpenCode Go 400 …`). Seats on this machine compact GLM models at 800k
(kept there on purpose, 2026-11-19, until more is measured: the failures seen
were at 517k-572k, below it)
(`modelSettings.glm-5.3.autoCompactWindow`, and `glm-5.3-flash`, in
`~/.claude/settings.json` and `~/.claude-glm/settings.json`).

## Spent, refused, no credential

All in the API's error shape, so Claude Code shows them as it shows the API's:

| Status | `error.type` | When | Message |
|---|---|---|---|
| 429 | `rate_limit_error` | every credential is spent, a Z.ai key's back first | `cv-proxy: usage limit reached on the Z.ai Coding Plan (key "<label>"): its 5h window is spent. Your limit will reset at 2026-11-12 18:00:00 (UTC+8), 2026-11-12T10:00:00Z.` |
| 429 | `rate_limit_error` | every credential is spent, OpenCode Go's back first | `cv-proxy: usage limit reached on OpenCode Go (credential "<label>"): OpenCode answered that a limit is reached. Your limit will reset at … That is when the proxy tries it again; …` |
| 429 | `rate_limit_error` + `retry-after` (no `x-should-retry: false`) | every credential is spent and OpenCode Go's block is its per-minute rate limit (`Rate limit exceeded. Please try again later.`, measured 2026-11-20) | `cv-proxy: OpenCode Go is rate-limiting requests on credential "<label>" (too many at once, not a used-up allowance); retry after …`. Claude Code waits and retries by itself. The credential is left alone for a minute (or OpenCode's `retry-after`). |
| 400 | `invalid_request_error` | OpenCode Go answered `[invalid_request] the request is invalid` and no other credential serves the model now | OpenCode's own answer, as it came, after one retry on another route (a new `x-opencode-session`) and, with another usable credential, one there; OpenCode Go is not marked spent. |
| 403 | `permission_error` | Z.ai answered 401/403 | `cv-proxy: Z.ai refused the request on Coding Plan key "<label>" (401: <Z.ai's message>); check the key in the app` |
| 403 | `permission_error` | OpenCode Go answered 401/403 after a refresh | `cv-proxy: OpenCode Go refused the request on credential "<label>" (403: <OpenCode's message>); check it in the app` |
| 403 | `permission_error` | an OpenCode Go credential cannot be refreshed and its token has expired | `cv-proxy: OpenCode Go credential "<label>" cannot be used (<why>); check it in the app` |
| 403 | `permission_error` | no stored credential serves the model | `cv-proxy: GLM models go to Z.ai or OpenCode Go, and no usable credential that serves this model is stored for this account; add one in the app` |

The 429 carries `x-should-retry: false`: retrying cannot succeed before the
reset. When several credentials are spent it names the one that comes back
first. Its wording is what `agent/tools/cv-quota.mjs` looks for in a worker's
transcript, Beijing time first, so a `--zai-quota` runner reads a refusal from
the proxy as it reads Z.ai's own. For OpenCode Go the time is the proxy's own
retry time unless OpenCode named one (see above).

A 401/403 reaches the seat as 403, never 401: a 401 tells Claude Code its
OAuth token is bad and starts a refresh, which is not what went wrong.

## The pool, the observer and auto-resume

- **The account pool is never involved.** A GLM request does not ask
  `Proxy.Credentials`, so no Anthropic account is leased, recorded for the
  seat, cooled or failed over, and a pooled seat with an empty pool can still
  use GLM.
- **The observer** mirrors a GLM turn and tracks the seat's readiness exactly
  as for Claude; `GET /proxy/_status` shows its `model`. Z.ai's
  `anthropic-ratelimit-*` headers, should it send any, are not given to the
  observer, which files those under the session's Anthropic account. (The seat
  still receives them.) A refusal from the proxy is observed as an API error,
  so the panel shows it and the seat settles idle.
- **Auto-resume** still hears when a main-loop GLM stream starts and ends: a
  server restart cuts a GLM stream as it cuts a Claude one, and the seat gets
  its `continue`. A spent plan does **not** open a pool incident: that
  incident waits for an Anthropic account, which a GLM seat does not need.
  There is no incident that nudges a GLM seat when its plan resets.

## The model picker

Claude Code 2.1.316 reads a `modelPicker` object from user settings
(`~/.claude/settings.json`). Rows are added to `/model`'s lineup;
`replaceBuiltInOptions: false` keeps the built-in rows. To offer the GLM
models on a machine, add:

```json
{
  "modelPicker": {
    "options": [
      {
        "model": "glm-5.3",
        "label": "GLM-5.3",
        "description": "Z.ai GLM-5.3 on the Coding Plan, through claudiverse",
        "behavesAs": "claude-sonnet-4-5"
      },
      {
        "model": "glm-5.3-flash",
        "label": "GLM-5.3 Flash",
        "description": "Z.ai GLM-5.3 Flash on the Coding Plan, through claudiverse",
        "behavesAs": "claude-haiku-4-5"
      }
    ],
    "replaceBuiltInOptions": false
  }
}
```

`behavesAs` names a model this version of Claude Code knows "whose
client-side handling — prompt profile, capability and effort defaults —
applies to it. Changes neither the row's label nor the model ID sent"
(2.1.316's own schema text). Without it Claude Code does not recognise the
model, assumes a context window and says so at startup. Why these two:

- Neither carries the `effort`, `max_effort` or `adaptive_thinking`
  capabilities that 4.6 and later models do. Those make Claude Code send
  request fields (`thinking: {"type": "adaptive"}`, an effort setting) that
  Z.ai's compatibility endpoint is not known to accept; the 4.5 models get
  the classic `thinking` with a budget.
- Both have a 200K window, so auto-compact keeps a session within 200K, and
  both accept the `[1m]` suffix. If GLM-5.3 takes more (the pi seats register
  it as 1M; not measured here), a row with `"model": "glm-5.3[1m]"` lets the
  session grow to 1M. The proxy strips the suffix if it ever reaches it.
- Sonnet's prompt profile for the general model, Haiku's for the small fast
  one.

These choices are reasoned from the catalog, not measured: see
[Live checks](#live-checks-before-relying-on-it).

### Claude main, GLM subagents

Keep the main model as it is and set, in the seat's environment or its
profile:

```bash
CLAUDE_CODE_SUBAGENT_MODEL=glm-5.3-flash
```

or give one agent its own model in its frontmatter
(`.claude/agents/<name>.md`):

```markdown
---
name: lorem-scout
description: Reads the tree and reports back
model: glm-5.3-flash
---
```

The main loop's requests go to Anthropic through the pool; the subagents' go
to Z.ai. Claude Code 2.1.316 also has `CLAUDE_CODE_SUBAGENT_MODEL_FORCE`; which
of the environment variable, the agent's frontmatter and the Agent call's own
`model` wins is not checked here.

## Pinning a seat to one provider

A seat that sends `x-claudiverse-glm-provider: <name>` has its GLM and
DeepSeek requests served only by credentials whose provider (`vibe`,
`mistral`, `opencode-go`, `zai`) or label is `<name>` (case-insensitive).
Nothing else is tried: when that credential is spent the seat gets its 429,
and with none that serves the model a 403 naming the pin. The header is
stripped before any upstream. Start such a seat with `cv-spawn --pool-only
--glm-provider vibe ...`, which adds it to the seat's
`ANTHROPIC_CUSTOM_HEADERS`. Asked for 2026-11-26: "a glm-5.3-flash on
specifically mistral".

## pi seats

pi speaks Anthropic Messages too, so a pi seat goes through the same proxy and
gets the same failover. Before 2026-11-24 the pi seat mod sent GLM straight
to Z.ai (plan, then pay-as-you-go); with both spent, vm_management-glm stopped
while the proxy still had OpenCode Go and Mistral.

`~/.pi/agent/models.json` on the host holds a `claudiverse` provider:

```json
"claudiverse": {
  "baseUrl": "http://claudiverse.example:4010/proxy/seat/pi-glm",
  "api": "anthropic-messages",
  "apiKey": "cv-pool",
  "headers": { "x-claudiverse-token": "$CLAUDIVERSE_TOKEN", "x-claudiverse-observe": "off" },
  "models": [
    { "id": "glm-5.3", "reasoning": true, "input": ["text"], "contextWindow": 1000000, "maxTokens": 131072 },
    { "id": "glm-5.3-flash", "reasoning": true, "input": ["text", "image"], "contextWindow": 1000000, "maxTokens": 131072 },
    { "id": "glm-5.4", "reasoning": true, "input": ["text"], "contextWindow": 1000000, "maxTokens": 131072 },
    { "id": "deepseek-v4.1-flash", "reasoning": true, "input": ["text"], "contextWindow": 1000000, "maxTokens": 65536 },
    { "id": "mistral-medium-3.5", "reasoning": false, "input": ["text", "image"], "contextWindow": 262144, "maxTokens": 32768 },
    { "id": "mistral-small", "reasoning": false, "input": ["text"], "contextWindow": 262144, "maxTokens": 32768 }
  ]
}
```

(each model also has a `name`, which is what pi shows.) pi fills
`$CLAUDIVERSE_TOKEN` from the seat's environment, which the seat already has.
`x-claudiverse-observe: off` keeps the seat's traffic out of the observer.

- **`glm/<model>`** (the pi seat mod's virtual models, `glm-models.ts`): when
  the `claudiverse` provider has the model, every request goes there. Without
  that provider the mod falls back to the old direct Z.ai route. So removing
  the provider is the rollback, and no code change is needed for it.
- **`claudiverse/<model>`**: picked directly. This is how a pi seat gets
  GLM-5.4, DeepSeek or Mistral.
- **The apps:** the host agent's `pi.models` (`~/.config/claudiverse/host-agent.json`)
  lists what the apps offer for a pi seat. It is read at startup only, so after
  an edit run `launchctl kickstart -k gui/$(id -u)/no.claudiverse.host-agent`.
  pi seats run in tmux and survive the restart.

MEASURED 2026-11-24, `pi -p --model claudiverse/<model>`:

| Model | Result |
|---|---|
| glm-5.3 (Z.ai plan spent) | answered; OpenCode Go served it |
| deepseek-v4.1-flash | answered |
| mistral-medium-3.5 | answered |
| mistral-small | answered |
| glm-5.4 | 429: the Z.ai plan is the only credential serving it, and its week was spent |

## Configuration

| Key | Default | Meaning |
|---|---|---|
| `config :claudiverse_server, :zai_api_url` | `"https://api.z.ai"` | Z.ai's base URL. GLM requests go to `<zai_api_url>/api/anthropic`; `Zai.Client` reads the quota from the same host. |
| `config :claudiverse_server, :zai_proxy_min_credits` | `20` | Credits a window must have left (by the poller's last reading) for a request to be sent on it. |
| `config :claudiverse_server, :opencode_go_url` | `"https://opencode.ai"` | OpenCode Go's base URL. GLM requests go to `<opencode_go_url>/inference/anthropic`. |
| `config :claudiverse_server, :opencode_console_url` | `"https://opencode.ai/console"` | The console a credential without `server` refreshes at. A credential's own `server` wins. |
| `config :claudiverse_server, :opencode_go_refresh_before_s` | `86400` | Refresh an OpenCode Go access token with less than this left. |

Fixed in code: 3 credentials per request, a 30-second credential cache, an
hour's wait for a Z.ai spent answer that names no reset, OpenCode Go's
provisional 1 hour / 15 minutes, the default priorities 10 / 20 / 30.

## Live checks before relying on it

None of these has been seen against the real upstreams through the proxy; the
tests use a local stand-in.

1. **Headers.** Z.ai accepts `Authorization: Bearer <key>` together with the
   betas Claude Code sends to the proxy (`claude-code-*`,
   `interleaved-thinking-*`, `context-1m-*` when `[1m]` is used,
   `fine-grained-tool-streaming-*` …) and the `x-claude-code-*` headers.
2. **Streaming.** A `glm-5.3` turn streams through the proxy as the SSE Z.ai
   sends, the observer rebuilds it (mirror, `turn_complete`, idle), and
   Claude Code renders it.
3. **`count_tokens`.** Whether `POST /api/anthropic/v1/messages/count_tokens`
   exists at Z.ai, and what Claude Code does if it answers 404.
4. **`[1m]`.** Whether Claude Code ever sends `glm-5.3[1m]` on the wire, and
   whether Z.ai would have accepted it.
5. **Spent plan.** The exact status, `error.type` and message of Z.ai's
   1308/1310 on the Anthropic endpoint (the parser accepts the code as `code`
   or `type`), and whether Claude Code honours `x-should-retry: false` on the
   proxy's 429.
6. **The picker.** That a row with `behavesAs` shows in `/model`, and that the
   requests it produces (thinking, effort, `context_management`) are ones Z.ai
   accepts.
7. **GLM-5.3's real context window**, to choose between `glm-5.3` and
   `glm-5.3[1m]` rows.
8. **OpenCode Go through the proxy**: a `glm-5.3` turn streams, with the
   headers above (measured by hand, not through the proxy), and
   `usage.opencode.billing_source` reads `go`.
9. ~~**OpenCode Go `count_tokens`**~~: measured 2026-11-18 directly (not
   through the proxy): `POST /inference/anthropic/v1/messages/count_tokens`
   with `opencode-go/glm-5.3` answers 200 `{"input_tokens":18}`. A made-up
   access token answers 401 `authentication_error` "Invalid credential", the
   status that sends the proxy to refresh; a request with no token at all
   answers 400 "Model is unavailable" (the proxy always sends one).
10. **OpenCode Go's used-up answer**: status, body and any reset it names, to
    tighten `Proxy.OpencodeGo.spent/3` (read it off the `[proxy] OpenCode Go
    credential … 429` log line).
11. **OpenCode Go refresh, live**: the first refresh (24 h before
    2026-12-18T09:14:49Z for the credential of 2026-11-18, or forced by a 401):
    that the console answers as the CLI's code reads, that the rotated token is
    stored (`expires_at` moves ~30 days), and whether the old access token
    keeps working until its own expiry.
12. **`x-opencode-session`**: whether OpenCode reads Claude Code's own session
    header natively, making the added one redundant.

## Source

- `server/api/lib/claudiverse_server/proxy/glm.ex`
- `server/api/lib/claudiverse_server/proxy/opencode_go.ex`
- `server/api/lib/claudiverse_server/proxy/zai_keys.ex`
- `server/api/lib/claudiverse_server/zai.ex`, `zai/key.ex`
- `server/api/lib/claudiverse_server/opencode_go.ex`, `opencode_go/client.ex`
- `server/api/lib/claudiverse_server_web/controllers/zai_controller.ex`
- `server/api/lib/claudiverse_server_web/proxy_plug.ex`
- `server/api/test/claudiverse_server_web/proxy_glm_test.exs`
- `server/api/test/claudiverse_server_web/zai_test.exs`
