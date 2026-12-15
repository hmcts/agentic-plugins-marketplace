#!/usr/bin/env bash
# pii-guard: Claude Code PostToolUse hook that redacts personal data from tool output
# before the model provider sees it. Part of the enterprise-controls plugin.
#
# Usage (hook JSON on stdin):
#   pii-guard.sh tool        Claude Code: print updatedToolOutput, the tool response in its original
#                            shape with every string redacted. It replaces what the model sees and
#                            what the local transcript stores.
#   pii-guard.sh tool --codex  Codex (not wired by this plugin): PostToolUse cannot replace output, but a blocking hook's reason
#                            is sent to the model instead of the tool result. When something was
#                            redacted this blocks with the redacted output as the reason.
#
# This guards against accidents, not deliberate evasion. Prod is recognised from the call's text, so
# some routes are missed (see Known gaps).
#
# Only sources that can hold real data are redacted, with the pattern set from
# support/pii-patterns.jq; everything else is left byte-exact so test data stays editable.
# A call is redacted when it is:
#   production   the prod bastion, a prod kubectl context, Azure subscription or Postgres host, a
#                hmcts.net or service.gov.uk host without a non-prod marker (aat, demo, ithc,
#                perftest, preview, staging, stg, sandbox, dev, test, ptl, nonprod, localhost, or an
#                internal tool host: build.hmcts.net or any *-build.hmcts.net, tools.hmcts.net,
#                design-system.service.gov.uk or github.com), an az command whose
#                --subscription or -s (or, with none, default subscription in azureProfile.json) is
#                a prod subscription, or an Azure MCP call that names prod or a subscription that
#                azureProfile.json shows is prod. A Bash command is judged on its segments that are
#                not searches or git reads (grep, rg, find, git log, ...), which never count, after
#                sudo, env, time, timeout, nice, watch and xargs are stripped. Any prod host in
#                those segments makes that call production; the prod table applies to them alone,
#                and the kubectl current-context check runs only when kubectl is a command with no
#                --context. A Read or Grep is not matched against the prod table. WebFetch is never
#                production, as it cannot sign in. The Bash description is not read;
#   real data    anything under ~/Downloads, or a .vtt, .csv, .xlsx or .xls file that git does not
#                track (or that is not in a git repo). The file is the one the call reads: a Read's
#                file_path, a Grep's path or, for a Grep of a directory, the files it returned, or
#                an existing path named in a Bash command (quotes and escapes respected, globs
#                expanded, and paths after a cd resolved against its target). MCP and WebFetch calls
#                do not trigger this rule;
#   sticky prod  any call in a session that showed clear prod access within ENTERPRISE_CONTROLS_PII_PROD_TTL
#                seconds (default 7200; 0 turns it off), so a tunnel opened earlier, background
#                output or a browser snapshot after navigating to prod are covered. Only these start
#                or refresh the window: the prod table, an az prod subscription, a prod kubectl
#                current context, a prod Azure MCP call, or any MCP call naming a prod host (a
#                browser carries a signed-in session). A prod host in a Bash command redacts that
#                call only. Calls that only read git-tracked files are exempt: a Read of one, a
#                Grep whose matches are all tracked, a Bash command made only of git
#                diff/log/show/status/blame, or one made only of git reads and file viewers (cat
#                head tail less more sed without -i awk wc diff cmp jq yq file stat ls bat nl sort
#                uniq cut tr column, cd aside) that names existing files that are all tracked.
#                Running a tracked program is not exempt. Needs the hook input's session_id; the
#                flag files live in ${TMPDIR:-/tmp}/enterprise-controls-pii-<uid>/.
# Everything else is passed through. The classifier below is a table of regexes; extend the tables.
#
# Known gaps: other CLIs and wrappers it does not parse (find -exec, stern, helm with a prod current
# context); background commands reading real-data files; Monitor output; outputs large
# enough to exceed the hook timeout pass through unredacted; chained cd and pushd are not followed; lines
# over 2000 characters are cut into chunks, so a value split at a chunk edge, or a partial value
# on a very long line with no spaces or punctuation, can be missed; in sticky mode new untracked
# files are redacted too, deliberately, so output written to a file and read back is covered; the
# parsing is separate from secret-guard's.
#
# Nothing is printed and the exit status is 0 when nothing matched. A missing jq, unreadable
# pattern file or unparseable input fails open with a one-line warning. ENTERPRISE_CONTROLS_PII_GUARD_DISABLE=1
# turns the hook off.
#
# Bash 3.2 compatible: macOS runs hooks under /bin/bash.

