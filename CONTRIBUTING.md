# Contributing

Bug reports and ideas go into the [issues](https://github.com/mygrexit/claude-unraid-manager/issues). Before a pull request, run the check in [AGENTS.md](AGENTS.md#check); CI runs it again, then builds and smoke-tests the image.

## Standards

- Bash only, clean under `shellcheck`. Enforced by CI.
- Every change to `claude-guard` or `managed-settings.json` comes with new or changed cases in `tests/run.sh`, and the rule summaries in `claude-md/base.md` and `docs/security.md` change with it.
- Every change to the guardian's Docker allowlist comes with cases in `tests/proxy-acceptance.sh`.
- Examples, tests and docs use placeholders (`server-a`, `192.0.2.10`, `/mnt/user/example`), never real host names or addresses.

## Error classes

| Class | What goes wrong | What prevents it |
|---|---|---|
| Guard fails open | an error inside `claude-guard` lets a command through | any failure exits 1, and the hook is registered with `onFailure: "block"`; `tests/run.sh` |
| Docker call past the guardian | Claude reaches a Docker API call that is not on the allowlist | the guardian's allowlist; `tests/proxy-acceptance.sh` in CI |
| Settings change a safety answer | an `env` entry in a Claude settings file changes what `boot-mode` or `claude-audit` decide | the installed scripts ignore those variables (`MOUNTINFO`, `CLAUDE_AUDIT_SINK`); the image smoke test in CI |
| Script missing from the image or the lint | a new script is not in the `Dockerfile` COPY line or the shellcheck list | review only (the AGENTS.md check rule); the smoke test catches a missing script that it calls |
