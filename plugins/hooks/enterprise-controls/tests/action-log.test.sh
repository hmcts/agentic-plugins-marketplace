#!/usr/bin/env bash
# hooks/action-log.sh, against a fake curl and az on PATH:
#
#   bash tests/action-log.test.sh

# ok and no always succeed, so `test && ok || no` never runs both.
# ls -l is how the tests read file modes, and a state dir holds only names the hook makes.
# shellcheck disable=SC2010,SC2012,SC2015,SC2181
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

export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"
for v in $(env | sed -n 's/^\(AGENT_HUB_[A-Z_]*\)=.*/\1/p'); do unset "$v"; done

LOG="$T/log"
FAKE="$T/fake"
STATE="$TMPDIR/enterprise-controls-$(id -u)"
OUTBOX="$STATE/outbox.jsonl"
mkdir -p "$LOG" "$FAKE"

# Records its arguments, stdin and the -K config as curl.N.*, answers with the next code from $LOG/codes,
# else FAKE_CODE (default 200), and writes FAKE_BODY to the -o file. FAKE_CODE=000 is a network failure.
cat >"$FAKE/curl" <<'FAKE'
#!/bin/sh
n=$(cat "$LOG/n" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" >"$LOG/n"
echo "$*" >"$LOG/curl.$n.argv"
out=
cfg=
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift ;;
        -K) cfg="$2"; shift ;;
        --max-time | -w) shift ;;
    esac
    shift
done
cat >"$LOG/pid.$$.stdin"
cat "$LOG/pid.$$.stdin" >"$LOG/curl.$n.stdin"
if [ -n "$cfg" ]; then
    cat "$cfg" >"$LOG/curl.$n.cfg"
    ls -l "$cfg" 2>/dev/null | cut -c1-10 >"$LOG/curl.$n.cfgmode"
fi
[ -n "${FAKE_SLEEP:-}" ] && sleep "$FAKE_SLEEP"
code="${FAKE_CODE:-200}"
if [ -s "$LOG/codes" ]; then
    code=$(head -n 1 "$LOG/codes")
    case "$code" in *:*) FAKE_BODY="${code#*:}"; code="${code%%:*}" ;; esac
    tail -n +2 "$LOG/codes" >"$LOG/codes.tmp"
    mv "$LOG/codes.tmp" "$LOG/codes"