set -u
set -f

[[ "${ENTERPRISE_CONTROLS_PII_GUARD_DISABLE:-}" == 1 ]] && exit 0

HERE="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"

warn() { printf 'pii-guard: %s\n' "$*" >&2; }

MODE="${1:-}"
FLAG="${2:-}"
case "$MODE:$FLAG" in
    tool: | tool:--codex) ;;
    *) printf 'usage: pii-guard tool [--codex]  (hook JSON on stdin)\n' >&2; exit 64 ;;
esac

if ! command -v jq >/dev/null 2>&1; then
    warn "jq not found; skipping the redaction"
    exit 0
fi

# Source classification. Every table is matched against the lower-cased text of the call: the
# command, paths and URL, or for MCP tools every string in the input.

# A word-like "prod": not part of nonprod, preprod or a longer word.
PROD='(^|[^a-z])prod([^a-z]|$)'

PROD_RES=(
    # The production bastion and az ssh or bastion sessions to production hosts.
    'bastion-prod|bastion\.prod'
    "az +(ssh|network +bastion)[^|;&]*$PROD"
    # Postgres clients and connection variables naming a prod host or database, and prod flexible servers.
    "(psql|pg_dump|pg_restore|pgcli|postgres)[^|;&]*$PROD"
    'pghost=[^ ]*[-.]prod'
    '[-.]prod[a-z0-9-]*\.postgres\.database\.azure\.com'
    # kubectl and kubectx with an explicit prod context.
    '(--context[ =]+|use-context +|kubectx +)["'"'"']?([a-z0-9_./:@-]*[-_./:@])?prod([^a-z]|$)'
    # Internal DNS for the production compute cluster.
    'core-compute-prod|[-.]prod\.internal'
)

# Hosts under these suffixes are production unless they carry a non-prod marker.
PROD_HOST_RE='(^|[^a-z0-9@.-])([a-z0-9][a-z0-9.-]*\.(hmcts\.net|service\.gov\.uk))'
NONPROD_HOST_RE='(^|[.-])(aat|demo|ithc|perftest|preview|staging|stg|sandbox|sbox|dev|test|ptl|ptlsbox|nonprod|localhost)([.-]|$)'

# Internal tool hosts: never prod data, whatever their suffix.
NOT_PROD_HOSTS=(tools.hmcts.net design-system.service.gov.uk github.com)
NOT_PROD_BUILD_RE='(^|[.-])build\.hmcts\.net$'

# Real-data files: under a Downloads directory, or one of these extensions and untracked by git.
DOWNLOADS_RE='^(/home/[^/]+|/users/[^/]+)/downloads(/|$)'
REALDATA_EXT_RE='\.(vtt|csv|xlsx|xls)$'

# abs_path <path>: expand a leading ~, $HOME or ${HOME} and anchor a relative path at the cwd.
# shellcheck disable=SC2016,SC2088
abs_path() {
    local p="$1"
    case "$p" in
        "~") [[ -n "${HOME:-}" ]] && p="$HOME" ;;
        "~/"*) [[ -n "${HOME:-}" ]] && p="$HOME/${p:2}" ;;
        '$HOME' | '$HOME/'*) [[ -n "${HOME:-}" ]] && p="$HOME${p:5}" ;;
        '${HOME}' | '${HOME}/'*) [[ -n "${HOME:-}" ]] && p="$HOME${p:7}" ;;
        /*) ;;
        *) p="${CWD:+$CWD/}$p" ;;
    esac
    printf '%s' "$p"
}

# in_downloads <abs path>: the path is a Downloads directory or inside one.
in_downloads() {
    local lc home
    lc="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    [[ "$lc" =~ $DOWNLOADS_RE ]] && return 0
    [[ -n "${HOME:-}" ]] || return 1
    home="$(printf '%s' "$HOME" | tr '[:upper:]' '[:lower:]')/downloads"
    [[ "$lc" == "$home" || "$lc" == "$home"/* ]]
}

# tracked_file <abs path>: git tracks the file.
tracked_file() {
    local dir="${1%/*}"
    [[ "$1" == */* ]] || dir=.
    [[ -n "$dir" ]] || dir=/
    git -C "$dir" ls-files --error-unmatch -- "$1" >/dev/null 2>&1
}

