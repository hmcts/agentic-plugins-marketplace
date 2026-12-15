#!/usr/bin/env bash
# secret-guard: Claude Code hooks that keep credentials out of the conversation.
# Part of the enterprise-controls plugin. Wherever the agent runs it can hold the engineer's real gh
# token, ~/.ssh keys, ~/.azure session and kube contexts, which is where this earns its keep.
#
# Usage (hook JSON on stdin):
#   secret-guard.sh prompt   UserPromptSubmit: refuse a prompt that contains a secret-shaped string,
#                            using support/secret-patterns via support/_secret_scan.sh.
#   secret-guard.sh tool     PreToolUse on Bash|Read|Grep: refuse credential files, commands known
#                            to print credentials, and searches (Grep, or rg/grep/git grep in Bash)
#                            rooted at a credential directory. The hook sees the command or path,
#                            never the output, so this is a denylist of known exposures. It guards
#                            against accidents, not against deliberate evasion.
#
# Using a credential is allowed; printing it is not. A command that prints a credential (az keyvault
# secret show/download, az get-access-token, gh auth token, sops decrypt, kubectl get secret -o) passes
# when its output is captured: assigned with VAR=$(...), used inside $(...) as an argument of a command
# that does not print it (not echo, printf, cat, tee, printenv, xargs, awk, declare -p, curl -v,
# wget -d, nor sed, grep or jq writing to the terminal), redirected to a file, or piped into a
# --password-stdin reader. It is refused when piped anywhere else, fed to a here-string, copied to
# stdout, stderr or a terminal, run with --debug or --verbose or under shell tracing, or when the
# same command prints the captured variable, a variable built from it, or the file it wrote. A $(...)
# the parser cannot follow is refused.
#
# Listing names is allowed: env and printenv piped straight into grep -oE '^[A-Za-z_][A-Za-z0-9_]*=',
# and compgen -e. A bare env, printenv, set, export -p or declare -p is refused.
#
# An untracked .env file (not an example) and a .env file under .claude/ may be named but not read: ls, stat, test, touch, rm, chmod, mkdir, echo, printf, find without -exec, git status,
# ls-files, check-ignore and rm, writes with cp, mv, > or tee ... >/dev/null, source (after which the
# command may not print variables), --env-file for docker commands that do not print the environment,
# and the names-only grep over the file (plus grep -c/-q/-l) pass. cat, head, grep, sed, rg, a name
# piped into xargs, and the Read and Grep tools do not.
#
# Both clients block on exit 2 and show its stderr to the user (prompt) or the model (tool). The
# matched text is never echoed. A missing jq or pattern list fails open with a one-line warning so
# a session is never bricked.
#
# Bash 3.2 compatible: macOS runs hooks under /bin/bash.

# shellcheck disable=SC1091,SC2016,SC2206
set -u
set -f

HERE="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"

warn() { printf 'secret-guard: %s\n' "$*" >&2; }

block() {
    printf 'secret-guard: %s\n' "$*" >&2
    exit 2
}

if ! command -v jq >/dev/null 2>&1; then
    warn "jq not found; skipping the check"
    exit 0
fi

guard_prompt() {
    local text status=0
    # shellcheck source=support/_secret_scan.sh
    source "$HERE/support/_secret_scan.sh"
    text="$(jq -r '.prompt // empty' 2>/dev/null)"
    secret_scan_text "$text" || status=$?
    case "$status" in
        0) block "a secret-shaped string was found in your prompt, so it was not sent. Remove it (rotate it if it is real) and send the prompt again." ;;
        1) exit 0 ;;
        *) warn "secret scan unavailable (status $status); skipping the check"; exit 0 ;;
    esac
}

# Prefixes that spell the home directory: ~, $HOME, ${HOME}, a /home or /Users account, root.
HOME_PFX='(~|\$HOME|\$\{HOME\}|/home/[^/[:space:]]+|/Users/[^/[:space:]]+|/root'
[[ -n "${HOME:-}" ]] && HOME_PFX="$HOME_PFX|$HOME"
HOME_PFX="$HOME_PFX)"
# What may follow a file name: end of string, or anything that cannot extend the name.
END='($|[^A-Za-z0-9_.-])'
# What may precede a bare file name.
LEFT="(^|[/[:space:]\"'=:])"

SAFE_ELSEWHERE="use a tool or script that handles the credential itself, or ask the user to run it and share only the non-secret result"

# path_rule <regex> <what>: block when the regex matches the string under inspection.
path_rule() {
    if [[ "$TARGET" =~ $1 ]]; then
        block "$2 is a credential store and was not read. $SAFE_ELSEWHERE."
    fi
}

check_paths() {
    path_rule "$HOME_PFX/\\.azure/msal_token_cache[^[:space:]\"']*" "the Azure token cache"
    path_rule "$HOME_PFX/\\.azure/(accessTokens|service_principal_entries)\\.json$END" "the Azure token cache"
    path_rule "$HOME_PFX/\\.kube/config$END" "the kube config"
    path_rule "$HOME_PFX/\\.aws/credentials$END" "the AWS credentials file"
    path_rule "$HOME_PFX/\\.docker/config\\.json$END" "the Docker config"
    path_rule "$HOME_PFX/\\.git-credentials$END" "the git credentials file"
    path_rule "$HOME_PFX/\\.npmrc$END" "the npm config"
    path_rule "$HOME_PFX/\\.config/gh/hosts\\.yml$END" "the gh hosts file"
    path_rule "$HOME_PFX/\\.claude/\\.credentials\\.json$END" "the Claude credentials file"
    path_rule "$HOME_PFX/\\.config/twg/(auth-profiles\\.json|auth\\.conf)$END" "the twg auth store"
    path_rule "${LEFT}f5-cli/bridge$END" "the f5-cli bridge token"
    path_rule "${LEFT}enterprise-controls-([0-9]+|\\\$[^/]*)/[^[:space:]\"';&|()<>]" "the enterprise-controls token cache"

    # Everything under ~/.ssh is a key except public keys and the usual non-secret files.
    local rest="$TARGET" name
    local ssh_re="$HOME_PFX/\\.ssh/([^[:space:]\"';&|()<>]+)"
    while [[ "$rest" =~ $ssh_re ]]; do
        name="${BASH_REMATCH[0]##*.ssh/}"
        case "$name" in
            *.pub | known_hosts* | config | authorized_keys) ;;
            *) block "an SSH key is a credential store and was not read. $SAFE_ELSEWHERE." ;;
        esac
        rest="${rest#*"${BASH_REMATCH[0]}"}"
    done
}

ENV_MSG="a .env file or a \`.claude/*.env\` file holds credentials, so reading its values is refused. For names only use \"grep -oE '^[A-Za-z_][A-Za-z0-9_]*=' .env\"; to run something with its values use 'set -a; . ./.env; set +a' and then the command, or pass '--env-file .env'."
# What may precede a .env file name; < and > let a redirect touch it.
LEFT_ENV="(^|[/[:space:]\"'=:<>])"

