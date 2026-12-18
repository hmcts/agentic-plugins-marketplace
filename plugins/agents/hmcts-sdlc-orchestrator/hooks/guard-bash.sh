#!/usr/bin/env bash
# Block dangerous shell invocations: hook bypass, force-push to main, prod cluster/DB access.
# Wired to PreToolUse:Bash.

set -euo pipefail

[[ "${CPP_HOOKS_DISABLE:-0}" == "1" ]] && exit 0

input="$(cat)"
[[ "$(jq -r '.hook_event_name // empty' <<<"$input")" == "PreToolUse" ]] || exit 0
[[ "$(jq -r '.tool_name // empty'       <<<"$input")" == "Bash" ]]       || exit 0

cmd="$(jq -r '.tool_input.command // empty' <<<"$input")"
[[ -z "$cmd" ]] && exit 0

block() {
  local label="$1" reason="$2"
  cat >&2 <<EOF
[guard-bash] Blocked: $label

$reason

CPP rule: see https://tools.hmcts.net/confluence/pages/viewpage.action?pageId=1969095323
Override (single session) with CPP_HOOKS_DISABLE=1 only if you understand the consequences.
EOF
  exit 2
}

# The rules match the command text itself, so a dangerous command cannot hide
# inside quotes, a comment, a command substitution or a script handed to a
# shell. The text is only tidied first, and only in ways that fail closed:
#
#  1. Quotes are removed and the quoted text is KEPT as part of the command
#     ("main" -> main). Quoted text holding $( ) or backticks is read as
#     commands as well, and so is every quoted script when a shell is named.
#  2. Text that is plainly a message is replaced by the placeholder _Q_:
#       - the quoted argument of -m / --message / --body / --title / --notes /
#         --description / --subject / --grep, and of echo / printf;
#       - the body of a here-document read by cat or tee.
#     A double-quoted message that contains $( ) or backticks is replaced
#     too, and its text is also read as commands on lines of their own (so
#     `-m "$(cat <<EOF ...)"` still works and a flag after it is still seen).
#  3. Nothing at all is replaced when the command mentions a shell that could
#     run that text (sh, bash, zsh ..., eval, xargs, source, ssh): piping an
#     echo to sh, `bash -c`, `bash <<<` and `cat <<EOF | bash` are all checked.
#     A flag and a branch joined by an unquoted substitution are still one
#     command: `git push --force $(git remote) main` is checked as a whole.
#  4. Comments and backslash-newline continuations are removed, redirections
#     are dropped (a file after > or < is not an argument), and the command is
#     split at ; & | ( ) and backticks. Each rule must match within one
#     command, so a flag in one command and a branch in the next do not combine.
#  5. A grep / rg command is not checked: its arguments are search terms.
#     This is skipped if a quote was left open, which means the text was not
#     understood.
SINK='(^|[[:space:];&|()/`"'"'"'])((ba|z|da|k|fi|c|tc|a|pw)?sh|\$\{?SHELL\}?|busybox|osascript|eval|xargs|source|ssh|python[0-9.]*|perl|ruby|node|php)([[:space:];&|()<`"'"'"']|$)'
DOT='(^|[;&|(`])[[:space:]]*\.[[:space:]]'   # the `.` builtin, as a command
sink=0
grep -E -q -e "$SINK" -e "$DOT" <<<"$cmd" && sink=1

