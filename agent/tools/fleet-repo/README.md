# Fleet branch repo

A private bare git repo on an always-on LAN host. Execution sites (machines
running a fleet's runners) push their work to it, so no site needs push access
to the real origin. The operator's laptop fetches the fleet branches from it,
reviews them, and stays the only machine that merges and pushes upstream.

First use: the ipsum-fleet fleet, 2026-10-18 (`fleet.prefix = my-fleet`, site `xps13`),
on the claudiverse server's host.

## Setup on the host

```
sudo useradd -m -s /bin/sh git && sudo passwd -l git        # keys only
sudo -u git git init --bare ~git/<repo>.git
sudo -u git git -C ~git/<repo>.git config fleet.prefix <prefix>
sudo install -o git -g git -m 755 pre-receive ~git/<repo>.git/hooks/
```

`~git/.ssh/authorized_keys` has one line per key, each forced through
git-shell with the site it belongs to:

```
restrict,command="SITE=laptop exec git-shell -c \"$SSH_ORIGINAL_COMMAND\"" <laptop key>
restrict,command="SITE=xps13 exec git-shell -c \"$SSH_ORIGINAL_COMMAND\"" <xps13's key>
```

Because the command is forced, a key can run git push and fetch and nothing
else: no shell, no forwarding. `SITE` is set by the server, so no client can
set it.

## The rules (`pre-receive`)

- **A site** may push only `refs/heads/<prefix>-<site>-*`. That means:
  - no other branch, no other site's branches, no tags;
  - no deletes and no non-fast-forwards, so history a reviewer has seen is
    never rewritten.
  One refused ref refuses the whole push.
- **`laptop`** may push anything: the mainline the sites fetch, and deletes of
  merged fleet branches.

Each rule was shown refused from xps13 on 2026-10-18, against an accepted
control push of its own branch:

| Refused push | Reason given |
|---|---|
| the mainline branches | not a fleet branch |
| a tag | not a fleet branch |
| another site's branch | not this site's prefix |
| a force-push | not a fast-forward |
| a delete | only the laptop deletes |
| ssh shell / arbitrary command | `unrecognized command` |

## On the laptop

```
git remote add fleet git@<host>:<repo>.git
git config --replace-all remote.fleet.fetch '+refs/heads/<prefix>-*:refs/remotes/fleet/<prefix>-*'
git push fleet <mainline branch>      # the mainline the sites serve
```

The fetch refspec lets only fleet branches into the laptop's repo.