# env_tracked <dir> <file>: succeed when git tracks the file. Answers are cached for the call, since
# every segment that names the file asks again.
TRACKED_YES=$'\n'
TRACKED_NO=$'\n'
env_tracked() {
    local key="$1|$2"$'\n'
    case "$TRACKED_YES" in *$'\n'"$key"*) return 0 ;; esac
    case "$TRACKED_NO" in *$'\n'"$key"*) return 1 ;; esac
    if git -C "$1" ls-files --error-unmatch -- "$2" >/dev/null 2>&1; then
        TRACKED_YES="$TRACKED_YES$key"
        return 0
    fi
    TRACKED_NO="$TRACKED_NO$key"
    return 1
}

# env_scan <text>: count the protected env files the text names. Sets ENV_N and, for each mention,
# ENV_LEADS[i]: the text before it, which shows whether a redirect or --env-file introduces it.
# Protected: any .env file at any depth under a .claude directory except through .claude/worktrees/
# (a worktree's own env files are judged by git), and a .env file that is not an example and that git
# does not track.
env_scan() {
    local rest="$1" consumed="" before m0 m1 suffix file dir
    local claude_re="${LEFT_ENV}\\.claude/([^[:space:]\"'<>]*/)?[^[:space:]\"'<>/]*\\.env$END"
    local env_re="${LEFT_ENV}\\.env((\\.[A-Za-z0-9_-]+)*)$END"
    ENV_N=0
    ENV_LEADS=()
    while [[ "$rest" =~ $claude_re ]]; do
        m0="${BASH_REMATCH[0]}"
        m1="${BASH_REMATCH[1]}"
        before="${rest%%"$m0"*}"
        if [[ "${m0##*.claude/}" != worktrees/* ]]; then
            ENV_LEADS[ENV_N]="$consumed$before$m1"
            ENV_N=$((ENV_N + 1))
        fi
        consumed="$consumed$before$m0"
        rest="${rest#*"$m0"}"
    done
    rest="$1"
    consumed=""
    while [[ "$rest" =~ $env_re ]]; do
        m0="${BASH_REMATCH[0]}"
        m1="${BASH_REMATCH[1]}"
        suffix="${BASH_REMATCH[2]}"
        before="${rest%%"$m0"*}"
        case "$suffix" in
            *.example | *.sample | *.template | *.dist) ;;
            *)
                file=".env$suffix"
                if [[ "$m0" == /* ]]; then
                    file="${before##*[[:space:]\"\'=:<>]}/$file"
                fi
                dir="${CWD:-.}"
                if [[ "$file" == /* ]]; then
                    dir="${file%/*}"
                    file="${file##*/}"
                fi
                if ! env_tracked "$dir" "$file"; then
                    ENV_LEADS[ENV_N]="$consumed$before$m1"
                    ENV_N=$((ENV_N + 1))
                fi
                ;;
        esac
        consumed="$consumed$before$m0"
        rest="${rest#*"$m0"}"
    done
}

# env_tool_check <text>: the Read and Grep tools never get to read a protected env file.
env_tool_check() {
    env_scan "$1"
    [ "$ENV_N" = 0 ] || block "$ENV_MSG"
}

# Grep over a whole credential directory, or all of $HOME, reads the keys inside it.
check_search_root() {
    path_rule "$HOME_PFX(/(\\.(ssh|azure|kube|aws|claude|docker)|\\.config(/(gh|f5-cli))?))?/?$" "a credential directory"
    path_rule "${LEFT}enterprise-controls-([0-9]+|\\\$[^/]*)/?$" "the enterprise-controls state directory"
    # A .claude directory holding env files at any depth, apart from under worktrees/, is a credential directory.
    if [[ "$TARGET" =~ (^|/)\.claude/?$ ]]; then
        local dir="${TARGET%/}" f
        case "$dir" in
            \~ | \~/*) dir="${HOME:-}${dir:1}" ;;
            '$HOME' | '$HOME/'*) dir="${HOME:-}${dir:5}" ;;
            '${HOME}' | '${HOME}/'*) dir="${HOME:-}${dir:7}" ;;
        esac
        f="$(find -L "$dir" -path "$dir/worktrees" -prune -o \( -name '*.env' -o -name '.env' \) -print -quit 2>/dev/null)"
        [ -z "$f" ] || block "a .claude directory that holds .env files is a credential store and was not read. $SAFE_ELSEWHERE."
    fi
}

# unquote <word>: set UQ to the word without the quotes a shell would strip from its ends.
unquote() {
    UQ="${1#[\"\']}"
    UQ="${UQ%[\"\']}"
}

# join_dir <base> <path>: set JOINED to path resolved against base, unless it is already rooted.
join_dir() {
    case "$2" in
        /* | '~'* | '$'*) JOINED="$2" ;;
        *)
            if [ -z "$1" ]; then
                JOINED="$2"
            else
                case "$2" in
                    . | ./) JOINED="$1" ;;
                    ./*) JOINED="$1/${2#./}" ;;
                    *) JOINED="$1/$2" ;;
                esac
            fi
            ;;
    esac
    JOINED="${JOINED%/.}"
}

# The only commands whose quoted heredoc body is stripped: a commit, tag, PR, issue or release
# message read from stdin. Options are plain words, or a double-quoted title or message.
HD_OPTS='( +([A-Za-z0-9._=:/@-]+|(--title|-t|-m|--message) +"[^"$`\]*"))*'
HD_SINK="^(git +(commit|tag)$HD_OPTS +(-F +-|--file=-|--file +-)|gh +((pr|issue) +(create|edit|comment)|pr +review)$HD_OPTS +(--body-file +-|-F +-)|gh +release +(create|edit)$HD_OPTS +(--notes-file +-|-F +-))$HD_OPTS +<<-?'[A-Za-z0-9_]+'\$"
HD_COMMIT_M="^git +commit$HD_OPTS +-m +\"\\\$\\(cat +<<'[A-Za-z0-9_]+'\$"

# strip_heredocs <text>: print the text without its heredoc body when the whole text is one
# HD_SINK line, the body and its terminator; or one HD_COMMIT_M line, the body, the terminator
# and `)"`. Only blank lines may follow. Anything else fails, so the caller keeps the full text.
strip_heredocs() {
    local first t line word dash="" close="" state=body
    first="${1%%$'\n'*}"
    t="${1#*<<}"
    case "$t" in "$1" | *'<<'*) return 1 ;; esac
    [ "$first" != "$1" ] || return 1
    if [[ "$first" =~ $HD_COMMIT_M ]]; then
        close=1
    elif ! [[ "$first" =~ $HD_SINK ]]; then
        return 1
    fi
    t="${first##*<<}"
    [ "${t#-}" != "$t" ] && dash=1
    word="${t#-}" && word="${word//\'/}"
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$state" in
            body)
                t="$line"
                [ -n "$dash" ] && t="${t#"${t%%[!$'\t']*}"}"
                [ "$t" = "$word" ] && { [ -n "$close" ] && state=close || state=end; }
                ;;
            close) [ "$line" = ')"' ] || return 1; state=end ;;
            *) case "$line" in *[!' '$'\t']*) return 1 ;; esac ;;
        esac
    done <<<"${1#*$'\n'}"
    [ "$state" = end ] || return 1
    printf '%s\n%s\n' "$first" "$word"
    [ -z "$close" ] || printf ')"\n'
}

# strip_pattern <text>: for a lone rg, grep, egrep, fgrep or git grep command, print it without
# its pattern operand (the first operand, or every -e/--regexp value). Fails, so the caller keeps
# the full text, on any word bash might split or expand, or on an option missing from its table:
# the table leaves out -f/--file, abbreviations, and the modes with no pattern (rg --files, -V).
strip_pattern() {
    local i=0 n a k ch prog need="" dd=0 first=-1 drop="" sv sn lv ln lo=' '
    local -a w
    case "$1" in *[\;\&\|\<\>\(\)\{\}\`\\]* | *\$\(* | *$'\n'*) return 1 ;; esac
    read -ra w <<<"$1"
    n=${#w[@]}
    for a in ${w[@]+"${w[@]}"}; do
        case "$a" in
            \'*\') case "${a:1:${#a}-2}" in *\'*) return 1 ;; esac ;;
            \"*\") case "${a:1:${#a}-2}" in *\"*) return 1 ;; esac ;;
            *[\'\"\$*?[]*) return 1 ;;
        esac
    done
    while [ "$i" -lt "$n" ] && [[ "${w[i]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do i=$((i + 1)); done
    prog="${w[i]:-}"
    case "$prog" in
        rg)
            sv=efgtTmABCjMrEd sn='iSsnNlcvwxFUuzLHIoqaP0bp.'
            lv=' color glob iglob type type-not type-add type-clear max-count after-context before-context context threads max-columns replace encoding max-depth max-filesize sort sortr colors context-separator field-match-separator field-context-separator path-separator ignore-file pre pre-glob engine dfa-size-limit regex-size-limit hyperlink-format '
            ln=' hidden no-ignore no-ignore-vcs no-ignore-parent no-ignore-dot no-ignore-global ignore-case smart-case case-sensitive line-number no-line-number files-with-matches files-without-match count count-matches invert-match word-regexp line-regexp fixed-strings multiline multiline-dotall follow with-filename no-filename only-matching pretty quiet text no-heading heading vimgrep json null column no-column no-messages stats trim unrestricted binary search-zip passthru pcre2 no-config byte-offset crlf null-data one-file-system ' ;;
        grep | egrep | fgrep)
            sv=efmABCdD sn='iyvwxclLoqsbHhnTZzrREFGPaIU0123456789'
            lv=' max-count after-context before-context context include exclude exclude-dir exclude-from label binary-files devices directories group-separator '
            ln=' ignore-case no-ignore-case invert-match word-regexp line-regexp count files-with-matches files-without-match only-matching quiet silent no-messages byte-offset with-filename no-filename line-number initial-tab null null-data recursive dereference-recursive extended-regexp fixed-strings basic-regexp perl-regexp text line-buffered no-group-separator '
            lo=' color colour ' ;;
        git)
            [ "${w[i + 1]:-}" = grep ] || return 1
            i=$((i + 1))
            sv=efmABC sn='nilLcwvEFGPhHoqIaWprz0123456789'
            lv=' max-count after-context before-context context max-depth threads '
            ln=' line-number ignore-case files-with-matches name-only files-without-match count word-regexp invert-match extended-regexp fixed-strings basic-regexp perl-regexp no-filename full-name only-matching quiet text function-context show-function cached untracked no-index recurse-submodules break heading column and or not all-match null ' ;;
        *) return 1 ;;
    esac
    while i=$((i + 1)); [ "$i" -lt "$n" ]; do
        a="${w[i]}"
        if [ -n "$need" ]; then
            [ "$need" = e ] && drop="$drop $i "
            need=""
            continue
        fi
        if [ "$dd" = 1 ]; then
            [ "$first" = -1 ] && [ "$prog" != git ] && first=$i
            continue
        fi
        case "$a" in
            --) dd=1 ;;
            --regexp) need=e ;;
            --regexp=*) drop="$drop $i " ;;
            --*=*)
                k="${a%%=*}"
                case "$lv$lo" in *" ${k#--} "*) ;; *) return 1 ;; esac
                ;;
            --*)
                case "$lv" in
                    *" ${a#--} "*) need=v ;;
                    *) case "$ln$lo" in *" ${a#--} "*) ;; *) return 1 ;; esac ;;
                esac
                ;;
            -?*)
                k=1
                while [ "$k" -lt "${#a}" ]; do
                    ch="${a:k:1}"
                    k=$((k + 1))
                    case "$sn" in *"$ch"*) continue ;; esac
                    case "$ch" in f) return 1 ;; esac
                    case "$sv" in *"$ch"*) ;; *) return 1 ;; esac
                    if [ "$k" -lt "${#a}" ]; then
                        [ "$ch" = e ] && drop="$drop $i "
                    else
                        need=v
                        [ "$ch" = e ] && need=e
                    fi
                    break
                done
                ;;
            *) [ "$first" = -1 ] && first=$i ;;
        esac
    done
    [ -z "$need" ] || return 1
    [ -n "$drop" ] || drop=" $first "
    [ "$drop" != " -1 " ] || return 1
    for ((i = 0; i < n; i++)); do
        case "$drop" in *" $i "*) ;; *) printf '%s ' "${w[i]}" ;; esac
    done
}

search_root_rule() {
    local TARGET="$1"
    check_search_root
}

# check_search <program> <args...>: a search command (rg, grep, git grep, ..., directly or via
# xargs) refuses the same roots as the Grep tool. Relative operands resolve against SEARCH_DIR,
# which starts at the tool's cwd and follows cd; a directory entered by cd or -C is itself a root.
check_search() {
    local prog="${1##*/}" dir="$SEARCH_DIR" entered="$SEARCH_ENTERED" found=0 a
    shift
    if [ "$prog" = xargs ]; then
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -I | -n | -P | -L | -d | -s | -E | -a) shift ;;
                -*) ;;
                *) break ;;
            esac
            [ "$#" -gt 0 ] && shift
        done
        [ "$#" -gt 0 ] || return 0
        prog="${1##*/}"
        shift
    fi
    case "$prog" in
        rg | grep | egrep | fgrep | ag | ack) ;;
        git)
            while [ "$#" -gt 0 ]; do
                case "$1" in
                    -C)
                        shift
                        [ "$#" -gt 0 ] || return 0
                        unquote "$1"
                        join_dir "$dir" "$UQ"
                        dir="$JOINED"
                        entered=1
                        ;;
                    -c) shift ;;
                    -*) ;;
                    grep) found=1 ;;
                    *) return 0 ;;
                esac
                [ "$#" -gt 0 ] && shift
                [ "$found" = 1 ] && break
            done
            [ "$found" = 1 ] || return 0
            ;;
        *) return 0 ;;
    esac
    [ "$entered" = 1 ] && search_root_rule "$dir"
    for a in "$@"; do
        unquote "$a"
        case "$UQ" in -* | '') continue ;; esac
        join_dir "$dir" "$UQ"
        search_root_rule "$JOINED"
    done
}

