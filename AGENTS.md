# claude-unraid-manager

Shell scripts and one Docker image that run Claude Code as an Unraid system manager. Public repo on GitHub; strangers open issues, so write issue and PR text for outsiders and keep host names, IPs and personal names out (the global public-repo rule applies).

## Check

`bash tests/run.sh` (no Docker or Unraid needed; a fake `docker` stands in; needs socat, flock, perl, python3, tmux, jq, logger). CI (`.github/workflows/docker-publish.yml`) runs `shellcheck` over every script (the file list is in the workflow: add a new script there, and to the `Dockerfile` COPY line), then `tests/run.sh`, then builds the image and smoke-tests it. `tests/proxy-acceptance.sh` needs a real guardian; run it only when asked.

## Two roles, one image

The same image runs as the manager (default `CMD`, `entrypoint.sh`) and as the guardian (the Unraid template overrides the command with `/usr/local/bin/guardian`; it holds the real Docker socket and runs `--pid=host`). A change to a shared script (`docker-env`, `docker-mode`, `healthcheck`, `claude-guard`, `claude-audit`) affects both roles: check both paths.

## Two different CLAUDE.md files

- `/CLAUDE.md` (this repo's agent file) is for agents working on this repo.
- `generate-claude-md.sh` builds a different CLAUDE.md at container start from `claude-md/base.md` plus `claude-md/snippets/`, into `/workspace/CLAUDE.md` inside the container (tests redirect it with `CLAUDE_MD_DEST`). Edit those sources for what the in-container Claude is told; never this file.
- The root `.gitignore` lists `CLAUDE.md`, so the root file is tracked only because it was added with `git add -f`; edit it normally, but a fresh copy of it needs `-f` again.
