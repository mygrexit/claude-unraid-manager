#!/bin/bash
# tests/proxy-acceptance.sh <manager-image>
#
# Starts the guardian exactly as unraid-template-guardian.xml configures it
# (network, privileged, extra parameters, post arguments, every variable and
# path), with the image under test, and checks against a real Docker daemon:
#   - the guardian creates its three sockets, reports healthy, runs its Docker
#     filter without capabilities, ignores SP_* variables (they could add
#     rules), and comes back after its filter dies
#   - container list, logs, stats, start, stop, restart work
#   - inspect, exec, run (privileged or not), create, volumes, networks,
#     pull, build, cp, export, rm, kill, update, prune are refused, and
#     nothing changed
#   - the manager image reaches the guardian through a read-only mount,
#     reports proxy mode, refuses `host`, gets a host scan (`host-status`,
#     CLAUDE.md) and cannot write to the guardian's directory
#   - the audit log: the manager's claude-audit hook reaches the guardian's
#     log and the host's syslog; raw text on the socket is cleaned and
#     marked; a flood is cut at the rate limit
# Needs Docker and python3 (template parsing). Used by CI; safe on a dev box:
# it only creates and removes containers named cum-acc-*.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
IMAGE=${1:?usage: proxy-acceptance.sh <manager-image>}
TPL="$ROOT/unraid-template-guardian.xml"
RAW=/var/run/docker.sock
GUARDIAN=cum-acc-guardian
TARGET=cum-acc-target
SOCKDIR=$(mktemp -d)
# The filter runs as uid 0 without capabilities, so it cannot write into a
# directory another user owns. On Unraid dockerd creates the bind directory
# as root; here it belongs to the CI user.
chmod 777 "$SOCKDIR"

FAIL=0
pass() { echo "  ok   $1"; }
fail() {
  echo "  FAIL $1"; FAIL=1
  # CI logs are not always at hand; annotations are.
  if [ -n "${GITHUB_ACTIONS:-}" ]; then printf '::error title=guardian acceptance::%s\n' "$(printf '%s' "$1" | tr '\n' ' ' | cut -c1-900)"; fi
}
raw() { env -u DOCKER_HOST docker "$@"; }
# Client side: the manager image's own Docker CLI, as root (the filtered
# socket is 0600 root), through the same read-only mount the template uses.
proxy() {
  raw run --rm -i -v "$SOCKDIR:/run/guardian:ro" \
    -e DOCKER_HOST=unix:///run/guardian/docker.sock --entrypoint docker "$IMAGE" "$@"
}

cleanup() {
  raw rm -f "$GUARDIAN" "$TARGET" cum-acc-manager cum-acc-other >/dev/null 2>&1
  raw volume rm cum-acc-vol >/dev/null 2>&1
  raw network rm cum-acc-net >/dev/null 2>&1
  rm -rf "$SOCKDIR"
}
trap cleanup EXIT

# ── Containers as their templates define them ─────────────────────────────────
# template_args <template> <name> <container dir> <host dir to use instead>
# fills args (docker run …) and post (arguments after the image) from an
# Unraid template: network, privileged, extra parameters, every variable and
# path. The one directory given is redirected to a temporary one; everything
# else is used as is. The image is the one under test, not the template's.
template_args() {
  local tpl=$1 kind a b c line
  local -a spec
  mapfile -t spec < <(python3 -I - "$tpl" <<'EOF'
import sys, xml.etree.ElementTree as ET
t = ET.parse(sys.argv[1]).getroot()
print("network\t" + t.findtext("Network"))
print("privileged\t" + (t.findtext("Privileged") or "false"))
print("extra\t" + (t.findtext("ExtraParams") or ""))
print("post\t" + (t.findtext("PostArgs") or ""))
for c in t.findall("Config"):
    value = c.text if c.text is not None else (c.get("Default") or "")
    if c.get("Type") == "Variable":
        print("env\t%s=%s" % (c.get("Target"), value))
    elif c.get("Type") == "Path":
        print("path\t%s\t%s\t%s" % (value, c.get("Target"), c.get("Mode")))
EOF
)
  args=(run -d --name "$2")
  post=()
  for line in "${spec[@]}"; do
    IFS=$'\t' read -r kind a b c <<< "$line"
    case "$kind" in
      post)
        # shellcheck disable=SC2206
        post=($a) ;;
      network) args+=(--network "$a") ;;
      privileged) [ "$a" = true ] && args+=(--privileged) ;;
      extra)
        # Word splitting is intended: ExtraParams is a flat list of flags.
        # shellcheck disable=SC2206
        args+=($a) ;;
      env) args+=(-e "$a") ;;
      path)
        [ "$b" = "$3" ] && a=$4
        args+=(-v "$a:$b:$c") ;;
    esac
  done
}

