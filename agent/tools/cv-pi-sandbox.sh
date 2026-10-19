#!/usr/bin/env bash
#
# cv-pi-sandbox.sh — print a macOS Seatbelt profile for a pi seat: it reads
# everything and writes only to the given folders, plus what pi itself needs
# (its config and session store, its log, the npm cache, temp, /dev). The
# kernel enforces it on pi and on every process pi starts, bash and the MCP
# child included. pi has no sandbox of its own (its docs/security.md).
#
# Measured 2026-10-18 on Darwin 25.5, live on a seat: a write-tool call inside
# a write root succeeded; one outside failed with EPERM, a bash `echo > f`
# outside with "Operation not permitted"; reads and the claudiverse tools
# worked. sandbox-exec is deprecated by Apple but still works.
#
# Usage: cv-pi-sandbox.sh <write-root>... > profile.sb
#
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: cv-pi-sandbox.sh <write-root>..." >&2; exit 2; }

# A folder as a Seatbelt string. Seatbelt matches resolved paths (/tmp is
# /private/tmp), so the path is resolved first.
sbstr() {
  local p
  p=$(cd "$1" 2>/dev/null && pwd -P) || { echo "cv-pi-sandbox: no such folder: $1" >&2; exit 2; }
  case "$p" in *'"'*|*'\'*) echo "cv-pi-sandbox: unsupported character in $p" >&2; exit 2;; esac
  printf '"%s"' "$p"
}

mkdir -p "$HOME/.pi" "$HOME/.npm" "$HOME/Library/Logs"
echo '(version 1)'
echo '(allow default)'
echo '(deny file-write*)'
echo '(allow file-write*'
for r in "$@"; do echo "  (subpath $(sbstr "$r"))"; done
echo "  (subpath $(sbstr "$HOME/.pi"))"
echo "  (subpath $(sbstr "$HOME/.npm"))"
echo "  (literal \"$(cd "$HOME/Library/Logs" && pwd -P)/claudiverse-pi-seat.log\")"
echo '  (subpath "/private/tmp")'
echo '  (subpath "/private/var/folders")'
echo '  (subpath "/dev"))'
