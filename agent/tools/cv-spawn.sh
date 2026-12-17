#!/usr/bin/env bash
#
# cv-spawn.sh — spawn an interactive (patched) claudiverse Claude Code instance
# in a detached tmux session, mirrored to the claudiverse server and driveable
# via cv_send / cv_tail / cv_status.
#
# Hands-off: before the launch, cv-trust.mjs trusts the folder and marks Claude
# Code's first-run setup done in the seat's global config (CLAUDE_CONFIG_DIR's
# .claude.json, else ~/.claude.json), under Claude Code's own lock, so the
# instance boots straight to the REPL with no dialog waiting; if it cannot,
# nothing is started. (CLAUDIVERSE_SKIP_TRUST=1, still set, is a patched
# build's switch: stock Claude Code ignores it.) The mod or the patched
# sidecar mirrors and drives; this script allocates the tmux PTY and the
# process lifecycle.
#
# This is the canonical spawn primitive: cv-runner and each machine's host agent
# (agent/host, "New seat" in the app) run THIS script, so
# there is one source of truth for how an instance launches. (The server's old
# POST /api/spawn, which ran it on the server's own host, is gone.)
#
# Usage:
#   cv-spawn.sh <working_dir> [options]
#
# Options:
#   --title  T     session title (default: basename of working_dir)
#   --mcp    CFG   path to an extra --mcp-config (e.g. worker.mcp.json); repeatable
#   --mode   MODE  --permission-mode: auto|acceptEdits|plan|default (default: auto)
#   --effort L     reasoning effort: low|medium|high|xhigh|max (default: binary's own)
#   --model  M     model to run this instance on (default: the binary's own default).
#                  NOTE: --mode and --model are different things and the names invite
#                  confusing them. --mode is the PERMISSION mode; --model is the model.
#   --prompt "..." initial prompt passed to the REPL at launch (optional)
#   --prompt-file F  the same, read from file F (a prompt over 128 KiB cannot be
#                  one argument on Linux); F is copied and may be deleted after
#   --token  TOK   bearer token (default: $CLAUDIVERSE_TOKEN, else extracted from --mcp)
#   --url    URL   server base url (default: $CLAUDIVERSE_URL or http://localhost:4010)
#   --bin    PATH  claude binary (default: $CLAUDIVERSE_BIN or patch-ref/claude)
#   --fleet  F     the fleet this seat belongs to (e.g. lorem-fleet); shown and grouped by
#                  in the app. Default: none.
#   --resume ID    resume Claude Code conversation ID (a session uuid) instead of
#                  starting a new one. Run it in the conversation's ORIGINAL
#                  working_dir: Claude Code keeps transcripts per project folder.
#                  A pi seat resumes its pi session the same way (pi --session ID;
#                  pi, too, keeps sessions per working_dir).
#   --origin O     how the seat was started: spawn (default) | runner | manual | profile.
#                  Runner seats may not request a human (cv_request_human).
#   --profile ID   the seat profile this seat is started from (a host agent's
#                  start_profile), with --revision N, the profile revision:
#                  the seat registers them, and the server fills its fleet,
#                  notify and origin from the profile.
#   --host NAME    the machine name the seat reports (the host agent's name);
#                  default: the runtime's own (hostname).
#   --debug        CLAUDIVERSE_DEBUG=1 in the seat.
#   --config-dir D Claude Code's config folder for this seat (CLAUDE_CONFIG_DIR),
#                  with its auto-updater off: a seat that must not share ~/.claude
#                  (a pilot with its own plugins and login). A fresh config dir
#                  otherwise runs the updater, which repoints ~/.local/bin/claude.
#   --pooled       model requests go through the server's proxy, which sends them
#                  with a pool account and fails over on a spent one. The seat
#                  keeps its own login (feature flags, so mods load); the proxy
#                  replaces it on model calls (X-Claudiverse-Pool) and does not
#                  record them (X-Claudiverse-Observe: off; the seat mirrors
#                  itself). Through this machine's local relay when it runs
#                  (see "The local relay" below): then its Claude model calls
#                  go on while the server is down; without it they stop.
#   --pool-only    for a machine with NO Claude Code login of its own: the seat
#                  logs in with the pool's placeholder (CLAUDE_CODE_OAUTH_TOKEN=
#                  cv-pool, which the proxy swaps for a pool account), and is
#                  --pooled. Nothing about it works while the server is down.
#                  The mod loads all the same (measured on stock 2.1.296).
#   --glm-provider P
#                  with --pooled/--pool-only: the proxy serves this seat's GLM
#                  and DeepSeek requests from provider P only (vibe, mistral,
#                  opencode-go, zai) or the one credential labelled P, and
#                  refuses rather than moving it to another provider.
#   --oauth-token-file F
#                  the seat logs in with the long-lived token in F (`claude
#                  setup-token`), as CLAUDE_CODE_OAUTH_TOKEN, instead of the
#                  config dir's refreshing login. Read by the seat's shell at
#                  launch, so the token is never on a command line. For slots
#                  that share one config dir: a rejected refresh blanks the
#                  shared login for all of them (measured 2026-10-06, M1 pilot).
#   --runtime R    claude (default) | pi. A pi seat is pi (Earendil Works) with
#                  mods/claudiverse-pi-seat, on a local model: the panic seat
#                  for when no Anthropic account is left. It takes --title,
#                  --model, --prompt/--prompt-file, --fleet, --origin, --host,
#                  --token, --url, --write, --system-prompt-file, --resume, --effort (pi's
#                  thinking level: off|minimal|low|medium|high|xhigh|max, which
#                  pi clamps to what the model has; default off), --mcp (an
#                  mcp.json the pi-seat registers itself, as
#                  CLAUDIVERSE_PI_MCP: pi's own project .pi/mcp.json is not
#                  read under --no-approve), --bin (the pi binary; default
#                  $CLAUDIVERSE_PI_BIN, else ~/.local/bin/pi); the Claude-only
#                  options are refused. macOS only (sandbox-exec). The router
#                  model that switches thinking on and off per run comes from
#                  $CLAUDIVERSE_PI_ROUTER_URL / _MODEL, passed through if set.
#   --write DIR    pi only: a folder the seat may write; repeatable, or a
#                  colon-separated list (default: working_dir). It reads
#                  everything; writes anywhere else fail ("Operation not
#                  permitted"), from its own tools and from bash alike
#                  (cv-pi-sandbox.sh).
#   --system-prompt-file F
#                  pi only: the seat runs with file F as its system prompt, in
#                  place of pi's own coding-assistant prompt (pi --system-prompt
#                  F: pi 1.3.0 reads an existing path's contents, docs/cli.md
#                  `--system-prompt <text|path>`). F must be a non-empty regular
#                  file (pi reads an empty prompt as none and runs its own). Its
#                  absolute path is passed, not its contents (nothing long on the
#                  typed line, see the prompt file below), and is also the seat's
#                  CLAUDIVERSE_PI_SYSTEM_PROMPT_FILE: pi overwrites its argv with
#                  its process title, so the environment is where it can be read
#                  back. pi reads the file when it starts.
#
# Defaults from the environment, for a caller that cannot pass flags (a
# cv-runner slot, whose launcher exports them; the runner's env reaches this
# script): CV_SPAWN_ORIGIN, CV_SPAWN_POOLED=1, CV_SPAWN_CONFIG_DIR,
# CV_SPAWN_OAUTH_TOKEN_FILE, CV_SPAWN_POOL_ONLY=1, CV_SPAWN_RUNTIME,
# CV_SPAWN_PI_MAX (pi seats one machine may run at once; default 1, as the
# model host holds one big model), CV_SPAWN_CARRY_ENV (space-separated names,
# added to --carry-env: a runner slot whose workers run on another endpoint,
# e.g. lorem-fleet's GLM slots on Z.ai, 2026-11-06). Flags win.
#
# The local relay (claudiverse-host-agent lib/relay.mjs): a pooled seat's
# ANTHROPIC_BASE_URL is http://127.0.0.1:<port>/seat/<title> instead of the
# server's /proxy/seat/<title> when this machine's host agent runs its relay;
# the relay forwards to the server's proxy with the seat's own headers, and
# goes straight to Anthropic on the pool's synced tokens while the server is
# away (2026-12-08: a hung server stopped every pooled seat for ~40 min). The
# port: $CV_SPAWN_RELAY_PORT (the host agent passes its own), else "relay_port"
# in the host agent's config ($CLAUDIVERSE_HOST_AGENT_CONFIG, else
# ~/.config/claudiverse/host-agent.json). Used only when its /_relay answers
# within 2 s at launch; otherwise, or with CV_SPAWN_NO_RELAY=1, the server's
# proxy as before. The headers are the same either way.
#
# Notes:
#  - 'auto' mode is the recommended default for unattended spawns: it runs the
#    permission-classifier guardrail (auto-approves safe ops, gates risky ones).
#  - NO SECRET IS TYPED INTO THE PANE. The seat token, the pool headers (which
#    carry it) and every --carry-env value go into a 0600 file in a 0700 folder;
#    the line typed sources it in a subshell, deletes it, and execs claude. The
#    pane's scrollback, every capture-pane and the pane's own shell never see a
#    value. (They used to be typed inline: a runner's stall evidence, a pane
#    capture, held a seat token in clear text, 2026-10-14.)
#  - Initial --prompt is passed as a positional arg to the interactive REPL. If a
#    given build doesn't honor that, inject it via cv_send after the instance
#    reports idle instead.
#
set -euo pipefail