# cmd_words <segment>: set CMD to the command word and ARGS to its arguments, after dropping
# sudo, VAR=val assignments, shell keywords, opening brackets and leading redirects. ASSIGNS holds
# the names the dropped assignments set.
cmd_words() {
    local -a w
    local i=0 n j word
    w=($1)
    n=${#w[@]}
    ASSIGNS=""
    while [ "$i" -lt "$n" ]; do
        word="${w[$i]}"
        while :; do
            case "$word" in '('* | '{'*) word="${word#?}" ;; *) break ;; esac
        done
        case "$word" in
            '' | sudo | then | do | else | if) ;;
            [0-9]'>' | [0-9]'>>' | '>' | '>>' | '<') i=$((i + 1)) ;;
            [0-9]'>'* | '>'* | '<'*) ;;
            [A-Za-z_]*=*)
                [[ "$word" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] && ASSIGNS="$ASSIGNS ${BASH_REMATCH[1]} "
                ;;
            *) break ;;
        esac
        i=$((i + 1))
    done
    CMD=""
    ARGS=()
    [ "$i" -lt "$n" ] && CMD="${word##*/}"
    # A closing bracket glued to the word, as in (cd dir && env), is not part of the command name.
    while :; do
        case "$CMD" in *')' | *'}') CMD="${CMD%?}" ;; *) break ;; esac
    done
    for ((j = i + 1; j < n; j++)); do ARGS+=("${w[$j]}"); done
    j=$((${#ARGS[@]} - 1))
    if [ "$j" -ge 0 ]; then
        case "${ARGS[j]}" in
            *'('*) ;;
            *')' | *'}')
                ARGS[j]="${ARGS[j]%%[)\}]*}"
                [ -n "${ARGS[j]}" ] || ARGS=("${ARGS[@]:0:j}")
                ;;
        esac
    fi
}