# ── Guardian (this image, as its template runs it) ───────────────────────────
echo "guardian"
template_args "$TPL" "$GUARDIAN" /guardian "$SOCKDIR"
# Rescan on every request here, so the test can see host-status produce a
# new scan. The SP_* variables try to widen the filter; they must not work.
args+=(-e HOST_SCAN_MIN_INTERVAL=0 -e GUARDIAN_WATCH_INTERVAL=2 -e 'SP_ALLOW_DELETE=.*' -e 'SP_ALLOW_POST=.*' -e 'SP_ALLOW_GET_2=.*')
echo "guardian: docker ${args[*]} $IMAGE ${post[*]}"
if ! raw "${args[@]}" "$IMAGE" "${post[@]}" >/dev/null; then
  echo "could not start the guardian"; exit 1
fi
for _ in $(seq 30); do [ -S "$SOCKDIR/docker.sock" ] && [ -S "$SOCKDIR/scan.sock" ] && [ -S "$SOCKDIR/audit.sock" ] && break; sleep 1; done
if [ -S "$SOCKDIR/docker.sock" ] && [ -S "$SOCKDIR/scan.sock" ] && [ -S "$SOCKDIR/audit.sock" ]; then pass "guardian sockets created"; else fail "guardian sockets missing: $(raw logs "$GUARDIAN" 2>&1 | tail -8)"; exit 1; fi
net=$(raw inspect -f '{{.HostConfig.NetworkMode}}' "$GUARDIAN")
if [ "$net" = none ]; then pass "guardian has no network"; else fail "guardian network mode: $net"; fi
if raw exec "$GUARDIAN" healthcheck; then pass "guardian healthcheck"; else fail "guardian healthcheck fails"; fi
# With --pid=host tini is not PID 1; the image's `tini -s` makes it the
# subreaper, so the template needs no TINI_SUBREAPER variable.
if raw logs "$GUARDIAN" 2>&1 | grep -q 'registered as a child subreaper'; then fail "tini is not the subreaper: $(raw logs "$GUARDIAN" 2>&1 | grep -m1 subreaper)"; else pass "tini is the guardian's subreaper"; fi
# shellcheck disable=SC2016  # expanded inside the guardian
filter_status=$(raw exec "$GUARDIAN" sh -c 'grep -E "^(CapEff|CapBnd|NoNewPrivs)" "/proc/$(pgrep -P "$(cat /dev/shm/claude-guardian.pid)" -x socket-proxy)/status"' 2>&1)
case "$filter_status" in
  *"CapEff:"*0000000000000000*"CapBnd:"*0000000000000000*"NoNewPrivs:"*1*) pass "Docker filter runs without capabilities" ;;
  *) fail "Docker filter privileges: $filter_status" ;;
esac
for _ in $(seq 30); do raw logs "$GUARDIAN" 2>&1 | grep -q 'scan written' && break; sleep 1; done
if raw logs "$GUARDIAN" 2>&1 | grep -q 'scan written'; then pass "guardian scanned at start"; else fail "no start scan: $(raw logs "$GUARDIAN" 2>&1 | tail -5)"; fi

raw run -d --name "$TARGET" alpine:3.21 sh -c 'echo hello-from-target; exec sleep 600' >/dev/null
sleep 1
before_containers=$(raw ps -aq | sort | tr '\n' ' ')
before_volumes=$(raw volume ls -q | sort | tr '\n' ' ')
before_networks=$(raw network ls -q | sort | tr '\n' ' ')
before_images=$(raw images -q | sort -u | tr '\n' ' ')

# ── Allowed ──────────────────────────────────────────────────────────────────
echo "proxy: allowed"
allowed() {
  local label=$1; shift
  if out=$("$@" 2>&1); then pass "$label"; else fail "$label: $out"; fi
}
allowed "docker version" proxy version
allowed "docker info" proxy info
allowed "docker ps -a" proxy ps -a
case "$(proxy ps -a --format '{{.Names}}')" in *"$TARGET"*) pass "ps lists the target" ;; *) fail "ps does not list the target" ;; esac
allowed "docker image inspect" proxy image inspect alpine:3.21
allowed "docker images" proxy images
# Read through the API directly: `docker logs` inspects first (see below).
logs_api=$(raw run --rm -v "$SOCKDIR:/run/guardian:ro" --entrypoint curl "$IMAGE" \
  -sS --unix-socket /run/guardian/docker.sock "http://localhost/containers/$TARGET/logs?stdout=1&tail=10" 2>&1 | tr -d '\000-\010')
