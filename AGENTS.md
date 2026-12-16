# claude-unraid-manager

Public repo on GitHub; strangers open issues, so write issue and PR text for outsiders (the global public-repo rule applies).

## Check

`make check` (`make lint` runs shellcheck over every script, `make test` runs `tests/run.sh`; no Docker or Unraid needed, a fake `docker` stands in). CI runs the same `make check`. A new script goes into `SCRIPTS` in the `Makefile` and the `Dockerfile` COPY line; adding it there is part of creating the script and needs no separate OK. CI also builds the image, smoke-tests it and runs `tests/proxy-acceptance.sh` (needs Docker; it starts the guardian from the built image), so leave those to CI.

## Two roles, one image

The same image runs as the manager (default `CMD`, `entrypoint.sh`) and as the guardian (the Unraid template overrides the command with `/usr/local/bin/guardian`). Some scripts tie the two roles together: `healthcheck` runs in both, `guardian-watch` compares the files in its `HASHED` list with the guardian's own copies, and `guardian-audit` parses the lines `claude-audit` writes. A change to one of them affects both roles: check both paths.

## Guard and managed settings

`claude-guard` and `managed-settings.json` are the product's safety guardrails for the in-container Claude (`docs/security.md` says what they do and do not stop). A change there needs new or extended cases in `tests/run.sh` and the code review at `high`, and the rule summaries in `claude-md/base.md` and `docs/security.md` change with it.

## Files for the in-container Claude

`generate-claude-md.sh` builds a CLAUDE.md at container start from `claude-md/base.md` plus `claude-md/snippets/`, into `/workspace/CLAUDE.md` inside the container. Edit those sources for what the in-container Claude is told; never the repo-root `CLAUDE.md`/`AGENTS.md`. `settings.json` and `managed-settings.json` are that Claude's settings too, not settings for agents working on this repo.

## Releases

A release adds an entry to the `<Changes>` section of both `unraid-template.xml` and `unraid-template-guardian.xml`; a `v*` tag makes CI publish the image. Unraid installs the templates from the separate repo `mygrexit/unraid-templates` (their `TemplateURL`), so both files are then copied there unchanged, merged only once the image is published.

## Exceptions from the repo conventions

- The image runs as root, no `USER`: both roles use the root-owned Docker socket or the guardian's sockets, and the guardian enters the host's namespaces for its scan.
- Logs are plain text lines, not JSON: the audit log goes to the Unraid syslog and the container log, where people read it.
- A moving tag is what gets installed: the Unraid templates pull `:beta`, because that is how Unraid updates containers. CI tags releases only by version, `beta` and `latest`, no commit tag: every release image comes from a `v*` tag, which already names its commit (a manual `test-<branch>` image is only for trying a branch on Unraid).
- The check leaves out what needs Docker (see Check): the agent's box has no container runtime.
- The scripts sit flat in the repo root, not in `bin/`: the `Dockerfile` copies them flat into `/usr/local/bin`, and moving them would touch the Dockerfile, CI and every test for no gain.
- `shellcheck` is not pinned: CI uses the runner's version, so a new release can bring new warnings to fix.
- No `docs/adr/`: the decisions and their reasons live in `docs/security.md` and `docs/hardening-ideas.md`.