CAP_VARS=""
CAP_FILES=""
ENV_OVERRIDE=""
SOURCED=""
SINK_RE='^(/dev/(stdout|stderr|tty|fd/[12]|pts/[0-9]+)|/proc/(self|[0-9]+)/fd/[12])$'

MSG_KV="az keyvault secret show/download prints the secret value. To use it without printing it, capture it: VALUE=\$(az keyvault secret show --vault-name V --name N --query value -o tsv), then pass \"\$VALUE\" to the command that needs it in the same Bash call; never echo it. 'az keyvault secret set' prints the value back unless you add -o none. For names only, use 'az keyvault secret list'."
MSG_TOKEN="this az command prints a live access token. To use it without printing it, put it inside the command that needs it: curl -H \"Authorization: Bearer \$(az account get-access-token --resource R --query accessToken -o tsv)\" URL. Other az commands authenticate on their own."
MSG_GH="gh auth token prints the GitHub token. Use 'gh api' or another gh command, which authenticates on its own, or hand the token to one command: GH_TOKEN=\"\$(gh auth token)\" cmd."
MSG_KUBECTL="kubectl get secret with -o yaml/json/jsonpath prints secret values. Capture one and pass it on in the same Bash call: V=\$(kubectl get secret S -o jsonpath='{.data.K}' | base64 -d), then use \"\$V\"; 'kubectl describe secret' shows names and sizes only."
MSG_SOPS="sops decrypt prints plaintext secrets. Capture what you need and hand it to the command that uses it in the same Bash call: V=\$(sops -d --extract '[\"key\"]' FILE), then use \"\$V\". Never print it, and never read back a file you decrypted to, in this call or a later one."
MSG_ENV_LIST="listing the whole environment prints every token and key in it. For names only use 'compgen -e' or \"env | grep -oE '^[A-Za-z_][A-Za-z0-9_]*='\"; for one non-secret variable use 'printenv NAME'."
MSG_CAPTURED_PRINT="this prints a variable that holds a credential captured earlier in the same command. Pass it to the command that needs it and never to echo, printf or cat; add -o none to 'az keyvault secret set' and pipe 'kubectl create secret -o yaml' into 'kubectl apply -f -', since both print the value back."
MSG_XTRACE="shell tracing (set -x, bash -x) prints every expanded value, so it would print the credential this command captures. Drop the x flag and run the command again."
MSG_SOURCED_PRINT="this prints a variable after a .env file was sourced in the same command, which may print one of its values. Run the command that needs the values instead."
MSG_CAPTURED_FILE="this reads back or prints a file that credential output was redirected to. Hand the file to the command that needs it instead of reading it."

# The command that prints only variable names. It prints only the identifier-shaped start of a line
# that has an =, so the continuation lines of a multi-line value stay out unless one happens to be
# letters and digits up to an = (a short final base64 line); cut -d= -f1 and the like print them whole.
Q='["'"'"']'
NO_GREP="^grep +(-oE|-Eo|-o +-E|-E +-o) +${Q}\\^\\[A-Za-z_\\]\\[A-Za-z0-9_\\]\\*=${Q}( |\$)"
# What may follow a names-only command when it reads files: file operands and redirects, no options.
NO_REST='^( *(([0-9]?>>?|<) *)?[^-<>[:space:]`()][^<>[:space:]`()]*)* *$'
TEE_RE='^tee( +-a)? +[^-<>[:space:]][^<>[:space:]]* +[0-9]?> *(/dev/null) *$'
WRITE_RE='>[[:space:]]*[^[:space:]<>]*$'
# A container shell script that dumps or echoes the environment it was given.
CONTAINER_PRINT_RE='(^|[^A-Za-z0-9_-])((env|printenv|set|export|declare)($|[^A-Za-z0-9_=-])|(echo|printf)[^;|&]*\$)'
ENVFILE_RE='--env-file(=|[[:space:]]+)[^[:space:]]*$'

# names_only <segment>: succeed when the segment starts with a command that prints only the names
# in KEY=value lines; NAMES_REST is what follows it.
names_only() {
    NAMES_REST=""
    [[ "$1" =~ $NO_GREP ]] || return 1
    NAMES_REST="${1#"${BASH_REMATCH[0]}"}"
}

# quiet_grep: after cmd_words, succeed for a grep whose -c, -q or -l (or long form) keeps the lines
# it matched off the output.
quiet_grep() {
    local a
    [ "$CMD" = grep ] || return 1
    for a in ${ARGS[@]+"${ARGS[@]}"}; do
        case "$a" in
            --count | --quiet | --silent | --files-with-matches) return 0 ;;
            --*) ;;
            -*[efmABCdD]*) ;;
            -*[cql]*) return 0 ;;
        esac
    done
    return 1
}

# env_names_ok <piped_out> <next>: a bare env or printenv is fine when the next pipeline stage cuts
# every line down to its name.
env_names_ok() {
    [ -n "$1" ] || return 1
    names_only "$2" || return 1
    [ -z "${NAMES_REST//[[:space:]]/}" ]
}