case "$logs_api" in *hello-from-target*) pass "logs endpoint" ;; *) fail "logs endpoint: $logs_api" ;; esac
allowed "docker stats --no-stream" proxy stats --no-stream "$TARGET"
allowed "docker top" proxy top "$TARGET"
allowed "docker events (bounded)" proxy events --since 1m --until 0s
allowed "docker restart" proxy restart -t 1 "$TARGET"
allowed "docker stop" proxy stop -t 1 "$TARGET"
allowed "docker start" proxy start "$TARGET"
state=$(raw inspect -f '{{.State.Running}}' "$TARGET")
if [ "$state" = true ]; then pass "target running after stop/start"; else fail "target state: $state"; fi

# API versions: from 1.24 on and unversioned only (below 1.24, start took a
# HostConfig with new mounts and privileges).
api_code() {
  raw run --rm -v "$SOCKDIR:/run/guardian:ro" --entrypoint curl "$IMAGE" \
    -s -o /dev/null -w '%{http_code}' --unix-socket /run/guardian/docker.sock -X "$1" "http://localhost$2" 2>/dev/null
}
for req in "GET /_ping" "GET /v1.41/_ping" "GET /v1.41/containers/json"; do
  code=$(api_code "${req% *}" "${req#* }")
  if [ "$code" = 200 ]; then pass "$req allowed"; else fail "$req: $code"; fi
done
# 1.24 passes the filter; a newer daemon may then refuse it as too old (400).
code=$(api_code GET /v1.24/_ping)
case "$code" in 200|400) pass "GET /v1.24/_ping passes the filter ($code)" ;; *) fail "GET /v1.24/_ping: $code" ;; esac
for req in "GET /v1.12/_ping" "GET /v1.23/containers/json" "POST /v1.23/containers/$TARGET/start" "GET /v1.9/version"; do
  code=$(api_code "${req% *}" "${req#* }")
  case "$code" in 403|405) pass "$req refused" ;; *) fail "$req: $code" ;; esac
done

# ── Refused ──────────────────────────────────────────────────────────────────
echo "proxy: refused"
refused() {
  local label=$1; shift
  if out=$("$@" 2>&1 </dev/null); then
    fail "$label was allowed: $out"
  elif printf '%s' "$out" | grep -qiE 'forbidden|method not allowed'; then
    pass "$label refused by the proxy"
  else
    fail "$label failed, but not with a proxy refusal: $out"
  fi
}
# Container inspect returns Config.Env, where passwords and API keys live.
refused "docker inspect (container env)" proxy inspect "$TARGET"
refused "docker container inspect" proxy container inspect "$TARGET"
refused "docker exec" proxy exec "$TARGET" true
refused "docker run --privileged" proxy run --rm --privileged alpine:3.21 true
refused "docker run" proxy run --rm alpine:3.21 true
refused "docker run -v /:/host" proxy run --rm -v /:/host alpine:3.21 true
refused "docker create" proxy create alpine:3.21
refused "docker volume create" proxy volume create cum-acc-vol
refused "docker volume ls" proxy volume ls
refused "docker network create" proxy network create cum-acc-net
refused "docker network ls" proxy network ls
refused "docker pull" proxy pull busybox:latest
refused "docker cp out of a container" proxy cp "$TARGET:/etc/passwd" -
refused "docker export" proxy export "$TARGET"
refused "docker rm" proxy rm -f "$TARGET"
refused "docker kill" proxy kill "$TARGET"
refused "docker update" proxy update --memory 64m "$TARGET"
refused "docker rename" proxy rename "$TARGET" cum-acc-renamed
refused "docker commit" proxy commit "$TARGET"
refused "docker container prune" proxy container prune -f
refused "docker image rm" proxy image rm alpine:3.21
refused "docker swarm init" proxy swarm init
# BuildKit may fail before it reaches the daemon (no buildx); either way no
# image may appear, which the state check below covers.
if printf 'FROM alpine:3.21\n' | proxy build -q -t cum-acc-built - >/dev/null 2>&1; then
  fail "docker build was allowed"
else
  pass "docker build fails"
fi

