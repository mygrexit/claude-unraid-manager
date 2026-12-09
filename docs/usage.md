# Using it

Sessions, login, configuration and building the image yourself. Installing:
[getting-started.md](getting-started.md). Back to the [README](../README.md).

## Attaching to the session

Three ways in, all ending in the same terminal:

1. **Unraid web UI:** Docker tab → click the container → **Console**. The
   shell that opens attaches to the Claude session by itself.
2. **SSH from your computer**, one line (worth an alias):
   ```bash
   ssh -t root@<unraid-ip> docker exec -it claude-unraid-manager bash
   ```
3. **Phone or browser:** Remote Control, see below.
4. **A host command**, see next.

## A host command

Typing `claude-unraid` in any Unraid terminal (SSH, the web terminal, a
console) drops you into the session. The container does not set this up for
you, on purpose: a container should not install commands on its host. You add
it once yourself, which also makes it persistent. Run this in the Unraid
terminal as root:

```bash
cat >> /boot/config/go <<'EOF'
# claude-unraid: attach to the Claude Unraid Manager session
printf '#!/bin/bash\nexec docker exec -it claude-unraid-manager bash\n' > /usr/local/bin/claude-unraid
chmod +x /usr/local/bin/claude-unraid
EOF
printf '#!/bin/bash\nexec docker exec -it claude-unraid-manager bash\n' > /usr/local/bin/claude-unraid
chmod +x /usr/local/bin/claude-unraid
```

The first block appends two lines to `/boot/config/go`, which Unraid runs at
every boot (everything outside `/boot` is rebuilt from RAM, so the command
has to be recreated each time); the last two lines create it right now. If
you named the container differently, change `claude-unraid-manager` in both
places. When the container is stopped, the command says so.

`Ctrl-b` then `d` detaches and leaves Claude running; closing the window does
the same. From the detached shell, `tmux attach -t main` goes back in.

On first start, attach and complete the login (claude.ai subscription or
Console account). Inside a container the browser cannot open on its own:
press `c` to copy the login URL, open it on any device, and paste the code it
shows back into the terminal when asked. If Claude Code asks whether to switch
its default to auto mode, answer no to keep the permission prompts. In the
Unraid console, hold Shift while dragging to select text: tmux takes plain
drags, and their copy only reaches the clipboard when the web UI uses HTTPS.

A claude.ai login lasts about a month (29 days from sign-in; token renewals do
not extend it). The start log shows the expiry date, leaving the session warns
in its last week, and `claude-login --status` prints it any time. To renew:
`Ctrl-b` `d`, then `claude-login`. It prints the URL on one line, takes the
code and restarts Claude in the session so Remote Control reconnects.

If Claude exits for any reason, it restarts after 5 seconds; press Ctrl-C
during that pause to get a shell instead. If it keeps exiting right away, the
wrapper first drops `--continue` (in case the previous conversation is what
fails) and gives up after five fast exits in a row, leaving the output on
screen.

From phone/tablet: open the Claude app and look for the Remote Control session name (defaults to the container hostname). Remote Control requires a claude.ai login; it is not available with an API key alone.

## Customizing CLAUDE.md

The `## Custom` section at the bottom of the generated `CLAUDE.md` is yours. Add project-specific instructions, safety overrides, or preferred workflows there — the discovery script preserves this section across restarts.

## Environment variables

| Variable | Default | Description |
|----------|---------|-------------|
| `TZ` | `UTC` | Timezone |
| `TMUX_SESSION` | `main` | tmux session name |
| `REMOTE_CONTROL_NAME` | hostname | Name shown in the Claude app; `off` disables Remote Control |
| `CONTINUE` | `true` | Resume last conversation on start |
| `AUDIT_LOG` | `true` | `false` switches the [audit log](security.md#audit-log) off; each start then logs that it is off |
| `CLAUDE_LANG` | *(empty)* | Language for answers and for the descriptions in permission prompts (e.g. `de`, `fr`, `es`). Empty = English |
| `ANTHROPIC_API_KEY` | *(empty)* | Optional. Bill usage to a Claude Console API key instead of logging in. Disables Remote Control |
| `HOST_HELPER_IMAGE` | `alpine:3.21` | Full mode only: image for the helper container behind `host`. Pulled on start |

## A note on appdata

`/root` holds Claude's login, settings and conversation history, which means
many small writes. The default path is on `/mnt/user/appdata` and works, but a
cache-only (exclusive) appdata share avoids the FUSE overhead of user shares
and is the usual recommendation on Unraid.

## Building and testing locally

The image is Debian slim plus the Claude Code native binary, the Docker CLI,
tmux, git, ssh, ripgrep and jq. Node.js is not included — Claude Code does not
need it — so MCP servers that are started through `npx` do not work inside
this container.

```bash
# On the Unraid terminal. Uses the appdata location configured under
# Settings → Docker, so no new share is created on systems that keep it elsewhere.
APPDATA=$(sed -n 's/^DOCKER_APP_CONFIG_PATH="\(.*\)"$/\1/p' /boot/config/docker.cfg)
APPDATA=${APPDATA%/}; APPDATA=${APPDATA:-/mnt/user/appdata}
cd "$APPDATA" && git clone https://github.com/mygrexit/claude-unraid-manager.git claude-unraid-manager-src
docker build -t claude-unraid-manager:local claude-unraid-manager-src
# Point the template at the local image instead of GHCR:
sed 's#<Repository>.*</Repository>#<Repository>claude-unraid-manager:local</Repository>#' \
  claude-unraid-manager-src/unraid-template.xml \
  > /boot/config/plugins/dockerMan/templates-user/my-claude-unraid-manager.xml

# Scanner and guard tests run without Docker or Unraid:
bash tests/run.sh
# The image itself against a real Docker daemon (guardian included):
bash tests/proxy-acceptance.sh claude-unraid-manager:local
```
