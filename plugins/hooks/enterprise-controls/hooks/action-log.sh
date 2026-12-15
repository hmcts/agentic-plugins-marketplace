#!/usr/bin/env bash
# action-log: ship each tool call to agent-hub (hmcts/dtsse-agent-hub) as an action record.
#
# Usage: action-log.sh PostToolUse|PostToolUseFailure   (hook JSON on stdin)
#
# The record is valid by construction against the hub's POST /api/agent/actions schema, since one invalid
# action makes the hub refuse the whole batch. A send the hub did not take, for a reason that can clear,
# is queued in outbox.jsonl and retried with the next successful send; the hub dedupes on
# (user, session, tool_use_id), so resending is safe. State lives in ${TMPDIR:-/tmp}/enterprise-controls-<uid>/.
#
# Needs jq and curl, and either a launch token (AGENT_HUB_LAUNCH_TOKEN with AGENT_HUB_VIRTUAL_AGENT_ID),
# AGENT_HUB_DEV_USER, or the Azure CLI signed in. Without them it does nothing. It always exits 0.
#
# Bash 3.2 compatible: macOS runs hooks under /bin/bash.

set -u
umask 077

payload="$(cat)"

case "${1:-}" in
    PostToolUse | PostToolUseFailure) EVENT="$1" ;;
    *) printf 'usage: action-log.sh PostToolUse|PostToolUseFailure  (hook JSON on stdin)\n' >&2; exit 64 ;;
esac

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=support/_secret_scan.sh disable=SC1091
. "$HERE/support/_secret_scan.sh"

URL="${AGENT_HUB_URL:-https://agent-hub.aat.platform.hmcts.net}"
while [ "${URL%/}" != "$URL" ]; do URL="${URL%/}"; done
SCOPE="${AGENT_HUB_SCOPE:-api://dtsse-agent-hub/.default}"
TOKFILE=
OUTBOX_MAX=500
BATCH_MAX=20
BATCH_BYTES=250000

pod=0
if [ -n "${AGENT_HUB_LAUNCH_TOKEN:-}" ] && [ -n "${AGENT_HUB_VIRTUAL_AGENT_ID:-}" ]; then pod=1; fi
command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 || exit 0
if [ "$pod" = 0 ] && [ -z "${AGENT_HUB_DEV_USER:-}" ]; then
    command -v az >/dev/null 2>&1 || exit 0
fi

D="${TMPDIR:-/tmp}/enterprise-controls-$(id -u)"
mkdir -p "$D" 2>/dev/null
[ -d "$D" ] && [ ! -L "$D" ] && [ -O "$D" ] || exit 0
chmod 700 "$D" 2>/dev/null

held=0
# shellcheck disable=SC2329  # run by the EXIT trap
cleanup() {
    rm -f "$D"/*."$$"
    if [ "$held" = 1 ]; then rmdir "$D/lock" 2>/dev/null; fi
}
trap cleanup EXIT
trap 'exit 0' HUP INT TERM

now_s=$(date -u '+%s %Y-%m-%dT%H:%M:%SZ')
now="${now_s%% *}"
iso="${now_s#* }"
# The hub accepts the years 2000 to 2999; a machine whose clock was never set must not poison a batch.
case "$iso" in 2[0-9][0-9][0-9]-*) ;; *) exit 0 ;; esac

slug() {
    printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C sed 's/[^a-z0-9-][^a-z0-9-]*/-/g; s/^-*//; s/-*$//' | cut -c1-64
}