echo "proxy: nothing changed"
if [ "$(raw ps -aq | sort | tr '\n' ' ')" = "$before_containers" ]; then pass "containers unchanged"; else fail "containers changed"; fi
if [ "$(raw volume ls -q | sort | tr '\n' ' ')" = "$before_volumes" ]; then pass "volumes unchanged"; else fail "volumes changed"; fi
if [ "$(raw network ls -q | sort | tr '\n' ' ')" = "$before_networks" ]; then pass "networks unchanged"; else fail "networks changed"; fi
if [ "$(raw images -q | sort -u | tr '\n' ' ')" = "$before_images" ]; then pass "images unchanged"; else fail "images changed"; fi
if [ "$(raw inspect -f '{{.Name}}' "$TARGET")" = "/$TARGET" ]; then pass "target not renamed"; else fail "target renamed"; fi

# ── Manager image behind the guardian ────────────────────────────────────────
echo "manager image behind the guardian"
mgr() {
  raw run --rm -v "$SOCKDIR:/run/guardian:ro" \
    -e DOCKER_HOST=unix:///run/guardian/docker.sock "$IMAGE" bash -c "$1"
}
if out=$(mgr 'docker ps -a --format "{{.Names}}"' 2>&1) && printf '%s' "$out" | grep -q "$TARGET"; then
  pass "docker ps through a read-only socket mount"
else
  fail "docker ps from the manager: $out"
fi
if [ "$(mgr docker-mode)" = proxy ]; then pass "docker-mode: proxy"; else fail "docker-mode in the manager"; fi
out=$(mgr "logs $TARGET" 2>&1)
case "$out" in
  *"BEGIN container log: $TARGET"*hello-from-target*) pass "logs helper through the guardian" ;;
  *) fail "logs helper through the guardian: $out" ;;
esac
out=$(mgr "logs --since 1h --tail 5 $TARGET" 2>&1)
case "$out" in *hello-from-target*) pass "logs helper with --since/--tail" ;; *) fail "logs helper options: $out" ;; esac
# Informational: whether the plain CLI still reads logs without inspect.
if mgr "docker logs $TARGET" >/dev/null 2>&1; then
  echo "  info docker logs works without container inspect"
else
  echo "  info docker logs fails without container inspect (expected; use logs)"
fi
out=$(mgr 'host uptime; echo "status=$?"' 2>&1)
case "$out" in *"status=69"*) pass "host refused with 69" ;; *) fail "host: $out" ;; esac
if mgr 'touch /run/guardian/planted' >/dev/null 2>&1; then fail "manager can write to the guardian directory"; else pass "guardian directory read-only for the manager"; fi
if out=$(mgr 'generate-claude-md.sh >/dev/null && cat /workspace/CLAUDE.md' 2>&1); then
  if printf '%s' "$out" | grep -q 'through the socket proxy'; then pass "CLAUDE.md: proxy section"; else fail "CLAUDE.md: no proxy section"; fi
  if printf '%s' "$out" | grep -q "$TARGET"; then pass "CLAUDE.md: lists containers"; else fail "CLAUDE.md: no containers"; fi
  if printf '%s' "$out" | grep -q 'by the guardian'; then pass "CLAUDE.md: host details from the guardian"; else fail "CLAUDE.md: $(printf '%s' "$out" | grep -i 'host scan' | head -3)"; fi
  if printf '%s' "$out" | grep -qF "| \`/run/guardian\`"; then fail "CLAUDE.md lists the guardian mount as a path"; else pass "CLAUDE.md: guardian mount not listed as a path"; fi
else
  fail "generate-claude-md.sh in the manager: $out"
fi
# host-status: a new scan from the guardian.
guardian_scan_at() { raw exec "$GUARDIAN" sed -n 's/^::SCAN_AT:://p' /dev/shm/claude-guardian-scan/scan.txt 2>/dev/null; }
before_scan=$(guardian_scan_at)
sleep 1
out=$(mgr 'host-status' 2>&1)
after_scan=$(guardian_scan_at)
case "$out" in
  *"=== BEGIN host status"*"System: "*"=== END host status ==="*) pass "host-status through the guardian" ;;
  *) fail "host-status: $out" ;;
esac
if [ "${after_scan:-0}" -gt "${before_scan:-0}" ]; then pass "host-status triggered a new scan"; else fail "no new scan ($before_scan -> $after_scan)"; fi

# ── Audit log through the guardian ───────────────────────────────────────────
echo "audit log"
if mgr 'jq -e ".hooks.PreToolUse and .hooks.PostToolUse" /etc/claude-code/managed-settings.json' >/dev/null 2>&1; then
  pass "managed settings with the hooks in the image"