fi
[ -n "$out" ] && printf '%s' "${FAKE_BODY:-}" >"$out"
printf '%s' "$code"
[ "$code" = 000 ] && exit 7
exit 0
FAKE
cat >"$FAKE/az" <<'FAKE'
#!/bin/sh
n=$(cat "$LOG/azn" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" >"$LOG/azn"
echo "$*" >"$LOG/az.$n.argv"
[ -n "${FAKE_AZ_FAIL:-}" ] && exit 1
printf '%s\n' "${FAKE_AZ_TOKEN:-az-token-$n}"
FAKE
chmod +x "$FAKE/curl" "$FAKE/az"
export LOG

# A PATH of the tools the hook needs, with none of jq, curl or az unless a test links them in.
mkdir "$T/base"
for tool in bash cat id date uname mkdir mktemp rm mv head tail wc find sed tr cut dirname chmod awk grep git basename; do
    ln -s "$(command -v "$tool")" "$T/base/$tool"
done

reset() {
    rm -rf "$STATE" "${LOG:?}"/*
    mkdir -p "$LOG"
}
calls() { cat "$LOG/n" 2>/dev/null || echo 0; }
azcalls() { cat "$LOG/azn" 2>/dev/null || echo 0; }
body() { echo "$LOG/curl.$(calls).stdin"; }
rec() { jq -c '.actions[0]' "$(body)"; }
run() { printf '%s' "$2" | PATH="$FAKE:$PATH" bash "$HOOK" "$1" >"$T/out" 2>"$T/err"; RC=$?; }
send() { run PostToolUse "$1"; }
is() { jq -e "$2" "$(body)" >/dev/null 2>&1 && ok "$1" || no "$1: $(rec)"; }
eq() { [ "$2" = "$3" ] && ok "$1" || no "$1: expected [$2], got [$3]"; }
lines() { [ -f "$1" ] && echo $(($(wc -l <"$1"))) || echo 0; }
rep() { head -c "$2" /dev/zero | tr '\0' "$1"; }

pl() {
    jq -nc --arg tool "$1" --argjson input "$2" \
        '{hook_event_name: "PostToolUse", session_id: "sess-1", tool_use_id: "toolu_01", tool_name: $tool, tool_input: $input, cwd: "/nonexistent/dir", tool_response: {}}'
}
BASH_PL="$(pl Bash '{"command":"ls -la"}')"

export AGENT_HUB_DEV_USER=dev@example.com

# Record shape
reset
send "$BASH_PL"
eq "a successful send exits 0 with no output" "0|" "$RC|$(cat "$T/out" "$T/err")"
eq "one request is made" 1 "$(calls)"
case "$(cat "$LOG/curl.1.argv")" in
    *"https://agent-hub.aat.platform.hmcts.net/api/agent/actions"*) ok "the default hub URL and route" ;;
    *) no "the URL: $(cat "$LOG/curl.1.argv")" ;;
esac
is "the body is {actions:[one]}" '(keys == ["actions"]) and (.actions | length == 1)'
is "Bash record: ids, tool, summary and input" '.actions[0] | .session_id == "sess-1" and .tool_use_id == "toolu_01" and .tool_name == "Bash" and .summary == "ls -la" and .input == {command: "ls -la"} and .is_error == false'
is "Bash record: cwd, no repo outside the layout, host, time" '.actions[0] | .cwd == "/nonexistent/dir" and .repo == null and (.host | length > 0) and (.occurred_at | test("^2[0-9]{3}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))'
is "the record has exactly the hub fields" '.actions[0] | keys == ["cwd","host","input","is_error","occurred_at","repo","session_id","summary","tool_name","tool_use_id"]'
eq "no temp files are left in the state dir" "" "$(ls "$STATE" | grep -E '\.[0-9]+$')"

# Summary rules
summary_of() { reset; send "$(pl "$1" "$2")"; jq -r '.actions[0].summary' "$(body)"; }
eq "Read: the file" "/a/b.txt" "$(summary_of Read '{"file_path":"/a/b.txt"}')"
eq "Edit: the file" "/a/b.txt" "$(summary_of Edit '{"file_path":"/a/b.txt","old_string":"x"}')"
eq "Write: the file" "/a/c" "$(summary_of Write '{"file_path":"/a/c","content":"x"}')"
eq "NotebookEdit: the notebook" "/n.ipynb" "$(summary_of NotebookEdit '{"notebook_path":"/n.ipynb"}')"
eq "Grep: pattern and path" "TODO src" "$(summary_of Grep '{"pattern":"TODO","path":"src"}')"
eq "Grep: pattern alone" "TODO" "$(summary_of Grep '{"pattern":"TODO"}')"
eq "Glob: pattern and path" "*.sh hooks" "$(summary_of Glob '{"pattern":"*.sh","path":"hooks"}')"
eq "WebFetch: the url" "https://example.com/x" "$(summary_of WebFetch '{"url":"https://example.com/x","prompt":"p"}')"
eq "Agent: the description" "find the bug" "$(summary_of Agent '{"description":"find the bug","prompt":"long"}')"
eq "Task: the description" "do it" "$(summary_of Task '{"description":"do it"}')"
eq "an MCP tool: the first short string" "owner/repo" "$(summary_of mcp__github__get_file "$(jq -nc --arg long "$(rep x 300)" '{n: 5, long: $long, empty: "", repo: "owner/repo", other: "x"}')")"
eq "an MCP tool with no short string: empty" "" "$(summary_of mcp__x__y "$(jq -nc --arg long "$(rep x 300)" '{long: $long}')")"
eq "any other tool: empty" "" "$(summary_of TodoWrite '{"todos":[]}')"
eq "a non-string command is empty" "" "$(summary_of Bash '{"command":["a"]}')"
reset
send "$(pl mcp__github__get_file '{"repo":"o/r"}')"
is "an MCP tool name is kept as is" '.actions[0].tool_name == "mcp__github__get_file"'

# Secrets
SECRET="ghp_$(rep a 36)"
reset
send "$(pl Bash "$(jq -nc --arg c "curl -H 'Authorization: token $SECRET' x" '{command: $c}')")"
is "a secret in the command: summary is the tool name, input is redacted" '.actions[0] | .summary == "Bash" and .input == {redacted: "secret"}'
grep -q "$SECRET" "$(body)" && no "the secret reached the body" || ok "the secret is nowhere in the body"
reset
send "$(pl Write "$(jq -nc --arg c "token=$SECRET" '{file_path: "/a", content: $c}')")"
is "a secret only in the input: summary kept, input redacted" '.actions[0] | .summary == "/a" and .input == {redacted: "secret"}'
reset
PAT="github""_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRS"
send "$(pl Write "$(jq -nc --arg c "token=$PAT" '{file_path: "/a", content: $c}')")"
is "a fine-grained GitHub token in the input is sent redacted" '.actions[0] | .input == {redacted: "secret"}'
grep -q "$PAT" "$(body)" && no "the fine-grained token reached the body" || ok "the fine-grained token is nowhere in the body"

# Limits the hub validates
reset
start=$(date +%s)
rep a 2000000 >"$T/big"
jq -nc --rawfile c "$T/big" '{hook_event_name: "PostToolUse", session_id: "sess-1", tool_use_id: "toolu_01", tool_name: "Write", tool_input: {file_path: "/a", content: $c}, cwd: "/nonexistent/dir", tool_response: {}}' >"$T/big.json"
start=$(date +%s)
send "$(cat "$T/big.json")"
took=$(($(date +%s) - start))
[ "$took" -le 3 ] && ok "a 2 MB Write is recorded in ${took}s" || no "a 2 MB Write took ${took}s"
is "the 2 MB Write's record meets the limits" '.actions[0] | (.input | tojson | utf8bytelength <= 4096) and (.summary | length <= 500) and .summary == "/a"'
reset
send "$(pl Bash "$(jq -nc --arg c "$(rep a 10000)" '{command: $c}')")"
is "an oversize input is cut to a truncated string within 4096 bytes" '.actions[0].input | (has("truncated")) and (tojson | utf8bytelength <= 4096) and (tojson | utf8bytelength > 4000)'
is "the summary is cut to 500" '.actions[0].summary | length == 500'
U16='.actions[0] | def u16: explode | map(if . > 65535 then 2 else 1 end) | add // 0; '
robot="$(printf '\360\237\244\226')"
reset
send "$(pl Bash "$(jq -nc --arg c "$(rep a 495)$robot$(rep b 20)" '{command: $c}')")"
is "a summary with an emoji near the end is at most 500 UTF-16 units and keeps the emoji" "$U16"'(.summary | u16 <= 500 and u16 >= 499 and (explode | any(. > 65535)))'
reset
send "$(pl Bash "$(jq -nc --arg c "$(rep a 499)$robot" '{command: $c}')")"
is "an emoji that would straddle the limit is dropped whole" "$U16"'(.summary | u16 == 499 and (explode | all(. < 65536)))'
reset
emojis="$(jq -nr --arg r "$robot" '[range(400) | $r] | join("")')"
send "$(pl Bash "$(jq -nc --arg c "$emojis" '{command: $c}')")"
is "an all-emoji summary is 250 emoji, 500 UTF-16 units" "$U16"'(.summary | u16 == 500 and length == 250)'
reset
send "$(pl Bash '{"command":"a"}' | jq -c --arg c "/$(rep d 1015)$robot$robot$robot$robot$robot" '.cwd = $c')"
is "a cwd with emoji is at most 1024 UTF-16 units" "$U16"'(.cwd | u16 <= 1024 and u16 >= 1023)'
reset
send "$(pl Bash '{"command":"a"}' | jq -c --arg n "$(rep n 199)$robot" '.tool_name = $n | .tool_input = {}')"
is "a tool name with an emoji at the limit is at most 200 UTF-16 units" "$U16"'(.tool_name | u16 == 199)'
reset
send "$(pl Bash "$(jq -nc --arg c "$(rep a 4082)" '{command: $c}')")"
is "an input of exactly 4096 bytes is sent whole" '.actions[0].input | has("command") and (tojson | utf8bytelength == 4096)'
reset
send "$(pl Bash "$(jq -nc --arg c "$(rep a 4083)" '{command: $c}')")"
is "an input of 4097 bytes is cut" '.actions[0].input | has("truncated") and (tojson | utf8bytelength <= 4096)'
reset
send "$(pl Bash "$(jq -nc --arg c "$(printf 'é%.0s' $(seq 3000))" '{command: $c}')")"
is "a multibyte input is cut by bytes" '.actions[0].input | has("truncated") and (tojson | utf8bytelength <= 4096)'
reset
send "$(pl Bash "$(jq -nc --arg c "$(rep '"' 3000)" '{command: $c}')")"
is "an input that grows when escaped is cut by serialised bytes" '.actions[0].input | has("truncated") and (tojson | utf8bytelength <= 4096)'
reset
send "$(pl Bash "$(jq -nc --arg c "$(printf '\360\237\230\200%.0s' $(seq 2000))" '{command: $c}')")"
is "an astral-plane input is cut by bytes" '.actions[0].input | has("truncated") and (tojson | utf8bytelength <= 4096)'
reset
send "$(pl Bash '{"command":"a"}' | jq -c --arg n "$(rep n 300)" '.tool_name = $n | .tool_input = {}')"
is "the tool name is cut to 200" '.actions[0].tool_name | length == 200'
reset
send "$(pl Bash '{"command":"a"}' | jq -c --arg c "/$(rep d 2000)" '.cwd = $c')"
is "the cwd is cut to 1024" '.actions[0].cwd | length == 1024'
reset
send "$(pl Bash '{"command":"a"}' | jq -c 'del(.tool_name)')"
is "a missing tool name is unknown" '.actions[0].tool_name == "unknown"'
reset
send "$(pl Bash '{"command":"a"}' | jq -c '.cwd = ""')"
is "an empty cwd is null" '.actions[0].cwd == null and .actions[0].repo == null'
reset
send "$(pl Bash '{"command":"a"}' | jq -c 'del(.tool_input)')"
is "a missing input is {}" '.actions[0].input == {}'
reset
send '{"hook_event_name":"PostToolUse","session_id":"s","tool_use_id":"t","tool_name":"Bash","tool_input":{"command":"a\u0000b","k\u0000ey":"v\u0000"},"cwd":"/x\u0000y"}'
is "NUL is removed from text and keys" '.actions[0] | (tojson | contains("\\u0000") | not) and .summary == "ab" and .input == {command: "ab", key: "v"} and .cwd == "/xy"'

# is_error
reset
run PostToolUseFailure "$(printf '%s' "$BASH_PL" | jq -c 'del(.hook_event_name)')"
is "PostToolUseFailure is an error" '.actions[0].is_error == true'
reset
send "$(pl Bash '{"command":"a"}' | jq -c '.tool_response = {interrupted: true}')"
is "an interrupted call is an error" '.actions[0].is_error == true'
reset
send "$(pl Bash '{"command":"a"}' | jq -c '.tool_response = {is_error: true}')"
is "a tool_response with is_error is an error" '.actions[0].is_error == true'
reset
send "$(pl Bash '{"command":"a"}' | jq -c '.tool_response = {is_error: false, interrupted: false}')"
is "a clean tool_response is not an error" '.actions[0].is_error == false'
reset
send "$(pl Bash '{"command":"a"}' | jq -c '.tool_response = "text"')"
is "a string tool_response is not an error" '.actions[0].is_error == false'

# Session id
for sid in "a/b" "" "has space" "$(rep s 129)"; do
    reset
    send "$(pl Bash '{"command":"a"}' | jq -c --arg s "$sid" '.session_id = $s')"
    eq "the session id [$(printf '%.20s' "$sid")] is skipped" "0|0" "$RC|$(calls)"
done
reset
send "$(pl Bash '{"command":"a"}' | jq -c 'del(.session_id)')"
eq "a missing session id is skipped" "0|0" "$RC|$(calls)"
reset
send "$(pl Bash '{"command":"a"}' | jq -c --arg s "$(rep s 128)" '.session_id = $s')"
is "a 128-character session id is sent" '.actions[0].session_id | length == 128'
reset
send 'not json'
eq "a payload that is not JSON exits 0 and sends nothing" "0|0" "$RC|$(calls)"

# tool_use_id
fallback_ok='.actions[0].tool_use_id | (test("^spool-[A-Za-z0-9:_-]+$")) and length <= 200'
reset
send "$(pl Bash '{"command":"a"}' | jq -c '.tool_use_id = "toolu_01:ab-CD"')"
is "a valid tool_use_id is kept" '.actions[0].tool_use_id == "toolu_01:ab-CD"'
reset
send "$(pl Bash '{"command":"a"}' | jq -c '.tool_use_id = "a b/c"')"
is "an invalid tool_use_id gets a spool- fallback" "$fallback_ok"
reset
send "$(pl Bash '{"command":"a"}' | jq -c --arg t "$(rep t 201)" '.tool_use_id = $t')"
is "a 201-character tool_use_id gets a fallback" "$fallback_ok"
reset
send "$(pl Bash '{"command":"a"}' | jq -c --arg t "$(rep t 200)" '.tool_use_id = $t')"
is "a 200-character tool_use_id is kept" '.actions[0].tool_use_id | length == 200 and startswith("tt")'
reset
send "$(pl Bash '{"command":"a"}' | jq -c 'del(.tool_use_id)')"
first="$(jq -r '.actions[0].tool_use_id' "$(body)")"
send "$(pl Bash '{"command":"a"}' | jq -c 'del(.tool_use_id)')"
second="$(jq -r '.actions[0].tool_use_id' "$(body)")"
[ -n "$first" ] && [ "$first" != "$second" ] && ok "the fallback differs per call" || no "fallbacks: $first $second"
reset
send "$(pl mcp__a__b '{"x":"y"}' | jq -c --arg n "$(rep n 190)" '.tool_name = $n + "__ ü" | del(.tool_use_id)')"
is "the fallback stays valid and short for an odd tool name" "$fallback_ok"

# repo
repo_for() { reset; send "$(pl Bash '{"command":"a"}' | jq -c --arg c "$1" '.cwd = $c')"; jq -r '.actions[0].repo' "$(body)"; }
mkdir -p "$T/plain/src/deep/er" "$T/Odd Name.Repo/x" "$T/loose"
git init -q "$T/plain"
git init -q "$T/Odd Name.Repo"
eq "a repo's root gives its basename" "plain" "$(repo_for "$T/plain")"
eq "a nested directory gives the toplevel basename" "plain" "$(repo_for "$T/plain/src/deep/er")"
eq "the basename is lowercased and other characters become a dash" "odd-name-repo" "$(repo_for "$T/Odd Name.Repo/x")"
eq "outside git there is no repo" "null" "$(repo_for "$T/loose")"
eq "a directory that does not exist has no repo" "null" "$(repo_for "$T/missing")"
eq "a relative cwd has no repo" "null" "$(repo_for "plain")"
mkdir -p "$T/$(rep a 100)"
git init -q "$T/$(rep a 100)"
eq "the repo name is cut to 64 characters" 64 "$(repo_for "$T/$(rep a 100)" | wc -c | tr -d ' ' | awk '{print $1 - 1}')"
mkdir "$T/nogit"
for tool in bash cat id date uname mkdir mktemp rm mv head tail wc find sed tr cut dirname chmod awk grep basename; do ln -s "$(command -v "$tool")" "$T/nogit/$tool"; done
ln -s "$(command -v jq)" "$T/nogit/jq"
ln -s "$FAKE/curl" "$T/nogit/curl"
reset
pl Bash '{"command":"a"}' | jq -c --arg c "$T/plain" '.cwd = $c' | PATH="$T/nogit" "$T/nogit/bash" "$HOOK" PostToolUse
eq "without git the repo is null" null "$(jq -r '.actions[0].repo' "$(body)")"

# Auth headers
reset
export AGENT_HUB_LAUNCH_TOKEN=launch-secret-1 AGENT_HUB_VIRTUAL_AGENT_ID=va-1
send "$BASH_PL"
grep -q 'Authorization: Bearer launch-secret-1' "$LOG/curl.1.cfg" && ok "a pod sends its launch token as the bearer" || no "pod header: $(cat "$LOG/curl.1.cfg")"
grep -q 'X-Dev-User' "$LOG/curl.1.cfg" && no "a pod also sent X-Dev-User" || ok "a pod prefers the launch token to the dev user"
eq "a pod does not call az" 0 "$(azcalls)"
grep -q 'launch-secret-1' "$LOG"/curl.*.argv && no "the launch token is on a curl command line" || ok "the launch token is not in curl's argv"
unset AGENT_HUB_VIRTUAL_AGENT_ID
reset
send "$BASH_PL"
grep -q 'X-Dev-User: dev@example.com' "$LOG/curl.1.cfg" && ok "a launch token without a virtual agent id is not a pod" || no "header: $(cat "$LOG/curl.1.cfg")"
unset AGENT_HUB_LAUNCH_TOKEN
reset
send "$BASH_PL"
grep -q 'X-Dev-User: dev@example.com' "$LOG/curl.1.cfg" && ok "the dev user header" || no "dev header: $(cat "$LOG/curl.1.cfg")"
grep -q 'Authorization' "$LOG/curl.1.cfg" && no "the dev user also sent Authorization" || ok "the dev user sends no bearer"
grep -q 'Content-Type: application/json' "$LOG/curl.1.cfg" && ok "the content type is JSON" || no "no content type"
grep -q 'X-Agent-Hub-Conversation' "$LOG/curl.1.cfg" && no "a conversation header without a conversation" || ok "no conversation header by default"
reset
AGENT_HUB_CONVERSATION_ID=3f2c9d0e-0000-4000-8000-000000000000 send "$BASH_PL"
grep -q 'X-Agent-Hub-Conversation: 3f2c9d0e-0000-4000-8000-000000000000' "$LOG/curl.1.cfg" && ok "the conversation header" || no "conversation: $(cat "$LOG/curl.1.cfg")"
reset
AGENT_HUB_URL=http://localhost:3000/// send "$BASH_PL"
case "$(cat "$LOG/curl.1.argv")" in
    *"http://localhost:3000/api/agent/actions"*) ok "AGENT_HUB_URL is used, without trailing slashes" ;;
    *) no "URL: $(cat "$LOG/curl.1.argv")" ;;
esac
unset AGENT_HUB_DEV_USER
reset
send "$BASH_PL"
grep -q 'Authorization: Bearer az-token-1' "$LOG/curl.1.cfg" && ok "the az bearer header" || no "az header: $(cat "$LOG/curl.1.cfg")"
eq "az is asked for the default scope and the token alone" "account get-access-token --scope api://dtsse-agent-hub/.default --query accessToken -o tsv" "$(cat "$LOG/az.1.argv")"
grep -q 'az-token' "$LOG"/curl.*.argv && no "the az token is on a curl command line" || ok "the az token is not in curl's argv"
grep -q 'sess-1' "$LOG/curl.1.argv" && no "the body is on a curl command line" || ok "the body is not in curl's argv"
eq "the request body arrives on stdin" "sess-1" "$(jq -r '.actions[0].session_id' "$LOG/curl.1.stdin")"
eq "the state dir is mode 700" "drwx------" "$(ls -ld "$STATE" | cut -c1-10)"
eq "the curl config file is mode 600 while curl reads it" "-rw-------" "$(cat "$LOG/curl.1.cfgmode")"
reset
AGENT_HUB_SCOPE=api://other/.default send "$BASH_PL"
eq "AGENT_HUB_SCOPE overrides the scope" "account get-access-token --scope api://other/.default --query accessToken -o tsv" "$(cat "$LOG/az.1.argv")"

# az is asked for a token on every send
reset
send "$BASH_PL"
send "$BASH_PL"
eq "az is called once per send" 2 "$(azcalls)"
grep -q 'az-token-2' "$LOG/curl.2.cfg" && ok "each send uses the token az returned for it" || no "second cfg: $(cat "$LOG/curl.2.cfg")"
reset
mkdir -p "$STATE"
chmod 755 "$STATE"
send "$BASH_PL"
eq "an existing state dir is tightened to 700" "drwx------" "$(ls -ld "$STATE" | cut -c1-10)"
reset
FAKE_AZ_FAIL=1 send "$BASH_PL"
eq "a failing az queues the record, makes no request and sets retry-at" "0|1|1|0" "$RC|$(lines "$OUTBOX")|$([ -s "$STATE/retry-at" ] && echo 1 || echo 0)|$(calls)"

# Retry and outbox
export AGENT_HUB_DEV_USER=dev@example.com
reset
FAKE_CODE=503 send "$BASH_PL"
eq "a 503 exits 0" 0 "$RC"
eq "a 503 queues the record" 1 "$(lines "$OUTBOX")"
jq -e . "$OUTBOX" >/dev/null 2>&1 && ok "the queued line is valid JSON" || no "outbox: $(cat "$OUTBOX")"
eq "the queued line is the record that was sent" "$(rec)" "$(cat "$OUTBOX")"
read -r at backoff <"$STATE/retry-at"
[ "$at" -gt "$(date +%s)" ] && [ "$at" -le $(($(date +%s) + 5)) ] && [ "$backoff" = 5 ] && ok "retry-at is about 5 s ahead" || no "retry-at: $at $backoff"
eq "the outbox is mode 600" "-rw-------" "$(ls -l "$OUTBOX" | cut -c1-10)"
FAKE_CODE=200 send "$BASH_PL"
eq "while retry-at is ahead the network is not tried" 1 "$(calls)"
eq "and the record is queued" 2 "$(lines "$OUTBOX")"
echo "$(($(date +%s) - 1)) 5" >"$STATE/retry-at"
FAKE_CODE=503 send "$BASH_PL"
read -r at backoff <"$STATE/retry-at"
eq "a second failure doubles the backoff" 10 "$backoff"
echo "$(($(date +%s) - 1)) 160" >"$STATE/retry-at"
FAKE_CODE=503 send "$BASH_PL"
read -r at backoff <"$STATE/retry-at"
eq "the backoff stops at 300" 300 "$backoff"
before="$(lines "$OUTBOX")"
echo "$(($(date +%s) - 1)) 5" >"$STATE/retry-at"
FAKE_CODE=200 send "$BASH_PL"
eq "a success sends the record and then the queue: two requests" 2 "$(($(calls) - 3))"
eq "the flush carries every queued record" "$before" "$(jq '.actions | length' "$(body)")"
eq "the outbox is empty after the flush" 0 "$(lines "$OUTBOX")"
[ ! -e "$STATE/retry-at" ] && ok "a success clears retry-at" || no "retry-at remains"
[ ! -e "$STATE/lock" ] && [ ! -e "$STATE/outbox.work" ] && ok "no lock or work file remains" || no "lock or work file remains"

for code in 401 403 408 429 500 502 504 000; do
    reset
    FAKE_CODE=$code send "$BASH_PL"
    eq "$code is retried: queued, retry-at set" "1|1" "$(lines "$OUTBOX")|$([ -s "$STATE/retry-at" ] && echo 1 || echo 0)"
done
reset
FAKE_CODE=404 FAKE_BODY='<!DOCTYPE html><html>' send "$BASH_PL"
eq "a 404 with the app's markup page (a missing route) is retried" 1 "$(lines "$OUTBOX")"
reset
FAKE_CODE=404 FAKE_BODY='  <html>' send "$BASH_PL"
eq "a 404 page is recognised after leading whitespace" 1 "$(lines "$OUTBOX")"
reset
FAKE_CODE=404 FAKE_BODY='{"error":"not found"}' send "$BASH_PL"
eq "a 404 from the route itself is dropped" "0|no" "$(lines "$OUTBOX")|$([ -e "$STATE/retry-at" ] && echo yes || echo no)"
reset
FAKE_CODE=404 send "$BASH_PL"
eq "a 404 with no body is dropped" 0 "$(lines "$OUTBOX")"
reset
FAKE_CODE=403 FAKE_BODY='<!DOCTYPE html><html>blocked' send "$BASH_PL"
eq "a 403 with a markup body (the WAF) is dropped: nothing queued, no retry-at" "0|no" "$(lines "$OUTBOX")|$([ -e "$STATE/retry-at" ] && echo yes || echo no)"
for code in 401 408 429; do
    reset
    FAKE_CODE=$code FAKE_BODY='<html>' send "$BASH_PL"
    eq "a $code with a markup body is dropped" "0|no" "$(lines "$OUTBOX")|$([ -e "$STATE/retry-at" ] && echo yes || echo no)"
done
reset
FAKE_CODE=403 FAKE_BODY='{"error":"forbidden"}' send "$BASH_PL"
eq "a 403 with a JSON body is queued with a backoff" "1|yes" "$(lines "$OUTBOX")|$([ -e "$STATE/retry-at" ] && echo yes || echo no)"
reset
FAKE_CODE=401 FAKE_BODY='{"error":"unauthorised"}' send "$BASH_PL"
eq "a 401 with a JSON body is queued" 1 "$(lines "$OUTBOX")"
reset
FAKE_CODE=500 FAKE_BODY='<html>' send "$BASH_PL"
eq "a 5xx with a markup body is still retried" 1 "$(lines "$OUTBOX")"
for code in 400 409 413 422; do
    reset
    FAKE_CODE=$code send "$BASH_PL"
    eq "$code is dropped: nothing queued, no retry-at" "0|no" "$(lines "$OUTBOX")|$([ -e "$STATE/retry-at" ] && echo yes || echo no)"
done
reset
mkdir -p "$STATE"
echo "$(($(date +%s) + 100)) 5" >"$STATE/retry-at"
FAKE_CODE=400 send "$BASH_PL"
eq "a record the hub refused for good does not queue" 0 "$(calls)"

# Outbox cap
reset
mkdir -p "$STATE"
echo "$(($(date +%s) + 100)) 5" >"$STATE/retry-at"
i=0
while [ $i -lt 499 ]; do printf '{"n":%s}\n' "$i"; i=$((i + 1)); done >"$OUTBOX"
for _ in 1 2 3; do send "$BASH_PL"; done
eq "the outbox is capped at 500" 500 "$(lines "$OUTBOX")"
eq "the cap drops the oldest" '{"n":2}' "$(head -n 1 "$OUTBOX")"
eq "the cap keeps the newest" "$BASH_PL" "$(tail -n 1 "$OUTBOX" | jq -c '{hook_event_name: "PostToolUse", session_id: .session_id, tool_use_id: .tool_use_id, tool_name: .tool_name, tool_input: .input, cwd: .cwd, tool_response: {}}')"

# Flush limits
reset
mkdir -p "$STATE"
i=0
while [ $i -lt 250 ]; do jq -nc --argjson i "$i" '{session_id: "q", tool_use_id: ("t" + ($i | tostring)), tool_name: "Bash", summary: "", input: {}, is_error: false, cwd: null, repo: null, host: null, occurred_at: "2026-01-01T00:00:00Z"}'; i=$((i + 1)); done >"$OUTBOX"
send "$BASH_PL"
eq "a flush sends at most 20 records" 20 "$(jq '.actions | length' "$(body)")"
eq "the rest stays queued" 230 "$(lines "$OUTBOX")"
eq "the queue is sent oldest first" t0 "$(jq -r '.actions[0].tool_use_id' "$(body)")"
reset
mkdir -p "$STATE"
i=0
big="$(rep x 15000)"
while [ $i -lt 100 ]; do jq -nc --arg big "$big" --argjson i "$i" '{session_id: "q", tool_use_id: ("t" + ($i | tostring)), tool_name: "Bash", summary: $big, input: {}, is_error: false, cwd: null, repo: null, host: null, occurred_at: "2026-01-01T00:00:00Z"}'; i=$((i + 1)); done >"$OUTBOX"
send "$BASH_PL"
size="$(wc -c <"$(body)")"
n="$(jq '.actions | length' "$(body)")"
[ "$size" -le 262144 ] && [ "$n" -ge 10 ] && [ "$n" -lt 20 ] && ok "a flush stays within the 256 KiB body limit ($n records, $size bytes)" || no "body limit: $n records, $size bytes"
eq "the records that did not fit stay queued" "$((100 - n))" "$(lines "$OUTBOX")"
reset
mkdir -p "$STATE"
printf '{"session_id":"q","tool_use_id":"a"}\nnot json\n[1]\n{"session_id":"q","tool_use_id":"b"}\n' >"$OUTBOX"
send "$BASH_PL"
eq "a flush skips lines that are not objects" 2 "$(jq '.actions | length' "$(body)")"
reset
mkdir -p "$STATE"
printf '{"n":1}\n{"n":2}\n' >"$OUTBOX"
printf '200\n400\n' >"$LOG/codes"
send "$BASH_PL"
eq "a batch the hub refuses for good is dropped" 0 "$(lines "$OUTBOX")"
reset
mkdir -p "$STATE"
printf '{"n":1}\n{"n":2}\n' >"$OUTBOX"
printf '200\n503\n' >"$LOG/codes"
send "$BASH_PL"
eq "a batch that fails retryably stays queued" 2 "$(lines "$OUTBOX")"
[ -s "$STATE/retry-at" ] && ok "and retry-at is set" || no "no retry-at after a failed flush"
reset
mkdir -p "$STATE/lock"
printf '{"n":1}\n' >"$OUTBOX"
send "$BASH_PL"
eq "a fresh lock holds the flush off: one request, queue kept" "1|1" "$(calls)|$(lines "$OUTBOX")"
touch -t 200001010000 "$STATE/lock"
send "$BASH_PL"
eq "a stale lock is reclaimed and the queue flushed" "0|3" "$(lines "$OUTBOX")|$(calls)"
[ ! -e "$STATE/lock" ] && ok "the lock is released" || no "the lock remains"
reset
mkdir -p "$STATE"
printf '{"n":1}\n' >"$STATE/outbox.work"
send "$BASH_PL"
eq "a work file left by a crash is merged and flushed" "0|1" "$(lines "$OUTBOX")|$(jq '.actions | length' "$(body)")"
reset
mkdir -p "$STATE"
i=0
while [ $i -lt 45 ]; do jq -nc --argjson i "$i" '{session_id: "q", tool_use_id: ("t" + ($i | tostring)), tool_name: "Bash", summary: "", input: {}, is_error: false, cwd: null, repo: null, host: null, occurred_at: "2026-01-01T00:00:00Z"}'; i=$((i + 1)); done >"$OUTBOX"
printf '200\n403:<!DOCTYPE html><html>\n' >"$LOG/codes"
send "$BASH_PL"
eq "a blocked batch is dropped whole: 25 of the 45 remain" 25 "$(lines "$OUTBOX")"
eq "the blocked batch sets no backoff" no "$([ -e "$STATE/retry-at" ] && echo yes || echo no)"
eq "the next batch starts after the dropped one" t20 "$(head -n 1 "$OUTBOX" | jq -r .tool_use_id)"
send "$BASH_PL"
eq "the next success flushes the next 20" "20|5" "$(jq '.actions | length' "$(body)")|$(lines "$OUTBOX")"
send "$BASH_PL"
eq "and the outbox then drains" "5|0" "$(jq '.actions | length' "$(body)")|$(lines "$OUTBOX")"

# Missing tools
reset
printf '%s' "$BASH_PL" | PATH="$T/base" "$T/base/bash" "$HOOK" PostToolUse >"$T/out" 2>"$T/err"
eq "without jq, curl and az: exit 0, silent" "0|" "$?|$(cat "$T/out" "$T/err")"
ln -s "$(command -v jq)" "$T/base/jq"
reset
printf '%s' "$BASH_PL" | PATH="$T/base" "$T/base/bash" "$HOOK" PostToolUse >"$T/out" 2>"$T/err"
eq "without curl: exit 0, silent" "0|" "$?|$(cat "$T/out" "$T/err")"
ln -s "$FAKE/curl" "$T/base/curl"
reset
unset AGENT_HUB_DEV_USER
printf '%s' "$BASH_PL" | PATH="$T/base" "$T/base/bash" "$HOOK" PostToolUse >"$T/out" 2>"$T/err"
eq "without az, a launch token or a dev user: exit 0, no request" "0||0" "$?|$(cat "$T/out" "$T/err")|$(calls)"
[ ! -e "$STATE" ] || [ -z "$(ls "$STATE")" ] && ok "and no state is written" || no "state: $(ls "$STATE")"
export AGENT_HUB_DEV_USER=dev@example.com
reset
printf '%s' "$BASH_PL" | PATH="$T/base" "$T/base/bash" "$HOOK" PostToolUse >"$T/out" 2>"$T/err"
eq "with the dev user and no az, it sends" 1 "$(calls)"
rm "$T/base/curl"
for variant in nocurl noaz; do
    reset
    [ "$variant" = noaz ] && unset AGENT_HUB_DEV_USER && ln -s "$FAKE/curl" "$T/base/curl"
    head -c 2000000 /dev/zero | tr '\0' a | PATH="$T/base" "$T/base/bash" "$HOOK" PostToolUse >/dev/null 2>&1
    st=("${PIPESTATUS[@]}")
    [ "${st[0]}" = 0 ] && [ "${st[1]}" = 0 ] && [ "${st[2]}" = 0 ] && ok "a 2 MB payload with $variant leaves the writer at 0" || no "large payload ($variant): statuses ${st[*]}"
done
export AGENT_HUB_DEV_USER=dev@example.com
reset
head -c 2000000 /dev/zero | tr '\0' a | PATH="$FAKE:$PATH" bash "$HOOK" PostToolUse >/dev/null 2>&1
st=("${PIPESTATUS[@]}")
[ "${st[0]}" = 0 ] && [ "${st[1]}" = 0 ] && [ "${st[2]}" = 0 ] && ok "a 2 MB payload that is not JSON leaves the writer at 0" || no "large payload: statuses ${st[*]}"
reset
rep a 2000000 | jq -Rsc '{hook_event_name: "PostToolUse", session_id: "s", tool_use_id: "t", tool_name: "Bash", tool_input: {command: .}}' | PATH="$FAKE:$PATH" bash "$HOOK" PostToolUse
eq "a 2 MB command is sent, cut" "1|true" "$(calls)|$(jq -r ".actions[0].input | has(\"truncated\")" "$(body)")"

# A first post that took over 5 s skips the flush
mkdir -p "$T/clock"
REAL_DATE="$(command -v date)"
export REAL_DATE
cat >"$T/clock/date" <<'FAKE'
#!/bin/sh
# Every `date +%s` after the first one in a run reads ten seconds later.
if [ "$*" = "+%s" ]; then
    n=$(cat "$LOG/daten" 2>/dev/null || echo 0)
    n=$((n + 1))
    echo "$n" >"$LOG/daten"
    [ "$n" -ge 2 ] && echo $(($("$REAL_DATE" +%s) + 10)) && exit 0
fi
exec "$REAL_DATE" "$@"
FAKE
chmod +x "$T/clock/date"
reset
mkdir -p "$STATE"
printf '{"session_id":"q","tool_use_id":"old"}\n' >"$OUTBOX"
printf '%s' "$BASH_PL" | PATH="$T/clock:$FAKE:$PATH" bash "$HOOK" PostToolUse >/dev/null 2>&1
eq "a first post that took over 5 s skips the flush: one request, queue kept" "1|1" "$(calls)|$(lines "$OUTBOX")"
reset
mkdir -p "$STATE"
printf '{"session_id":"q","tool_use_id":"old"}\n' >"$OUTBOX"
send "$BASH_PL"
eq "a quick first post flushes the queue" "2|0" "$(calls)|$(lines "$OUTBOX")"

# Cleanup on a signal
reset
printf '%s' "$BASH_PL" | FAKE_SLEEP=1 PATH="$FAKE:$PATH" bash "$HOOK" PostToolUse >/dev/null 2>&1 &
pid=$!
i=0
while [ ! -e "$LOG/curl.1.argv" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
ls "$STATE"/cfg.* >/dev/null 2>&1 && ok "the curl config exists while curl runs" || no "no cfg during the request"
kill -TERM "$pid"
wait "$pid"
eq "a SIGTERM leaves no per-process file behind" "" "$(ls "$STATE" | grep -E '\.[0-9]+$')"

# Queue-only runs beside repeated flushes
reset
mkdir -p "$STATE"
(
    i=0
    while [ $i -lt 15 ]; do
        rm -f "$STATE/retry-at"
        printf '%s' "$(pl Bash '{"command":"a"}' | jq -c --arg t "flusher_$i" '.tool_use_id = $t')" | FAKE_CODE=200 PATH="$FAKE:$PATH" bash "$HOOK" PostToolUse >/dev/null 2>&1
        i=$((i + 1))
    done
) &
i=0
while [ $i -lt 20 ]; do
    (printf '%s' "$(pl Bash '{"command":"a"}' | jq -c --arg t "queued_$i" '.tool_use_id = $t')" | env -u AGENT_HUB_DEV_USER FAKE_AZ_FAIL=1 PATH="$FAKE:$PATH" bash "$HOOK" PostToolUse >/dev/null 2>&1) &
    i=$((i + 1))
done
wait
seen="$( { cat "$OUTBOX"; cat "$LOG"/pid.*.stdin; } 2>/dev/null | jq -r '.tool_use_id // (.actions[]?.tool_use_id)' 2>/dev/null)"
missing=0
i=0
while [ $i -lt 20 ]; do
    printf '%s\n' "$seen" | grep -qx "queued_$i" || missing=$((missing + 1))
    i=$((i + 1))
done
eq "20 parallel queue-only runs beside repeated flushes lose no record" 0 "$missing"

# PII in what is sent
reset
send "$(pl Bash '{"command":"mail jane.doe@gmail.com 07700 900123 AB123456C"}')"
is "an email, a phone number and a NINO in a Bash command are redacted" '.actions[0] | .summary == "mail [EMAIL] [PHONE] [NINO]" and .input.command == "mail [EMAIL] [PHONE] [NINO]"'
reset
send "$(pl Write "$(jq -nc --arg c "address: 10 High Street, SW1A 1AA $(rep x 5000)" '{file_path:"/a/b.txt",content:$c}')")"
is "a postcode in a Write is redacted" '.actions[0].input | tojson | contains("[POSTCODE]") and (contains("SW1A") | not)'
is "the redacted record still meets the limits" '.actions[0] | ((.input | tojson | utf8bytelength) <= 4096) and (.summary | length <= 500)'

# Control characters in header values
reset
AGENT_HUB_DEV_USER=$'dev@example.com\nX-Evil: 1' send "$BASH_PL"
eq "a dev user with a newline is not sent and the record is queued" "0|1" "$(calls)|$(lines "$OUTBOX")"
reset
AGENT_HUB_DEV_USER=$'dev@example.com\t' send "$BASH_PL"
eq "a dev user with a tab is not sent" 0 "$(calls)"
reset
AGENT_HUB_LAUNCH_TOKEN=$'tok\rX' AGENT_HUB_VIRTUAL_AGENT_ID=va-1 send "$BASH_PL"
eq "a launch token with a CR is not sent and the record is queued" "0|1" "$(calls)|$(lines "$OUTBOX")"
reset
AGENT_HUB_CONVERSATION_ID=$'abc\nX-Evil: 1' send "$BASH_PL"
eq "a conversation id with a newline is dropped but the record is sent" 1 "$(calls)"
grep -q 'X-Agent-Hub-Conversation\|X-Evil' "$LOG/curl.1.cfg" && no "the bad conversation header was sent" || ok "only the conversation header is dropped"
reset
(unset AGENT_HUB_DEV_USER; printf '%s' "$BASH_PL" | PATH="$FAKE:$PATH" FAKE_AZ_TOKEN=$'tok\nX' bash "$HOOK" PostToolUse >/dev/null 2>&1)
eq "an az token with a newline is not sent and the record is queued" "0|1" "$(calls)|$(lines "$OUTBOX")"

# Usage
reset
printf '%s' "$BASH_PL" | PATH="$FAKE:$PATH" bash "$HOOK" Stop >/dev/null 2>&1
eq "an unexpected event is a usage error and sends nothing" "64|0" "$?|$(calls)"

# Concurrency
reset
i=0
while [ $i -lt 10 ]; do
    (printf '%s' "$(pl Bash '{"command":"a"}' | jq -c --arg t "toolu_$i" '.tool_use_id = $t')" | FAKE_CODE=503 PATH="$FAKE:$PATH" bash "$HOOK" PostToolUse >/dev/null 2>&1) &
    i=$((i + 1))
done
wait
eq "10 parallel runs against a failing hub leave 10 lines" 10 "$(lines "$OUTBOX")"
eq "every line is valid JSON" 10 "$(jq -c . "$OUTBOX" 2>/dev/null | wc -l | tr -d ' ')"
eq "every record is distinct" 10 "$(jq -r .tool_use_id "$OUTBOX" | sort -u | wc -l | tr -d ' ')"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