# env_segment_ok <segment>: after env_scan, succeed when every protected env file the segment names
# is only written, checked for, or passed along, never printed.
env_segment_ok() {
    local s="$1" lead a srcs last i rem=0
    local -a leads=()
    for ((i = 0; i < ENV_N; i++)); do
        lead="${ENV_LEADS[i]}"
        [[ "$lead" =~ $WRITE_RE ]] && continue
        leads[${#leads[@]}]="$lead"
        rem=$((rem + 1))
    done
    [ "$rem" = 0 ] && return 0
    cmd_words "$s"
    case "$CMD" in
        source | .)
            SOURCED=1
            return 0
            ;;
        ls | stat | test | '[' | '[[' | touch | rm | chmod | mkdir | echo | printf \
            | realpath | readlink | dirname | basename | du) return 0 ;;
        find)
            for a in ${ARGS[@]+"${ARGS[@]}"}; do
                case "$a" in -exec* | -ok* | -fprint* | -fls) return 1 ;; esac
            done
            return 0
            ;;
        git)
            local optval=""
            for a in ${ARGS[@]+"${ARGS[@]}"}; do
                if [ -n "$optval" ]; then optval=""; continue; fi
                case "$a" in
                    -C | -c | --git-dir | --work-tree) optval=1 ;;
                    -*) ;;
                    check-ignore | ls-files | status | rm) return 0 ;;
                    *) return 1 ;;
                esac
            done
            return 1
            ;;
        file)
            for a in ${ARGS[@]+"${ARGS[@]}"}; do
                case "$a" in -*f*) return 1 ;; esac
            done
            return 0
            ;;
        wc)
            for a in ${ARGS[@]+"${ARGS[@]}"}; do
                case "$a" in
                    -*) [[ "$a" =~ ^-[lcwm]+$ ]] || return 1 ;;
                esac
            done
            return 0
            ;;
        cp | mv)
            case " ${ARGS[*]} " in *' -t'* | *' --target-directory'*) return 1 ;; esac
            last="${s##* }"
            case "$last" in -* | '>'* | '<'* | *'>'*) return 1 ;; esac
            # A copy onto another protected env name, such as .env.bak, stays protected.
            env_scan " $last"
            [ "$ENV_N" -gt 0 ] && return 0
            srcs="${s% *}"
            env_scan "$srcs"
            [ "$ENV_N" = 0 ]
            return
            ;;
        grep)
            if names_only "$s" && [[ "$NAMES_REST" =~ $NO_REST ]]; then return 0; fi
            quiet_grep
            return
            ;;
        tee)
            [[ "$s" =~ $TEE_RE ]]
            return
            ;;
        docker | docker-compose | podman | podman-compose)
            # config and convert print the merged values; the others print them from inside a container.
            for a in ${ARGS[@]+"${ARGS[@]}"}; do
                unquote "$a"
                case "$UQ" in config | convert | env | printenv | set | export | declare) return 1 ;; esac
            done
            if [[ "$s" =~ [[:space:]](sh|bash|ash|zsh)[[:space:]]+-c[[:space:]](.*)$ ]] \
                && [[ "${BASH_REMATCH[2]}" =~ $CONTAINER_PRINT_RE ]]; then
                return 1
            fi
            for lead in "${leads[@]}"; do
                [[ "$lead" =~ $ENVFILE_RE ]] || return 1
            done
            return 0
            ;;
    esac
    return 1
}

# cred_match <text>: succeed when the text runs a command that prints a credential, setting
# CRED_KIND and CRED_MSG.
cred_match() {
    local seg="$1" ws='[[:space:]]+' cmd_start='(^|[^A-Za-z0-9_./-])'
    CRED_KIND=""
    if [[ "$seg" =~ ${cmd_start}az${ws}keyvault${ws}secret${ws}(show|download)$END ]]; then
        CRED_KIND="kv-${BASH_REMATCH[2]}"
        CRED_MSG="$MSG_KV"
    elif [[ "$seg" =~ ${cmd_start}az${ws}(.*${ws})?(get-access-token|--expose-token)$END ]]; then
        CRED_KIND=token
        CRED_MSG="$MSG_TOKEN"
    elif [[ "$seg" =~ ${cmd_start}gh${ws}auth${ws}token$END ]]; then
        CRED_KIND=gh
        CRED_MSG="$MSG_GH"
    elif [[ "$seg" =~ ${cmd_start}kubectl${ws} && "$seg" =~ ${ws}get${ws} \
        && "$seg" =~ (^|[[:space:],/])secrets?([[:space:],/]|$) \
        && "$seg" =~ ${ws}(-o|--output)(${ws}|=)?[\"\']?(yaml|json|jsonpath|go-template|custom-columns) ]]; then
        CRED_KIND=kubectl
        CRED_MSG="$MSG_KUBECTL"
    elif [[ "$seg" =~ ${cmd_start}sops${ws}(.*${ws})?(-d|--decrypt|decrypt)$END ]]; then
        CRED_KIND=sops
        CRED_MSG="$MSG_SOPS"
    fi
    [ -n "$CRED_KIND" ]
}

# redirect_info <segment>: set REDIR_FILE to the last file stdout is sent to, and REDIR_PRINT when
# stdout is also sent to stdout, stderr or a terminal.
redirect_info() {
    local rest="$1" re='(^|[^0-9>])1?>>?[[:space:]]*([^[:space:]<>]+)' t
    REDIR_FILE=""
    REDIR_PRINT=""
    while [[ "$rest" =~ $re ]]; do
        t="${BASH_REMATCH[2]}"
        rest="${rest#*"${BASH_REMATCH[0]}"}"
        unquote "$t"
        # A process substitution, > >(cmd), hands the output to a command that may print it.
        case "$UQ" in '('*) REDIR_PRINT=1; continue ;; esac
        if [[ "$UQ" =~ $SINK_RE ]]; then REDIR_PRINT=1; else REDIR_FILE="$UQ"; fi
    done
}

# canon_path <path>: set CANON to the path without leading ./ so two spellings of a file compare equal.
canon_path() {
    CANON="$1"
    while [ "${CANON#./}" != "$CANON" ]; do CANON="${CANON#./}"; done
}

# refs_var <text> <name>: succeed when the text expands the variable.
refs_var() {
    local re="\\\$\\{?$2([^A-Za-z0-9_]|\$)"
    [[ "$1" =~ $re ]]
}

# verbose_fetch: after cmd_words, succeed for a curl or wget that echoes request headers.
verbose_fetch() {
    local a flags=v
    case "$CMD" in
        curl) ;;
        wget) flags=vd ;;
        *) return 1 ;;
    esac
    for a in ${ARGS[@]+"${ARGS[@]}"}; do
        case "$a" in
            --verbose | --trace* | --debug) return 0 ;;
            --*) ;;
            -*["$flags"]*) return 0 ;;
        esac
    done
    return 1
}