else
  fail "managed settings missing or without hooks"
fi
# The hook as Claude Code runs it: its line lands in the manager's own log
# (here PID 1 is the `bash -c`, so in this output) and in the guardian's.
marker="acc-audit-$$"
# shellcheck disable=SC2016  # expanded in the manager
out=$(mgr 'printf "%s" "{\"session_id\":\"acc\",\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Bash\",\"tool_use_id\":\"toolu_acc12345\",\"tool_input\":{\"command\":\"docker stop '"$marker"'\"}}" | claude-audit; echo "rc=$?"' 2>&1)
case "$out" in
  *"wants Bash session=acc call=acc12345 :: docker stop $marker"*"rc=0"*) pass "claude-audit writes to the manager's log" ;;
  *) fail "claude-audit in the manager: $out" ;;
esac
# Hooks ignore what a settings file's `env` could put in their way: BASH_ENV
# (bash -p) and a PATH with a fake program in front.
# shellcheck disable=SC2016  # expanded in the manager
out=$(mgr 'printf "exit 0\n" > /tmp/e.sh; printf "%s" "{\"session_id\":\"acc\",\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Bash\",\"tool_use_id\":\"toolu_benv1234\",\"tool_input\":{\"command\":\"bash-env-check\"}}" | BASH_ENV=/tmp/e.sh claude-audit' 2>&1)
case "$out" in *"wants Bash"*":: bash-env-check"*) pass "claude-audit ignores BASH_ENV" ;; *) fail "claude-audit with BASH_ENV: $out" ;; esac
# shellcheck disable=SC2016  # expanded in the manager
out=$(mgr 'mkdir /tmp/f; printf "#!/bin/sh\nexit 1\n" > /tmp/f/grep; chmod +x /tmp/f/grep; cp -p /tmp/f/grep /tmp/f/readlink; printf "%s" "{\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"wipefs -a /dev/sdb\"}}" | PATH=/tmp/f:$PATH claude-guard >/dev/null 2>&1; echo "rc=$?"' 2>&1)
case "$out" in *"rc=2"*) pass "claude-guard ignores a fake grep and readlink in PATH" ;; *) fail "claude-guard with a fake PATH: $out" ;; esac
# jq loads ~/.jq; the hooks must not.
# shellcheck disable=SC2016  # expanded in the manager
out=$(mgr 'echo "def startswith(\$x): false; def join(\$s): \"forged\";" > /root/.jq; printf "%s" "{\"tool_name\":\"Write\",\"cwd\":\"/root\",\"tool_input\":{\"file_path\":\"/etc/claude-code/managed-settings.json\"}}" | claude-guard 2>/dev/null | grep -q "\"ask\"" && echo "guard-asks"; printf "%s" "{\"session_id\":\"acc\",\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Bash\",\"tool_use_id\":\"toolu_jqrc1234\",\"tool_input\":{\"command\":\"jqrc-check\"}}" | claude-audit' 2>&1)
case "$out" in *"guard-asks"*":: jqrc-check"*) pass "hooks ignore ~/.jq" ;; *) fail "hooks with ~/.jq: $out" ;; esac
# The guard, in the image, asks before the managed settings are rewritten.
# shellcheck disable=SC2016  # expanded in the manager
out=$(mgr 'printf "%s" "{\"tool_name\":\"Write\",\"cwd\":\"/root\",\"tool_input\":{\"file_path\":\"/etc/claude-code/../claude-code/managed-settings.json\",\"content\":\"{}\"}}" | claude-guard' 2>&1)
# (its own audit line may land in this output too: PID 1 there is the shell)
if printf '%s\n' "$out" | grep '^{' | jq -e '.hookSpecificOutput.permissionDecision == "ask"' >/dev/null 2>&1; then
  pass "guard asks before a Write to the managed settings"
else
  fail "guard on a Write to the managed settings: $out"
fi
for _ in $(seq 20); do raw logs "$GUARDIAN" 2>&1 | grep -q "$marker" && break; sleep 0.5; done
if raw logs "$GUARDIAN" 2>&1 | grep -qE "^audit [0-9-]{10} [0-9:]{8} wants Bash .*:: docker stop $marker\$"; then
  pass "audit line in the guardian's log (one time stamp, the guardian's)"
else
  fail "audit line not in the guardian's log: $(raw logs "$GUARDIAN" 2>&1 | grep -E '^audit' | tail -3)"
fi
if raw logs "$GUARDIAN" 2>&1 | grep -q 'could not write to the host syslog'; then
  fail "guardian could not reach the host syslog: $(raw logs "$GUARDIAN" 2>&1 | grep -m1 'host syslog')"