DEFAULT_BIN="$HOME/.local/bin/claude"

CLAUDE_BIN="${CLAUDIVERSE_BIN:-$DEFAULT_BIN}"
URL="${CLAUDIVERSE_URL:-http://localhost:4010}"
TOKEN="${CLAUDIVERSE_TOKEN:-}"
MODE="auto"
# Empty = inherit whatever the binary defaults to. Deliberately NOT given a default
# model string: pinning one in the spawn primitive would silently override every
# caller, including the ones that never asked for a model.
MODEL=""
# Effort level: low|medium|high|xhigh|max. Empty = the binary's default, same
# reasoning as MODEL — do not pin a default here and silently override callers.
EFFORT=""
FLEET=""
ORIGIN="${CV_SPAWN_ORIGIN:-spawn}"
TITLE=""
PROMPT=""
PROMPT_FROM=""
RESUME=""
PROFILE=""
REVISION=""
HOSTNAME_ARG=""
DEBUG=""
# Set by their flags here; the CV_SPAWN_* defaults are applied once the runtime
# is known, to a Claude seat only (they describe a machine's Claude login).
POOLED=""
POOL_ONLY=""
GLM_PROVIDER=""
CONFIG_DIR=""
OAUTH_FILE=""
MCPS=()
# A restart (the host agent's restart_seat) passes on what the old claude was
# started with: options this script does not model, verbatim (--claude-arg,
# one argument each), and environment variables by NAME (--carry-env), their
# values taken from this script's own environment, never a command line.
CLAUDE_ARGS=()
CARRY_ENV=()
RUNTIME="${CV_SPAWN_RUNTIME:-claude}"
BIN_ARG=""
WRITES=()
SYSTEM_PROMPT_FILE=""