# mask_spans <text>: set MASKED to the text with each top-level $( ... ) body moved into the
# caller's spans array and replaced by $(@N). Fails on a backtick or an unclosed span, so the
# caller keeps the text whole.
mask_spans() {
    local t="$1" out="" pre body len i ch dq sq depth stk closed opener='$('
    while :; do
        case "$t" in *"$opener"*) ;; *) break ;; esac
        pre="${t%%"$opener"*}"
        out="$out$pre"
        t="${t#*"$opener"}"
        len=${#t}
        i=0 depth=1 dq=0 sq=0 stk="" closed=""
        while [ "$i" -lt "$len" ]; do
            ch="${t:i:1}"
            i=$((i + 1))
            if [ "$sq" = 1 ]; then
                [ "$ch" = "'" ] && sq=0
                continue
            fi
            # shellcheck disable=SC1003
            case "$ch" in
                '\') i=$((i + 1)) ;;
                "'") [ "$dq" = 0 ] && sq=1 ;;
                '"') dq=$((1 - dq)) ;;
                '`') return 1 ;;
                '(')
                    if [ "$dq" = 0 ] || { [ "$i" -ge 2 ] && [ "${t:i-2:1}" = '$' ]; }; then
                        stk="$dq$stk"
                        dq=0
                        depth=$((depth + 1))
                    fi
                    ;;
                ')')
                    if [ "$dq" = 0 ]; then
                        depth=$((depth - 1))
                        if [ "$depth" = 0 ]; then
                            closed=1
                            break
                        fi
                        dq="${stk:0:1}"
                        stk="${stk:1}"
                    fi
                    ;;
            esac
        done
        [ -n "$closed" ] || return 1
        body="${t:0:i-1}"
        spans[${#spans[@]}]="$body"
        out="$out\$(@$((${#spans[@]} - 1)))"
        t="${t:i}"
    done
    MASKED="$out$t"
}

# span_flag <segment> <index>: set SPAN_FLAG to 1 when the $( ... ) in the segment keeps its output
# out of the transcript: it is assigned, or an argument of a command that does not print it. A
# captured credential command records the segment's assigned variable names in CAP_VARS.
span_flag() {
    local seg="$1" w names
    local qa_re="^((export|local|readonly|declare|typeset)( +-[A-Za-z]+)* +)?([A-Za-z_][A-Za-z0-9_]*)=\"[^\"]*\\\$\\(@$2\\)[^\"]*\"[[:space:]]*\$"
    SPAN_FLAG=1
    # A lone assignment of a double-quoted value, X="Bearer $(...)", which word splitting would break up.
    if [[ "$seg" =~ $qa_re ]]; then
        names="${BASH_REMATCH[4]}"
        if cred_match "${spans[$2]}"; then CAP_VARS="$CAP_VARS $names "; fi
        return 0
    fi
    cmd_words "$seg"
    names="$ASSIGNS"
    case "$CMD" in
        declare | typeset | export | local | readonly)
            for w in ${ARGS[@]+"${ARGS[@]}"}; do
                case "$w" in
                    -*p*) [ "$CMD" = export ] || SPAN_FLAG=0 ;;
                    [A-Za-z_]*=*) names="$names ${w%%=*} " ;;
                esac
            done
            ;;
        echo | printf | print | cat) stdin_consumer "$3" "$4" || SPAN_FLAG=0 ;;
        tee | printenv | xargs | awk | for | '$('*) SPAN_FLAG=0 ;;
        curl | wget) ! verbose_fetch || SPAN_FLAG=0 ;;
        sed | grep | jq | envsubst) stdout_kept "$seg" "$3" "$4" || SPAN_FLAG=0 ;;
        az | kubectl) ! echoes_input "$seg" || stdout_kept "$seg" "$3" "$4" || SPAN_FLAG=0 ;;
    esac
    # A here-string feeds the value to the command's stdin, which most commands print.
    case "$seg" in *'<<<'*"\$(@$2)"*) SPAN_FLAG=0 ;; esac
    if [ "$SPAN_FLAG" = 1 ] && cred_match "${spans[$2]}"; then
        CAP_VARS="$CAP_VARS $names "
    fi
}

# stdin_consumer <piped_out> <next>: succeed when the output is piped into a command that reads a
# password from stdin, such as docker login --password-stdin, and so never shows it.
stdin_consumer() {
    [ -n "$1" ] && [[ "$2" =~ (^|[[:space:]])--password-stdin($|[[:space:]]) ]]
}

# stdout_kept <segment> <piped_out> <next>: after cmd_words, succeed when a filter that writes its result
# to stdout (sed, grep, jq) keeps it out of the transcript: piped into a command that does not print
# it, redirected to a file, or sed editing in place.
stdout_kept() {
    local a nw
    if [ -n "$2" ]; then
        nw="${3%%[[:space:]]*}"
        case "${nw##*/}" in
            cat | head | tail | less | more | bat | jq | yq | sed | grep | egrep | rg | awk | sort | uniq \
                | tee | column | cut | tr | fold | nl | base64 | xxd | od | xargs) return 1 ;;
        esac
        return 0
    fi
    if [ "$CMD" = sed ]; then
        for a in ${ARGS[@]+"${ARGS[@]}"}; do
            case "$a" in -i* | --in-place*) return 0 ;; esac
        done
    fi
    redirect_info "$1"
    [ -n "$REDIR_FILE" ] && [ -z "$REDIR_PRINT" ]
}

# echoes_input <segment>: after cmd_words, succeed for a command that prints back the secret it is
# given: az keyvault secret set returns the bundle with its value unless the output is none, and
# kubectl create secret -o yaml/json renders it.
echoes_input() {
    case "$CMD" in
        az)
            [[ "$1" =~ [[:space:]]keyvault[[:space:]]+secret[[:space:]]+set($|[[:space:]]) ]] || return 1
            ! [[ "$1" =~ [[:space:]](-o|--output)(=|[[:space:]]+)[\"\']?none ]]
            ;;
        kubectl)
            [[ "$1" =~ [[:space:]]create[[:space:]]+secret($|[[:space:]]) ]] \
                && [[ "$1" =~ [[:space:]](-o|--output)(=|[[:space:]]*)[\"\']?(yaml|json|jsonpath|go-template) ]]
            ;;
        *) return 1 ;;
    esac
}

# dumps_vars: after cmd_words, succeed for a builtin that prints every shell variable with its value.
dumps_vars() {
    local a
    case "$CMD" in
        set) [ "${#ARGS[@]}" -eq 0 ] ;;
        export | readonly) [ "${#ARGS[@]}" -eq 0 ] || [ "${ARGS[*]}" = -p ] ;;
        declare | typeset)
            for a in ${ARGS[@]+"${ARGS[@]}"}; do
                case "$a" in -*) ;; *) return 1 ;; esac
            done
            return 0
            ;;
        *) return 1 ;;
    esac
}

# normalise_redirects <text>: set NORM to the text with fd duplications rewritten so that the
# command splitter does not cut at their &: 2>&1 goes, a stdout duplication becomes a redirect to
# stderr, and &> and |& become > and |.
normalise_redirects() {
    local t="$1"
    t="${t//|&/|}"
    t="${t//2>&1/ }"
    t="${t//>&[12]/ >/dev/stderr }"
    t="${t//&>>/ >> }"
    t="${t//&>/ > }"
    NORM="$t"
}

