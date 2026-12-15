#!/usr/bin/env bash
# hooks/action-log.sh:
#
#   bash tests/action-log.test.sh

# ok and no always succeed, so `test && ok || no` never runs both.
# shellcheck disable=SC2015,SC2181
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
HOOK="$ROOT/hooks/action-log.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

PAYLOAD='{"hook_event_name":"PostToolUse","session_id":"s","tool_name":"Bash","tool_input":{"command":"ls"}}'

# A PATH with the tools the hook needs but no agent-hub, and an npm that records any call.
mkdir "$T/base" "$T/fake"
for tool in bash cat; do ln -s "$(command -v "$tool")" "$T/base/$tool"; done
printf '#!/bin/sh\ntouch "%s/npm-ran"\n' "$T" >"$T/base/npm"
chmod +x "$T/base/npm"

# A fake client that records its arguments and stdin.
cat >"$T/fake/agent-hub" <<FAKE
#!/bin/sh
printf '%s\n' "\$*" >"$T/args"
cat >"$T/stdin"
exit \${FAKE_STATUS:-0}
FAKE
chmod +x "$T/fake/agent-hub"

# No client: no logging, exit 0, and nothing is installed.
printf '%s' "$PAYLOAD" | PATH="$T/base" "$T/base/bash" "$HOOK" PostToolUse >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -s "$T/out" ] && [ ! -s "$T/err" ] && ok "a missing client exits 0 silently" || no "missing client: exit $s, stderr $(cat "$T/err")"
[ ! -e "$T/npm-ran" ] && ok "a missing client never starts an install" || no "the hook ran npm"
printf '%s' "$PAYLOAD" | PATH="$T/base" "$T/base/bash" "$HOOK" PostToolUseFailure >/dev/null 2>&1
[ "$?" = 0 ] && [ ! -e "$T/npm-ran" ] && ok "a missing client exits 0 for PostToolUseFailure too" || no "missing client on PostToolUseFailure"

# A client on PATH receives the event and the payload.
printf '%s' "$PAYLOAD" | PATH="$T/fake:$PATH" bash "$HOOK" PostToolUse >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ "$(cat "$T/args" 2>/dev/null)" = "hook PostToolUse" ] && ok "the client receives: hook PostToolUse" || no "client args: $(cat "$T/args" 2>/dev/null)"
[ "$(cat "$T/stdin" 2>/dev/null)" = "$PAYLOAD" ] && ok "the client receives the hook payload on stdin" || no "client stdin: $(cat "$T/stdin" 2>/dev/null)"
rm -f "$T/args"
printf '%s' "$PAYLOAD" | PATH="$T/fake:$PATH" bash "$HOOK" PostToolUseFailure >/dev/null 2>&1
[ "$(cat "$T/args" 2>/dev/null)" = "hook PostToolUseFailure" ] && ok "the client receives: hook PostToolUseFailure" || no "client args: $(cat "$T/args" 2>/dev/null)"

# A failing client never fails the hook.
printf '%s' "$PAYLOAD" | FAKE_STATUS=3 PATH="$T/fake:$PATH" bash "$HOOK" PostToolUse >/dev/null 2>&1
[ "$?" = 0 ] && ok "a failing client still exits 0" || no "a failing client failed the hook"

# Disable switch.
rm -f "$T/args"
printf '%s' "$PAYLOAD" | ENTERPRISE_CONTROLS_ACTION_LOG_DISABLE=1 PATH="$T/fake:$PATH" bash "$HOOK" PostToolUse >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -e "$T/args" ] && [ ! -s "$T/out" ] && ok "the disable switch skips the client" || no "disable switch: exit $s, args $(cat "$T/args" 2>/dev/null)"

# An early exit drains stdin, so a large payload does not kill the writer with SIGPIPE.
head -c 2000000 /dev/zero | tr '\0' a | PATH="$T/base" "$T/base/bash" "$HOOK" PostToolUse >/dev/null 2>&1
st=("${PIPESTATUS[@]}")
[ "${st[0]}" = 0 ] && [ "${st[1]}" = 0 ] && [ "${st[2]}" = 0 ] && ok "a 2 MB payload with no client leaves the writer at 0" || no "large payload: statuses ${st[*]}"
head -c 2000000 /dev/zero | tr '\0' a | ENTERPRISE_CONTROLS_ACTION_LOG_DISABLE=1 PATH="$T/fake:$PATH" bash "$HOOK" PostToolUse >/dev/null 2>&1
st=("${PIPESTATUS[@]}")
[ "${st[0]}" = 0 ] && [ "${st[1]}" = 0 ] && [ "${st[2]}" = 0 ] && ok "a 2 MB payload with the hook disabled leaves the writer at 0" || no "large payload, disabled: statuses ${st[*]}"

# Usage.
printf '%s' "$PAYLOAD" | PATH="$T/fake:$PATH" bash "$HOOK" Stop >/dev/null 2>&1
s=$?
[ "$s" = 64 ] && [ ! -e "$T/args" ] && ok "an unexpected event is a usage error and is not forwarded" || no "an unexpected event was forwarded"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
