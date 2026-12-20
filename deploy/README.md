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

- **The holder renews the lease every 2 s, for 40 s each time.** Once the
  lease has run out, the other copy takes it: this is the automatic failover.
  (The lease was 10 s, measured failover about 9 s, until 2026-12-20: the
  database then stopped writes for ~20 s and ~23 s, the lease ran out, and
  the live copy stepped down and restarted, twice in one morning.)
- **A busy database does not cost the lease.** When a renewal fails or hangs
  (`Database busy`, locked, a stalled query), the holder stays live and
  retries every 0.5 s: the lease row still names it until the last
  `expires_ms` it wrote, and the other copy cannot take it before then. It
  logs `lease renewal failed (…); still held until <time>, retrying`.
- **The holder stops being live 8 s before its lease runs out** (its
  deadline) if no renewal has got through by then. Each renewal is abandoned
  at the deadline, and `/api/health/active` checks the deadline itself
  without asking the lease process, so the old copy answers 503 and stops its
  live-only work strictly before the other copy may take over. The two copies
  run on one host and share its clock, which this relies on.
- **Only a lease row that names the other copy steps the holder down at
  once** (a deploy's take-over). A standby whose claims fail stays a standby.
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
  the standby. The proxy routes by this check. When the lease row cannot be
  read within 1 s, the holder answers from its own deadline instead of
  failing the check.
- **A copy that loses the lease stops its VM.** Docker starts it again as the
  standby, and every connection it held reconnects through the proxy.
- **A holder that hangs** leaves no live copy until its lease runs out: up to
  40 s, against 10 s before. A holder that stops releases the lease, and one
  that crashes and is restarted claims its own lease back at boot.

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

These were measured with the 10 s lease. With the 40 s lease, a live copy
that is killed and not restarted is replaced only once its lease runs out,
up to 40 s later. The proxy holds a request for at most 20 s
(`lb_try_duration`), so requests in that gap fail. Not measured yet.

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