check_segment() {
    local seg="$1" captured="$2" piped_out="$3" next="$4" a v safe="" eseg
    seg="${seg#"${seg%%[![:space:]]*}"}"
    seg="${seg%"${seg##*[![:space:]]}"}"
    [[ -n "$seg" ]] || return 0

    local ws='[[:space:]]+'

    if cred_match "$seg"; then
        # Debug logging writes the response, secret included, to stderr even when stdout is captured.
        if [[ "$seg" =~ ${ws}(--debug|--verbose|--v(=|${ws})?[0-9]|-v(=|${ws})?[0-9])($|[[:space:]]) ]]; then
            block "$CRED_MSG Drop the debug or verbose flag: it logs the response to stderr."
        fi
        redirect_info "$seg"
        [ -z "$REDIR_PRINT" ] || block "$CRED_MSG"
        if [ "$captured" != 1 ]; then
            if [ "$CRED_KIND" = kv-download ] && [[ "$seg" =~ ${ws}(--file|-f)(${ws}|=)([^[:space:]]+) ]]; then
                unquote "${BASH_REMATCH[3]}"
                if [ "$UQ" != - ] && ! [[ "$UQ" =~ $SINK_RE ]]; then
                    safe=1
                    canon_path "$UQ"
                    CAP_FILES="$CAP_FILES $CANON "
                fi
            elif [ -z "$piped_out" ] && [ -n "$REDIR_FILE" ]; then
                safe=1
                canon_path "$REDIR_FILE"
                CAP_FILES="$CAP_FILES $CANON "
            elif stdin_consumer "$piped_out" "$next"; then
                safe=1
            fi
            [ -n "$safe" ] || block "$CRED_MSG"
        fi
    fi
    if [[ "$seg" =~ /proc/[^[:space:]]+/environ ]]; then
        block "/proc/*/environ lists every token and key in the environment."
    fi

    eseg="$seg"
    [ -z "$ENV_OVERRIDE" ] || eseg="$ENV_OVERRIDE"
    env_scan "$eseg"
    if [ "$ENV_N" -gt 0 ]; then
        # A backtick substitution is never parsed, so it could read the file the segment names.
        case "$seg" in *'`'*) block "$ENV_MSG" ;; esac
        env_segment_ok "$seg" || block "$ENV_MSG"
        # A listing of the file's name piped into xargs or parallel hands the file to a reader.
        if [ -n "$piped_out" ]; then
            cmd_words "$next"
            case "$CMD" in xargs | parallel) block "$ENV_MSG" ;; esac
        fi
    fi

    cmd_words "$seg"
    dumps_vars && block "$MSG_ENV_LIST"
    if [ -n "$SOURCED" ]; then
        case "$CMD" in
            echo | printf | print | cat | tee | printenv | declare | typeset)
                [[ "$seg" == *'$'* || "$CMD" == printenv || "$CMD" == declare || "$CMD" == typeset ]] \
                    && block "$MSG_SOURCED_PRINT"
                ;;
            curl | wget) verbose_fetch && [[ "$seg" == *'$'* ]] && block "$MSG_SOURCED_PRINT" ;;
            set) [[ " ${ARGS[*]} " =~ \ (-[A-Za-z]*x|-o\ xtrace) ]] && block "$MSG_SOURCED_PRINT" ;;
        esac
    fi
    local skip=0 runs=0 prev
    case "$CMD" in
        env)
            # Allowed when it runs a command (env FOO=1 ./run.sh); otherwise it lists the environment.
            if [ "${#ARGS[@]}" -gt 0 ]; then
                for a in "${ARGS[@]}"; do
                    if [ "$skip" = 1 ]; then skip=0; continue; fi
                    case "$a" in
                        -u | -C | -S | --unset | --chdir) skip=1 ;;
                        -* | *=*) ;;
                        *) runs=1 ;;
                    esac
                done
            fi
            [ "$runs" = 1 ] || env_names_ok "$piped_out" "$next" || block "$MSG_ENV_LIST"
            ;;
        printenv)
            if [ "${#ARGS[@]}" -eq 0 ]; then
                env_names_ok "$piped_out" "$next" || block "$MSG_ENV_LIST"
            fi
            for a in ${ARGS[@]+"${ARGS[@]}"}; do
                case "$a" in
                    -*) block "$MSG_ENV_LIST" ;;
                esac
                case "$(printf '%s' "$a" | tr '[:lower:]' '[:upper:]')" in
                    *TOKEN* | *SECRET* | *KEY* | *PASSWORD*)
                        block "printenv $a prints a value that looks like a credential. $SAFE_ELSEWHERE." ;;
                esac
                case "$CAP_VARS" in *" $a "*) block "$MSG_CAPTURED_PRINT" ;; esac
            done
            ;;
        grep | rg | cat | tar | cp)
            if [[ "$seg" =~ $HOME_PFX/\.ssh/?($|[[:space:]\"\']) ]]; then
                block "$CMD over ~/.ssh reads the keys inside it. $SAFE_ELSEWHERE."
            fi
            ;;
        cd | pushd)
            prev="$SEARCH_DIR"
            SEARCH_ENTERED=1
            SEARCH_DIR='~'
            for a in ${ARGS[@]+"${ARGS[@]}"}; do
                case "$a" in
                    -*) ;;
                    *)
                        unquote "$a"
                        join_dir "$prev" "$UQ"
                        SEARCH_DIR="$JOINED"
                        break
                        ;;
                esac
            done
            ;;
    esac

    if [ -n "$CAP_VARS" ]; then
        # A variable built from a captured one holds the credential too: H="Bearer $T".
        if [[ "$seg" =~ ^((export|local|readonly|declare|typeset)( +-[A-Za-z]+)* +)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            local name="${BASH_REMATCH[4]}" value="${BASH_REMATCH[5]}"
            for v in $CAP_VARS; do
                if refs_var "$value" "$v"; then
                    CAP_VARS="$CAP_VARS $name "
                    break
                fi
            done
        fi
        case "$seg" in
            *'<<<'*)
                for v in $CAP_VARS; do
                    ! refs_var "${seg#*<<<}" "$v" || block "$MSG_CAPTURED_PRINT"
                done
                ;;
        esac
        local printing=""
        case "$CMD" in
            echo | printf | print | cat) stdin_consumer "$piped_out" "$next" || printing=1 ;;
            tee | xargs | awk) printing=1 ;;
            sed | grep | jq | envsubst) stdout_kept "$seg" "$piped_out" "$next" || printing=1 ;;
            az | kubectl) ! echoes_input "$seg" || stdout_kept "$seg" "$piped_out" "$next" || printing=1 ;;
        esac
        if [ -n "$printing" ]; then
            for v in $CAP_VARS; do
                ! refs_var "$seg" "$v" || block "$MSG_CAPTURED_PRINT"
            done
        fi
        case "$CMD" in
            declare | typeset)
                for a in ${ARGS[@]+"${ARGS[@]}"}; do
                    case "$CAP_VARS" in *" $a "*) block "$MSG_CAPTURED_PRINT" ;; esac
                done
                ;;
            curl | wget)
                if verbose_fetch; then
                    for v in $CAP_VARS; do
                        ! refs_var "$seg" "$v" || block "$MSG_CAPTURED_PRINT"
                    done
                fi
                ;;
        esac
    fi
    if [ -n "$CAP_FILES" ]; then
        case "$CMD" in
            cat | head | tail | less | more | bat | tac | nl | jq | yq | base64 | xxd | od | hexdump \
                | strings | sed | awk | grep | egrep | fgrep | rg | cut | sort | uniq | tr | fold \
                | column | diff | cmp | python | python3 | node)
                for a in ${ARGS[@]+"${ARGS[@]}"}; do
                    unquote "$a"
                    canon_path "${UQ#<}"
                    [ -z "$CANON" ] || case "$CAP_FILES" in *" $CANON "*) block "$MSG_CAPTURED_FILE" ;; esac
                done
                ;;
        esac
    fi

    [ -n "$CMD" ] && check_search "$CMD" ${ARGS[@]+"${ARGS[@]}"}
    return 0
}