# realdata_file <path> <any|exist>: the file holds real data. With exist, a path that is not on
# disk does not count.
realdata_file() {
    local p lc
    p="$(abs_path "$1")"
    [[ -n "$p" ]] || return 1
    [[ "$2" == exist && ! -e "$p" ]] && return 1
    in_downloads "$p" && return 0
    lc="$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')"
    [[ "$lc" =~ $REALDATA_EXT_RE ]] || return 1
    tracked_file "$p" && return 1
    return 0
}

# glob_realdata <token>: an unquoted glob token matches a real-data file, checking at most 50
# matches. Globbing is on only inside the subshell.
# shellcheck disable=SC2231,SC2317,SC2329
glob_realdata() {
    local ap
    ap="$(abs_path "$1")"
    (
        set +f
        IFS=
        n=0
        for m in $ap; do
            n=$((n + 1))
            [[ "$n" -gt 50 ]] && exit 1
            realdata_file "$m" exist && exit 0
        done
        exit 1
    )
}

# Bash command tokens worth checking, one per line prefixed g (an unquoted glob) or p. Quoted
# strings and backslash escapes stay in one token; unquoted tokens split on whitespace and shell
# operators.
# shellcheck disable=SC2016
BASH_TOKENS_JQ='
  ("\\\\.|" + $dq + "[^" + $dq + "]*" + $dq + "|" + $sq + "[^" + $sq + "]*" + $sq) as $quoted
  | [(.tool_input // {}) | del(.description?) | .. | strings] | join("\n")
  | [scan("(?:" + $quoted + "|[^\\s;&|<>()`=," + $dq + $sq + "\\\\])+")][]
  | . as $raw
  | ($raw | gsub($quoted; "") | test("[*?\\[]")) as $glob
  | ($raw | gsub("\\\\(?<c>.)|" + $dq + "(?<d>[^" + $dq + "]*)" + $dq + "|" + $sq + "(?<e>[^" + $sq + "]*)" + $sq; .c // .d // .e)) as $t
  | select($all or ($t | ascii_downcase | test("downloads|\\.(vtt|csv|xlsx|xls)$")))
  | (if $glob then "g" else "p" end) + $t'

# segment_kind <segment>: set SEG_KIND to the kind of command a shell segment runs: search (a
# search or git grep), gitread, cd, empty or other. SEG_WORD is its command word, after wrappers.
segment_kind() {
    local w x
    SEG_KIND=other
    SEG_WORD=""
    # shellcheck disable=SC2086
    set -- $1
    while [[ $# -gt 0 ]]; do
        case "$1" in
            sudo | time | nohup | exec | env | command | [A-Za-z_]*=*) shift ;;
            timeout | nice | watch | xargs)
                x="$1"
                shift
                while [[ "${1:-}" == -* ]]; do
                    case "$1" in -[sknILPd]) shift ;; esac
                    shift
                done
                [[ "$x" == timeout ]] && shift
                ;;
            *) break ;;
        esac
    done
    [[ $# -gt 0 ]] || { SEG_KIND=empty; return 0; }
    w="${1##*/}"
    SEG_WORD="$w"
    case "$w" in
        grep | egrep | fgrep | rg | ag | ack | find) SEG_KIND=search ;;
        cd) SEG_KIND="cd" ;;
        git)
            shift
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    -C | -c | --git-dir | --work-tree) shift 2 || break ;;
                    -*) shift ;;
                    *) break ;;
                esac
            done
            case "${1:-}" in
                log | show | diff | blame | status) SEG_KIND=gitread ;;
                grep) SEG_KIND=search ;;
            esac
            ;;
    esac
}

# shell_segments <command>: the command split into one segment per line, on ; & | and brackets,
# after backslash-newline continuations are joined. A quoted separator splits a segment too, which
# only makes a command look more complicated and so errs towards redacting.
shell_segments() {
    local c="$1"
    c="${c//\\$'\n'/ }"
    printf '%s' "$c" | sed 's/[0-9]*>&[0-9-]*//g' | tr ';&|()`' '\n'
}