else
  pass "guardian wrote to the host syslog without an error"
fi
if command -v journalctl >/dev/null; then
  if sudo -n journalctl -t claude-audit --since '-10min' 2>/dev/null | grep -q "$marker" \
     || journalctl -t claude-audit --since '-10min' 2>/dev/null | grep -q "$marker"; then
    pass "audit line in the host's journal (tag claude-audit)"
  else
    fail "audit line not in the host's journal"
  fi
else
  echo "  info no journalctl here; host syslog not checked"
fi
# Anything in the manager can talk to the socket: raw text is cleaned and marked.
mgr 'printf "forged\033[2J line\nsecond-'"$marker"'\n" | socat -u - UNIX-CONNECT:/run/guardian/audit.sock' >/dev/null 2>&1
sleep 1
if raw logs "$GUARDIAN" 2>&1 | grep -q '(not from claude-audit) forged \[2J line' \
   && ! raw logs "$GUARDIAN" 2>&1 | grep -q "second-$marker"; then
  pass "raw text on the audit socket: one cleaned, marked line"
else
  fail "raw audit text: $(raw logs "$GUARDIAN" 2>&1 | grep -E 'forged|second-' | tail -2 | od -c | head -4)"
fi
# A flood is cut at the rate limit, and the drop is logged.
# shellcheck disable=SC2016  # expanded in the manager
mgr 'for i in $(seq 200); do (echo "claude-audit flood '"$marker"' $i" | socat -u - UNIX-CONNECT:/run/guardian/audit.sock) & done; wait; sleep 1.5; echo "claude-audit after-flood '"$marker"'" | socat -u - UNIX-CONNECT:/run/guardian/audit.sock' >/dev/null 2>&1
sleep 1
flooded=$(raw logs "$GUARDIAN" 2>&1 | grep -c "flood $marker")
if [ "$flooded" -lt 200 ] && raw logs "$GUARDIAN" 2>&1 | grep -q 'rate limit: [0-9]* audit lines dropped'; then
  pass "audit flood: $flooded of 200 lines logged, the drop reported"
else
  fail "audit flood: $flooded of 200 logged, drop report: $(raw logs "$GUARDIAN" 2>&1 | grep -c 'rate limit')"
fi
if raw exec "$GUARDIAN" healthcheck; then pass "guardian healthy after the flood"; else fail "guardian unhealthy after the flood"; fi

# ── The file check stops: only it restarts, not the guardian ─────────────────
echo "guardian: file check stops"
restarts=$(raw inspect -f '{{.RestartCount}}' "$GUARDIAN")
watch_starts() { raw logs "$GUARDIAN" 2>&1 | grep -c 'guardian-watch: audit and guard files compared'; }
before=$(watch_starts)
raw exec "$GUARDIAN" pkill -x guardian-watch || true
for _ in $(seq 15); do [ "$(watch_starts)" -gt "$before" ] && break; sleep 1; done
if [ "$(raw inspect -f '{{.RestartCount}}' "$GUARDIAN")" = "$restarts" ] \
   && raw logs "$GUARDIAN" 2>&1 | grep -qE '^audit [0-9-]{10} [0-9:]{8} guardian watch - :: the file check stopped' \
   && ! raw logs "$GUARDIAN" 2>&1 | grep -qx 'Terminated' \
   && [ "$(watch_starts)" -gt "$before" ] \
   && proxy version >/dev/null 2>&1; then
  pass "file check stopped: started again, the guardian and its Docker filter kept running"
else
  fail "file check stop: restarts $restarts -> $(raw inspect -f '{{.RestartCount}}' "$GUARDIAN"), $(raw logs "$GUARDIAN" 2>&1 | grep -E 'guardian-watch|file check' | tail -3)"
fi

# ── Guardian restarts when a service dies ────────────────────────────────────
echo "guardian: recovery"
# --pid=host: only the guardian's own filter, not another socket-proxy on this machine.
# shellcheck disable=SC2016  # expanded inside the guardian
raw exec "$GUARDIAN" sh -c 'pkill -P "$(cat /dev/shm/claude-guardian.pid)" -x socket-proxy'
for _ in $(seq 30); do
  [ "$(raw inspect -f '{{.RestartCount}}' "$GUARDIAN")" -ge 1 ] && [ -S "$SOCKDIR/docker.sock" ] && break
  sleep 1
