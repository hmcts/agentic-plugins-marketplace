#!/usr/bin/env bash
# hooks/container-guard.sh:
#
#   bash tests/container-guard.test.sh
#
# Every probed file path is redirected into a fake root with ENTERPRISE_CONTROLS_TEST_ROOT, and the
# container environment variables are cleared, so the result does not depend on where the tests run.

# ok and no always succeed, so `test && ok || no` never runs both.
# shellcheck disable=SC2015,SC2181
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
GUARD="$ROOT/hooks/container-guard.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

N=0
# new_root <var>: set var to a fresh, empty fake root.
new_root() {
    N=$((N + 1))
    mkdir -p "$T/root$N/proc/1" "$T/root$N/proc/self" "$T/root$N/run"
    printf -v "$1" %s "$T/root$N"
}

# run <mode> <root> <json> [VAR=value ...]: run the hook with a clean container environment.
run() {
    local mode="$1" root="$2" json="$3"
    shift 3
    printf '%s' "$json" | env -u CODESPACES -u REMOTE_CONTAINERS -u KUBERNETES_SERVICE_HOST -u IS_SANDBOX \
        -u ENTERPRISE_CONTROLS_ALLOW_HOST ENTERPRISE_CONTROLS_TEST_ROOT="$root" \
        ${1+"$@"} bash "$GUARD" "$mode" >"$T/out" 2>"$T/err"
}

call_json() { jq -nc --arg s "$1" '{hook_event_name:"PreToolUse",session_id:$s,tool_name:"Bash",tool_input:{command:"ls"}}'; }
nosid_json='{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls"}}'

# allowed <name> <root> [VAR=value ...]: check passes for a call without a session_id.
allowed() {
    local name="$1" root="$2"
    shift 2
    run check "$root" "$nosid_json" ${1+"$@"}
    local s=$?
    [ "$s" = 0 ] && [ ! -s "$T/out" ] && [ ! -s "$T/err" ] && ok "allows: $name" || no "allows: $name (exit $s, stderr $(cat "$T/err"))"
}
denied() {
    local name="$1" root="$2"
    shift 2
    run check "$root" "$nosid_json" ${1+"$@"}
    local s=$?
    [ "$s" = 2 ] && ok "denies: $name" || no "denies: $name (exit $s)"
}

# Not in a container.
new_root R
denied "a host with no container signal" "$R"
printf '0::/init.scope\n' >"$R/proc/1/cgroup"
denied "a cgroup v2 host with only init.scope" "$R"
printf '36 35 8:1 / / rw,relatime shared:1 - ext4 /dev/sda1 rw\n' >"$R/proc/1/mountinfo"
denied "an ext4 root" "$R"
denied "CODESPACES=false" "$R" CODESPACES=false
denied "REMOTE_CONTAINERS=1" "$R" REMOTE_CONTAINERS=1
denied "IS_SANDBOX=true" "$R" IS_SANDBOX=true
denied "IS_SANDBOX=0" "$R" IS_SANDBOX=0
denied "an empty KUBERNETES_SERVICE_HOST" "$R" KUBERNETES_SERVICE_HOST=

# Each detection signal.
new_root R; : >"$R/.dockerenv"
allowed "/.dockerenv" "$R"
new_root R; : >"$R/run/.containerenv"
allowed "/run/.containerenv" "$R"
new_root R
allowed "KUBERNETES_SERVICE_HOST" "$R" KUBERNETES_SERVICE_HOST=10.0.0.1
allowed "CODESPACES=true" "$R" CODESPACES=true
allowed "REMOTE_CONTAINERS=true" "$R" REMOTE_CONTAINERS=true
allowed "IS_SANDBOX=1" "$R" IS_SANDBOX=1
for word in docker containerd kubepods lxc podman; do
    new_root R
    printf '12:cpu:/%s/abc123\n0::/%s/abc123\n' "$word" "$word" >"$R/proc/1/cgroup"
    allowed "a $word cgroup" "$R"
done

# The opt-out.
new_root R
allowed "ENTERPRISE_CONTROLS_ALLOW_HOST=1 on a host" "$R" ENTERPRISE_CONTROLS_ALLOW_HOST=1
denied "ENTERPRISE_CONTROLS_ALLOW_HOST=0 on a host" "$R" ENTERPRISE_CONTROLS_ALLOW_HOST=0
denied "ENTERPRISE_CONTROLS_ALLOW_HOST=true on a host" "$R" ENTERPRISE_CONTROLS_ALLOW_HOST=true