confused=0
pre="$(printf '%s' "$cmd" | awk -v sink="$sink" '
  function reset() { head = ""; tail = "" }
  function put(t,   u) {
    if (t == "") return
    printf "%s", t
    if (length(head) < 80) head = head t
    u = tail t; tail = substr(u, length(u) - 79)
    prev = substr(t, length(t), 1)
  }
  # A quoted string has been read: keep it, or replace it if it is a message.
  function quoted(body, kind, closed,   hs) {
    if (!closed) confused = 1
    if (closed && !sink && (tail ~ /(^|[ \t])(-[a-zA-Z]*m|--(message|body|title|notes|description|subject|grep))(=|[ \t]+)?$/ || head ~ /^[ \t]*(echo|printf)[ \t]/)) {
      # The commands inside are read afterwards, on lines of their own, so
      # the command they sit in stays whole (`git commit -m "$(date)" -n`).
      if (kind == "d" && body ~ /\$\(|`/) { extra[++nextra] = body; extranc[nextra] = 1 }
      put("_Q_")
      return
    }
    # Kept text that holds commands of its own is also read as commands:
    # every quoted script when a shell is named, and any $( ) or backticks.
    # Quotes nested in a script are removed the same way (a quoted main becomes main).
    if (sink && body ~ /[;|&()`\n\047"]/) {
      if (kind == "d") gsub(/\\"/, "\"", body)
      extra[++nextra] = body; extranc[nextra] = (kind == "d"); put("_Q_"); return
    }
    # Such text is wrapped in \001 ... \002 so the commit -n rule can leave it out.
    if (kind == "d" && body ~ /\$\(|`/) { extra[++nextra] = body; extranc[nextra] = 1; hs = 1 }
    gsub(/[;|&()`<>\n]/, " ", body)
    if (hs) printf "\001"
    put(body)
    if (hs) printf "\002"
  }
  # nc: the text came from inside double quotes, where # is not a comment.
  function norm(s, nc,   i, n, c, d, j, k, e, q, m, ansi, odd, word, strip, line, found, pend, pstrip, pq, bd) {
    reset(); prev = ""; pend = ""
    i = 1; n = length(s)
    while (i <= n) {
      c = substr(s, i, 1)
      if (c == "\\") {
        d = substr(s, i + 1, 1)
        # \git is git; other escapes are kept; a continuation is joined.
        # An escaped character is part of a word: the # of `\ #` is not a
        # comment, and a single quote after `\$` does not open an ANSI-C string.
        if (d ~ /[A-Za-z0-9]/) put(d)
        else if (d != "\n") { put(c d); prev = "x" }
        i += 2; continue
      }
      # The $ of an ANSI-C or locale string is not part of the word: the
      # string is read like any other quoted text, so a $ then quoted main
      # is main. An escaped \$ and the second $ of $$ are not such a $.
      if (c == "$" && substr(s, i + 1, 1) ~ /["\047]/) {
        m = 0; k = i - 1
        while (k >= 1 && substr(s, k, 1) == "$") { m++; k-- }
        e = 0
        while (k >= 1 && substr(s, k, 1) == "\\") { e++; k-- }
        if (e % 2) m--
        if (m % 2 == 0) { i++; continue }
      }
      # Inside ${ ... } a # is an operator, not a comment.
      if (c == "$" && substr(s, i + 1, 1) == "{") { bd++; put("${"); i += 2; continue }
      if (c == "}" && bd > 0) bd--
      if (c == "#" && !nc && bd == 0 && (prev == "" || prev ~ /[ \t\n;|&()`]/)) {
        while (i <= n && substr(s, i, 1) != "\n") i++
        continue
      }
      if (c == "\047" || c == "\"") {
        # Single quotes have backslash escapes only as an ANSI-C string, a $
        # then the quote. The $ must be a real one: not escaped (\$) and not
        # the second $ of $$.
        m = 0; k = i - 1
        while (k >= 1 && substr(s, k, 1) == "$") { m++; k-- }
        e = 0
        while (k >= 1 && substr(s, k, 1) == "\\") { e++; k-- }
        if (e % 2) m--
        ansi = (c == "\047" && m % 2 == 1)
        j = i + 1; found = 0
        while (j <= n) {
          d = substr(s, j, 1)
          if (d == "\\" && (c == "\"" || ansi)) { j += 2; continue }
          # "$(cat <<EOF ... EOF)": the body may itself contain a double quote.
          if (d == "$" && c == "\"" && match(substr(s, j, 80), /^\$\(cat[ \t]*<<-?[ \t]*["\047]?[A-Za-z_][A-Za-z0-9_]*["\047]?[ \t]*\n/)) {
            word = substr(s, j, RLENGTH); k = j + RLENGTH - 1
            gsub(/^\$\(cat[ \t]*<<-?[ \t]*["\047]?|["\047]?[ \t]*\n$/, "", word)
            e = index(substr(s, k), "\n" word "\n")
            if (e > 0) { j = k + e + length(word); continue }
          }
          if (d == c) { found = 1; break }
          j++
        }
        quoted(substr(s, i + 1, j - i - 1), (c == "\"" ? "d" : "s"), found)
        # A # straight after a quoted string is mid-word, not a comment.
        prev = "q"
        i = j + 1; continue
      }
      if (c == "<" && substr(s, i, 3) == "<<<") { put(" "); i += 3; continue }
      if (c == "<" && substr(s, i, 2) == "<<") {
        j = i + 2; strip = 0
        if (substr(s, j, 1) == "-") { strip = 1; j++ }
        while (substr(s, j, 1) ~ /[ \t]/) j++
        # The delimiter as bash reads it: quotes and backslashes are removed
        # (E\OF and "E"OF both end at EOF), and any of them makes it quoted.
        k = j; word = ""; q = ""; odd = 0
        while (k <= n) {
          d = substr(s, k, 1)
          if (d == "\\") { q = d; word = word substr(s, k + 1, 1); k += 2; continue }
          if (d == "\047" || d == "\"") {
            e = index(substr(s, k + 1), d)
            if (e == 0) { odd = 1; break }
            q = d; word = word substr(s, k + 1, e - 1); k += e + 1; continue
          }
          if (d ~ /[ \t\n;|&()<>`]/) break
          word = word d; k++
        }
        if (k > j && !odd) {
          # A body is skipped only for a plain delimiter; after any other the
          # body is read as commands.
          if (word ~ /^[A-Za-z0-9_.-]+$/ && !sink && head ~ /^[ \t]*(cat|tee)([ \t]|$)/) { pend = word; pstrip = strip; pq = q }
          put(" "); i = k; continue
        }
      }
      if (c == "\n") {
        printf "\n"; reset(); prev = c; i++
        if (pend != "") {
          # Skip the body only if its closing line exists, and not when an
          # unquoted delimiter lets bash run $( ) or backticks in the body.
          k = i; found = 0
          while (k <= n) {
            e = k
            while (e <= n && substr(s, e, 1) != "\n") e++
            line = substr(s, k, e - k)
            if (pstrip) sub(/^\t+/, "", line)
            if (line == pend) { found = 1; break }
            k = e + 1
          }
          if (found && (pq != "" || substr(s, i, k - i) !~ /\$\(|`/)) i = e + 1
          pend = ""
        }
        continue
      }
      if (index(";|&()`", c)) { printf "%s", c; reset(); prev = c; i++; continue }
      put(c); i++
    }
  }
  { all = all $0 "\n" }
  END {
    norm(all, 0); printf "\n"
    for (x = 1; x <= nextra; x++) { norm(extra[x], extranc[x]); printf "\n" }
    exit (confused ? 3 : 0)
  }
' | sed -E -e 's/(^|[[:space:]])[0-9]+([<>])/\1\2/g' \
           -e 's/[<>]+&?[[:space:]]*[^[:space:];|&()`]*/ /g')" || confused=1
# shellcheck disable=SC2020  # tr maps each separator character to a newline, by design
view="$(tr -d '\001\002' <<<"$pre" | tr ';|&()`' '\n\n\n\n\n\n')"

# A second view for the git rules, where an unquoted $( ) or backtick
# substitution stays inside the command that uses it, so the parts of
# `git push --force $(git remote) main` are not separated. The substitution's
# own text is kept (it may supply the flag or the branch) with its separators
# turned into spaces.
# shellcheck disable=SC2020
flat="$(awk '{
    line = $0
    while (match(line, /\$\([^()]*\)|`[^`]*`/)) {
      inner = substr(line, RSTART, RLENGTH)
      sub(/^(\$\(|`)/, "", inner); sub(/[)`]$/, "", inner)
      gsub(/[;|&]/, " ", inner)
      line = substr(line, 1, RSTART - 1) " " inner " " substr(line, RSTART + RLENGTH)
    }
    print line
  }' <<<"$pre" | tr -d '\001\002' | tr ';|&()`' '\n\n\n\n\n\n')"

# A third view for the `git commit -n` rule, holding only each command's own
# words: the text of a substitution, quoted or not, is taken out, so the -n of
# `git commit --date="$(git log -n 1 ...)"` is not read as the commit's flag.
# The substitution's text becomes a command of its own, so a commit inside one
# (`x=$(git commit -n ...)`) is still checked.
# shellcheck disable=SC2020
bare="$(awk '{
    nq = 1; q[1] = $0
    for (x = 1; x <= nq; x++) {
      line = q[x]
      gsub(/\001[^\002]*\002/, " ", line)
      while (match(line, /\$\([^()]*\)|`[^`]*`/)) {
        inner = substr(line, RSTART, RLENGTH)
        sub(/^(\$\(|`)/, "", inner); sub(/[)`]$/, "", inner)
        q[++nq] = inner
        line = substr(line, 1, RSTART - 1) " " substr(line, RSTART + RLENGTH)
      }
      print line
    }
  }' <<<"$pre" | tr ';|&()`' '\n\n\n\n\n\n')"

# Start of a command, allowing VAR=value prefixes and wrappers such as sudo.
PRE='^[[:space:]]*(([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|sudo|command|exec|time|nohup|env)[[:space:]]+)*'
if [[ "$confused" == 0 ]]; then
  NOT_SEARCH="${PRE}(([^[:space:]]*/)?([efrz]?grep|rg)|([^[:space:]]*/)?git[[:space:]]+grep)[[:space:]]"
  view="$(grep -E -v -- "$NOT_SEARCH" <<<"$view" || true)"
  flat="$(grep -E -v -- "$NOT_SEARCH" <<<"$flat" || true)"
  bare="$(grep -E -v -- "$NOT_SEARCH" <<<"$bare" || true)"
fi

# Lower-cased copies for the prod/live rules, with non-prod / non-live names
# (cpp-non-prod-aks) neutralised so they are not read as prod. "non" must
# start a word: canon-prod is still prod.
# shellcheck disable=SC2018,SC2019  # ASCII-only lower-casing is intended
nonprod() { tr 'A-Z' 'a-z' | sed -E 's/(^|[^a-z0-9])non[-_]?(production|prod|live)/\1nonp/g'; }
lview="$(nonprod <<<"$view")"
lcmd="$(nonprod <<<"$cmd")"

has()  { grep -E -q  -- "$1" <<<"$view"; }
hasi() { grep -E -iq -- "$1" <<<"$view"; }
hasl() { grep -E -q  -- "$1" <<<"$lview"; }

# End of a flag or target: whitespace or end of command.
T='($|[[:space:]<>])'
# `git` (also /usr/bin/git), then any global options (-C <dir>, -c <k=v>,
# --git-dir <dir>, --no-pager, -p ...), up to the subcommand.
GITCMD='(^|[[:space:]])([^[:space:]]*/)?git[[:space:]]'
GIT="${GITCMD}+((-[cC][[:space:]]+[^[:space:]]+|--(git-dir|work-tree|namespace|super-prefix|exec-path|config-env|attr-source)[[:space:]]+[^[:space:]]+|--[a-z-]+(=[^[:space:]]+)?|-[a-zA-Z])[[:space:]]+)*"

# Hook / signing bypass
has "(^|[[:space:]])--no-verify$T"                   && block "git --no-verify"               "Pre-commit/pre-push hooks must run."
has "(^|[[:space:]])--no-gpg-sign$T"                 && block "git --no-gpg-sign"             "Commit signing must not be bypassed."
has "(^|[[:space:]])--dangerously-skip-permissions$T" && block "--dangerously-skip-permissions" "Per-action approval is required on machines with CPP access."

# `git commit -n` is the short form of --no-verify, also inside a cluster such
# as -nm or -an. Only flags that take no value may come before the n, so
# -uno (--untracked-files=no) and -S<keyid> are not matched.
grep -E -q -- "${GIT}commit([[:space:]].*)?[[:space:]]-[aeiopqsvz]*n[a-zA-Z]*$T" <<<"$bare" && block "git commit -n" "-n is --no-verify; pre-commit hooks must run."

# Repointing core.hooksPath skips the hooks without any --no-verify flag.
# Only `git -c core.hooksPath=...` and `git config core.hooksPath <value>`
# count; reading, unsetting or grepping for the setting does not.
hasi "${GITCMD}(.*[[:space:]])?(-c[[:space:]]+core\\.hookspath=|config[[:space:]]+([^[:space:]]+[[:space:]]+)*core\\.hookspath[[:space:]]+[^-[:space:]<>])" && block "git core.hooksPath override" "Pre-commit/pre-push hooks must run."

# Force-push to protected branches: --force, --force-with-lease, -f (alone or
# in a cluster such as -fu), or a +refspec - all within the same `git push`.
# The branch must be a whole ref (main, HEAD:main, +main, refs/heads/main),
# so feature branches such as feature/main-menu are not caught. A branch may
# also be the default of an expansion (${BRANCH:-main}, HEAD:${B:=main}) or an
# alternative of a brace list ({main,x}): the default is read in place of the
# expansion, and each alternative as a word of its own. A variable given a
# protected branch in the same command (B=main; git push -f origin $B) is read
# as that branch. Any other variable ($BRANCH, $main) names no branch.
PROTECTED='(main|master|develop|release/[A-Za-z0-9._/-]+)'
held="$(grep -E -o -- "(^|[[:space:]])[A-Za-z_][A-Za-z0-9_]*=(refs/heads/)?${PROTECTED}$T" <<<"$view" | sed -E -e 's/^[[:space:]]*//' -e 's/=.*//' | sort -u | tr '\n' ' ' || true)"
branches() { awk -v held="$held" '{
    line = $0
    n = split(held, name, " ")
    for (v = 1; v <= n; v++) {
      gsub("\\$\\{" name[v] "\\}", "main", line)
      while (match(line, "\\$" name[v] "([^A-Za-z0-9_]|$)")) line = substr(line, 1, RSTART - 1) "main" substr(line, RSTART + length(name[v]) + 1)
    }
    while (match(line, /\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*]):?[-=+][^{}]*\}/)) {
      inner = substr(line, RSTART, RLENGTH)
      sub(/^\$\{[^:=+-]+:?[-=+]/, "", inner); sub(/\}$/, "", inner)
      line = substr(line, 1, RSTART - 1) inner substr(line, RSTART + RLENGTH)
    }
    while (match(line, /\{[^{}[:space:]]*,[^{}[:space:]]*\}/)) {
      inner = substr(line, RSTART, RLENGTH); gsub(/[{},]/, " ", inner)
      line = substr(line, 1, RSTART - 1) inner substr(line, RSTART + RLENGTH)
    }
    print line
  }'; }
if grep -E -- "${GIT}push$T" <<<"$view"$'\n'"$flat" | branches \
   | grep -E -- "(--force(-with-lease[^[:space:]]*)?$T|[[:space:]]-[a-zA-Z]*f[a-zA-Z]*$T|[[:space:]]\\+[^[:space:]]+)" \
   | grep -E -- "(^|[[:space:]:+]|refs/heads/)${PROTECTED}$T" >/dev/null; then
  block "git force-push to protected branch" "Force-pushing main/master/develop/release branches is not allowed."
fi

# Prod / live AKS or kubectl (non-prod / non-live names are not prod)
grep -E -q 'kubectl[[:space:]].*--context[= ][^[:space:]]*\b(prod|production|live)\b' <<<"$lcmd" && block "kubectl against prod context" "Claude must not run kubectl against prod/live clusters."
grep -E -q 'kubectl[[:space:]]+config[[:space:]]+(use-context|set-context)[[:space:]]+[^[:space:]]*\b(prod|production|live)\b' <<<"$lcmd" && block "kubectl against prod context" "Claude must not switch kubectl to prod/live clusters."
grep -E -q 'az[[:space:]]+aks[[:space:]].*\b(prod|live|production)\b' <<<"$lcmd" && block "az aks targeting prod" "Production AKS operations require human-driven workflows, not Claude."

# Prod DB connections (heuristic: the host contains prod/live). A DB client
# must be run somewhere in the command (also inside a loop, or behind sudo -u,
# timeout, kubectl exec --), and prod/live must be in the host: a -h / --host
# value (also attached, -hprod-db), the host part of a connection URL, a
# host= setting, or PGHOST / MYSQL_HOST (prod-db, prod01, cpp-production-db). A database name or URL path that
# contains prod/live is not a host. A postgres / mysql URL to a prod host is
# blocked in any command.
DBC="(^|[[:space:]])([^[:space:]]*/)?(psql|pg_dump|pg_restore|pgcli|mysql|mysqldump|mysqlsh|mycli|mariadb)[[:space:]]"
db_block() { block "DB connection to prod/live" "Do not connect Claude to production databases."; }
hasl "${DBC}(.*[[:space:]])?(-h[[:space:]]*|--host[=[:space:]]+)([^[:space:]]*[^a-z0-9_[:space:]])?(production|prod|live)([^a-z]|\$)" && db_block
hasl "${DBC}.*(://|host=)[^/?[:space:]]*\\b(production|prod|live)([^a-z]|\$)"                                       && db_block
hasl "(^|[[:space:]])(pghost|mysql_host)=[^[:space:]]*\\b(production|prod|live)([^a-z]|\$)"                        && db_block
hasl "(jdbc:(postgresql|mysql|mariadb)|postgres(ql)?|mysql|mariadb)://[^/?[:space:]]*\\b(production|prod|live)([^a-z]|\$)"                 && db_block

# Recursive rm on a protected directory, as a whole target or as its whole
# contents (<dir>/ , <dir>/* , <dir>/.):
#  - / and any top-level directory (/tmp, /srv, /Volumes)
#  - anything directly inside a system directory (/usr/local, /Volumes/Data)
#  - anything at any depth under a system root (/usr/local/bin, /etc/ssh/keys)
#  - a home directory (~, $HOME, /Users/<name>, /home/<name>) and anything
#    directly inside it (~/Documents, ~/cpp)
#  - a repo checkout directly under cpp/ (~/cpp/<repo>)
#  - a directory named cpp-* or cp-* at any depth below a home directory
#    (~/code/cpp-context-hearing), wherever the workspace is checked out
# The last segment may be a glob (~/cpp/cpp-*, ~/.*, ~/cpp/*/).
# Deeper paths, such as ~/cpp/<repo>/target or /tmp/build, are allowed.
# rm may be written with a path or a leading backslash (/bin/rm, \rm).
RM='(^|[[:space:]])([^[:space:]]*/)?rm[[:space:]]'
# The recursive flag must come after rm, so find's -print or -newer in
# `find ... -exec rm {}` is not read as -r.
REC="${RM}(.*[[:space:]])?(-[a-zA-Z]*[rR][a-zA-Z]*|--recursive)(\$|[[:space:]])"
CHILD='[^/[:space:]*]+'
# ${HOME:?}, ${HOME:-x} and ${HOME:=x} are still the home directory when it is set.
# shellcheck disable=SC2016  # a regex that matches the literal text $HOME, not an expansion
HOMEDIR='(~|\$HOME|\$\{HOME(:?[-?=][^}]*)?\}|/Users/[^/[:space:]*]+|/home/[^/[:space:]*]+)'
LAST='[^/[:space:]]+'   # a final path segment, which may be a glob (cpp-*, .*, D*)
SYSDIR="/(etc|usr|var|bin|sbin|lib|lib64|opt|System|Library|Applications|Volumes|private|root|boot|dev|proc|sys|run|srv|mnt|media|data|Users|home)(/${LAST})?"
# Anything, at any depth, under a true system root. /var is limited to its
# system subdirectories, so temp paths (/var/folders/..., /var/tmp/x) stay allowed.
SYSDEEP="/((etc|usr|bin|sbin|lib|lib64|System|Library|Applications|boot)|var/(lib|log|db|root|run|spool|mail|backups|cache|opt|www))(/${LAST})+"
REPO='cpp?-[^/[:space:]]*'   # a CPP repo name: cpp-context-hearing, cp-framework-libraries, cpp-*
END="(/|/\\*|/\\.)?$T"
TARGET="[[:space:]]((/|/\\*|/\\.)$T|(/${LAST}|${SYSDIR}|${SYSDEEP}|${HOMEDIR}(/${LAST})?|${HOMEDIR}/cpp/${LAST})${END})"
# A repo-named directory at any depth below home, unless the path runs
# through a dependency cache or another repo-named directory
# (node_modules/cp-file, .m2/.../cp-foo, <repo>/<cpp-module>), through the
# build output of a project (~/work/app/target/cp-foo; a build-like name
# directly under home, ~/dist, is not a project's output), or is already
# inside a ~/cpp/<repo>/ checkout (~/cpp/<repo>/docs/cp-notes; only the cpp/
# directly under home, so ~/code/cpp/hmcts/<repo> is a checkout). The whole
# contents of a checkout (<repo>/* , <repo>/.) are still a protected target.
REPO_TARGET="[[:space:]]${HOMEDIR}(/${CHILD})*/${REPO}${END}"
INSIDE='/([^[:space:]*.]|[*.][^[:space:]])'   # something below the directory, not its whole contents
NOT_CHECKOUT="/(node_modules|\\.m2|\\.gradle|\\.npm|\\.cache|cpp?-[^/]*)${INSIDE}|^[[:space:]]*${HOMEDIR}(/${CHILD})+/(target|build|dist|vendor)${INSIDE}|^[[:space:]]*${HOMEDIR}/cpp/${CHILD}${INSIDE}"
rm_block() { block "rm -rf on workspace root" "Refusing destructive recursive delete of a root, home, system or workspace directory."; }
# Repeated slashes are collapsed (~// is ~/) and spaces doubled, so each
# target keeps its own leading space when matched one at a time.
rms="$(grep -E -- "$RM" <<<"$view" | grep -E -- "$REC" | sed -E -e 's#/+#/#g' -e 's/[[:space:]]/  /g' || true)"
if [[ -n "$rms" ]]; then
  grep -E -q -- "$TARGET" <<<"$rms" && rm_block
  if grep -E -o -- "$REPO_TARGET" <<<"$rms" | grep -E -v -- "$NOT_CHECKOUT" >/dev/null; then rm_block; fi
fi

exit 0