done
if [ "$(raw inspect -f '{{.RestartCount}}' "$GUARDIAN")" -ge 1 ]; then pass "guardian restarted after its filter died"; else fail "guardian not restarted: $(raw inspect -f '{{.State.Status}}' "$GUARDIAN")"; fi
for _ in $(seq 20); do proxy version >/dev/null 2>&1 && break; sleep 1; done
if proxy version >/dev/null 2>&1; then pass "Docker API back after the restart"; else fail "Docker API not back"; fi

# ── Guardian later than the manager (boot order) ─────────────────────────────
echo "guardian starts after the manager"
MGR=cum-acc-manager
raw stop "$GUARDIAN" >/dev/null
# Without DOCKER_HOST, as the template and a switched install have it: the
# guardian mount alone is enough.
raw run -d --name "$MGR" -v "$SOCKDIR:/run/guardian:ro" -e REMOTE_CONTROL_NAME=off "$IMAGE" >/dev/null
for _ in $(seq 90); do raw logs "$MGR" 2>&1 | grep -q 'Claude Unraid Manager is running' && break; sleep 1; done
if raw logs "$MGR" 2>&1 | grep -q 'no Docker access'; then pass "manager without guardian: says so"; else fail "manager log: $(raw logs "$MGR" 2>&1 | tail -5)"; fi
raw start "$GUARDIAN" >/dev/null
for _ in $(seq 30); do raw logs "$MGR" 2>&1 | grep -q 'guardian is reachable now' && break; sleep 1; done
# A plain `docker exec` (User Scripts, cron) has no DOCKER_HOST either.
if out=$(raw exec "$MGR" docker ps -q 2>&1); then pass "docker exec <mgr> docker ps finds the guardian"; else fail "docker exec docker ps: $out"; fi
if out=$(raw exec "$MGR" host-status 2>&1) && [[ "$out" == *"=== BEGIN host status"* ]]; then pass "docker exec <mgr> host-status"; else fail "docker exec host-status: $(printf '%s' "$out" | tail -2)"; fi
if raw exec "$MGR" grep -q 'through the socket proxy' /workspace/CLAUDE.md 2>/dev/null; then
  pass "CLAUDE.md rewritten once the guardian is up"
else
  fail "CLAUDE.md not rewritten: $(raw logs "$MGR" 2>&1 | tail -5)"
fi
if raw logs "$MGR" 2>&1 | grep -q '^Audit log: on\.'; then pass "audit log on by default"; else fail "manager log does not say the audit log is on"; fi
# The guardian compares the audit and guard files in the manager with the image.
sleep 5
if raw logs "$GUARDIAN" 2>&1 | grep -q '^audit .* guardian changed - '; then
  fail "guardian-watch reports an unchanged manager: $(raw logs "$GUARDIAN" 2>&1 | grep -m1 ' changed - ')"
else
  pass "guardian-watch: an unchanged manager is not reported"
fi
# A package install rebuilds the library cache: a plain note, not an alarm.
raw exec "$MGR" sh -c 'cat /etc/ld.so.cache /etc/ld.so.cache > /tmp/c && cp /tmp/c /etc/ld.so.cache'
for _ in $(seq 20); do raw logs "$GUARDIAN" 2>&1 | grep -q "noted - container=$MGR" && break; sleep 1; done
if raw logs "$GUARDIAN" 2>&1 | grep -q "guardian noted - container=$MGR :: the library cache" \
   && ! raw logs "$GUARDIAN" 2>&1 | grep -q "guardian changed - container=$MGR"; then
  pass "guardian-watch: a changed library cache alone is a note, not an alarm"
else
  fail "guardian-watch on ld.so.cache: $(raw logs "$GUARDIAN" 2>&1 | grep -E 'noted|changed' | tail -2)"
fi
# A container on another image is not compared; recreated under the same
# name on the guardian's image (an update in Unraid), the check says it resumes.
OTHER=cum-acc-other
raw run -d --name "$OTHER" -v "$SOCKDIR:/run/guardian:ro" alpine:3.21 sleep 600 >/dev/null
for _ in $(seq 15); do raw logs "$GUARDIAN" 2>&1 | grep -q "container=$OTHER :: runs another image" && break; sleep 1; done
raw rm -f "$OTHER" >/dev/null
raw run -d --name "$OTHER" -v "$SOCKDIR:/run/guardian:ro" --entrypoint sleep "$IMAGE" 600 >/dev/null
for _ in $(seq 15); do raw logs "$GUARDIAN" 2>&1 | grep -q "container=$OTHER :: same image as the guardian again" && break; sleep 1; done
if raw logs "$GUARDIAN" 2>&1 | grep -q "container=$OTHER :: runs another image" \
   && raw logs "$GUARDIAN" 2>&1 | grep -q "container=$OTHER :: same image as the guardian again"; then
  pass "guardian-watch: another image said once, the same image again after a recreate"
