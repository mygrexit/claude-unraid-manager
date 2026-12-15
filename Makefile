# The same commands locally and in CI. `check` runs what CI runs without Docker;
# the image build, its smoke test and tests/proxy-acceptance.sh run only in CI.
SCRIPTS := entrypoint.sh generate-claude-md.sh host boot-mode docker-mode logs claude-guard claude-audit \
	claude-session claude-settings-merge claude-login host-status guardian guardian-scan guardian-audit \
	guardian-watch healthcheck docker-env docker-wrapper bashrc host-scan.sh tests/run.sh tests/proxy-acceptance.sh

.PHONY: check lint test

check: lint test

lint:
	shellcheck -x -s bash $(SCRIPTS)

test:
	bash tests/run.sh
