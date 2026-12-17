# Safe reboot

Safe reboot brings back what ran on a machine after it reboots: every Claude Code seat on its own conversation, and every `cv-runner` slot with its exact command line, folder and environment. Reopening is not paced (the one-spawn-per-10-s limit does not apply), is outside `max_seats`, and adopts nothing into a profile: a seat without a profile comes back as itself, and a profile's seat comes back as that profile's seat. Runner workers (origin `runner`, tmux sessions `<slot>-t<task>`) are left to their runners, which claim their tasks again.

There are two ways a list is taken. **Prepare reboot** (`prepare_reboot`, the app's button) writes a *prepared* list, and the agent reopens it by itself after the reboot. The agent also writes a *rolling* list every minute, so an unexpected reboot or a power loss can be recovered: that one is only *offered* after the reboot, and nothing is reopened until the operator asks (`reopen_seats`, the app's Reopen seats).

## How it works

### The lists

The lists live in `~/.claudiverse/reboot/`, a folder only the user can read (0700). Each file is 0600 and written whole (written to a temporary file, then renamed), because a runner's environment holds a seat token. Nothing of what is secret ever leaves the file: the server and the apps get titles, flags and the *names* of options and variables.

| File | What it is |
|---|---|
| `rolling.json` | Taken every 60 s. Rewritten only when what it says changed; otherwise only its modification time is touched, so its age is the last time it was known true. Not taken after the agent got SIGTERM: at a shutdown the seats are killed around it, and a list taken then would hold half of them. |
| `prepared.json` | Taken by `prepare_reboot`. |
| `recoverable.json` | After a reboot without Prepare: the rolling list from before it, offered. |
| `reopening.json` | The list being reopened. A list is renamed to it BEFORE it is reopened, so it is never reopened twice. |
| `reopened.json` | The last reopen's outcome, per seat and runner. No secrets. |
| `superseded.json`, `stale.json`, `stale-prepared.json` | Lists set aside at a boot, kept to look at. |

For each seat (a Claude Code session record in a configured config folder, whose process is alive and is still the process the record was written for) the list keeps what `restart_seat` builds to start it again (see [Seat control](seat-control.md)): its folder, title, conversation id, permission mode (the mode its footer shows, else the one it was started with), the binary it ran (a runtime's `current` link stays the link), its config folder, its model, effort, MCP configs and other options, its pooling and login file, the environment variables `restart_seat` carries, its fleet and origin, and for a profile's seat its profile id and revision (`--profile`, `--revision`). Whether it was **busy**: its session record's status was not `idle` (mid-turn, as `restart_seat`'s idle check reads it).

Its title is its tmux session's name; a seat in a plain terminal has `CLAUDIVERSE_TITLE`, else the mod's own `<folder>-<first 4 of its session id>`, and comes back in tmux. Left out, with a reason: a seat outside the roots, a `claude -p`, a second seat with the same title, a process whose command line cannot be read. Counted only: runner workers. Named only (`others`): tmux sessions with no Claude Code seat in them, such as a pi seat or a shell, which do not come back.

For each runner slot (a `node` process running `cv-runner.mjs --slot <slot>`): its exact argv, its folder, the tmux session it ran in (from its `TMUX_PANE`; `runner-<slot>` when it ran outside tmux) and its environment: `CLAUDIVERSE_*`, `CV_*`, `CLAUDE_*`, `ANTHROPIC_*`, `LC_*`, `PATH`, `LANG`, `TZ`, `NODE_OPTIONS`, `NODE_EXTRA_CA_CERTS` and every variable its `CV_SPAWN_CARRY_ENV` names, but not `CLAUDE_CODE_ENTRYPOINT`, `CLAUDE_CODE_SSE_PORT` (set by whatever started it) or the terminal's (`TMUX`, `TERM`).

### At the agent's start

The machine's boot time is `sysctl -n kern.boottime` on macOS, `btime` in `/proc/stat` on Linux. A list taken before it is a reboot's:

```mermaid
flowchart TD
    start([agent starts]) --> cut{reopening.json<br/>left by a reopen<br/>that did not finish?}
    cut -- yes --> offer1[it becomes recoverable.json:<br/>offered, never reopened by itself]
    cut -- no --> prep
    offer1 --> prep{prepared.json taken<br/>before this boot?}
    prep -- "yes, within 2 h" --> reopen[renamed reopening.json,<br/>reopened now, before connecting]
    prep -- "yes, older" --> setaside[stale-prepared.json]
    prep -- no --> roll
    setaside --> roll{rolling.json taken<br/>before this boot?}
    roll -- "yes, known true<br/>within 24 h" --> offer[recoverable.json:<br/>reported in the join]
    roll -- "yes, older" --> stale[stale.json]
    roll -- no --> none([nothing to do])
    reopen --> connect([connect, report the outcome])
```