# The name of the git repository the session is in, or nothing outside one.
repo_of() {
    local top
    case "$1" in /*) ;; *) return 0 ;; esac
    top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || return 0
    slug "$(basename "$top")"
}

leaks() { secret_scan_text "$1"; [ $? -ne 1 ]; }

# The hub's Zod .max(n) counts UTF-16 code units, so a character above U+FFFF costs 2. clip16 keeps the
# longest prefix of whole characters that fits. The 4096-byte input limit is in UTF-8 bytes, handled by fit below.
# shellcheck disable=SC2016  # a jq program
JQ_DEFS='
def sendable: split("\u0000") | join("");
def clip16($n):
    sendable | .[0:$n] | explode
    | reduce .[] as $c ({o: [], u: 0};
        ($c | if . > 65535 then 2 else 1 end) as $w
        | if .u + $w <= $n then .o += [$c] | .u += $w else .u = $n + 1 end)
    | .o | implode;
'

# build_record: the action as one line of JSON, or nothing when the session id is unusable.
build_record() {
    local rec summary itext sl=0 il=0
    rec=$(printf '%s' "$payload" | jq -c --arg event "$EVENT" --arg now "$iso" --arg uniq "$now-$$-$RANDOM" "$JQ_DEFS"'
        def s: if type == "string" then . else "" end;
        def first_short: [.[] | select(type == "string" and length > 0 and length <= 200)][0] // "";
        def summarise($tool; $in):
            if $tool == "Bash" then $in.command | s
            elif $tool == "Read" or $tool == "Edit" or $tool == "Write" then $in.file_path | s
            elif $tool == "NotebookEdit" then $in.notebook_path | s
            elif $tool == "Grep" or $tool == "Glob" then [($in.pattern | s), ($in.path | s)] | map(select(. != "")) | join(" ")
            elif $tool == "WebFetch" then $in.url | s
            elif $tool == "Task" or $tool == "Agent" then $in.description | s
            elif $tool | startswith("mcp__") then $in | first_short
            else "" end;
        (.session_id | s) as $sid
        | select($sid | test("^[A-Za-z0-9_-]{1,128}$"))
        | (.tool_name | s | clip16(200) | if . == "" then "unknown" else . end) as $tool
        | (.hook_event_name | s | if . == "" then $event else . end) as $ev
        | (.tool_input | if type == "object" then . else {} end) as $in
        | (.tool_use_id | s) as $tid
        | (.tool_response | if type == "object" then . else {} end) as $resp
        | {
            session_id: $sid,
            tool_use_id: (if ($tid | length) <= 200 and ($tid | test("^[A-Za-z0-9:_-]+$")) then $tid
                          else "spool-" + ($tool | gsub("[^A-Za-z0-9:_-]"; "_") | .[0:100]) + "-" + $uniq end),
            tool_name: $tool,
            summary: (summarise($tool; $in) | sendable),
            input: ((.tool_input // {}) | walk(if type == "string" then sendable
                                               elif type == "object" then with_entries(.key |= sendable)
                                               else . end)),
            is_error: ($ev == "PostToolUseFailure" or $resp.is_error == true or $resp.interrupted == true),
            cwd: (.cwd | s | clip16(1024) | if . == "" then null else . end),
            occurred_at: $now
        }' 2>/dev/null) || return 1
    [ -n "$rec" ] || return 1

    summary=$(printf '%s' "$rec" | jq -r '.summary')
    itext=$(printf '%s' "$rec" | jq -r '.input | ([.. | strings] | join("\n")), tojson')
    leaks "$summary" && sl=1
    leaks "$itext" && il=1
    local cwd repo host
    cwd=$(printf '%s' "$rec" | jq -r '.cwd // ""')
    repo=$(repo_of "$cwd")
    host=$(uname -n 2>/dev/null)

    printf '%s' "$rec" | jq -c --arg sl "$sl" --arg il "$il" --arg repo "$repo" --arg host "$host" "$JQ_DEFS"'
        def size($j; $n): {truncated: $j[0:$n]} | tojson | utf8bytelength;
        def fit($j): {truncated: $j[0:(4080 | until(size($j; .) <= 4096; . - ([1, ((size($j; .) - 4096) / 6 | floor)] | max)))]};
        .summary = (if $sl == "1" then .tool_name else .summary | clip16(500) end)
        | .input = (if $il == "1" then {redacted: "secret"}
                    else (.input | tojson) as $j | if ($j | utf8bytelength) <= 4096 then .input else fit($j) end end)
        | .repo = (if $repo == "" then null else $repo end)
        | .host = ($host | clip16(255) | if . == "" then null else . end)'
}

esc() { printf '%s' "$1" | sed 's/[\\"]/\\&/g'; }

# bearer: an Azure access token for the hub, cached with its expiry until five minutes before it. The cache
# file is named for the hub and scope, so a changed AGENT_HUB_URL or AGENT_HUB_SCOPE never reuses a token.
bearer() {
    local exp="" tok="" out eo
    TOKFILE="$D/token-$(printf '%s %s' "$URL" "$SCOPE" | cksum | cut -d' ' -f1)"
    if [ -f "$TOKFILE" ] && [ ! -L "$TOKFILE" ] && [ -O "$TOKFILE" ]; then
        { read -r exp; read -r tok; } <"$TOKFILE"
        case "$exp" in '' | *[!0-9]*) tok="" ;; esac
        if [ -n "$tok" ] && [ "$exp" -gt $((now + 300)) ]; then BEARER="$tok"; return 0; fi
    fi
    out=$(az account get-access-token --scope "$SCOPE" -o json 2>/dev/null) || return 1
    tok=$(printf '%s' "$out" | jq -r '.accessToken // empty') || return 1
    [ -n "$tok" ] || return 1
    exp=$(printf '%s' "$out" | jq -r '(.expires_on | tonumber?) // empty' 2>/dev/null)
    if [ -z "$exp" ]; then
        eo=$(printf '%s' "$out" | jq -r '.expiresOn // empty')
        exp=$(date -d "$eo" +%s 2>/dev/null || date -j -f '%Y-%m-%d %H:%M:%S' "${eo%.*}" +%s 2>/dev/null) || exp=$((now + 1800))
    fi
    printf '%s\n%s\n' "$exp" "$tok" >"$TOKFILE.$$" && mv "$TOKFILE.$$" "$TOKFILE"
    BEARER="$tok"
}

# make_cfg: the request headers as a curl config file, so no credential is on a command line.
make_cfg() {
    CFG="$D/cfg.$$"
    local auth
    if [ "$pod" = 1 ]; then
        auth="Authorization: Bearer $AGENT_HUB_LAUNCH_TOKEN"
    elif [ -n "${AGENT_HUB_DEV_USER:-}" ]; then
        auth="X-Dev-User: $AGENT_HUB_DEV_USER"
    else
        bearer || return 1
        auth="Authorization: Bearer $BEARER"
    fi
    {
        printf 'header = "Content-Type: application/json"\n'
        printf 'header = "%s"\n' "$(esc "$auth")"
        if [ -n "${AGENT_HUB_CONVERSATION_ID:-}" ]; then
            printf 'header = "X-Agent-Hub-Conversation: %s"\n' "$(esc "$AGENT_HUB_CONVERSATION_ID")"
        fi
    } >"$CFG"
}

# post <body-file>: sets V to ok, drop (the hub will never take it) or retry.
# A 4xx whose body is markup comes from the WAF in front of the hub, not the app, which answers in JSON:
# resending the same text is refused again, so it is dropped. The exception is a 404, where the app's own
# not-found page, which is markup, means the route is missing and may appear after a deploy.
post() {
    local code markup=0
    code=$(curl -sS --max-time 10 -K "$CFG" --data-binary @- -o "$D/resp.$$" -w '%{http_code}' "$URL/api/agent/actions" <"$1" 2>/dev/null) || true
    [ "$(head -c 200 "$D/resp.$$" 2>/dev/null | tr -d ' \t\r\n' | cut -c1)" = "<" ] && markup=1
    [ "$code" = 401 ] && [ -n "$TOKFILE" ] && rm -f "$TOKFILE"
    case "$code" in
        2??) V=ok ;;
        404) if [ "$markup" = 1 ]; then V=retry; else V=drop; fi ;;
        4??) if [ "$markup" = 1 ]; then V=drop; else
                case "$code" in 401 | 403 | 408 | 429) V=retry ;; *) V=drop ;; esac
            fi ;;
        *) V=retry ;;
    esac
}

lock() {
    if ! mkdir "$D/lock" 2>/dev/null; then
        [ -n "$(find "$D/lock" -maxdepth 0 -mmin +1 2>/dev/null)" ] || return 1
        rmdir "$D/lock" 2>/dev/null
        mkdir "$D/lock" 2>/dev/null || return 1
    fi
    held=1
    if [ -e "$D/outbox.work" ]; then
        cat "$D/outbox.work" >>"$D/outbox.jsonl" && rm -f "$D/outbox.work"
    fi
}
unlock() { rmdir "$D/lock" 2>/dev/null; held=0; }

# queue <record>: append under the lock that flush and trim hold, waiting up to about 2 s for it. Without
# the lock the record is appended anyway: a rare duplicate, which the hub dedupes, beats a lost record.
queue() {
    local deadline
    deadline=$(($(date +%s) + 2))
    until lock; do
        [ "$(date +%s)" -lt "$deadline" ] || break
        sleep 0.1 2>/dev/null || sleep 1
    done
    printf '%s\n' "$1" >>"$D/outbox.jsonl"
    [ "$held" = 1 ] || return 0
    if [ "$(($(wc -l <"$D/outbox.jsonl")))" -gt "$OUTBOX_MAX" ] && mv "$D/outbox.jsonl" "$D/outbox.work" 2>/dev/null; then
        tail -n "$OUTBOX_MAX" "$D/outbox.work" >>"$D/outbox.jsonl"
        rm -f "$D/outbox.work"
    fi
    unlock
}

# Backoff from 5 s, doubling to 300 s; retry-at holds the epoch before which the network is not tried.
failed() {
    local backoff=0
    [ -f "$D/retry-at" ] && read -r _ backoff <"$D/retry-at"
    case "$backoff" in '' | *[!0-9]*) backoff=0 ;; esac
    backoff=$((backoff * 2))
    [ "$backoff" -ge 5 ] || backoff=5
    [ "$backoff" -le 300 ] || backoff=300
    printf '%s %s\n' $((now + backoff)) "$backoff" >"$D/retry-at"
}

# flush: one batch of queued records, at most BATCH_MAX and inside the hub's 256 KiB body limit.
flush() {
    local n
    [ -s "$D/outbox.jsonl" ] || [ -e "$D/outbox.work" ] || return 0
    lock || return 0
    if mv "$D/outbox.jsonl" "$D/outbox.work" 2>/dev/null; then
        LC_ALL=C awk -v max="$BATCH_BYTES" -v n="$BATCH_MAX" \
            'c < n && b + length($0) + 1 <= max { b += length($0) + 1; c++; print; next } { exit }' \
            "$D/outbox.work" >"$D/lines.$$"
        n=$(($(wc -l <"$D/lines.$$")))
        jq -Rsc 'split("\n") | map(select(length > 0) | fromjson? | select(type == "object")) | select(length > 0) | {actions: .}' \
            <"$D/lines.$$" >"$D/body.$$" 2>/dev/null
        V=drop
        [ -s "$D/body.$$" ] && post "$D/body.$$"
        if [ "$V" = retry ]; then
            failed
            cat "$D/outbox.work" >>"$D/outbox.jsonl"
        else
            tail -n +$((n + 1)) "$D/outbox.work" >>"$D/outbox.jsonl"
        fi
        rm -f "$D/outbox.work"
    fi
    unlock
}

rec=$(build_record) || exit 0
[ -n "$rec" ] || exit 0

retry_at=0
[ -f "$D/retry-at" ] && read -r retry_at _ <"$D/retry-at"
case "$retry_at" in '' | *[!0-9]*) retry_at=0 ;; esac
if [ "$now" -lt "$retry_at" ]; then
    queue "$rec"
    exit 0
fi

if ! make_cfg; then
    failed
    queue "$rec"
    exit 0
fi

printf '{"actions":[%s]}' "$rec" >"$D/body.$$"
sent_at=$(date +%s)
post "$D/body.$$"
took=$(($(date +%s) - sent_at))
case "$V" in
    ok)
        rm -f "$D/retry-at"
        # A slow hub would carry the hook past its timeout inside the flush; the queue waits for a quicker send.
        [ "$took" -gt 5 ] || flush
        ;;
    drop) rm -f "$D/retry-at" ;;
    *) failed; queue "$rec" ;;
esac
exit 0
