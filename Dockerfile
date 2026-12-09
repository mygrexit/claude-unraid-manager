# ── the guardian's Docker API filter ─────────────────────────────────────────
# wollomatic/socket-proxy, a static Go binary, pinned by digest. Dependabot
# proposes updates; the proxy acceptance test checks every one.
FROM ghcr.io/wollomatic/socket-proxy:1.14.0@sha256:b9e5b7e320287ea329229c9cbe9c2f78492befe408c4510c6c76cd897696fa88 AS socket-proxy

# ── build: fetch the Claude Code native binary via npm ───────────────────────
# The npm package's postinstall copies the platform binary over bin/claude.exe;
# `claude` then execs it directly and no Node.js process stays resident. Only
# that one file is carried into the runtime image.
FROM node:22-bookworm-slim AS build

# Pin the Claude Code version so every image is reproducible.
# Bump this (and rebuild) to update Claude Code.
ARG CLAUDE_CODE_VERSION=2.1.296

RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && cp -L "$(readlink -f /usr/local/bin/claude)" /claude \
    && chmod 0755 /claude \
    && /claude --version

# ── runtime ──────────────────────────────────────────────────────────────────
# No Node.js in the runtime image: Claude Code runs natively. MCP servers that
# are started through `npx` therefore do not work inside this container.
FROM debian:bookworm-slim

COPY --from=build /claude /usr/local/bin/claude

# Docker CLI only (Debian's docker.io would pull in dockerd, containerd, runc).
# The real CLI sits behind a small wrapper (docker-wrapper → /usr/local/bin/docker)
# that picks the guardian or the raw socket from the mounts.
COPY --from=docker:28-cli /usr/local/bin/docker /usr/local/libexec/docker-cli
COPY --from=socket-proxy /socket-proxy /usr/local/bin/socket-proxy

RUN apt-get update && apt-get install -y --no-install-recommends \
      tini tmux git curl ca-certificates openssh-client \
      ripgrep jq procps socat \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Ship the base CLAUDE.md, snippets, generator and helpers inside the image.
COPY claude-md/            /usr/local/share/claude-unraid-manager/claude-md/
COPY host-scan.sh          /usr/local/share/claude-unraid-manager/host-scan.sh
COPY tmux.conf             /usr/local/share/claude-unraid-manager/tmux.conf
# Interactive shells (Console button, docker exec -it ... bash) attach to the
# Claude session. System-wide so it applies regardless of the persisted home.
COPY bashrc                /usr/local/share/claude-unraid-manager/bashrc
RUN printf '\n' >> /etc/bash.bashrc && cat /usr/local/share/claude-unraid-manager/bashrc >> /etc/bash.bashrc
COPY settings.json         /usr/local/share/claude-unraid-manager/settings.json
# The guard and the audit log as managed policy: Claude Code applies it above
# every user setting, and an update restores it. The same hooks are in
# settings.json, for a login whose organisation replaces this file.
COPY managed-settings.json /etc/claude-code/managed-settings.json
COPY docker-wrapper /usr/local/bin/docker
COPY entrypoint.sh generate-claude-md.sh host boot-mode docker-mode docker-env logs claude-guard claude-audit claude-session claude-settings-merge claude-login host-status guardian guardian-scan guardian-audit guardian-watch healthcheck /usr/local/bin/
RUN chmod +x /usr/local/bin/docker /usr/local/bin/entrypoint.sh /usr/local/bin/generate-claude-md.sh \
             /usr/local/bin/host /usr/local/bin/boot-mode /usr/local/bin/docker-mode /usr/local/bin/logs /usr/local/bin/claude-guard /usr/local/bin/claude-audit \
             /usr/local/bin/claude-session /usr/local/bin/claude-settings-merge \
             /usr/local/bin/claude-login /usr/local/bin/host-status \
             /usr/local/bin/guardian /usr/local/bin/guardian-scan /usr/local/bin/guardian-audit /usr/local/bin/guardian-watch /usr/local/bin/healthcheck

# IS_SANDBOX is deliberately not set: it only serves to allow
# --dangerously-skip-permissions as root, which this image does not support.
ENV DISABLE_AUTOUPDATER=1 \
    TERM=xterm-256color \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

WORKDIR /workspace

# The same image runs as claude-unraid-manager and as its guardian
# (`guardian`); the check knows both.
# The start period covers a first host scan that spins up sleeping disks.
HEALTHCHECK --interval=30s --timeout=5s --start-period=300s --retries=3 \
  CMD ["/usr/local/bin/healthcheck"]

LABEL org.opencontainers.image.source="https://github.com/mygrexit/claude-unraid-manager" \
      org.opencontainers.image.description="Claude Code as an Unraid system manager" \
      org.opencontainers.image.licenses="MIT"

# -s: tini registers as child subreaper. The guardian runs with --pid=host,
# where tini is not PID 1; without it, orphaned scan processes would be
# reparented to the host's init instead of being reaped here. Harmless as PID 1.
ENTRYPOINT ["/usr/bin/tini", "-s", "--"]
CMD ["/usr/local/bin/entrypoint.sh"]
