#!/bin/bash
set -euo pipefail

SESSION="${TMUX_SESSION:-main}"
RC_NAME="${REMOTE_CONTROL_NAME:-$(hostname)}"
CONTINUE="${CONTINUE:-true}"
export HOST_HELPER_IMAGE="${HOST_HELPER_IMAGE:-alpine:3.21}"

# ── Seed dotfiles into the persisted home on first run ───────────────────────
[ -f /root/.tmux.conf ] || cp /usr/local/share/claude-unraid-manager/tmux.conf /root/.tmux.conf

# Seed default settings (manual permission mode, read-only allow list, deny
# list, guard and audit hooks). First run: copy. Later runs: keep the user's
# file; when the shipped settings gained keys since the install was last
# brought up to date (version stamp), merge them underneath the user's keys
# once. A key the user removes afterwards stays removed. The hooks are also
# in /etc/claude-code/managed-settings.json (image), which no user setting
# can remove.
SETTINGS_DEFAULT=/usr/local/share/claude-unraid-manager/settings.json
SETTINGS=/root/.claude/settings.json
SETTINGS_STAMP=/root/.claude/.claude-unraid-manager-settings-version
SETTINGS_VERSION=6   # bump whenever settings.json gains keys existing installs should receive (next: 7; test images used 4 and 5)
mkdir -p /root/.claude
stamp=$(cat "$SETTINGS_STAMP" 2>/dev/null || true)
case "$stamp" in ''|*[!0-9]*) stamp=0 ;; esac
if [ ! -f "$SETTINGS" ]; then
  cp "$SETTINGS_DEFAULT" "$SETTINGS"
  echo "$SETTINGS_VERSION" > "$SETTINGS_STAMP"
elif [ "$stamp" -lt "$SETTINGS_VERSION" ]; then
  if claude-settings-merge "$SETTINGS_DEFAULT" "$SETTINGS" > "$SETTINGS.merged" 2>/dev/null; then
    cp "$SETTINGS" "$SETTINGS.bak"
    mv "$SETTINGS.merged" "$SETTINGS"
    echo "$SETTINGS_VERSION" > "$SETTINGS_STAMP"
    echo "settings.json: merged in the shipped defaults (guard and audit hooks, permission mode, deny list) underneath your settings (backup: settings.json.bak)."
    missing=$(claude-settings-merge --missing-allow "$SETTINGS_DEFAULT" "$SETTINGS" 2>/dev/null | tr '\n' ' ')
    [ -z "$missing" ] || echo "settings.json: your allow list was left as is; shipped read-only entries it does not have: $missing"
  else
    rm -f "$SETTINGS.merged"
    echo "Warning: settings.json is not valid JSON; the shipped defaults (guard hook, permission mode) were not merged in."
  fi
fi