if [ $# -lt 1 ]; then
  echo "usage: cv-spawn.sh <working_dir> [--title T] [--mcp CFG] [--mode MODE] [--prompt ... | --prompt-file F] [--token TOK] [--url URL] [--bin PATH]" >&2
  exit 2
fi
WORKDIR="$1"; shift

while [ $# -gt 0 ]; do
  case "$1" in
    --title)  TITLE="$2"; shift 2;;
    --mcp)    MCPS+=("$2"); shift 2;;
    --mode)   MODE="$2"; shift 2;;
    --model)  MODEL="$2"; shift 2;;
    --effort) EFFORT="$2"; shift 2;;
    --fleet)  FLEET="$2"; shift 2;;
    --origin) ORIGIN="$2"; shift 2;;
    --prompt) PROMPT="$2"; shift 2;;
    --prompt-file) PROMPT_FROM="$2"; shift 2;;
    --resume) RESUME="$2"; shift 2;;
    --profile) PROFILE="$2"; shift 2;;
    --revision) REVISION="$2"; shift 2;;
    --host)   HOSTNAME_ARG="$2"; shift 2;;
    --debug)  DEBUG=1; shift;;
    --pooled) POOLED=1; shift;;
    --pool-only) POOL_ONLY=1; shift;;
    --glm-provider) GLM_PROVIDER="$2"; shift 2;;
    --config-dir) CONFIG_DIR="$2"; shift 2;;
    --oauth-token-file) OAUTH_FILE="$2"; shift 2;;
    --token)  TOKEN="$2"; shift 2;;
    --url)    URL="$2"; shift 2;;
    --bin)    BIN_ARG="$2"; shift 2;;
    --runtime) RUNTIME="$2"; shift 2;;
    --write)  IFS=: read -r -a _w <<< "$2"; WRITES+=("${_w[@]}"); shift 2;;
    --system-prompt-file) SYSTEM_PROMPT_FILE="$2"; shift 2;;
    --claude-arg) CLAUDE_ARGS+=("$2"); shift 2;;
    --carry-env)
      printf '%s' "$2" | grep -Eq '^[A-Z_][A-Z0-9_]*$' || { echo "cv-spawn: --carry-env needs a variable name, got: $2" >&2; exit 2; }
      CARRY_ENV+=("$2"); shift 2;;
    *) echo "cv-spawn: unknown arg: $1" >&2; exit 2;;
  esac
done

# Resolve & validate working dir.
WORKDIR_ABS="$(cd "$WORKDIR" 2>/dev/null && pwd)" || { echo "cv-spawn: no such dir: $WORKDIR" >&2; exit 1; }
TITLE="${TITLE:-$(basename "$WORKDIR_ABS")}"

# Validate the runtime and its binary.
case "$RUNTIME" in
  claude)
    [ -z "$BIN_ARG" ] || CLAUDE_BIN="$BIN_ARG"
    [ -x "$CLAUDE_BIN" ] || { echo "cv-spawn: claude binary not executable: $CLAUDE_BIN" >&2; exit 1; }
    [ "${#WRITES[@]}" -eq 0 ] || { echo "cv-spawn: --write is for --runtime pi (a Claude seat's limits are its permission mode)" >&2; exit 2; }
    [ -z "$SYSTEM_PROMPT_FILE" ] || { echo "cv-spawn: --system-prompt-file is for --runtime pi (a Claude seat takes it as --claude-arg --system-prompt-file --claude-arg F)" >&2; exit 2; }
    POOLED="${POOLED:-${CV_SPAWN_POOLED:-}}"
    POOL_ONLY="${POOL_ONLY:-${CV_SPAWN_POOL_ONLY:-}}"
    CONFIG_DIR="${CONFIG_DIR:-${CV_SPAWN_CONFIG_DIR:-}}"
    OAUTH_FILE="${OAUTH_FILE:-${CV_SPAWN_OAUTH_TOKEN_FILE:-}}"
    for n in ${CV_SPAWN_CARRY_ENV:-}; do
      printf '%s' "$n" | grep -Eq '^[A-Z_][A-Z0-9_]*$' || { echo "cv-spawn: CV_SPAWN_CARRY_ENV holds a bad variable name: $n" >&2; exit 2; }
      CARRY_ENV+=("$n")
    done
    ;;
  pi)
    PI_BIN="${BIN_ARG:-${CLAUDIVERSE_PI_BIN:-$HOME/.local/bin/pi}}"
    [ -x "$PI_BIN" ] || { echo "cv-spawn: pi binary not executable: $PI_BIN" >&2; exit 1; }
    command -v sandbox-exec >/dev/null || { echo "cv-spawn: --runtime pi needs macOS sandbox-exec to limit its writes; not starting it unconfined" >&2; exit 1; }
    # Each Claude-only option, refused by name rather than ignored: a caller
    # that asked for one would otherwise get a seat without it and not know.
    pi_refuse=()
    [ -z "$POOLED$POOL_ONLY" ] || pi_refuse+=(--pooled/--pool-only)
    [ -z "$CONFIG_DIR" ] || pi_refuse+=(--config-dir)
    [ -z "$OAUTH_FILE" ] || pi_refuse+=(--oauth-token-file)
    [ -z "$PROFILE$REVISION" ] || pi_refuse+=(--profile/--revision)
    [ "${#CLAUDE_ARGS[@]}" -eq 0 ] || pi_refuse+=(--claude-arg)
    [ "${#CARRY_ENV[@]}" -eq 0 ] || pi_refuse+=(--carry-env)
    [ "$MODE" = auto ] || pi_refuse+=(--mode)
    [ "${#pi_refuse[@]}" -eq 0 ] || { echo "cv-spawn: --runtime pi does not take: ${pi_refuse[*]}" >&2; exit 2; }
    [ "${#WRITES[@]}" -gt 0 ] || WRITES=("$WORKDIR_ABS")
    # The system prompt file, by absolute path (pi reads it when it starts).
    if [ -n "$SYSTEM_PROMPT_FILE" ]; then
      [ -f "$SYSTEM_PROMPT_FILE" ] && [ -r "$SYSTEM_PROMPT_FILE" ] && [ -s "$SYSTEM_PROMPT_FILE" ] \
        || { echo "cv-spawn: --system-prompt-file is not a readable, non-empty file: $SYSTEM_PROMPT_FILE" >&2; exit 2; }
      SYSTEM_PROMPT_FILE="$(cd "$(dirname "$SYSTEM_PROMPT_FILE")" && pwd)/$(basename "$SYSTEM_PROMPT_FILE")"
    fi
    # One machine runs at most CV_SPAWN_PI_MAX pi seats (default 1): the model
    # host holds one big model (measured on the M1, 64 GB: the 27B q8 takes
    # 35.6 GB). Refused, never made room for: a runner's task must not close a
    # seat someone is using. Counted by process name: pi renames its process
    # "pi", hiding its arguments (so `pgrep -f` on the extension path matched
    # nothing beside a running seat, measured 2026-10-18), and every pi process,
    # a seat or not, uses the model host.
    pi_max="${CV_SPAWN_PI_MAX:-1}"
    [[ "$pi_max" =~ ^[0-9]+$ ]] || { echo "cv-spawn: CV_SPAWN_PI_MAX must be a number, got: $pi_max" >&2; exit 2; }
    pi_running=$({ pgrep -x pi || true; } | wc -l | tr -d ' ')
    [ "$pi_running" -lt "$pi_max" ] || { echo "cv-spawn: $pi_running pi seat(s) already run on this machine (CV_SPAWN_PI_MAX=$pi_max); not starting $TITLE" >&2; exit 1; }
    ;;
  *) echo "cv-spawn: --runtime must be claude or pi, got: $RUNTIME" >&2; exit 2;;