A prepared list is reopened by the agent itself, BEFORE it connects to the server. The server's profile autostart runs at the join, and by then the reopened seats run and are in the join's `live_seats`, so it does not start them a second time. A prepared list older than 2 hours at the boot is not reopened: Prepare reboot means "I reboot now", and seats stopped since would come back. A list the agent restarted on without a reboot (an update) is left alone: a prepared list then waits for the reboot.

### Reopening

Seats first, four at a time (each start waits 5 s to see that Claude Code is still running, and 40 started one by one took minutes; all at once would start 40 Claude Codes on a machine that has just booted), then runners one at a time.

A seat is **skipped** when a seat of its title already runs (it came back another way: a profile's autostart, the operator) or its folder is no longer inside the roots. Otherwise it is started with `cv-spawn.sh` as `restart_seat` starts it, with `--resume <its conversation>`, unpaced and outside `max_seats`; a seat the agent had started counts under `max_seats` again, one started by hand does not. A seat that never had a turn has no conversation: it starts fresh under its name. Two starts of the same title cannot overlap: a title being started is refused as already running until its start is done.

A runner is **skipped** when a runner with its slot already runs or its tmux session exists. Otherwise its environment is written to a 0600 file and it is started as the operator's `relaunch.sh` starts runners:

```sh
tmux new-session -d -s <session> -x 220 -y 50 "/bin/bash -c '<set -a; . <env file>; set +a; rm -f <env file>; cd <folder> && exec <argv>>'"
```

Every argument is single-quoted: tmux hands the command to the login shell (zsh), which read the `[1m]` in `--model claude-opus-5-5[1m]` as a glob and exited at once. The environment file is read and deleted before the runner starts, so no value is on a command line or left on disk. A runner whose session or process is gone 3 s later has **failed**.

Each seat and runner is reported `started`, `skipped` or `failed`, with a reason. A seat that was busy when the list was taken and was resumed on its conversation is reported with `busy: true, resumed: true`: the server sends it one `continue` once it is back and idle. The agent never types into a pane.

## Interface

### Join payload: `reboot`

Every join carries `reboot`, the same object `reboot_status` answers:

```json
{"recoverable": {"kind":"rolling","taken_at":"2026-11-10T08:01:00.000Z","checked_at":"2026-11-10T08:30:00.000Z","boot_time":"2026-11-09T07:00:00.000Z",
                 "seats":[{"title":"ipsum-admin","busy":true}],"runners":[{"slot":"ipsum-w5"}],"busy":1},
 "prepared": null, "last_reopen": null, "reopening": null}
```

`recoverable`: a list offered after an unexpected reboot, while it is at most a day old; `prepared`: a prepared list waiting for its reboot; `reopening`: a reopen running now; `last_reopen`: the last reopen's outcome (as `reopen_seats` answers it). The agent pushes `reboot_status` with this object whenever it changes (a prepare, a reopen).

### Ops

| Op | Args | Answer |
|---|---|---|
| `prepare_reboot` | none | The list's summary: `{kind, taken_at, checked_at, boot_time, seats: [{title, busy, dir, session_id, mode, fleet, origin, profile_id, terminal, argv, env, dropped}], runners: [{slot, tmux, cwd, env}], excluded: [{title, reason}], workers, others}` (`argv`, `env`: names only). |
| `reopen_seats` | `taken_at` (optional): the recoverable list's `taken_at` as shown; a different list is refused (`process_changed`) | `{id, kind, taken_at, reopened_at, seats: [{title, session_id, busy, resumed, outcome, code, reason}], runners: [{slot, tmux, outcome, code, reason}], counts}`. `not_found`: no recoverable list (none, or older than a day); `busy`: a reopen is running. |
| `reboot_status` | none | The `reboot` object above. |

## Failure modes and troubleshooting

| What you see | Cause and action |
|---|---|
| `cannot read this machine's boot time: no reboot list is reopened or offered` | `sysctl` or `/proc/stat` could not be read. Nothing is reopened; the lists stay. |
| `reboot: a prepared list from … is older than 120 min at this boot; not reopened` | The machine was prepared but rebooted much later. The rolling list, if fresh, is offered instead. |
| `reboot: a reopen of the … list did not finish` | The agent stopped mid-reopen. What is left is offered; Reopen seats skips what already runs. |
| A seat `skipped` with `a seat named … already runs here` | It came back another way (a profile's autostart). |
| A seat `failed` with `nothing to resume: conversation … does not exist here` | Its conversation is in a config folder the agent was not told about. |
| A runner `failed`, `it exited within 3 s of starting` | Run its command by hand from `reboot/reopening.json`'s argv to see why; the environment file is gone by then. |
| A pi seat does not come back | Pi seats have no Claude Code session record, so the list cannot resume them; it names them in `others`. |

## Related pages

- [Seat control](seat-control.md): `restart_seat`, whose start a reopen reuses
- [Starting seats](starting-seats.md): `cv-spawn.sh`, the environment a seat gets
- [The host channel](channel.md)

## Source

- `lib/reboot.mjs`: the list, the boot check, reopening, the runner command
- `cv-host-agent.mjs`: the machine's side (process reads, the rolling timer, the ops)
- `test/reboot.test.mjs`