# The deny shape: exit 2, the reason on stderr, nothing on stdout, and the way forward named.
run check "$R" "$(call_json s-shape)"
s=$?
[ "$s" = 2 ] && [ ! -s "$T/out" ] && ok "a deny exits 2 with nothing on stdout" || no "deny shape: exit $s, stdout $(cat "$T/out")"
[ "$(wc -l <"$T/err" | tr -d ' ')" = 1 ] && ok "a deny is one line on stderr" || no "deny stderr is not one line"
for want in "not running inside a container" "devcontainer" "Docker sandbox" "ENTERPRISE_CONTROLS_ALLOW_HOST=1"; do
    grep -qF "$want" "$T/err" && ok "the deny reason mentions: $want" || no "the deny reason lacks: $want"
done

new_root HOST
new_root IN; : >"$IN/.dockerenv"

# Malformed hook input still gets the detection, and fails closed on a host.
run check "$HOST" 'not json'
[ "$?" = 2 ] && ok "unparseable input on a host is denied" || no "unparseable input on a host was allowed"
run check "$IN" 'not json'
[ "$?" = 0 ] && ok "unparseable input in a container is allowed" || no "unparseable input in a container was denied"

# SessionStart notice.
run notice "$HOST" '{"hook_event_name":"SessionStart","session_id":"n1"}'
s=$?
[ "$s" = 0 ] && [ "$(wc -l <"$T/out" | tr -d ' ')" = 1 ] && jq -e '.systemMessage | contains("ENTERPRISE_CONTROLS_ALLOW_HOST=1")' <"$T/out" >/dev/null \
    && ok "the notice is one systemMessage line outside a container" || no "notice outside a container: exit $s, $(cat "$T/out")"
run notice "$IN" '{"hook_event_name":"SessionStart","session_id":"n1"}'
[ "$?" = 0 ] && [ ! -s "$T/out" ] && ok "the notice is silent inside a container" || no "notice printed inside a container"
run notice "$HOST" '{"session_id":"n1"}' ENTERPRISE_CONTROLS_ALLOW_HOST=1
[ "$?" = 0 ] && [ ! -s "$T/out" ] && ok "the notice is silent with the opt-out" || no "notice printed with the opt-out"

# The guard needs no jq.
mkdir "$T/bin"
for tool in bash awk cat grep id; do ln -s "$(command -v $tool)" "$T/bin/$tool"; done
printf '%s' "$(call_json s-nojq)" | env -u CODESPACES -u REMOTE_CONTAINERS -u KUBERNETES_SERVICE_HOST -u IS_SANDBOX -u ENTERPRISE_CONTROLS_ALLOW_HOST PATH="$T/bin" ENTERPRISE_CONTROLS_TEST_ROOT="$HOST" bash "$GUARD" check >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 2 ] && ok "check denies on a host when jq is missing" || no "jq missing on a host: exit $s"
printf '%s' "$(call_json s-nojq)" | env -u CODESPACES -u REMOTE_CONTAINERS -u KUBERNETES_SERVICE_HOST -u IS_SANDBOX -u ENTERPRISE_CONTROLS_ALLOW_HOST PATH="$T/bin" ENTERPRISE_CONTROLS_TEST_ROOT="$IN" bash "$GUARD" check >"$T/out" 2>"$T/err"
[ "$?" = 0 ] && [ ! -s "$T/err" ] && ok "check allows in a container when jq is missing" || no "jq missing in a container"
printf '%s' '{}' | env -u CODESPACES -u REMOTE_CONTAINERS -u KUBERNETES_SERVICE_HOST -u IS_SANDBOX -u ENTERPRISE_CONTROLS_ALLOW_HOST PATH="$T/bin" ENTERPRISE_CONTROLS_TEST_ROOT="$HOST" bash "$GUARD" notice >"$T/out" 2>"$T/err"
[ "$?" = 0 ] && grep -q systemMessage "$T/out" && ok "notice still prints when jq is missing" || no "notice with jq missing printed nothing"

# Usage.
run bogus "$HOST" '{}'
[ "$?" = 64 ] && ok "an unknown mode is a usage error" || no "unknown mode did not exit 64"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
