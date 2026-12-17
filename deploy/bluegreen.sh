#!/usr/bin/env bash
#
# bluegreen.sh — deploy the claudiverse server without taking it down
# (deploy/README.md). Run on the server host, from anywhere; it works in the
# repository this script lives in.
#
#   bluegreen.sh status            which copy is live, each copy's image and health
#   bluegreen.sh deploy [--no-snapshot]
#                                  build the checked-out code into the IDLE copy,
#                                  start it, check it, then move the lease to it.
#                                  The live copy is never touched until the new
#                                  one is healthy; if the proxy does not follow
#                                  the switch, it switches back.
#   bluegreen.sh failback          move the lease back to the standby (the old
#                                  version, until `sync`)
#   bluegreen.sh sync              put the standby on the live copy's image, so
#                                  both run the same version
#
# Never `docker compose up` the servers by hand without `-f compose.yml`:
# the dev compose.dev.yml binds port 4000 (that took the server down for
# 70 minutes on 2026-10-18).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
COMPOSE=(docker compose -f compose.yml)
PORT="$(sed -n 's/^PORT=//p' .env | tail -1)"; PORT="${PORT:-4000}"
DB=/data/claudiverse.db
# Deploy snapshots go to the ZFS store (an NFS mount from nas.example), not
# the docker disk: on 2026-10-27 28 copies of the database filled its 216 GB,
# and the live database shares that disk. The newest BACKUP_KEEP are kept.
BACKUP_DIR="${BACKUP_DIR:-/MainZFS/claudiverse-db-backups}"
BACKUP_KEEP="${BACKUP_KEEP:-4}"
log() { printf '%s  %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

other() { [ "$1" = blue ] && echo green || echo blue; }
cid() { "${COMPOSE[@]}" ps -aq "server-$1" 2>/dev/null; }
image_id() { docker image inspect -f '{{.Id}}' "claudiverse-server:$1" 2>/dev/null | cut -c8-19; }
# A copy's own /api/health, asked inside its container ({} when it does not answer).
health() { local c; c="$(cid "$1")"; [ -n "$c" ] && docker exec "$c" curl -fsS -m 3 "http://localhost:$PORT/api/health" 2>/dev/null || echo '{}'; }
# The node the proxy sends traffic to, or "none".
live() {
  curl -fsS -m 3 "http://127.0.0.1:$PORT/api/health" 2>/dev/null \
    | sed -n 's/.*"node":"\([a-z]*\)".*/\1/p' | grep . || echo none
}
field() { sed -n "s/.*\"$2\":\([a-z\"]*\).*/\1/p" <<<"$1" | tr -d '"'; }
take_over() {
  docker exec "$(cid "$1")" bin/claudiverse_server rpc 'ClaudiverseServer.Active.take_over()' >/dev/null
}
# Wait until the proxy sends traffic to $1; false after $2 seconds.
wait_live() {
  local i
  for i in $(seq 1 "$2"); do [ "$(live)" = "$1" ] && return 0; sleep 1; done
  return 1
}

status() {
  log "live (answering through the proxy on :$PORT): $(live)"
  local c h
  for c in blue green; do
    h="$(health "$c")"
    local img st; img="$(image_id "$c")"; st="$(docker inspect -f '{{.State.Status}}' "$(cid "$c")" 2>/dev/null)"
    log "server-$c: image ${img:-none}, container ${st:-absent}, active=$(field "$h" active)"
  done
  local any; any="$(cid blue)"; any="${any:-$(cid green)}"
  [ -z "$any" ] || log "lease: $(docker exec "$any" sqlite3 -readonly "$DB" "select holder || ' until ' || datetime(expires_ms/1000,'unixepoch') from server_leases" 2>/dev/null)"
}

snapshot() {
  local ts; ts="$(date -u +%Y%m%dT%H%MZ)"
  # 🔴 The folder must be on its own filesystem: with the NFS share unmounted,
  # docker would create it on the local disk and fill that instead.
  [ -d "$BACKUP_DIR" ] || die "the backup folder $BACKUP_DIR is not there (is the ZFS share mounted?); deploy --no-snapshot to go without"
  [ "$(stat -c %d "$BACKUP_DIR")" != "$(stat -c %d /var/lib/docker)" ] \
    || die "the backup folder $BACKUP_DIR is on the docker disk, not the ZFS share; deploy --no-snapshot to go without"
  log "DB snapshot $BACKUP_DIR/snap-$ts.db (VACUUM INTO, safe beside the live copy); keeping the newest $BACKUP_KEEP"
  # A one-off container of the new copy's image, on the compose project's own
  # database volume and the backup folder; the app is not started in it.
  "${COMPOSE[@]}" run --rm --no-deps -T --quiet-pull -v "$BACKUP_DIR:/backup" --entrypoint sh "server-$1" -c \
    "sqlite3 $DB \"VACUUM INTO '/backup/snap-$ts.db'\" && sqlite3 -readonly /backup/snap-$ts.db 'pragma integrity_check'" 2>/dev/null \
    | grep -qx ok && { prune_snapshots; return 0; }
  # A failed snapshot is half a file: it goes, so it is never taken for a good one.
  rm -f "$BACKUP_DIR/snap-$ts.db" "$BACKUP_DIR/snap-$ts.db-journal"
  # Nothing was started on the new image: its slot's tag goes back to the
  # image the standby still runs (deploy's $prev).
  [ -z "${prev:-}" ] || docker tag "$prev" "claudiverse-server:$1"
  die "the snapshot failed its integrity check; nothing deployed"
}

# The newest $BACKUP_KEEP snapshots stay; older ones go. Only snap-*.db, and
# newest by NAME (snap-YYYYMMDDTHHMMZ): a copied file's mtime is its copy's.
prune_snapshots() {
  local old
  old="$(ls -1 "$BACKUP_DIR"/snap-*.db 2>/dev/null | sort -r | tail -n +$((BACKUP_KEEP + 1)))"
  [ -z "$old" ] && return 0
  log "removing $(echo "$old" | wc -l | tr -d ' ') older snapshot(s): $(echo "$old" | xargs -n1 basename | tr '\n' ' ')"
  echo "$old" | xargs rm -f
}

deploy() {
  local snap=1; [ "${1:-}" = --no-snapshot ] && snap=0
  local cur new
  cur="$(live)"
  new="$( [ "$cur" = none ] && echo blue || other "$cur")"
  log "live: $cur; deploying $(git log --oneline -1 2>/dev/null || echo 'this tree') to server-$new"

  # The slot's current image is the standby's, the version to fail back to:
  # kept, so a deploy that fails puts the standby back on it.
  local prev=""
  if [ -n "$(image_id "$new")" ]; then prev="claudiverse-server:$new-prev"; docker tag "claudiverse-server:$new" "$prev"; fi
  log "building claudiverse-server:$new"
  docker build -q -t "claudiverse-server:$new" ./server/api >/dev/null || die "the build failed; nothing changed"
  [ "$snap" = 0 ] || snapshot "$new"

  "${COMPOSE[@]}" up -d --no-deps proxy >/dev/null 2>&1
  # It migrates the shared database as it boots: migrations must leave the
  # schema usable by the live copy's code (deploy/README.md).
  "${COMPOSE[@]}" up -d --no-deps --force-recreate "server-$new" >/dev/null 2>&1
  local i h=""
  for i in $(seq 1 120); do
    h="$(health "$new")"
    [ "$(field "$h" status)" = ok ] && break
    sleep 1
  done
  if [ "$(field "$h" status)" != ok ] || [ "$(field "$h" node)" != "$new" ]; then
    log "server-$new never answered healthy; server-$cur stays live, untouched"
    "${COMPOSE[@]}" logs --tail 30 "server-$new" >&2 || true
    if [ -n "$prev" ]; then
      log "putting server-$new back on its previous image (the standby to fail back to)"
      docker tag "$prev" "claudiverse-server:$new"
      "${COMPOSE[@]}" up -d --no-deps --force-recreate "server-$new" >/dev/null 2>&1
    else
      "${COMPOSE[@]}" stop "server-$new" >/dev/null 2>&1
    fi
    exit 1
  fi
  log "server-$new is up as the standby ($h)"

  log "moving the lease to server-$new"
  take_over "$new" || die "take_over on server-$new failed; server-$cur stays live"
  if ! wait_live "$new" 30; then
    log "the proxy did not move to server-$new within 30 s: switching back"
    [ "$cur" = none ] || take_over "$cur"
    die "deploy rolled back; server-$cur is live"
  fi
  log "server-$new is live. Watching for 60 s..."
  for i in $(seq 1 60); do
    [ "$(live)" = "$new" ] || die "the proxy left server-$new after the switch (now: $(live)); check it, then failback"
    sleep 1
  done
  if [ "$cur" = none ]; then
    log "done: server-$new live. 'bluegreen.sh sync' starts the standby on the same version."
  else
    log "done: server-$new live; server-$cur is the standby on the previous version."
    log "      'bluegreen.sh failback' returns to it; 'bluegreen.sh sync' once this one is validated."
  fi
}

failback() {
  local cur; cur="$(live)"
  [ "$cur" != none ] || die "no copy is live through the proxy; start one first"
  local to; to="$(other "$cur")"
  # A copy that just stepped down is still booting again as the standby.
  local i
  for i in $(seq 1 120); do [ "$(field "$(health "$to")" status)" = ok ] && break; sleep 1; done
  [ "$(field "$(health "$to")" status)" = ok ] || die "server-$to is not up; nothing to fail back to"
  log "moving the lease from server-$cur to server-$to"
  take_over "$to"
  wait_live "$to" 30 || die "the proxy did not move to server-$to"
  log "server-$to is live"
}

sync() {
  local cur; cur="$(live)"
  [ "$cur" != none ] || die "no copy is live through the proxy"
  local sb; sb="$(other "$cur")"
  log "putting server-$sb (the standby) on server-$cur's image"
  docker tag "claudiverse-server:$cur" "claudiverse-server:$sb"
  "${COMPOSE[@]}" up -d --no-deps --force-recreate "server-$sb" >/dev/null 2>&1
  local i
  for i in $(seq 1 120); do [ "$(field "$(health "$sb")" status)" = ok ] && break; sleep 1; done
  [ "$(field "$(health "$sb")" active)" = false ] || die "server-$sb did not come up as the standby"
  [ "$(live)" = "$cur" ] || die "the live copy changed during sync (now: $(live))"
  log "both copies run the same image; server-$cur live, server-$sb standby"
}

case "${1:-}" in
  status) status ;;
  deploy) deploy "${2:-}" ;;
  failback) failback ;;
  sync) sync ;;
  *) echo "usage: bluegreen.sh status | deploy [--no-snapshot] | failback | sync" >&2; exit 2 ;;
esac