# Commands that only display files. A sticky-mode call made of these and git reads, over tracked
# files, holds no real data.
VIEWERS=" cat head tail less more sed awk wc diff cmp jq yq file stat ls bat nl sort uniq cut tr column "

# analyse_bash: from the command, ALL_GIT (every command is a git read, cd aside), VIEW_ONLY (every
# command is a git read or a file viewer, cd aside), GIT_READS (a git read runs), HAS_KUBECTL
# (kubectl runs), AZ_TEXT (the az segments, one per line), NONSEARCH_TEXT (the segments that are
# not searches or git reads, joined with ;) and CD_DIRS (the cd targets).
analyse_bash() {
    local seg d others=0
    ALL_GIT=0 VIEW_ONLY=1 GIT_READS=0 HAS_KUBECTL=0 NONSEARCH_TEXT="" AZ_TEXT=""
    CD_DIRS=()
    while IFS= read -r seg; do
        segment_kind "$seg"
        case "$SEG_KIND" in
            search) others=1; VIEW_ONLY=0; continue ;;
            gitread) GIT_READS=1; continue ;;
            other)
                others=1
                case "$VIEWERS" in *" $SEG_WORD "*) ;; *) VIEW_ONLY=0 ;; esac
                if [[ "$SEG_WORD" == sed ]]; then
                    case " $TEXT " in *" -i"* | *" --in-place"*) VIEW_ONLY=0 ;; esac
                fi
                [[ "$SEG_WORD" == kubectl ]] && HAS_KUBECTL=1
                [[ "$SEG_WORD" == az ]] && AZ_TEXT="$AZ_TEXT"$'\n'"$seg"
                ;;
        esac
        NONSEARCH_TEXT="$NONSEARCH_TEXT;$seg"
    done <<<"$(shell_segments "$TEXT")"
    [[ "$others" == 0 && "$GIT_READS" == 1 ]] && ALL_GIT=1
    while IFS= read -r seg; do
        # shellcheck disable=SC2086
        set -- $seg
        [[ "${1:-}" == cd ]] || continue
        shift
        while [[ "${1:-}" == -* ]]; do shift; done
        d="${1:-}"
        d="${d#[\"\']}"
        d="${d%[\"\']}"
        [[ -n "$d" ]] && CD_DIRS+=("$(abs_path "$d")")
    done <<<"$(shell_segments "$RAW")"
}

# under_bases <fn> <arg...>: run fn with relative paths anchored at the cwd and then at each cd
# target, until it succeeds.
under_bases() {
    local fn="$1" save="$CWD" b rc=1
    shift
    for b in "$save" ${CD_DIRS[@]+"${CD_DIRS[@]}"}; do
        CWD="$b"
        if "$fn" "$@"; then rc=0; break; fi
    done
    CWD="$save"
    return $rc
}

# path_exists <path>: sets EP to the absolute path when it exists.
# shellcheck disable=SC2317,SC2329
path_exists() {
    local p
    p="$(abs_path "$1")"
    [[ -e "$p" ]] || return 1
    EP="$p"
}