esac

# Token: env/flag, else extract CLAUDIVERSE_TOKEN from the first --mcp config.
if [ -z "$TOKEN" ] && [ "${#MCPS[@]}" -gt 0 ] && command -v jq >/dev/null 2>&1; then
  TOKEN="$(jq -r '.. | .CLAUDIVERSE_TOKEN? // empty' "${MCPS[0]}" 2>/dev/null | head -1)"
fi
[ -n "$TOKEN" ] || { echo "cv-spawn: no token — set \$CLAUDIVERSE_TOKEN, pass --token, or pass --mcp with a token" >&2; exit 1; }

# Refuse to clobber an existing session of the same title. EXACT match ("="):
# a bare target falls back to a prefix match, so seat "ipsum-fleet" would be refused
# whenever "ipsum-admin" runs.
if tmux has-session -t "=$TITLE" 2>/dev/null; then
  echo "cv-spawn: tmux session '$TITLE' already exists (kill it first: tmux kill-session -t $TITLE)" >&2
  exit 1
fi

# --- Anthropic account pool (AnthropicAuths) ---------------------------------
#
# NOTHING TO DO HERE. cv-spawn used to lease an account and pass
# CLAUDE_CODE_OAUTH_TOKEN on the launch line. That moved INTO the binary:
# SidecarClient leases at module init whenever CLAUDIVERSE_TOKEN is set, which
# covers every session — runner-spawned workers, hand-launched seats, and
# long-lived ones like the watcher — instead of only the ones that came through
# this script.
#
# Removed rather than kept as a belt-and-braces second path: two mechanisms
# doing the same job drift, and the launch-line version only ever covered a
# subset. The binary still honours a pre-set CLAUDE_CODE_OAUTH_TOKEN, so an
# external pre-lease remains possible if something ever needs one.

[ -z "$CONFIG_DIR" ] || [ -d "$CONFIG_DIR" ] || { echo "cv-spawn: --config-dir is not a folder: $CONFIG_DIR" >&2; exit 2; }

# No seat starts at a dialog nobody answers. MEASURED 2026-10-13: two runner
# workers sat 35 min at "trust this folder?" (2.1.296 ignores
# CLAUDIVERSE_SKIP_TRUST). cv-trust.mjs trusts the folder as Claude Code's own
# dialog would and marks first-run setup done, in the config this seat reads.
# (A pi seat starts with --no-approve instead: pi asks about a folder only when
# it carries project-local pi resources (.pi/settings.json, extensions), and
# an unattended seat ignores those rather than run a folder's own extension.)
CV_SPAWN_HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ "$RUNTIME" = claude ]; then
  command -v node >/dev/null || { echo "cv-spawn: node is needed to trust $WORKDIR_ABS before the launch" >&2; exit 1; }
  CLAUDE_CONFIG_DIR="${CONFIG_DIR:-${CLAUDE_CONFIG_DIR:-}}" node "$CV_SPAWN_HERE/cv-trust.mjs" "$WORKDIR_ABS" \
    || { echo "cv-spawn: not starting ${TITLE:-the seat}: it would wait at Claude Code's trust or first-run dialog" >&2; exit 1; }
fi
[ -z "$OAUTH_FILE" ] || [ -s "$OAUTH_FILE" ] || { echo "cv-spawn: --oauth-token-file is missing or empty: $OAUTH_FILE" >&2; exit 2; }
[ -z "$POOLED" ] || [ "$POOLED" = 1 ] || { echo "cv-spawn: CV_SPAWN_POOLED must be 1 or unset" >&2; exit 2; }
[ -z "$POOL_ONLY" ] || [ "$POOL_ONLY" = 1 ] || { echo "cv-spawn: CV_SPAWN_POOL_ONLY must be 1 or unset" >&2; exit 2; }
if [ -n "$POOL_ONLY" ]; then
  [ -z "$OAUTH_FILE" ] || { echo "cv-spawn: --pool-only and --oauth-token-file are two different logins; give one" >&2; exit 2; }
  POOLED=1