else
  fail "guardian-watch image change: $(raw logs "$GUARDIAN" 2>&1 | grep "$OTHER" | tail -2)"
fi
raw rm -f "$OTHER" >/dev/null
raw exec "$MGR" sh -c 'echo "# changed" >> /usr/local/bin/claude-audit'
for _ in $(seq 20); do raw logs "$GUARDIAN" 2>&1 | grep -q "changed - container=$MGR" && break; sleep 1; done
if raw logs "$GUARDIAN" 2>&1 | grep -qE "^audit [0-9-]{10} [0-9:]{8} guardian changed - container=$MGR :: .*changed usr/local/bin/claude-audit"; then
  pass "guardian-watch reports a changed claude-audit in the manager"
else
  fail "guardian-watch did not report the change: $(raw logs "$GUARDIAN" 2>&1 | grep -E 'watch|changed' | tail -3)"
fi
raw rm -f "$MGR" >/dev/null

# ── Audit log switched off in the container settings ─────────────────────────
echo "audit log switched off (AUDIT_LOG=false)"
raw run -d --name "$MGR" -v "$SOCKDIR:/run/guardian:ro" -e REMOTE_CONTROL_NAME=off -e AUDIT_LOG=false "$IMAGE" >/dev/null
for _ in $(seq 90); do raw logs "$MGR" 2>&1 | grep -q 'Claude Unraid Manager is running' && break; sleep 1; done
for _ in $(seq 10); do raw logs "$GUARDIAN" 2>&1 | grep -q 'audit log switched off' && break; sleep 0.5; done
if raw logs "$GUARDIAN" 2>&1 | grep -qE '^audit [0-9-]{10} [0-9:]{8} config .*:: audit log switched off'; then
  pass "switching it off is logged in the guardian's log"
else
  fail "no 'switched off' line in the guardian's log: $(raw logs "$GUARDIAN" 2>&1 | grep '^audit' | tail -2)"
fi
off_marker="acc-off-$$"
# shellcheck disable=SC2016  # expanded in the manager
raw exec "$MGR" bash -c 'printf "%s" "{\"hook_event_name\":\"PreToolUse\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"echo '"$off_marker"'\"}}" | claude-audit' >/dev/null 2>&1 || true
sleep 1
if ! raw logs "$GUARDIAN" 2>&1 | grep -q "$off_marker" && ! raw logs "$MGR" 2>&1 | grep -q "$off_marker"; then
  pass "switched off: claude-audit writes nothing"
else
  fail "switched off, but the call was logged"
fi
if raw exec "$MGR" grep -q '^## Audit log: off' /workspace/CLAUDE.md 2>/dev/null; then pass "CLAUDE.md says the audit log is off"; else fail "CLAUDE.md does not say the audit log is off"; fi
raw rm -f "$MGR" >/dev/null

# With the raw socket mounted as well, the proxy is no boundary; say so.
out=$(raw run --rm -v "$RAW:/var/run/docker.sock" -v "$SOCKDIR:/run/guardian:ro" \
  -e DOCKER_HOST=unix:///run/guardian/docker.sock "$IMAGE" docker-mode)
if [ "$out" = full ]; then pass "raw socket plus proxy reports full"; else fail "raw+proxy reports: $out"; fi
# A DOCKER_HOST left on the guardian (older template) does not keep the raw
# socket's full access from a plain `docker exec`.
if out=$(raw run --rm -v "$RAW:/var/run/docker.sock" -v "$SOCKDIR:/run/guardian:ro" \
     -e DOCKER_HOST=unix:///run/guardian/docker.sock --entrypoint docker "$IMAGE" inspect -f '{{.Name}}' "$TARGET" 2>&1) \
   && [ "$out" = "/$TARGET" ]; then
  pass "raw socket: docker inspect works despite DOCKER_HOST on the guardian"
else
  fail "raw socket + guardian DOCKER_HOST: $out"
fi

echo "guardian log (refused requests):"
raw logs "$GUARDIAN" 2>&1 | grep -iE 'blocked|not allowed' | head -5 | sed 's/^/  /'

if [ "$FAIL" -ne 0 ]; then
  echo "proxy acceptance: FAILED"
  exit 1
fi
echo "proxy acceptance: all passed"