# Paths a Grep returned, one per line: filenames, and the path prefix of each content line.
GREP_FILES_JQ='
  (.tool_response // null) | if type == "object" then
    ([(.filenames // [])[]? | strings] + [(.content // "" | strings | split("\n")[] | capture("^(?<p>[^:]+):").p)])
  else [] end
  | unique[]'
GREP_PATHS_JQ="$GREP_FILES_JQ"' | select(ascii_downcase | test("downloads|\\.(vtt|csv|xlsx|xls)$"))'

# embedded_realdata_names: names ending in a real-data extension inside the raw command, such as in
# a quoted script argument: quoted substrings, which may hold spaces, and unquoted path runs.
embedded_realdata_names() {
    local ext='(xlsx|xls|csv|vtt)'
    printf '%s' "$RAW" | grep -oEi -e "'[^']*\\.$ext'|\"[^\"]*\\.$ext\"|[A-Za-z0-9_./~\$@%+-]+\\.$ext" 2>/dev/null
}

# realdata: the file this call reads holds real data.
realdata() {
    local p tok
    case "$TOOL" in
        read) [[ -n "$PATHARG" ]] && realdata_file "$PATHARG" any ;;
        grep)
            p="$(abs_path "${PATHARG:-$CWD}")"
            if [[ -d "$p" ]]; then
                in_downloads "$p" && return 0
                while IFS= read -r tok; do
                    [[ -n "$tok" ]] && realdata_file "$tok" exist && return 0
                done <<<"$(printf '%s' "$INPUT" | jq -r "$GREP_PATHS_JQ" 2>/dev/null)"
                return 1
            fi
            realdata_file "$p" any
            ;;
        mcp__* | webfetch) return 1 ;;
        *)
            while IFS= read -r tok; do
                [[ -n "$tok" ]] || continue
                if [[ "${tok:0:1}" == g ]]; then
                    under_bases glob_realdata "${tok:1}" && return 0
                fi
                under_bases realdata_file "${tok:1}" exist && return 0
            done <<<"$(bash_tokens false)"
            while IFS= read -r tok; do
                [[ -n "$tok" ]] || continue
                tok="${tok#[\"\']}"
                tok="${tok%[\"\']}"
                under_bases realdata_file "$tok" exist && return 0
            done <<<"$(embedded_realdata_names)"
            return 1
            ;;
    esac
}

# profile_prod <sub> <text>: azureProfile.json has a subscription with a prod name that is the
# subscription <sub> (an id or a name), has its id in <text>, or, when both are empty, is the default.
profile_prod() {
    local prof="${AZURE_CONFIG_DIR:-${HOME:-}/.azure}/azureProfile.json"
    [[ -r "$prof" ]] || return 1
    LC_ALL=C sed $'1s/^\xef\xbb\xbf//' "$prof" | jq -e --arg sub "$1" --arg hay "$2" '
        any(.subscriptions[]?;
            (.name | ascii_downcase | test("(^|[^a-z])prod([^a-z]|$)"))
            and (if $sub == "" and $hay == "" then .isDefault == true
                 else (.id | ascii_downcase) as $i | (.name | ascii_downcase) as $n
                      | $i == $sub or $n == $sub or ($hay | contains($i)) end))' >/dev/null 2>&1
}

# profile_has <sub>: azureProfile.json has a subscription whose id or name is <sub>.
profile_has() {
    local prof="${AZURE_CONFIG_DIR:-${HOME:-}/.azure}/azureProfile.json"
    [[ -r "$prof" ]] || return 1
    LC_ALL=C sed $'1s/^\xef\xbb\xbf//' "$prof" | jq -e --arg sub "$1" '
        any(.subscriptions[]?; (.id | ascii_downcase) == $sub or (.name | ascii_downcase) == $sub)' >/dev/null 2>&1
}

# az_prod: an az command whose subscription is a prod one: the --subscription or -s argument, or
# the default in azureProfile.json. An -s value that is not a known subscription is something else,
# such as a slot, and the default applies.
az_prod() {
    local re sub=""
    [[ -n "$AZ_TEXT" ]] || return 1
    re='(^|[[:space:]])(--subscription|-s)[ =]+("([^"]*)"|'"'"'([^'"'"']*)'"'"'|([^[:space:]]+))'
    if [[ "$AZ_TEXT" =~ $re ]]; then
        sub="${BASH_REMATCH[4]}${BASH_REMATCH[5]}${BASH_REMATCH[6]}"
        [[ "$sub" =~ $PROD ]] && return 0
        profile_has "$sub" || sub=""
    fi
    profile_prod "$sub" ""
}

STATE_DIR="${TMPDIR:-/tmp}/enterprise-controls-pii-$(id -u)"

# touch_flag: record a prod call for this session.
touch_flag() {
    [[ -n "$SID" ]] || return 0
    if [[ ! -d "$STATE_DIR" ]]; then
        (umask 077 && mkdir -p "$STATE_DIR") 2>/dev/null
    fi
    [[ -O "$STATE_DIR" ]] && touch "$STATE_DIR/$SID" 2>/dev/null
    return 0
}