fi

# They reach the shell line: integers only.
for v in "$PROFILE" "$REVISION"; do
  [[ -z "$v" || "$v" =~ ^[0-9]{1,12}$ ]] || { echo "cv-spawn: --profile/--revision must be integers, got: $v" >&2; exit 2; }
done

# --glm-provider: the proxy serves this seat's GLM/DeepSeek requests from that
# provider (vibe, mistral, opencode-go, zai) or that one credential (its
# label) only, never another (x-claudiverse-glm-provider; glm-models.md).
if [ -n "$GLM_PROVIDER" ]; then
  [ -n "$POOLED" ] || { echo "cv-spawn: --glm-provider needs --pooled or --pool-only (the header rides the pool's)" >&2; exit 2; }
  printf '%s' "$GLM_PROVIDER" | grep -Eq '^[A-Za-z0-9._ -]{1,60}$' || { echo "cv-spawn: --glm-provider is a provider or credential label, got: $GLM_PROVIDER" >&2; exit 2; }
fi

# The local relay's port (see the header), or nothing.
relay_port() {
  if [ -n "${CV_SPAWN_RELAY_PORT:-}" ]; then printf '%s' "$CV_SPAWN_RELAY_PORT"; return 0; fi
  local cfg="${CLAUDIVERSE_HOST_AGENT_CONFIG:-$HOME/.config/claudiverse/host-agent.json}"
  [ -r "$cfg" ] || return 0
  # Only relay_port is printed: the file also holds the host's tokens.
  node -e 'try { const p = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).relay_port; if (Number.isInteger(p) && p > 0) process.stdout.write(String(p)); } catch {}' "$cfg" 2>/dev/null || true
}

# One variable, newline-separated "Name: value" lines (measured on 2.1.289:
# all three arrive).
POOL_ENV=""
if [ -n "$POOLED" ]; then
  HDRS="X-Claudiverse-Token: $TOKEN"$'\n'"X-Claudiverse-Pool: 1"$'\n'"X-Claudiverse-Observe: off"
  [ -z "$GLM_PROVIDER" ] || HDRS+=$'\n'"X-Claudiverse-Glm-Provider: $GLM_PROVIDER"
  # The seat's fleet with its very first model request (the proxy's
  # ZaiKeys.note_fleet/3): a runner stamps the fleet on the seat's row only after
  # those, so for ~5 s a fleet-restricted credential (Numes, Freebuff) was
  # withheld from a new worker (#3887, 2026-12-08).
  [ -z "$FLEET" ] || HDRS+=$'\n'"X-Claudiverse-Fleet: $FLEET"
  BASE="${URL%/}/proxy/seat/$TITLE"
  RELAY_PORT="$(relay_port)"
  # The relay takes a title of [A-Za-z0-9._-]{1,64} only (its path is not
  # escaped); any other title goes to the server as before.
  if [ -z "${CV_SPAWN_NO_RELAY:-}" ] && [[ "$RELAY_PORT" =~ ^[0-9]{1,5}$ ]] && [[ "$TITLE" =~ ^[A-Za-z0-9._-]{1,64}$ ]] && [[ ! "$TITLE" =~ ^\.+$ ]] \
     && relay_says="$(curl -s --max-time 2 "http://127.0.0.1:$RELAY_PORT/_relay" 2>/dev/null)" && [[ "$relay_says" =~ ^(pool|direct)$ ]]; then
    BASE="http://127.0.0.1:$RELAY_PORT/seat/$TITLE"
  fi
  POOL_ENV="ANTHROPIC_BASE_URL=$(printf %q "$BASE") "
fi

# The secrets, for the env file (never the typed line): the seat token, the
# pool headers that carry it, and each carried variable (whatever it holds).
SECRETS="export CLAUDIVERSE_TOKEN=$(printf %q "$TOKEN")"$'\n'
[ -z "$POOLED" ] || SECRETS+="export ANTHROPIC_CUSTOM_HEADERS=$(printf %q "$HDRS")"$'\n'
for n in ${CARRY_ENV[@]+"${CARRY_ENV[@]}"}; do SECRETS+="export $n=$(printf %q "${!n-}")"$'\n'; done

# A session uuid only: it reaches the shell line, so nothing else is let through.
if [ -n "$RESUME" ]; then
  printf '%s' "$RESUME" | grep -Eq '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' \
    || { echo "cv-spawn: --resume needs a session uuid, got: $RESUME" >&2; exit 2; }
fi