# Fix SSH key permissions (bind-mount may loosen them)
if [ -d /root/.ssh ]; then
  chmod 700 /root/.ssh 2>/dev/null || true
  find /root/.ssh -type f -name 'id_*' ! -name '*.pub' -exec chmod 600 {} + 2>/dev/null || true
  chmod 644 /root/.ssh/*.pub 2>/dev/null || true
  chmod 600 /root/.ssh/config /root/.ssh/known_hosts 2>/dev/null || true
fi

# ── Docker access ────────────────────────────────────────────────────────────
# The template mounts the guardian's directory, not the raw socket. Mounting
# it is enough: DOCKER_HOST follows from it (an existing install switches by
# swapping the socket path for the guardian path). The guardian may start
# after this one, so wait for its socket a while.
GUARDIAN_DIR="${GUARDIAN_DIR:-/run/guardian}"
HOST_WAS="${DOCKER_HOST:-}"
# shellcheck source=docker-env
. /usr/local/bin/docker-env
DOCKER_MODE=$(docker-mode)
case "${DOCKER_HOST:-}" in
  unix://*)
    if [ "$DOCKER_MODE" = none ]; then
      echo "Waiting up to 60 s for the guardian's Docker socket ${DOCKER_HOST#unix://} ..."
      for _ in $(seq 60); do
        sleep 1
        DOCKER_MODE=$(docker-mode)
        [ "$DOCKER_MODE" = none ] || break
      done
    fi ;;
esac
case "$DOCKER_MODE" in
  proxy) echo "Docker: through the guardian's filter (${DOCKER_HOST#unix://}). host commands are unavailable." ;;
  full)
    echo "Docker: raw socket mounted. This container is root-equivalent on the host."
    if [ ! -d "$GUARDIAN_DIR" ]; then
      echo "Tip: a safer mode keeps the socket in a separate guardian container (Claude gets list, logs, start/stop and a host overview, not root):"
      echo "     https://github.com/mygrexit/claude-unraid-manager#switching-to-the-guardian"
    fi
    # docker-env has switched a DOCKER_HOST on the guardian to the raw socket.
    if [ -n "$HOST_WAS" ] && [ "$HOST_WAS" != "$DOCKER_HOST" ]; then
      echo "Warning: DOCKER_HOST was set ($HOST_WAS), but with the raw socket mounted the guardian is no boundary; using the raw socket. Remove the variable from the template."
    fi
    ;;
  *) echo "Warning: no Docker access. Is the claude-unraid-manager-guardian container running?" ;;
esac

# ── Make sure the host helper image is available ─────────────────────────────
# `host` (and the scan below) start a tiny helper container; pull it now so
# the first host command does not stall or fail on a cold cache. Only with the
# raw socket: the proxy refuses pulls and container creation.
if [ "$DOCKER_MODE" = full ]; then
  if ! docker image inspect "$HOST_HELPER_IMAGE" >/dev/null 2>&1; then
    timeout 60 docker pull -q "$HOST_HELPER_IMAGE" >/dev/null 2>&1 \
      || echo "Warning: could not pull $HOST_HELPER_IMAGE within 60 s — the first host command will pull it instead."
  fi
fi

# ── Audit log switch (template: Audit Log) ───────────────────────────────────
# On unless set to false. claude-audit reads the switch from this process's
# environment (/proc/1/environ via tini), which only the container settings
# set. Every start says in the audit log whether it is on or off (guardian log
# and syslog, when the guardian is up), and a stop says so too, so a gap in
# the log has a visible reason.
audit_notice() {
  jq -cn --arg t "$1" '{hook_event_name: "ConfigChange", source: "container", file_path: $t}' \
    | claude-audit --notice >/dev/null 2>&1 || true
}
case "${AUDIT_LOG:-true}" in
  false|False|FALSE|no|off|0)
    audit_notice "audit log switched off (Audit Log = false in the container settings); tool calls are not logged until it is set to true"
    echo "Audit log: off (Audit Log = false in the container settings)." ;;
  *)
    audit_notice "audit log on (container start)"
    echo "Audit log: on." ;;
esac

# ── Generate / refresh CLAUDE.md ─────────────────────────────────────────────
/usr/local/bin/generate-claude-md.sh

# The guardian may come up later (boot order, a restart). Then rewrite
# CLAUDE.md once it is reachable, so it does not keep saying "no Docker
# access". Checking for a socket file in RAM every 5 s costs nothing and
# touches no disk.
if [ "$DOCKER_MODE" = none ]; then
  case "${DOCKER_HOST:-}" in
    unix://*)
      ( while [ "$(docker-mode)" = none ]; do sleep 5; done
        if /usr/local/bin/generate-claude-md.sh >/dev/null; then
          echo "Docker: the guardian is reachable now; CLAUDE.md refreshed."
        else
          echo "Docker: the guardian is reachable now, but CLAUDE.md could not be refreshed."
        fi ) & ;;
  esac
fi

# ── Build the claude launch arguments ────────────────────────────────────────
ARGS=()
[ "$CONTINUE" = "true" ] && ARGS+=(--continue)
# Remote Control needs a claude.ai login; with an API key it cannot start.
# REMOTE_CONTROL_NAME=off disables it explicitly.
REMOTE_CONTROL=false
if [ -n "${ANTHROPIC_API_KEY:-}" ]; then
  echo "ANTHROPIC_API_KEY is set: Remote Control disabled (requires a claude.ai login)."
elif [ -n "$RC_NAME" ] && [ "$RC_NAME" != "off" ]; then
  ARGS+=(--remote-control "$RC_NAME")
  REMOTE_CONTROL=true
fi

# ── Start tmux with Claude inside ────────────────────────────────────────────
# "=" makes tmux match the session name exactly instead of by prefix. For
# pane targets (send-keys) the session must end with ":" or tmux reads the
# whole string as a pane name.
if ! tmux has-session -t "=$SESSION" 2>/dev/null; then
  tmux new-session -d -s "$SESSION" -c /workspace
  # Small delay so tmux is fully ready before sending keys
  sleep 0.3
  # claude-session restarts claude if it exits; %q keeps names with spaces intact.
  tmux send-keys -t "=$SESSION:" "clear; $(printf '%q ' claude-session "${ARGS[@]}")" C-m
fi

echo "Claude Unraid Manager is running."
echo "  Attach: docker exec -it \$(hostname) tmux attach -t $SESSION"
if [ "$REMOTE_CONTROL" = true ]; then
  echo "  Remote: open the Claude app and look for '$RC_NAME'"
else
  echo "  Remote: Remote Control is disabled"
fi
# A claude.ai login leaves .credentials.json and an oauthAccount entry in .claude.json.
if [ -z "${ANTHROPIC_API_KEY:-}" ] && [ ! -f /root/.claude/.credentials.json ] \
   && ! grep -qs oauthAccount /root/.claude.json; then
  echo "  Login:  not logged in yet — attach and complete the login once"
elif [ -f /root/.claude/.credentials.json ]; then
  # A claude.ai login lasts about a month; say when it runs out.
  claude-login --status 2>/dev/null | sed 's/^/  /' || true
fi

# Keep the container alive without burning CPU. On stop, end the tmux server
# first so Claude shuts down cleanly instead of being killed with the container.
shutdown() {
  audit_notice "container stopping"
  tmux kill-server 2>/dev/null || true
  exit 0
}
trap shutdown TERM INT
tail -f /dev/null &
wait $!