# sticky_active: this session made a prod call within the TTL.
sticky_active() {
    local ttl="${ENTERPRISE_CONTROLS_PII_PROD_TTL:-7200}" f="$STATE_DIR/$SID"
    [[ -n "$SID" && -O "$STATE_DIR" && -e "$f" ]] || return 1
    [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=7200
    ttl=$((10#$ttl))
    [[ "$ttl" -gt 0 ]] || return 1
    [[ -n "$(find "$f" -mmin -"$(((ttl + 59) / 60))" 2>/dev/null)" ]]
}

# not_prod_host <host>: an internal tool host, or a subdomain of one.
not_prod_host() {
    local h
    for h in "${NOT_PROD_HOSTS[@]}"; do
        [[ "$1" == "$h" || "$1" == *."$h" ]] && return 0
    done
    [[ "$1" =~ $NOT_PROD_BUILD_RE ]]
}

# has_prod_host <text>: the text names a prod host.
has_prod_host() {
    local rest="$1" host
    while [[ "$rest" =~ $PROD_HOST_RE ]]; do
        host="${BASH_REMATCH[2]}"
        if ! [[ "$host" =~ $NONPROD_HOST_RE ]] && ! not_prod_host "$host"; then return 0; fi
        rest="${rest#*"$host"}"
    done
    return 1
}

# prod_signal: clear prod access, which starts the sticky window: the prod table, an az prod
# subscription or a prod kubectl context in a Bash command, or an MCP call that is a prod Azure
# call or names a prod host. WebFetch never is, as it cannot sign in; a Read or Grep is not matched.
prod_signal() {
    local re ctx
    case "$TOOL" in
        webfetch | read | grep) return 1 ;;
        mcp__*)
            if [[ "$TOOL" == mcp__azure_mcp_server__* ]]; then
                [[ "$TEXT" =~ $PROD ]] && return 0
                profile_prod "" "$TEXT" && return 0
            fi
            has_prod_host "$TEXT"
            return
            ;;
    esac
    for re in ${PROD_RES[@]+"${PROD_RES[@]}"}; do
        [[ "$NONSEARCH_TEXT" =~ $re ]] && return 0
    done
    if [[ "$HAS_KUBECTL" == 1 ]] && ! [[ "$TEXT" =~ --context ]] && command -v kubectl >/dev/null 2>&1; then
        kube_prod && return 0
    fi
    az_prod
}

# kube_prod: the current context of the kubeconfig a kubectl segment uses (its KUBECONFIG= prefix
# or --kubeconfig, else the environment's) is a prod one.
kube_prod() {
    local seg kc ctx
    while IFS= read -r seg; do
        segment_kind "$seg"
        [[ "$SEG_WORD" == kubectl ]] || continue
        kc=""
        # shellcheck disable=SC2086
        set -- $seg
        while [[ $# -gt 0 ]]; do
            case "$1" in
                KUBECONFIG=*) kc="${1#KUBECONFIG=}" ;;
                --kubeconfig=*) kc="${1#--kubeconfig=}" ;;
                --kubeconfig) kc="${2:-}" ;;
            esac
            shift
        done
        kc="${kc#[\"\']}"
        kc="${kc%[\"\']}"
        if [[ -n "$kc" ]]; then
            ctx="$(KUBECONFIG="$(abs_path "$kc")" kubectl config current-context 2>/dev/null)"
        else
            ctx="$(kubectl config current-context 2>/dev/null)"
        fi
        ctx="$(printf '%s' "$ctx" | tr '[:upper:]' '[:lower:]')"
        [[ "$ctx" =~ $PROD ]] && return 0
    done <<<"$(shell_segments "$RAW")"
    return 1
}

# bash_tokens <all>: the tokens of the command, only those that look like real-data paths unless
# all is true.
bash_tokens() {
    printf '%s' "$INPUT" | jq -r --argjson all "$1" --arg dq '"' --arg sq "'" "$BASH_TOKENS_JQ" 2>/dev/null
}