# Build the command (quoted so paths/prompts with spaces survive). It runs in a
# subshell that has sourced the env file (see LAUNCH below).
if [ "$RUNTIME" = pi ]; then
  # The writes it may make, as a Seatbelt profile in a folder only this user
  # can open; the pane removes it once pi exits.
  SBX_DIR="${TMPDIR:-/tmp}/cv-sbx"
  mkdir -p -m 700 "$SBX_DIR" && chmod 700 "$SBX_DIR" || { echo "cv-spawn: cannot create $SBX_DIR" >&2; exit 1; }
  SBX_FILE="$(umask 077 && mktemp "$SBX_DIR/cv-sbx-XXXXXX")" || { echo "cv-spawn: cannot create a sandbox profile" >&2; exit 1; }
  "$CV_SPAWN_HERE/cv-pi-sandbox.sh" "${WRITES[@]}" > "$SBX_FILE" || { rm -f "$SBX_FILE"; exit 1; }
  # The seat's own MCP servers: absolute paths, colon-joined, each readable.
  PI_MCP=""
  for cfg in ${MCPS[@]+"${MCPS[@]}"}; do
    [ -r "$cfg" ] || { rm -f "$SBX_FILE"; echo "cv-spawn: --mcp file not readable: $cfg" >&2; exit 2; }
    abs="$(cd "$(dirname "$cfg")" && pwd)/$(basename "$cfg")"
    PI_MCP="${PI_MCP:+$PI_MCP:}$abs"
  done
  # The title is CLAUDIVERSE_PI_TITLE and the origin CLAUDIVERSE_PI_ORIGIN: a
  # pi started from a Claude seat's shell inherits that seat's
  # CLAUDIVERSE_TITLE/_ORIGIN, and once registered under the parent's title
  # and knocked it off the server (2026-10-18). PI_BG_FEATURES (the
  # pi-background-tasks package, installed in ~/.pi/agent since 2026-10-28):
  # background shell jobs only. Not its delegate: its child loads no
  # extensions, so on a glm/ seat every bg_delegate failed with 'Unknown
  # provider "glm"' (wc3-hostbot-glm-4, 2026-10-29); agents are pi-subagents'
  # subagent tool, whose child gets glm-models.ts. Not its Anthropic
  # attribution or its fusion tools either, which need an Anthropic or ChatGPT
  # subscription login a pi seat does not have. Thinking is --effort, else
  # "off" as the base level; the extension's router turns it off per run for
  # real (reasoning_effort "none"), as pi's own "off" does nothing on Qwen 3.x.
  CMD="CLAUDIVERSE_PI_TITLE=$(printf %q "$TITLE") \
CLAUDIVERSE_PI_ORIGIN=$(printf %q "$ORIGIN") \
CLAUDIVERSE_TMUX=$(printf %q "$TITLE") \
${FLEET:+CLAUDIVERSE_FLEET=$(printf %q "$FLEET") }\
${HOSTNAME_ARG:+CLAUDIVERSE_HOST=$(printf %q "$HOSTNAME_ARG") }\
${CLAUDIVERSE_PI_ROUTER_URL:+CLAUDIVERSE_PI_ROUTER_URL=$(printf %q "$CLAUDIVERSE_PI_ROUTER_URL") }\
${CLAUDIVERSE_PI_ROUTER_MODEL:+CLAUDIVERSE_PI_ROUTER_MODEL=$(printf %q "$CLAUDIVERSE_PI_ROUTER_MODEL") }\
${PI_MCP:+CLAUDIVERSE_PI_MCP=$(printf %q "$PI_MCP") }\
${SYSTEM_PROMPT_FILE:+CLAUDIVERSE_PI_SYSTEM_PROMPT_FILE=$(printf %q "$SYSTEM_PROMPT_FILE") }\
PI_BG_FEATURES=$(printf %q "${PI_BG_FEATURES:-process}") \
CLAUDIVERSE_URL=$(printf %q "$URL") \
exec sandbox-exec -f $(printf %q "$SBX_FILE") $(printf %q "$PI_BIN") --no-approve --thinking $(printf %q "${EFFORT:-off}") \
-e $(printf %q "$CV_SPAWN_HERE/../mods/claudiverse-pi-seat/index.ts") --name $(printf %q "$TITLE")"
  [ -n "$MODEL" ] && CMD="$CMD --model $(printf %q "$MODEL")"
  [ -n "$RESUME" ] && CMD="$CMD --session $(printf %q "$RESUME")"
  [ -n "$SYSTEM_PROMPT_FILE" ] && CMD="$CMD --system-prompt $(printf %q "$SYSTEM_PROMPT_FILE")"
else
  CMD="CLAUDIVERSE_TITLE=$(printf %q "$TITLE") \
  CLAUDIVERSE_ORIGIN=$(printf %q "$ORIGIN") \
  ${FLEET:+CLAUDIVERSE_FLEET=$(printf %q "$FLEET") }\
  ${PROFILE:+CLAUDIVERSE_PROFILE=$PROFILE CLAUDIVERSE_TMUX=$(printf %q "$TITLE") }\
  ${REVISION:+CLAUDIVERSE_PROFILE_REVISION=$REVISION }\
  ${HOSTNAME_ARG:+CLAUDIVERSE_HOST=$(printf %q "$HOSTNAME_ARG") }\
  ${DEBUG:+CLAUDIVERSE_DEBUG=1 }\
  ${POOL_ENV}\
  ${CONFIG_DIR:+CLAUDE_CONFIG_DIR=$(printf %q "$CONFIG_DIR") DISABLE_AUTOUPDATER=1 }\
  ${OAUTH_FILE:+CLAUDE_CODE_OAUTH_TOKEN=\"\$(cat $(printf %q "$OAUTH_FILE"))\" }\
  ${POOL_ONLY:+CLAUDE_CODE_OAUTH_TOKEN=cv-pool }\
  CLAUDIVERSE_SKIP_TRUST=1 \
  CLAUDIVERSE_URL=$(printf %q "$URL") \
  exec $(printf %q "$CLAUDE_BIN")"
  for cfg in ${MCPS[@]+"${MCPS[@]}"}; do
    CMD="$CMD --mcp-config $(printf %q "$cfg")"
  done
  CMD="$CMD --permission-mode $(printf %q "$MODE")"
  # Claude Code's own name for the session (its /resume picker, terminal title,
  # Remote Control) is the seat's title too; without --name it derives one from
  # the folder ("standalone-carol-49" for the seat standalone-carol). A binary
  # without the flag is launched as before.
  "$CLAUDE_BIN" --help 2>/dev/null | grep -q -- '--name <name>' && CMD="$CMD --name $(printf %q "$TITLE")"
  # A GLM model always runs with its 1M-context id (operator 2026-11-26: "fix it so
  # its always [1m]"). Claude Code reads a bare glm-* id as a 200K-class model; the
  # proxy strips the suffix before any upstream. stadia-an1 on bare glm-5.3 auto-
  # compacted at 176k-284k despite a 450k autoCompactWindow (whether the bare id was
  # the cause is still being observed). DeepSeek is left alone: it takes no suffix.
  case "$MODEL" in
    *"[1m]") ;;
    glm-*) MODEL="$MODEL[1m]" ;;
  esac
  # --model is APPENDED ONLY IF ASKED FOR. An empty MODEL must not emit `--model ""`,
  # which the binary would read as an explicit empty model rather than as "unset".
  [ -n "$MODEL" ] && CMD="$CMD --model $(printf %q "$MODEL")"
  [ -n "$EFFORT" ] && CMD="$CMD --effort $(printf %q "$EFFORT")"
  for a in ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"}; do CMD="$CMD $(printf %q "$a")"; done
  [ -n "$RESUME" ] && CMD="$CMD --resume $(printf %q "$RESUME")"