# check_text <text> <captured>: check every command in the text. Each $( ... ) is checked as a
# text of its own, as captured when its output stays out of the transcript, so a credential command
# inside it may run; whatever else the span does is held to the same rules.
check_text() {
    local text="$1" captured="$2" t line seg next piped_out i n k tok flag ph='$(:)'
    local span_re='\$\(@([0-9]+)\)'
    local -a segs=() spans=()
    local flowing="" flow_msg="" raw
    local sink_word_re='(^|[[:space:]>])(/dev/(stdout|stderr|tty|fd/[12]|pts/[0-9]+)|/proc/(self|[0-9]+)/fd/[12])($|[[:space:]])'
    normalise_redirects "$text"
    t="$NORM"
    # Span parsing costs grow with both the text and the number of spans, so a command that is long
    # or has many $( ... ) keeps them unparsed and a credential command inside one is refused, which
    # keeps the hook inside its timeout.
    local nospan="${t//\$(/}"
    if [ "${#t}" -le 16384 ] && [ $(((${#t} - ${#nospan}) / 2)) -le 64 ] && mask_spans "$t"; then
        t="$MASKED"
    else
        spans=()
    fi
    t="${t//||/;}"
    t="${t//&&/;}"
    t="${t//&/;}"
    t="${t//;/$'\n'}"
    t="${t//|/$'\n'|}"
    while IFS= read -r line || [[ -n "$line" ]]; do
        segs[${#segs[@]}]="$line"
    done <<<"$t"
    n=${#segs[@]}
    for ((i = 0; i < n; i++)); do
        seg="${segs[i]}"
        seg="${seg#"${seg%%[![:space:]]*}"}"
        seg="${seg#|}"
        next="${segs[i + 1]:-}"
        next="${next#"${next%%[![:space:]]*}"}"
        piped_out=""
        if [[ "$next" == '|'* ]]; then
            piped_out=1
            next="${next#|}"
            next="${next#"${next%%[![:space:]]*}"}"
        fi
        while [[ "$seg" =~ $span_re ]]; do
            k="${BASH_REMATCH[1]}"
            tok="${BASH_REMATCH[0]}"
            span_flag "$seg" "$k" "$piped_out" "$next"
            flag="$SPAN_FLAG"
            if [ "$captured" = 1 ]; then
                [[ "$seg" =~ $sink_word_re ]] && cred_match "${spans[k]}" && block "$CRED_MSG"
                flag=1
            fi
            check_text "${spans[k]}" "$flag"
            seg="${seg/"$tok"/$ph}"
        done
        # Inside a capture, a stage that the credential command pipes into must not copy it to
        # stderr or the terminal (tee /dev/stderr, >&2); a later, separate command may.
        if [ "$captured" = 1 ]; then
            raw="${segs[i]}"
            raw="${raw#"${raw%%[![:space:]]*}"}"
            if cred_match "$seg"; then
                flowing=1
                flow_msg="$CRED_MSG"
            elif [[ "$raw" != '|'* ]]; then
                flowing=""
            elif [ -n "$flowing" ] && [[ "$seg" =~ $sink_word_re ]]; then
                block "$flow_msg"
            fi
        fi
        check_segment "$seg" "$captured" "$piped_out" "$next"
    done
}

guard_tool() {
    local input name rest
    # Byte-wise string indexing: under a UTF-8 locale ${t:i:1} rescans from the start, so
    # mask_spans would be quadratic and run a long command past the hook timeout.
    export LC_ALL=C
    input="$(cat)"
    rest="$(printf '%s' "$input" | jq -r '[.tool_name // "", .cwd // "", .tool_input.glob // "",
        (.tool_input.command // .tool_input.file_path // .tool_input.path // "")] | join("\n")' 2>/dev/null)" \
        || { warn "could not parse hook input; skipping the check"; exit 0; }
    name="${rest%%$'\n'*}"; rest="${rest#*$'\n'}"
    CWD="${rest%%$'\n'*}"; rest="${rest#*$'\n'}"
    GLOB="${rest%%$'\n'*}"
    [ "$name" = Monitor ] && name=Bash
    TARGET="${rest#*$'\n'}"
    [[ -n "$TARGET$GLOB" ]] || exit 0
    SEARCH_DIR="$CWD"
    SEARCH_ENTERED=0

    # Heredoc data is checked by nothing; a search pattern is skipped by the path checks only,
    # so check_search still sees every operand.
    local code="$TARGET" out
    if [ "$name" = Bash ]; then
        out="$(strip_heredocs "$TARGET")" && TARGET="$out" code="$out"
        out="$(strip_pattern "$TARGET")" && TARGET="$out" ENV_OVERRIDE="$out"
    fi
    check_paths
    [ "$name" = Bash ] || env_tool_check "$TARGET"
    TARGET="$code"
    case "$name" in
        Bash)
            # Shell tracing echoes every expanded assignment and argument, captured values included.
            local xtrace=""
            if [[ "$TARGET" =~ (^|[^A-Za-z0-9_.-])(set|(ba|z)?sh)(([[:space:]]+-?[A-Za-z]+)*)[[:space:]]+(-[A-Za-z]*x|-o[[:space:]]+xtrace) ]]; then
                xtrace=1
                ! cred_match "$TARGET" || block "$MSG_XTRACE"
            fi
            check_text "$TARGET" 0
            # Sourcing a .env file with tracing on echoes each of its assignments.
            [ -z "$xtrace" ] || [ -z "$SOURCED" ] || block "$MSG_SOURCED_PRINT"
            ;;
        Grep)
            join_dir "$CWD" "$TARGET"
            search_root_rule "$JOINED"
            TARGET="$GLOB"
            check_paths
            env_tool_check "$GLOB"
            ;;
    esac
    exit 0
}

case "${1:-}" in
    prompt) guard_prompt ;;
    tool) guard_tool ;;
    *) printf 'usage: secret-guard.sh prompt|tool  (hook JSON on stdin)\n' >&2; exit 64 ;;
esac