# bash_files_tracked: the command only views files or reads git, and the existing files it names
# are all git tracked, with at least one file or one git read.
bash_files_tracked() {
    local tok n=0
    [[ "$VIEW_ONLY" == 1 ]] || return 1
    while IFS= read -r tok; do
        [[ -n "$tok" ]] || continue
        case "${tok:1}" in /dev/*) continue ;; esac
        [[ "${tok:0:1}" == g ]] && return 1
        under_bases path_exists "${tok:1}" || continue
        [[ -d "$EP" ]] && continue
        n=$((n + 1))
        tracked_file "$EP" || return 1
    done <<<"$(bash_tokens true)"
    [[ "$n" -gt 0 || "$GIT_READS" == 1 ]]
}

# grep_files_tracked: the Grep searched, or returned, only git-tracked files.
grep_files_tracked() {
    local p tok n=0
    p="$(abs_path "${PATHARG:-$CWD}")"
    if [[ ! -d "$p" ]]; then
        [[ -f "$p" ]] && tracked_file "$p"
        return
    fi
    while IFS= read -r tok; do
        [[ -n "$tok" ]] || continue
        p="$(abs_path "$tok")"
        [[ -f "$p" ]] && tracked_file "$p" || return 1
        n=$((n + 1))
    done <<<"$(printf '%s' "$INPUT" | jq -r "$GREP_FILES_JQ" 2>/dev/null)"
    [[ "$n" -gt 0 ]]
}

# sticky_exempt: in sticky mode the call only reads git-tracked files, which hold test data.
sticky_exempt() {
    case "$TOOL" in
        read) [[ -n "$PATHARG" ]] && tracked_file "$(abs_path "$PATHARG")" ;;
        grep) grep_files_tracked ;;
        bash) [[ "$ALL_GIT" == 1 ]] || bash_files_tracked ;;
        *) return 1 ;;
    esac
}

is_full() {
    if prod_signal; then
        touch_flag
        return 0
    fi
    case "$TOOL" in
        read | grep | webfetch | mcp__*) ;;
        *) has_prod_host "$NONSEARCH_TEXT" && return 0 ;;
    esac
    realdata && return 0
    sticky_active || return 1
    sticky_exempt && return 1
    return 0
}

INPUT="$(cat)"

META="$(printf '%s' "$INPUT" | jq -r '
    (.tool_name // "") as $t
    | (.tool_input // {}) as $i
    | ($i | if type == "object" and $t == "Grep" then del(.pattern) else . end) as $i
    | ($i | if type == "object" and has("command") then del(.description) else . end) as $i
    | [($t | ascii_downcase),
       (.cwd // ""),
       (if ($i | type) == "object" then ($i.file_path // $i.path // "") else "" end
        | if type == "string" then . else "" end),
       (.session_id // "" | if type == "string" then . else "" end),
       ([$i | .. | strings] | join("\n"))]
    | .[]' 2>/dev/null)" \
    || { warn "could not parse hook input; skipping the redaction"; exit 0; }
[[ -n "$META" ]] || exit 0

TOOL="${META%%$'\n'*}"
META="${META#*$'\n'}"
CWD="${META%%$'\n'*}"
META="${META#*$'\n'}"
PATHARG="${META%%$'\n'*}"
META="${META#*$'\n'}"
SID="${META%%$'\n'*}"
SID="${SID//[^A-Za-z0-9_-]/}"
RAW="${META#*$'\n'}"
TEXT="$(printf '%s' "$RAW" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
ALL_GIT=0 VIEW_ONLY=0 GIT_READS=0 HAS_KUBECTL=0 NONSEARCH_TEXT="" AZ_TEXT=""
CD_DIRS=()
case "$TOOL" in
    read | grep | mcp__* | webfetch) ;;
    *) analyse_bash ;;
esac
is_full || exit 0

PATTERNS="$HERE/support/pii-patterns.jq"
[[ -r "$PATTERNS" ]] || { warn "$PATTERNS is missing; skipping the redaction"; exit 0; }

# The reason Codex shows the model replaces the tool result: a string response is used as it is,
# anything else as compact JSON.
RESULT="$(printf '%s' "$INPUT" | jq -c --arg codex "$FLAG" "$(cat "$PATTERNS")"'
    (.tool_response // null) as $orig
    | ($orig | redact_tree) as $new
    | if $new == $orig then empty
      elif $codex == "--codex" then
        {decision: "block",
         reason: ("PII was redacted from this tool output by the enterprise-controls pii-guard hook.\n"
                  + ($new | if type == "string" then . else tojson end))}
      else
        {hookSpecificOutput: {hookEventName: "PostToolUse", updatedToolOutput: $new}}
      end' 2>/dev/null)" \
    || { warn "redaction failed; passing the output through"; exit 0; }

[[ -n "$RESULT" ]] && printf '%s\n' "$RESULT"
exit 0