fi

# THE PROMPT GOES VIA A FILE, NEVER INLINE ON THE COMMAND LINE.
#
# MEASURED: a launch line carrying the prompt inline arrived at the pane cut to
# exactly 1013 chars — twice, at the identical character, leaving zsh parked on
# an unterminated quote with no process, no error, and this script reporting
# success. 1013 is MAX_CANON (1024), the tty's CANONICAL-mode line limit.
#
# It only bites when the tty is in canonical mode — i.e. when no shell line
# editor owns it. An idle zsh at a prompt holds the tty in RAW mode, where the
# limit does not apply, which is why ~10 controls sending 4,000-14,670 chars to
# a settled pane ALL passed and could not reproduce this. The two real failures
# both sent into a canonical-mode tty: once while zsh was still starting, once
# while a child process (`clear`) held the terminal.
#
# Rather than keep racing the tty mode, make the payload irrelevant: the prompt
# is written to a file and expanded by the shell INSIDE the pane, so the line
# actually typed stays a few hundred bytes and fits under 1024 either way.
# `rm -f` runs after the process exits, so the pane cleans up after itself.
#
# 🔴 AND THE PROMPT IS NOT AN ARGUMENT EITHER: the seat gets a short prompt that
# @-attaches the file. Expanding the file into argv put a whole task brief
# (~68 KB) on every worker's command line, where `pkill -f` matches it: one
# worker's `pkill -f "landing_gate.sh usa --strict"`, meant for its own gate,
# SIGTERMed three other workers whose briefs contained that text (MEASURED
# 2026-10-06 17:56:59, M1 w2/w3/w4; BSD pkill spares its own ancestors, so the
# killer survived). Claude Code attaches an @file in the first prompt, but a
# large one is often READ instead (a Read tool call), and a read outside the
# seat's folders asks permission: the seat would sit at the prompt. So the
# file lives in its own folder, granted with --add-dir. Measured on 2.1.291.
PROMPT_FILE=""
# --prompt-file: the prompt as a file, for a caller whose prompt may be too big
# for one argument (Linux caps one argv string at 128 KiB; cv-runner's briefs
# reached it, "spawn E2BIG", 2026-10-08). It is copied, so the caller may
# delete its own file once this returns.
if [ -n "$PROMPT_FROM" ]; then
  [ -f "$PROMPT_FROM" ] && [ -s "$PROMPT_FROM" ] || { echo "cv-spawn: --prompt-file $PROMPT_FROM is missing or empty" >&2; exit 2; }
  [ -z "$PROMPT" ] || { echo "cv-spawn: give --prompt or --prompt-file, not both" >&2; exit 2; }
fi
if [ -n "$PROMPT" ] || [ -n "$PROMPT_FROM" ]; then
  PROMPT_DIR="${TMPDIR:-/tmp}/cv-prompts"
  mkdir -p "$PROMPT_DIR" || { echo "cv-spawn: cannot create $PROMPT_DIR" >&2; exit 1; }
  PROMPT_FILE="$(mktemp "$PROMPT_DIR/cv-prompt-XXXXXX")" || { echo "cv-spawn: cannot create prompt file" >&2; exit 1; }
  if [ -n "$PROMPT_FROM" ]; then
    cp "$PROMPT_FROM" "$PROMPT_FILE" || { echo "cv-spawn: cannot copy $PROMPT_FROM" >&2; exit 1; }
  else
    printf '%s' "$PROMPT" > "$PROMPT_FILE"
  fi
  # --add-dir takes several folders and would swallow the prompt after it as
  # one more (measured: the seat started with no prompt), so it goes in front
  # of an option that ends its list.
  if [ "$RUNTIME" = pi ]; then
    # pi takes @files before its message and attaches them; it reads anywhere.
    CMD="$CMD $(printf %q "@$PROMPT_FILE") $(printf %q "Your instructions are in the attached file - read all of it and follow it.")"
  else
    # Since 2.1.326 --add-dir asks to trust a folder never trusted ("Adding a
    # new directory… Yes, add it"), and the seat waits there. MEASURED
    # 2026-11-20 on 2.1.329 (wc3-frames): every prompt spawn stopped at it;
    # trusted as cv-trust trusts the working folder, it starts unasked.
    CLAUDE_CONFIG_DIR="${CONFIG_DIR:-${CLAUDE_CONFIG_DIR:-}}" node "$CV_SPAWN_HERE/cv-trust.mjs" "$PROMPT_DIR" \
      || { echo "cv-spawn: not starting ${TITLE:-the seat}: it would wait at Claude Code's trust dialog for $PROMPT_DIR" >&2; exit 1; }
    CMD="${CMD/ --permission-mode / --add-dir $(printf %q "$PROMPT_DIR") --permission-mode }"
    CMD="$CMD $(printf %q "Your instructions are in @$PROMPT_FILE - read all of it and follow it.")"
  fi
fi

