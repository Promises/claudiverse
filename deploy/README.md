# Blue/green deploys

Two copies of the server run against one database. A proxy owns the public
port and sends all traffic to the copy that is live. A deploy goes to the
idle copy, and only takes over once that copy is up and healthy. The old
version stays on as a warm standby, ready to take over again.

```
clients ──► proxy (Caddy, :PORT) ──► server-blue   ┐
                                 └─► server-green  ┴─► one SQLite DB (shared volume)
```

## How a copy knows it is live

One row in `server_leases`, `active`, names the live copy
(`ClaudiverseServer.Active`):

- **The holder renews the lease every 2 s.** If it goes 10 s without renewing,
  the other copy takes the lease. This is the automatic failover, measured at
  about 9 s.
- **Only the holder starts the live-only work:**
  - zombie sweep
  - scheduler
  - AutoResume
  - usage and GitHub pollers
  - auto-restart
  - snapshots
  - notification router

  On a standby, these would mark every seat stopped, fire schedules twice, or
  call Anthropic and GitHub twice. They start when the copy takes the lease.
- **`/api/health/active` answers 200 only on the holder.** It answers 503 on
  the standby. The proxy routes by this check.
- **A copy that loses the lease stops its VM.** Docker starts it again as the
  standby, and every connection it held reconnects through the proxy.

A server started without `CLAUDIVERSE_NODE` is a single copy (dev, tests, a
one-server install). It is always live and nothing changes for it.

## Commands

Run these on the server, from the repo checkout (`/opt/claudiverse`):

```
deploy/bluegreen.sh status          # which copy is live, each copy's image, the lease
deploy/bluegreen.sh deploy          # snapshot the DB, build HEAD into the idle copy, switch to it
deploy/bluegreen.sh failback        # back to the standby (the previous version, until sync)
deploy/bluegreen.sh sync            # once validated: the standby gets the live copy's image
```

**`deploy`** works on the idle copy only:

1. It saves the idle copy's current image as `:<color>-prev`.
2. It builds HEAD and snapshots the DB with `VACUUM INTO` into
   `/MainZFS/claudiverse-db-backups/snap-<ts>.db` (the ZFS store, an NFS
   mount; `BACKUP_DIR`), keeping the newest 4 (`BACKUP_KEEP`). It refuses to
   deploy when that folder is missing or on the docker disk.
3. It starts the idle copy, waits up to 120 s for it to answer healthy as a
   standby, and then moves the lease to it.

Ways it can fail:

- **The new copy never comes up.** It is put back on its previous image, so
  the failback target survives a failed deploy. The live copy is never
  touched.
- **The proxy does not follow within 30 s.** The script switches back.

After a successful switch, the script watches the new copy for 60 s.

Measured locally on 2026-10-18:

| Test | Requests | Failed |
|---|---|---|
| Switch under traffic (one request every 100 ms) | 372 | 0 |
| Kill the live copy | 99 | 0 (requests waited up to ~9 s at the proxy) |
| Deploy a release that crashes at boot | 767 | 0 (live copy untouched) |

## Rules

- **Migrations only add.** The new copy migrates the shared DB at boot, while
  the old copy is still live. The old copy is also the failback target. Any
  migration must leave the schema usable by the previous version's code.
  Dropping or renaming a column belongs to a later deploy, once no copy runs
  code that reads it.
- **Always pass `-f compose.yml`.** The dev `compose.dev.yml` binds
  port 4000. A build and `up` without `-f` took the server down for 70
  minutes on 2026-10-18. Use `bluegreen.sh`.
- **The client address comes from the proxy.** Host placement and the login
  throttle use the client's address. The proxy forwards it in
  `X-Forwarded-For`, which the server trusts only from the proxy's fixed
  address, `10.231.40.2` (`CLAUDIVERSE_TRUSTED_PROXY`, `ClientIp`).

## Limits

- **It is still one machine.** Losing the host loses both copies.
- **`docker kill` is not undone.** Docker does not restart a copy stopped
  that way. A copy that exits by itself or crashes is restarted. `status`
  shows a stopped copy; `sync` starts it again.
- **A standby has no in-memory state.** Pings the router had queued, and held
  questions, are lost at a switch, just as they are at a restart.

## Moving from the single-container stack

This was done once, on 2026-10-18:

1. Build `claudiverse-server:blue` and tag it as `:green` too.
2. Stop the old `claudiverse-server-1`, but do not remove it.
3. Bring up `proxy` and `server-blue`. Blue migrates the DB (adding
   `server_leases`) and takes the lease. Then bring up `server-green`.
4. To roll back: stop `proxy`, `server-blue` and `server-green`, then
   `docker start claudiverse-server-1`. The old image ignores the new table.
