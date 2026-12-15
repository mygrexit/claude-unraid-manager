# Claude Unraid Manager

[Claude Code](https://claude.com/claude-code) set up as an **Unraid
administrator**: an always-on container in which Claude looks after your
containers, storage, VMs and plugins, from the Unraid terminal or from your
phone. It asks before it acts, as long as you keep the permission prompts on
and read them.

> ⚠️ **For experienced Unraid users only.** An AI agent on your server can do
> serious damage. If you would not do the same work yourself on the Unraid
> command line, this is not for you. Read [Security](docs/security.md) and
> the [Disclaimer](#disclaimer), and keep backups.

On every start it scans your server (pools, array, SMART, containers, VMs,
plugins, shares, network) and writes a `CLAUDE.md`, so Claude starts with a
picture of *your* server and the rules for working on it. Every action
Claude takes is written to an audit log that it cannot erase (behind the
guardian), in the guardian's log and the Unraid syslog.

**Status: beta.** Tested on the author's two Unraid 7.3.3 servers (ZFS,
pool-only). Arrays with parity, btrfs and XFS pools have code paths nobody has
watched run yet. Report rough edges in the
[issues](https://github.com/mygrexit/claude-unraid-manager/issues).

## Two ways to run it

| | **With the guardian** (default) | **Full access** |
|---|---|---|
| Apps | claude-unraid-manager + claude-unraid-manager-guardian | claude-unraid-manager only |
| Docker | list, logs, start, stop, restart; everything else refused, `docker inspect` too (it shows passwords) | everything |
| Host | read-only overview: `host-status` (system, SMART, ZFS, array, VMs, …) | any command through `host …` (as root) |
| Boundary | the guardian, a separate container; Claude never gets the Docker socket | none: the Docker socket is root on the host |

The guardian is the same image in a second container. It holds the Docker
socket and lets Claude do only the calls above; its rules are built into the
image. Details: [docs/security.md](docs/security.md#guardian).

## What it is for

An admin assistant with you in the loop: "Plex won't start, find out why",
"what is filling the cache pool", "set up a container for X so it shows in the
Docker tab". It is **not** a monitoring tool (a script and Unraid
notifications are simpler for that), not an autonomous operator, and not a
coding environment.

## Install

Step by step: **[docs/getting-started.md](docs/getting-started.md)**. In short:

1. Install **claude-unraid-manager-guardian**, autostart on, and drag it above
   claude-unraid-manager in the Docker tab (start order at boot).
2. Install **claude-unraid-manager**. Check the two appdata paths if yours is
   not `/mnt/user/appdata`.
3. Docker tab → claude-unraid-manager → **Console**, log in once. `Ctrl-b d`
   leaves the session running.

### Switching to the guardian

Installs from before the guardian keep the raw Docker socket after an update
and work as before (full access). To switch:

1. Install **claude-unraid-manager-guardian** (autostart on, above
   claude-unraid-manager in the Docker tab).
2. Edit claude-unraid-manager: remove the path `/var/run/docker.sock`, and add
   a path with container path `/run/guardian`, host path
   `/var/run/claude-guardian`, access mode read-only. Apply.

The log then says "Docker: through the guardian's filter". Login, settings,
history and your Custom section stay.

### Full access instead

Without the guardian, Claude gets the raw Docker socket: every Docker call
and any host command, as root. Edit claude-unraid-manager:

1. Remove the path `/run/guardian`, if it is there.
2. Add a path with container path `/var/run/docker.sock`, host path
   `/var/run/docker.sock`, access mode read/write. Apply.

The log then says "Docker: raw socket mounted". If the guardian is
installed, you can remove it. While the raw socket is mounted it is used
anyway, guardian or not.

## More

- [docs/getting-started.md](docs/getting-started.md): installation, login, phone
- [docs/usage.md](docs/usage.md): attaching, re-login, a `claude-unraid` host
  command, environment variables, your own `CLAUDE.md` rules, building the image
- [docs/security.md](docs/security.md): what is enforced where, the guardian,
  mounts, guard hook, audit log, prompt injection
- [docs/hardening-ideas.md](docs/hardening-ideas.md): what is hardened so far
  and what is still open

## Disclaimer

**You are responsible for what Claude does on your system.** Review every
action before confirming it, start with read-only access, and keep backups.
This project is not affiliated with Lime Technology (Unraid) or Anthropic.
It is provided as-is, without warranty; no liability is accepted for data
loss, misconfiguration, downtime or any other damage. See the
[MIT license](LICENSE).