# Spawn detached, sized for a sane Ink REPL.
tmux new-session -d -s "$TITLE" -x 220 -y 50

# WAIT FOR THE SHELL TO BE READY BEFORE SENDING ANYTHING.
#
# new-session returns as soon as the PTY exists, not when a shell is reading
# input. Second line of defence behind the prompt-file above: the payload is
# now short enough to survive canonical mode anyway, but an idle prompt is
# still the only state in which send-keys is unconditionally safe.
#
# Deliberately NO `clear` after this gate. A `clear` is a CHILD PROCESS, and
# while it runs the tty drops back to canonical mode — which is precisely the
# window the second observed truncation landed in. Do not add cosmetics here.
#
# The sentinel token is split ("CV" "READY") so the ECHO of this command cannot
# match the test. A readiness check that its own command text satisfies reports
# ready instantly and forever, which is the failure it exists to prevent.
#
# Matched with bash's own [[ == ]] rather than grep on purpose: `grep` is
# shadowed by a wrapper on at least one machine in this fleet and rejects the
# flags you would reach for, which turns this gate into an unconditional
# failure. No external command, nothing to shadow.
#
# ONE probe in flight at a time. A probe sent every 0.2 s piled up as typed-
# ahead input behind a slow prompt (oh-my-zsh runs git status on each redraw
# in a big repo), the launch line queued behind ~40 of them, and by the time
# the shell reached it the env file below was already deleted: nothing
# started. MEASURED 2026-11-09 norgips-s2-t38390 and 2026-11-10
# norgips-s1-t40870. Now a probe gets 3 s to answer before the next is sent,
# and the launch waits until the pane has stopped changing, so nothing typed
# earlier is still queued ahead of it.
ready=0
for _ in $(seq 1 8); do
  tmux send-keys -t "$TITLE" 'printf "CV""READY\n"' Enter
  for _ in $(seq 1 15); do
    sleep 0.2
    pane="$(tmux capture-pane -p -t "$TITLE" 2>/dev/null)"
    if [[ "$pane" == *CVREADY* ]]; then ready=1; break 2; fi
  done
done
[ "$ready" = 1 ] || { echo "cv-spawn: shell in '$TITLE' never became ready (24s)" >&2; tmux kill-session -t "$TITLE" 2>/dev/null; exit 1; }
# Quiet: the same screen twice, 0.5 s apart (at most 10 s): every probe
# still queued has run and the prompt is idle.
prev=""
for _ in $(seq 1 20); do
  sleep 0.5
  pane="$(tmux capture-pane -p -t "$TITLE" 2>/dev/null)"
  [ "$pane" = "$prev" ] && break
  prev="$pane"
done

# The secrets, in a file only this user can read, in a folder only this user
# can open. The typed line names the file, sources it in a subshell, deletes
# it, and execs claude there; the pane's shell never holds a value. The prompt
# file goes once claude exits.
ENV_DIR="${TMPDIR:-/tmp}/cv-env"
mkdir -p -m 700 "$ENV_DIR" && chmod 700 "$ENV_DIR" || { echo "cv-spawn: cannot create $ENV_DIR" >&2; tmux kill-session -t "$TITLE" 2>/dev/null; exit 1; }
ENV_FILE="$(umask 077 && mktemp "$ENV_DIR/cv-env-XXXXXX")" || { echo "cv-spawn: cannot create an env file in $ENV_DIR" >&2; tmux kill-session -t "$TITLE" 2>/dev/null; exit 1; }
printf '%s' "$SECRETS" > "$ENV_FILE"
# A pi seat's own log lines (its extension writes to stderr, which would land
# in the TUI) go to its log file.
[ "$RUNTIME" != pi ] || CMD="$CMD 2>>\"\$HOME/Library/Logs/claudiverse-pi-seat.log\""
LAUNCH="cd $(printf %q "$WORKDIR_ABS") && ( . $(printf %q "$ENV_FILE") && rm -f $(printf %q "$ENV_FILE") && $CMD )"
[ -z "$PROMPT_FILE" ] || LAUNCH="$LAUNCH; rm -f $(printf %q "$PROMPT_FILE")"
[ -z "${SBX_FILE:-}" ] || LAUNCH="$LAUNCH; rm -f $(printf %q "$SBX_FILE")"

tmux send-keys -t "$TITLE" "$LAUNCH" Enter

# VERIFY THE LAUNCH ACTUALLY HAPPENED. Until now this script printed "spawned"
# unconditionally, so a truncated command line — which leaves the shell parked
# and no process running — was reported upstream as a SUCCESSFUL SPAWN. The
# caller then waited on a worker that had never started. Exit non-zero instead,
# so a runner's spawn-failure path releases the task rather than hanging on it.
launched=0
for _ in $(seq 1 60); do
  sleep 0.5
  case "$(tmux display-message -p -t "$TITLE" '#{pane_current_command}' 2>/dev/null)" in
    ""|sh|bash|zsh|fish) ;;
    *) launched=1; break;;
  esac
done
# Sourced and deleted by the pane once claude started; gone either way.
rm -f "$ENV_FILE"
if [ "$launched" != 1 ]; then
  echo "cv-spawn: '$TITLE' still at a shell prompt 30s after launch — the command did not start." >&2
  echo "cv-spawn: pane left ALIVE for inspection: tmux attach -t $TITLE" >&2
  exit 1
fi

echo "cv-spawn: spawned '$TITLE'"
echo "  dir:    $WORKDIR_ABS"
if [ "$RUNTIME" = pi ]; then
  echo "  runtime: pi; writes only: ${WRITES[*]}"
else
  echo "  mode:   $MODE"
fi
echo "  verify: cv_status $TITLE   |   attach: tmux attach -t $TITLE   |   kill: tmux kill-session -t $TITLE"
