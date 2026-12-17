# claude-relay.sh — source from ~/.zshrc or ~/.bashrc to run a plain `claude`
# through this machine's claudiverse relay (the host agent's "relay_port").
#
#   source /path/to/claudiverse/agent/host/claude-relay.sh
#
# Only `claude` typed in a shell is affected, and only when nothing set
# ANTHROPIC_BASE_URL already: seats started by cv-spawn or a profile use an
# absolute binary path with their own routing and never pass through here.
# Deliberately NOT settings.json "env": that overrides every session's own
# environment (measured on 2.1.291), seats included.
# The relay falls back to Anthropic directly with your own login whenever the
# server can't serve a request, so `claude` keeps working with no server.
CLAUDIVERSE_RELAY_PORT="${CLAUDIVERSE_RELAY_PORT:-4097}"
# The native install by default. NOT `command claude`: PATH can hold an older
# claude first (measured on the M5: a bun global 2.1.90 ahead of ~/.local/bin).
CLAUDIVERSE_CLAUDE_BIN="${CLAUDIVERSE_CLAUDE_BIN:-$HOME/.local/bin/claude}"
#
# With the server reachable, the session runs on the POOL ALONE: it starts with
# the pool's placeholder login (CLAUDE_CODE_OAUTH_TOKEN=cv-pool), so it never
# asks for /login, whatever state ~/.claude's own login is in. It then has no
# claude.ai connectors (they need a real login). CLAUDIVERSE_OWN_LOGIN=1 claude
# keeps your own login (and the connectors), still through the pool. With the
# server away it uses your own login; if the server goes away mid-session the
# relay sends that session's requests with its fallback token instead.
claude() {
  # curl, not /dev/tcp: zsh has no /dev/tcp. /_relay is answered by the relay itself.
  local relay="http://127.0.0.1:$CLAUDIVERSE_RELAY_PORT" state
  if [ -n "${ANTHROPIC_BASE_URL:-}" ] || ! state=$(curl -s --max-time 2 "$relay/_relay?check=1"); then
    "$CLAUDIVERSE_CLAUDE_BIN" "$@"
  elif [ "$state" = pool ] && [ -z "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && [ -z "${CLAUDIVERSE_OWN_LOGIN:-}" ]; then
    ANTHROPIC_BASE_URL="$relay" CLAUDE_CODE_OAUTH_TOKEN=cv-pool "$CLAUDIVERSE_CLAUDE_BIN" "$@"
  else
    ANTHROPIC_BASE_URL="$relay" "$CLAUDIVERSE_CLAUDE_BIN" "$@"
  fi
}
