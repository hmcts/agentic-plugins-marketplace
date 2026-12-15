#!/usr/bin/env bash
# hooks/pii-guard.sh, the PostToolUse hook that redacts personal data:
#
#   bash tests/pii-guard.test.sh
#
# Each case feeds the hook a realistic tool call and response on stdin and inspects what it prints.
# Identifiers are built at runtime, with their check digits computed here, so no real-looking
# literal sits in this file.

# ok and no always succeed, so `test && ok || no` never runs both.
# shellcheck disable=SC2015,SC2016,SC2088
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
GUARD="$ROOT/hooks/pii-guard.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

# luhn_complete <digits>: print the digits with the Luhn check digit appended.
luhn_complete() {
    local d="$1" i n sum=0 dig dbl=1
    n=${#d}
    i=$((n - 1))
    while [ "$i" -ge 0 ]; do
        dig="${d:i:1}"
        if [ "$dbl" = 1 ]; then
            dig=$((dig * 2))
            [ "$dig" -gt 9 ] && dig=$((dig - 9))
        fi
        sum=$((sum + dig))
        dbl=$((1 - dbl))
        i=$((i - 1))
    done
    printf '%s%s' "$d" $(((10 - sum % 10) % 10))
}

# nhs_complete <9 digits>: print the digits with the modulus-11 check digit appended.
nhs_complete() {
    local d="$1" i sum=0 c
    for i in 0 1 2 3 4 5 6 7 8; do sum=$((sum + ${d:i:1} * (10 - i))); done
    c=$((11 - sum % 11))
    [ "$c" = 11 ] && c=0
    [ "$c" = 10 ] && return 1
    printf '%s%s' "$d" "$c"
}

bad_check() {
    local last="${1: -1}"
    printf '%s%s' "${1%?}" $(((last + 1) % 10))
}

CARD="$(luhn_complete 411111111111111)"
CARD_BAD="$(bad_check "$CARD")"
CARD_SPACED="${CARD:0:4} ${CARD:4:4} ${CARD:8:4} ${CARD:12:4}"
NHS="$(nhs_complete 943476591)"
NHS_BAD="$(bad_check "$NHS")"
NHS_SPACED="${NHS:0:3} ${NHS:3:3} ${NHS:6:4}"
REF="$(luhn_complete 123456781234567)"
REF_DASHED="${REF:0:4}-${REF:4:4}-${REF:8:4}-${REF:12:4}"
NINO="AB""123456C"
NINO_SPACED="AB 12 34 56 C"
HMRC_EXAMPLE="QQ""123456C"
PHONE_MOBILE="07700 900""123"
PHONE_INTL="+44 7700 900""123"
PHONE_LAND="020 7946 0""123"
POSTCODE="SW1A 1""AA"
EMAIL="jane.doe""@gmail.com"

# Shapes: bash, read, grep, mcp. Each builds the hook input for a source and a response text.
# SRC is the command, path, or MCP input string that decides the source.
call_json() {
    case "$1" in
        bash) jq -nc --arg s "$2" --arg t "$3" '{hook_event_name:"PostToolUse",tool_name:"Bash",cwd:"/work",tool_input:{command:$s},tool_response:{stdout:$t,stderr:"",interrupted:false,isImage:false,noOutputExpected:false}}' ;;
        read) jq -nc --arg s "$2" --arg t "$3" '{hook_event_name:"PostToolUse",tool_name:"Read",cwd:"/work",tool_input:{file_path:$s},tool_response:{type:"text",file:{filePath:$s,content:$t,numLines:4,startLine:1,totalLines:4}}}' ;;
        grep) jq -nc --arg s "$2" --arg t "$3" '{hook_event_name:"PostToolUse",tool_name:"Grep",cwd:"/work",tool_input:{pattern:"x",path:$s},tool_response:{mode:"content",numFiles:0,filenames:[],content:$t,numLines:1,totalLines:1}}' ;;
        mcp) jq -nc --arg s "$2" --arg t "$3" '{hook_event_name:"PostToolUse",tool_name:"mcp__Azure_MCP_Server__postgres",cwd:"/work",tool_input:{subscription:$s,query:"select 1"},tool_response:{content:[{type:"text",text:$t}],isError:false}}' ;;
    esac
}

text_path() {
    case "$1" in
        bash) echo '["stdout"]' ;;
        read) echo '["file","content"]' ;;
        grep) echo '["content"]' ;;
        mcp) echo '["content",0,"text"]' ;;
    esac
}

SHAPES="bash read grep mcp"

local_src() {
    case "$1" in
        bash) echo 'curl -s http://localhost:4000/cases' ;;
        read) echo "$ROOT/apps/pcs/pcs-api/src/test/fixture.json" ;;
        grep) echo "$ROOT/apps/pcs/pcs-api" ;;
        mcp) echo 'dcd-cftapps-stg' ;;
    esac
}

unplaced_src() {
    case "$1" in
        bash) echo 'curl -s https://example.org/cases' ;;
        read) echo '/elsewhere/apps/pcs/fixture.json' ;;
        grep) echo '/elsewhere/apps/pcs' ;;
        mcp) echo 'dcd-cftapps-unknown' ;;
    esac
}

prod_src() {
    case "$1" in
        bash) echo 'curl -s https://manage-case.platform.hmcts.net/cases' ;;
        read) echo '/tmp/meeting.vtt' ;;
        grep) echo '/tmp/meeting.vtt' ;;
        mcp) echo 'DCD-CFTAPPS-PROD' ;;
    esac
}

# redacted <shape> <source> <text> [flag]: run the hook; REDACTED holds the response text it
# printed, or is empty when it printed nothing.
redacted() {
    local json
    json="$(call_json "$1" "$2" "$3")"
    printf '%s' "$json" | CLAUDE_PROJECT_DIR="$ROOT" bash "$GUARD" tool ${4:+"$4"} >"$T/out" 2>"$T/err"
    RC=$?
    OUTPUT="$(cat "$T/out")"
    if [ -z "$OUTPUT" ]; then
        REDACTED=""
    else
        REDACTED="$(jq -r --argjson p "$(text_path "$1")" '.hookSpecificOutput.updatedToolOutput | getpath($p)' <"$T/out")"
    fi
}

# changes <class> <name> <text> <placeholder>: in every shape the hook replaces the text.
changes() {
    local class="$1" name="$2" text="$3" ph="$4" shape src
    for shape in $SHAPES; do
        src="$("${class}_src" "$shape")"
        redacted "$shape" "$src" "see $text here"
        [ "$REDACTED" = "see $ph here" ] && ok "$name is redacted in $shape output ($class source)" \
            || no "$name in $shape output ($class source): got '$REDACTED'"
    done
}

# keeps <class> <name> <text>: in every shape the hook prints nothing.
keeps() {
    local class="$1" name="$2" text="$3" shape src
    for shape in $SHAPES; do
        src="$("${class}_src" "$shape")"
        redacted "$shape" "$src" "see $text here"
        [ -z "$OUTPUT" ] && [ "$RC" = 0 ] && ok "$name is left alone in $shape output ($class source)" \
            || no "$name in $shape output ($class source): got '$REDACTED'"
    done
}

# Unplaced sources are not redacted, even for checksummed identifiers; prod sources are.
keeps unplaced "a National Insurance number" "$NINO" "[NINO]"
changes prod "a National Insurance number" "$NINO" "[NINO]"
keeps unplaced "a spaced National Insurance number" "$NINO_SPACED" "[NINO]"
keeps unplaced "an NHS number" "$NHS" "[NHS_NUMBER]"
keeps unplaced "a spaced NHS number" "$NHS_SPACED" "[NHS_NUMBER]"
keeps unplaced "a card number" "$CARD" "[CARD]"
keeps unplaced "a spaced card number" "$CARD_SPACED" "[CARD]"
keeps unplaced "HMRC's example National Insurance number" "$HMRC_EXAMPLE"
keeps unplaced "an NHS-shaped number with a bad check digit" "$NHS_BAD"
keeps unplaced "a card-shaped number with a bad check digit" "$CARD_BAD"
keeps unplaced "a National Insurance number with an excluded prefix" "BG""123456C"
keeps unplaced "a National Insurance number with a bad suffix" "AB""123456E"

# None: local and test sources are not redacted at all.
keeps local "a National Insurance number" "$NINO"
keeps local "an NHS number" "$NHS"
keeps local "a card number" "$CARD"
keeps local "a postcode" "$POSTCODE"
keeps local "an email address" "$EMAIL"
keeps local "a phone number" "$PHONE_MOBILE"
keeps local "a CCD case reference" "$REF"
keeps local "a date of birth after a label" "DOB: 12/03/1985"

# Full set: redacted for prod sources and real-data files only.
changes prod "a mobile number" "$PHONE_MOBILE" "[PHONE]"
changes prod "an international number" "$PHONE_INTL" "[PHONE]"
changes prod "a landline" "$PHONE_LAND" "[PHONE]"
changes prod "a postcode" "$POSTCODE" "[POSTCODE]"
changes prod "an email address" "$EMAIL" "[EMAIL]"
changes prod "a CCD case reference" "$REF" "[CASE_REF]"
changes prod "a dashed CCD case reference" "$REF_DASHED" "[CASE_REF]"
changes prod "a date of birth after a label" "DOB: 12/03/1985" "DOB: [DOB]"
changes prod "a long-form date of birth" "date of birth 12 March 1985" "date of birth [DOB]"
keeps prod "a date with no birth label" "2026-12-02"
keeps prod "an allowlisted justice.gov.uk email" "a.person""@justice.gov.uk"
keeps prod "an allowlisted hmcts.net email" "a.person""@hmcts.net"
keeps prod "an allowlisted example.com email" "a.person""@example.com"
keeps prod "an @2x image name" "icon""@2x.png"
keeps prod "a version spec" "left-pad""@1.2.3"
keeps unplaced "a postcode" "$POSTCODE"
keeps unplaced "an email address" "$EMAIL"
keeps unplaced "a phone number" "$PHONE_MOBILE"
keeps unplaced "a CCD case reference" "$REF"
keeps unplaced "a date of birth after a label" "DOB: 12/03/1985"

# A CCD reference is not reported as a card when the full set runs.
redacted bash "$(prod_src bash)" "ref $REF_DASHED and $REF"
[ "$REDACTED" = "ref [CASE_REF] and [CASE_REF]" ] && ok "case references run before cards" || no "case reference ordering: got '$REDACTED'"

# A date of birth in an object key is redacted without a label in the value.
printf '%s' "$(jq -nc '{tool_name:"mcp__x__y",cwd:"/w",tool_input:{url:"https://manage-case.platform.hmcts.net"},tool_response:{dateOfBirth:"1985-03-12",createdOn:"2026-12-02"}}')" \
    | bash "$GUARD" tool >"$T/out" 2>/dev/null
[ "$(jq -c '.hookSpecificOutput.updatedToolOutput' <"$T/out")" = '{"dateOfBirth":"[DOB]","createdOn":"2026-12-02"}' ] \
    && ok "a dateOfBirth key is redacted and sibling dates are not" || no "dateOfBirth key: $(cat "$T/out")"

# Source classification: a phone number is redacted by the full set, so it tells a full source from
# a source that is left alone.
class_of() {
    local tool="$1" src="$2" cwd="${3:-/work}" json got
    json="$(jq -nc --arg t "$tool" --arg s "$src" --arg c "$cwd" --arg p "$PHONE_MOBILE" --arg n "$NINO" \
        '{tool_name:$t,cwd:$c,tool_input:{command:$s,file_path:$s,path:$s,url:$s},tool_response:{stdout:($p + " " + $n)}}')"
    printf '%s' "$json" | CLAUDE_PROJECT_DIR="$ROOT" bash "$GUARD" tool >"$T/out" 2>/dev/null
    got=none
    grep -q '\[PHONE\]' "$T/out" && got=full
    CLASS="$got"
}
source_is() {
    local want="$1" tool="$2" src="$3" cwd="${4:-/work}"
    class_of "$tool" "$src" "$cwd"
    [ "$CLASS" = "$want" ] && ok "$want source: $tool $src" || no "$tool '$src' classified $CLASS, wanted $want"
}

# Real-data fixtures: HOME is a temp directory, DATA is outside any git repo, REPO has one tracked
# and one untracked file of each real-data extension.
HOME="$T/home"
export HOME
DATA="$T/data"
REPO="$T/repo"
mkdir -p "$HOME/Downloads" "$DATA" "$REPO"
: >"$HOME/Downloads/export.txt"
: >"$DATA/meeting.vtt"
: >"$DATA/report.csv"
: >"$DATA/people.XLSX"
: >"$REPO/fixture.csv"
: >"$REPO/definition.xlsx"
: >"$REPO/untracked.csv"
: >"$REPO/tracked.txt"
: >"$REPO/other.txt"
: >"$DATA/Private Landlord - Morning (7).vtt"
git -C "$REPO" init -q
git -C "$REPO" add fixture.csv definition.xlsx tracked.txt
git -C "$REPO" -c user.name=test -c user.email=test@example.com commit -q -m fixtures

for src in \
    'az ssh vm --name bastion-prod-01 --resource-group rg' \
    'az network bastion ssh --name x-prod --resource-group rg' \
    'psql -h pcs-api-postgres-db-v15-prod.postgres.database.azure.com -U u' \
    'psql "host=db.example dbname=pcs_prod"' \
    'kubectl --context cft-prod-00-aks get pods' \
    'kubectl get pods --context=cft-prod-00-aks' \
    'az account set --subscription DCD-CFTAPPS-PROD' \
    'az monitor log-analytics query --subscription "dts-sharedservices-prod"' \
    'curl -s https://manage-case.platform.hmcts.net/api/user' \
    'curl -s https://idam-api.platform.hmcts.net/details' \
    'curl -s https://something.service.gov.uk/x' \
    'curl -s http://localhost:4000/x https://manage-case.platform.hmcts.net/x' \
    "cat ~/Downloads/export.txt" \
    'cat $HOME/Downloads/export.txt' \
    'cat ${HOME}/Downloads/export.txt' \
    "cat \"$HOME/Downloads/export.txt\"" \
    "ls $HOME/Downloads" \
    "head -20 $DATA/meeting.vtt" \
    "grep -c x '$DATA/report.csv'" \
    "cat $DATA/people.XLSX | wc -l" \
    "cat $REPO/untracked.csv"; do
    source_is full Bash "$src"
done
source_is full Bash "cat report.csv" "$DATA"
source_is full Bash "cat ./meeting.vtt" "$DATA"
for src in \
    'curl -s http://localhost:4000/x' \
    'curl -s http://127.0.0.1:4000/x' \
    'curl -s https://manage-case.aat.platform.hmcts.net/x' \
    'curl -s https://xui-pcs-api-pr-1.preview.platform.hmcts.net/x' \
    'curl -s https://idam-api.demo.platform.hmcts.net/x' \
    'curl -s https://x.perftest.platform.hmcts.net/x' \
    'curl -s https://x.ithc.platform.hmcts.net/x' \
    'curl -s https://x.dev.platform.hmcts.net/x' \
    'kubectl --context cft-preview-00-aks get pods' \
    'kubectl --context cft-nonprod get pods' \
    'az account set --subscription DCD-CFTAPPS-STG' \
    'psql -h localhost -U postgres -d pcs' \
    'git log --author=someone@hmcts.net' \
    'cat apps/pcs/pcs-api/build.gradle' \
    'curl -s https://example.org/x' \
    'echo "the product team"' \
    'ls *.csv' \
    'cat report.csv' \
    'cat /nonexistent/meeting.vtt' \
    'cat ~/Downloads/missing.txt' \
    "cat $REPO/fixture.csv" \
    "cat $REPO/definition.xlsx" \
    'echo done'; do
    source_is none Bash "$src"
done
source_is full Bash "wc -l untracked.csv fixture.csv" "$REPO"
source_is none Bash "wc -l fixture.csv definition.xlsx" "$REPO"
source_is none Bash "ls" "$HOME/Downloads"
source_is none Bash "ls" "$ROOT/apps/pcs"
source_is full Read "$HOME/Downloads/a.txt"
source_is full Read "/home/someone/Downloads/a.txt"
source_is full Read "/Users/someone/Downloads/a.txt"
source_is full Read "~/Downloads/a.txt"
source_is full Read "/tmp/a.vtt"
source_is full Read "$DATA/report.csv"
source_is full Read "report.csv" "$DATA"
source_is full Read "$ROOT/apps/pcs/exports/people.csv"
source_is full Read "$ROOT/apps/pcs/exports/people.xlsx"
source_is full Read "$ROOT/.claude/worktrees/x/apps/pcs/Downloads/a.vtt"
source_is full Read "$REPO/untracked.csv"
source_is none Read "$REPO/fixture.csv"
source_is none Read "$REPO/definition.xlsx"
source_is none Read "fixture.csv" "$REPO"
source_is none Read "$ROOT/apps/pcs/README.md"
source_is none Read "/work/apps/pcs/README.md"
source_is none Read "apps/pcs/README.md" "/elsewhere"
source_is none Read "$ROOT/../other/README.md"
source_is none Read "$HOME/notes.txt"
source_is none Grep "$ROOT/apps/pcs"
source_is none Grep "/elsewhere/apps"
source_is none Grep "$DATA"
source_is full Grep "$HOME/Downloads"
source_is full Grep "$DATA/report.csv"
source_is full Grep "$ROOT/apps/pcs/people.csv"
source_is none Grep "$REPO/fixture.csv"
source_is full Grep "$REPO/untracked.csv"
source_is none WebFetch "https://manage-case.platform.hmcts.net/x"
source_is none WebFetch "https://manage-case.aat.platform.hmcts.net/x"
source_is none WebFetch "https://github.com/hmcts/agentic-plugins-marketplace"
source_is none WebFetch "$DATA/report.csv"
source_is full mcp__Azure_MCP_Server__kusto "DCD-CFTAPPS-PROD"
source_is full mcp__Azure_MCP_Server__applicationinsights "app-insights-pcs-prod"
source_is none mcp__Azure_MCP_Server__kusto "dcd-cftapps-stg"
source_is none mcp__Azure_MCP_Server__monitor "dcd-cftapps-nonprod"
source_is none mcp__Azure_MCP_Server__kusto "dcd-cftapps-unknown"
source_is none mcp__jenkins__get_build "prod"
source_is none mcp__jenkins__get_build "$DATA/report.csv"

# A Grep with no path searches the cwd.
grep_cwd_class() {
    local json
    json="$(jq -nc --arg c "$1" --arg p "$PHONE_MOBILE" --arg n "$NINO" \
        '{tool_name:"Grep",cwd:$c,tool_input:{pattern:"x"},tool_response:{content:($p + " " + $n)}}')"
    printf '%s' "$json" | CLAUDE_PROJECT_DIR="$ROOT" bash "$GUARD" tool >"$T/out" 2>/dev/null
    [ -s "$T/out" ] && echo redacted || echo none
}
[ "$(grep_cwd_class "$ROOT/apps/pcs")" = none ] && ok "a Grep with no path and the cwd in the workspace is none" || no "pathless Grep in the workspace was redacted"
[ "$(grep_cwd_class /elsewhere)" = none ] && ok "a Grep with no path and an ordinary cwd is none" || no "pathless Grep in an ordinary cwd was redacted"
[ "$(grep_cwd_class "$HOME/Downloads")" = redacted ] && ok "a Grep with no path and the cwd in Downloads is full" || no "pathless Grep in Downloads was not redacted"

# A fixture file is untouched wherever it is; the full set applies to real data.
fixture="card $CARD nino $NINO"
redacted read "$ROOT/apps/pcs/src/test/Fixture.java" "$fixture"
[ -z "$OUTPUT" ] && ok "a fixture Read inside the workspace is not changed" || no "fixture inside the workspace changed: $REDACTED"
redacted read "/elsewhere/Fixture.java" "$fixture"
[ -z "$OUTPUT" ] && ok "a fixture Read outside the workspace is not changed" || no "fixture outside the workspace changed: $REDACTED"
redacted bash "cat /elsewhere/Fixture.java" "$fixture"
[ -z "$OUTPUT" ] && ok "a card in an unplaced Bash command's output is not redacted" || no "card in unplaced Bash output changed: $REDACTED"
redacted read "$REPO/fixture.csv" "ring $PHONE_MOBILE nino $NINO"
[ -z "$OUTPUT" ] && ok "a tracked .csv in a git repo is not changed" || no "tracked csv changed: $REDACTED"
redacted read "$REPO/untracked.csv" "ring $PHONE_MOBILE nino $NINO"
[ "$REDACTED" = "ring [PHONE] nino [NINO]" ] && ok "the same .csv untracked gets the full set" || no "untracked csv: '$REDACTED'"
redacted read "$HOME/Downloads/export.txt" "ring $PHONE_MOBILE nino $NINO"
[ "$REDACTED" = "ring [PHONE] nino [NINO]" ] && ok "a file under ~/Downloads gets the full set" || no "Downloads file: '$REDACTED'"
redacted read "$ROOT/apps/pcs/exports/people.csv" "ring $PHONE_MOBILE nino $NINO"
[ "$REDACTED" = "ring [PHONE] nino [NINO]" ] && ok "a .csv inside the workspace that git does not track gets the full set" || no "csv inside the workspace: '$REDACTED'"
redacted bash "az ssh vm --name bastion-prod-01" "ring $PHONE_MOBILE"
[ "$REDACTED" = "ring [PHONE]" ] && ok "a prod Bash command gets the full set from inside the workspace" || no "prod Bash in the workspace: '$REDACTED'"
redacted bash "ls *.csv" "ring $PHONE_MOBILE"
[ -z "$OUTPUT" ] && ok "a glob naming .csv files is not real data" || no "csv glob: '$REDACTED'"

# A Grep pattern does not make a search a real-data search.
json="$(jq -nc --arg p "$PHONE_MOBILE" --arg r "$ROOT/apps" '{tool_name:"Grep",cwd:"/work",tool_input:{pattern:"\\.vtt|bastion-prod",path:$r},tool_response:{content:$p}}')"
printf '%s' "$json" | bash "$GUARD" tool >"$T/out" 2>/dev/null
[ ! -s "$T/out" ] && ok "a Grep pattern is not part of the source" || no "a Grep pattern classified the source"

# Shape preservation: only the strings change.
for shape in $SHAPES; do
    json="$(call_json "$shape" "$(prod_src "$shape")" "mail $EMAIL ok")"
    printf '%s' "$json" | bash "$GUARD" tool >"$T/out" 2>/dev/null
    p="$(text_path "$shape")"
    if printf '%s' "$json" | jq -e --slurpfile u "$T/out" --argjson p "$p" \
        '$u[0].hookSpecificOutput.hookEventName == "PostToolUse"
         and (.tool_response | setpath($p; "X")) == ($u[0].hookSpecificOutput.updatedToolOutput | setpath($p; "X"))' >/dev/null; then
        ok "$shape response keeps its shape and non-string fields"
    else
        no "$shape response shape changed: $(cat "$T/out")"
    fi
done

# Nothing matched: no output at all.
redacted bash "$(prod_src bash)" "nothing personal in here at all"
[ -z "$OUTPUT" ] && [ "$RC" = 0 ] && [ ! -s "$T/err" ] && ok "no output and no warning when nothing matched" || no "unexpected output for clean text"

# A multi-line response is redacted line by line.
redacted bash "$(prod_src bash)" "first
$EMAIL
third $POSTCODE"
[ "$REDACTED" = "first
[EMAIL]
third [POSTCODE]" ] && ok "multi-line text keeps its line structure" || no "multi-line text: got '$REDACTED'"

# A long single line is redacted too.
long="$(printf 'filler text, %.0s' $(seq 1 400)) $EMAIL tail"
redacted bash "$(prod_src bash)" "$long"
case "$REDACTED" in
    *"[EMAIL] tail") ok "a long single line is redacted" ;;
    *) no "long line was not redacted" ;;
esac

# Codex: a string tool_response, and a block carrying the redacted text.
codex_json() {
    jq -nc --arg c "$1" --arg t "$2" '{hook_event_name:"PostToolUse",tool_name:"Bash",cwd:"/work",tool_input:{command:$c},tool_response:$t}'
}
printf '%s' "$(codex_json "$(prod_src bash)" "call $PHONE_MOBILE now")" | bash "$GUARD" tool --codex >"$T/out" 2>"$T/err"
RC=$?
[ "$RC" = 0 ] && [ "$(jq -r '.decision' <"$T/out")" = block ] \
    && [ "$(jq -r '.reason' <"$T/out")" = "PII was redacted from this tool output by the enterprise-controls pii-guard hook.
call [PHONE] now" ] \
    && ok "codex mode blocks with the redacted string as the reason" || no "codex block output: $(cat "$T/out")"
printf '%s' "$(codex_json "echo hi" "call $PHONE_MOBILE now")" | bash "$GUARD" tool --codex >"$T/out" 2>"$T/err"
[ ! -s "$T/out" ] && ok "codex mode is silent for a source left alone" || no "codex mode printed for a source left alone"
printf '%s' "$(codex_json "echo hi" "id $NINO")" | bash "$GUARD" tool --codex >"$T/out" 2>"$T/err"
[ ! -s "$T/out" ] && ok "codex mode leaves a checksummed identifier alone for an unplaced source" || no "codex unplaced source: $(cat "$T/out")"
printf '%s' "$(codex_json "echo hi" "all clear")" | bash "$GUARD" tool --codex >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -s "$T/out" ] && ok "codex mode is silent when nothing matched" || no "codex mode printed for clean output"
printf '%s' "$(call_json mcp "$(prod_src mcp)" "mail $EMAIL")" | bash "$GUARD" tool --codex >"$T/out" 2>/dev/null
jq -e '.decision == "block" and (.reason | contains("[EMAIL]") and (contains("jane") | not))' <"$T/out" >/dev/null \
    && ok "codex mode reports an object response as compact JSON" || no "codex object response: $(cat "$T/out")"

# Opt-out.
printf '%s' "$(call_json bash "$(prod_src bash)" "mail $EMAIL")" | ENTERPRISE_CONTROLS_PII_GUARD_DISABLE=1 bash "$GUARD" tool >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -s "$T/out" ] && [ ! -s "$T/err" ] && ok "the disable switch turns the hook off" || no "the disable switch printed output"

# Bad input and usage.
printf 'not json' | bash "$GUARD" tool >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -s "$T/out" ] && [ "$(wc -l <"$T/err" | tr -d ' ')" = 1 ] && ok "unparseable input fails open with a one-line warning" || no "unparseable input: exit $s"
printf '' | bash "$GUARD" tool >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -s "$T/out" ] && ok "empty input is ignored" || no "empty input printed output"
printf '%s' "$(jq -nc '{tool_name:"Bash",tool_input:{command:"x"}}')" | bash "$GUARD" tool >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -s "$T/out" ] && ok "a call with no tool_response is ignored" || no "no tool_response printed output"
bash "$GUARD" bogus </dev/null >/dev/null 2>&1
[ "$?" = 64 ] && ok "an unknown mode is a usage error" || no "unknown mode did not exit 64"

# Fail open: no jq on PATH.
mkdir "$T/bin"
ln -s "$(command -v bash)" "$T/bin/bash"
printf '%s' "$(call_json bash "$(prod_src bash)" "mail $EMAIL")" | PATH="$T/bin" "$T/bin/bash" "$GUARD" tool >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -s "$T/out" ] && [ "$(wc -l <"$T/err" | tr -d ' ')" = 1 ] \
    && ok "the hook fails open with a one-line warning when jq is missing" || no "jq missing: exit $s"

# Fail open: pattern file missing.
mkdir -p "$T/ws/hooks"
cp "$GUARD" "$T/ws/hooks/pii-guard.sh"
printf '%s' "$(call_json bash "$(prod_src bash)" "mail $EMAIL")" | bash "$T/ws/hooks/pii-guard.sh" tool >"$T/out" 2>"$T/err"
s=$?
[ "$s" = 0 ] && [ ! -s "$T/out" ] && [ -s "$T/err" ] && ok "the hook fails open with a warning when the pattern file is missing" || no "pattern file missing: exit $s"

# A quoted or escaped path is one token, whatever spaces and parentheses it holds.
SPACED="$DATA/Private Landlord - Morning (7).vtt"
source_is full Bash "cat \"$SPACED\""
source_is full Bash "cat '$SPACED'"
source_is full Bash "cat $DATA/Private\\ Landlord\\ -\\ Morning\\ \\(7\\).vtt"
source_is full Bash "grep x \"$SPACED\" | wc -l"
source_is full Bash "cat \"Private Landlord - Morning (7).vtt\"" "$DATA"
source_is full Bash "wc --files0-from=\"$SPACED\""
source_is none Bash "cat \"$DATA/Missing File (1).vtt\""
source_is none Bash "cat \"$REPO/fixture.csv\""
source_is none Bash "echo \"Private Landlord - Morning (7).vtt\""

# A Grep of a directory is classified by the files it returned.
grep_dir_class() {
    local mode="$1" dir="$2" file="$3" json
    case "$mode" in
        files) json="$(jq -nc --arg d "$dir" --arg f "$file" --arg p "$PHONE_MOBILE" \
            '{tool_name:"Grep",cwd:"/work",tool_input:{pattern:"x",path:$d},tool_response:{mode:"files_with_matches",numFiles:1,filenames:[$f],content:$p}}')" ;;
        content) json="$(jq -nc --arg d "$dir" --arg f "$file" --arg p "$PHONE_MOBILE" \
            '{tool_name:"Grep",cwd:"/work",tool_input:{pattern:"x",path:$d,"-n":true},tool_response:{mode:"content",numFiles:0,filenames:[],content:($f + ":12:call " + $p),numLines:1}}')" ;;
        pathless) json="$(jq -nc --arg c "$dir" --arg f "$file" --arg p "$PHONE_MOBILE" \
            '{tool_name:"Grep",cwd:$c,tool_input:{pattern:"x"},tool_response:{mode:"files_with_matches",numFiles:1,filenames:[$f],content:$p}}')" ;;
    esac
    printf '%s' "$json" | bash "$GUARD" tool >"$T/out" 2>/dev/null
    [ -s "$T/out" ] && echo full || echo none
}
for mode in files content; do
    [ "$(grep_dir_class "$mode" "$REPO" "$REPO/untracked.csv")" = full ] && ok "a directory Grep ($mode mode) that matched an untracked csv is full" || no "directory Grep ($mode) untracked"
    [ "$(grep_dir_class "$mode" "$REPO" "$REPO/fixture.csv")" = none ] && ok "a directory Grep ($mode mode) that matched a tracked csv is none" || no "directory Grep ($mode) tracked"
    [ "$(grep_dir_class "$mode" "$REPO" "$REPO/tracked.txt")" = none ] && ok "a directory Grep ($mode mode) that matched a plain file is none" || no "directory Grep ($mode) plain"
    [ "$(grep_dir_class "$mode" "$DATA" "$DATA/meeting.vtt")" = full ] && ok "a directory Grep ($mode mode) that matched a vtt is full" || no "directory Grep ($mode) vtt"
done
[ "$(grep_dir_class pathless "$DATA" "$DATA/meeting.vtt")" = full ] && ok "a Grep with no path is classified by the files it returned" || no "pathless Grep with a vtt match"
[ "$(grep_dir_class files "$REPO" "untracked.csv")" = none ] && ok "a relative match path is taken from the cwd" || no "relative match path"

# Long single lines are chunked at whitespace.
fill() { printf "%*s" "$1" "" | tr " " x; }
# A value in a long line is redacted wherever the line is cut, and an allowlisted address is never altered.
# With word filler there is no whitespace cut that avoids a phone number's internal space, so it is lost
# when that space is the last whitespace in the window. A delimiter cut avoids it (see commas below).
words() { local i out=""; for ((i = 0; i < $1; i++)); do out="${out}ab cd "; done; printf '%s' "$out"; }
split_at=""
unspaced=0
alt=0
pc=0
for n in $(seq 1470 1510); do
    redacted bash "$(prod_src bash)" "$(words 400 | cut -c1-"$n") $PHONE_MOBILE $(words 100)"
    case "$REDACTED" in *900123* | "") split_at="$split_at $n" ;; esac
    redacted bash "$(prod_src bash)" "$(words 400 | cut -c1-"$n") 07700900123 $(words 100)"
    case "$REDACTED" in *7700900123* | "") unspaced=$((unspaced + 1)) ;; esac
    redacted bash "$(prod_src bash)" "$(words 400 | cut -c1-"$n")someone@hmcts.net $(words 100) $POSTCODE"
    case "$REDACTED" in *"[POSTCODE]") ;; *) pc=$((pc + 1)) ;; esac
    case "$REDACTED" in *"someone@hmcts.net"*) ;; *) alt=$((alt + 1)) ;; esac
done
[ "$unspaced" = 0 ] && ok "an unspaced phone number is redacted wherever a long line is cut" || no "$unspaced unspaced phone numbers escaped"
split_ok=1
for n in $split_at; do [ "$n" -ge 1487 ] && [ "$n" -le 1493 ] || split_ok=0; done
[ -n "$split_at" ] && [ "$split_ok" = 1 ] && ok "a spaced phone number can still escape with plain word filler, only when the cut is at its internal space" || no "spaced phone escapes at:$split_at"
[ "$alt" = 0 ] && [ "$pc" = 0 ] && ok "an allowlisted email is never altered and a trailing postcode is redacted" || no "allowlisted emails altered: $alt, postcodes missed: $pc"
commas() { local i out=""; for ((i = 0; i < $1; i++)); do out="${out}ab, cd, "; done; printf '%s' "$out"; }
miss=0
for n in $(seq 1470 1510); do
    redacted bash "$(prod_src bash)" "$(commas 400 | cut -c1-"$n") $PHONE_MOBILE $POSTCODE $(commas 100)"
    case "$REDACTED" in *900123* | *"1AA"* | "") miss=$((miss + 1)) ;; esac
done
[ "$miss" = 0 ] && ok "a spaced phone number and postcode are redacted at every offset when a delimiter cut is available" || no "$miss spaced values escaped with comma filler"
redacted bash "$(prod_src bash)" "$(fill 3000) date of birth: 1 jan 1980 $(fill 600)"
case "$REDACTED" in *1980*) no "a date of birth in a long unbroken line escaped" ;; *) ok "a long line with no whitespace falls back to a hard cut" ;; esac

# NINO and email match in any case; postcodes in upper case only.
redacted bash "$(prod_src bash)" "ni ab123456c and Ab 12 34 56 c at SW1A 1AA or sw1a 1aa"
[ "$REDACTED" = "ni [NINO] and [NINO] at [POSTCODE] or sw1a 1aa" ] && ok "lower-case NINO is redacted and a lower-case postcode is not" || no "case handling: '$REDACTED'"
redacted bash "$(prod_src bash)" "commit ab1c2de and deadbeef1a2bc"
[ -z "$OUTPUT" ] && ok "hex ids are not postcodes" || no "hex id redacted: '$REDACTED'"
redacted bash "$(prod_src bash)" "bg123456c and qq123456c"
[ -z "$OUTPUT" ] && ok "NINO prefix exclusions hold in lower case" || no "lower-case excluded NINO: '$REDACTED'"

# Globs are expanded for real-data extensions and Downloads.
source_is full Bash "cat *.vtt" "$DATA"
source_is full Bash "cat mee*.vtt" "$DATA"
source_is full Bash "cat *.csv" "$REPO"
source_is full Bash "wc -l ~/Downloads/*" "$DATA"
source_is full Bash "cat ../data/?eeting.vtt" "$REPO"
source_is full Bash "cat [m]eeting.vtt" "$DATA"
source_is none Bash "cat nomatch*.vtt" "$DATA"
source_is none Bash "cat fixture*.csv" "$REPO"
source_is none Bash "cat *.xlsx" "$REPO"
source_is none Bash "cat \"*.vtt\"" "$DATA"
source_is none Bash "cat *.txt" "$DATA"

# Sticky prod mode.
TMPDIR="$T/tmp"
export TMPDIR
mkdir -p "$TMPDIR"
STATE="$TMPDIR/enterprise-controls-pii-$(id -u)"
sticky_json() {
    local tool="$1" sid="$2" cmd="${3:-}" cwd="${4:-/work}"
    case "$tool" in
        Bash) jq -nc --arg id "$sid" --arg c "$cmd" --arg w "$cwd" --arg p "$PHONE_MOBILE" '{tool_name:"Bash",session_id:$id,cwd:$w,tool_input:{command:$c},tool_response:{stdout:$p}}' ;;
        Read) jq -nc --arg id "$sid" --arg c "$cmd" --arg w "$cwd" --arg p "$PHONE_MOBILE" '{tool_name:"Read",session_id:$id,cwd:$w,tool_input:{file_path:$c},tool_response:{file:{content:$p}}}' ;;
        pw_navigate) jq -nc --arg id "$sid" --arg c "$cmd" --arg p "$PHONE_MOBILE" '{tool_name:"mcp__playwright__browser_navigate",session_id:$id,cwd:"/work",tool_input:{url:$c},tool_response:{content:[{type:"text",text:$p}]}}' ;;
        pw_snapshot) jq -nc --arg id "$sid" --arg p "$PHONE_MOBILE" '{tool_name:"mcp__playwright__browser_snapshot",session_id:$id,cwd:"/work",tool_input:{},tool_response:{content:[{type:"text",text:$p}]}}' ;;
    esac
}
sticky_is() {
    local want="$1" label="$2" got=none
    shift 2
    sticky_json "$@" | bash "$GUARD" tool >"$T/out" 2>/dev/null
    grep -q '\[PHONE\]' "$T/out" && got=full
    [ "$got" = "$want" ] && ok "$label" || no "$label: got $got"
}
PROD_CMD='az ssh vm --name bastion-prod-01 --resource-group rg'
LOCAL_PSQL='psql "host=localhost port=5433 dbname=pcs user=u"'
sticky_is full "a prod call with no session id is full" Bash "" "$PROD_CMD"
sticky_is none "...but it leaves no state, so a later local call is none" Bash "" "$LOCAL_PSQL"
sticky_is none "a local psql with no earlier prod call is none" Bash s1 "$LOCAL_PSQL"
sticky_is full "a bastion command is full" Bash s1 "$PROD_CMD"
sticky_is full "a localhost psql after the tunnel in the same session is full" Bash s1 "$LOCAL_PSQL"
sticky_is full "reading background output later in the session is full" Bash s1 "cat /tmp/tasks/out.txt"
sticky_is none "another session is not affected" Bash s2 "$LOCAL_PSQL"
sticky_is full "a Read of an untracked file in a sticky session is full" Read s1 "$REPO/other.txt"
sticky_is none "a Read of a tracked file in a sticky session stays none" Read s1 "$REPO/tracked.txt"
sticky_is none "a Read of a tracked csv in a sticky session stays none" Read s1 "$REPO/fixture.csv"
sticky_is none "a Playwright snapshot before any navigation is none" pw_snapshot s3
sticky_is full "a Playwright navigate to a prod URL is full" pw_navigate s3 "https://manage-case.platform.hmcts.net/cases"
sticky_is full "a Playwright snapshot after it is full" pw_snapshot s3
sticky_is none "a Playwright snapshot in another session is none" pw_snapshot s4
sticky_is none "navigating to a non-prod URL sets nothing" pw_navigate s5 "https://manage-case.aat.platform.hmcts.net/cases"
sticky_is none "...so its snapshot is none" pw_snapshot s5
[ "$(find "$STATE" -maxdepth 0 -perm 700 2>/dev/null)" = "$STATE" ] && ok "the state directory is mode 700" || no "state directory mode"
touch -t 202001010000 "$STATE/s1"
sticky_is none "a call after the TTL has passed is none" Bash s1 "$LOCAL_PSQL"
sticky_is full "a prod call after the TTL is full again" Bash s1 "$PROD_CMD"
sticky_is full "...and refreshes the flag" Bash s1 "$LOCAL_PSQL"
touch -t 202001010000 "$STATE/s1"
sticky_json Bash s1 "$LOCAL_PSQL" | ENTERPRISE_CONTROLS_PII_PROD_TTL=999999999 bash "$GUARD" tool >"$T/out" 2>/dev/null
grep -q '\[PHONE\]' "$T/out" && ok "a longer ENTERPRISE_CONTROLS_PII_PROD_TTL keeps an old flag live" || no "TTL override"
sticky_json Bash s1 "$PROD_CMD" | bash "$GUARD" tool >/dev/null 2>&1
sticky_json Bash s1 "$LOCAL_PSQL" | ENTERPRISE_CONTROLS_PII_PROD_TTL=0 bash "$GUARD" tool >"$T/out" 2>/dev/null
grep -q '\[PHONE\]' "$T/out" && no "a zero TTL still redacted" || ok "a zero TTL turns sticky mode off"
sticky_is full "a prod call with an odd session id is full" Bash "../x/y z" "$PROD_CMD"
[ -e "$STATE/xyz" ] && [ ! -e "$TMPDIR/xyz" ] && ok "the session id is sanitised into the state directory" || no "session id sanitising"

# Azure subscriptions are resolved through azureProfile.json.
AZURE_CONFIG_DIR="$T/az"
export AZURE_CONFIG_DIR
mkdir -p "$AZURE_CONFIG_DIR"
PROD_ID="11111111-1111-1111-1111-111111111111"
STG_ID="22222222-2222-2222-2222-222222222222"
write_profile() {
    printf '\357\273\277' >"$AZURE_CONFIG_DIR/azureProfile.json"
    jq -nc --arg d "$1" --arg p "$PROD_ID" --arg s "$STG_ID" \
        '{subscriptions:[{id:$p,name:"DCD-CFTAPPS-PROD",isDefault:($d == "prod")},{id:$s,name:"DCD-CFTAPPS-STG",isDefault:($d == "stg")}]}' >>"$AZURE_CONFIG_DIR/azureProfile.json"
}
write_profile stg
source_is full Bash "az group list --subscription $PROD_ID"
source_is full Bash "az group list --subscription=$PROD_ID -o table"
source_is full Bash "az account set --subscription \"$PROD_ID\""
source_is none Bash "az group list --subscription $STG_ID"
source_is none Bash "az group list --subscription unknown-id"
source_is none Bash "az group list"
source_is none Bash "echo $PROD_ID"
write_profile prod
source_is full Bash "az group list"
source_is full Bash "az aks list -o table"
source_is none Bash "az group list --subscription $STG_ID"
source_is none Bash "echo az"
printf 'not json' >"$AZURE_CONFIG_DIR/azureProfile.json"
source_is none Bash "az group list"
rm -f "$AZURE_CONFIG_DIR/azureProfile.json"
source_is none Bash "az group list"
write_profile stg
sticky_is none "a plain az command with a non-prod default is none" Bash az1 "az group list"
sticky_is full "az account set to a prod id is full" Bash az1 "az account set --subscription $PROD_ID"
sticky_is full "a plain az command after it is full" Bash az1 "az group list"
sticky_is full "az -s with a prod name is full" Bash az2 'az monitor app-insights query -s DCD-CFTAPPS-PROD --app x'
sticky_is full "az -s with a prod id is full" Bash az3 "az group list -s $PROD_ID"
sticky_is none "curl -s to a prod-looking host is none" Bash cs1 'curl -s https://x-prod.example.com'
[ ! -e "$STATE/cs1" ] && ok "...and starts no sticky window" || no "curl -s created a flag"
write_profile prod
source_is full Bash 'az x; curl -s url'
source_is none Bash 'echo az x; curl -s url'
write_profile stg
source_is none Bash "az group list -s $STG_ID"
azmcp_is() {
    local want="$1" label="$2" input="$3" got=none
    jq -nc --argjson i "$input" --arg p "$PHONE_MOBILE" '{tool_name:"mcp__Azure_MCP_Server__monitor",session_id:"",cwd:"/work",tool_input:$i,tool_response:{content:[{type:"text",text:$p}]}}' \
        | bash "$GUARD" tool >"$T/out" 2>/dev/null
    grep -q '\[PHONE\]' "$T/out" && got=full
    [ "$got" = "$want" ] && ok "$label" || no "$label: got $got"
}
azmcp_is full "an Azure MCP call by prod subscription id is full" "{\"subscription\":\"$PROD_ID\"}"
azmcp_is full "an Azure MCP call with a prod id in a resource path is full" "{\"resource\":\"/subscriptions/$PROD_ID/resourceGroups/rg\"}"
azmcp_is none "an Azure MCP call by non-prod subscription id is none" "{\"subscription\":\"$STG_ID\"}"
azmcp_is none "an Azure MCP call with no subscription is none" '{"query":"traces"}'
azmcp_is full "an Azure MCP call naming prod is full" '{"subscription":"dcd-cftapps-prod"}'
rm -f "$AZURE_CONFIG_DIR/azureProfile.json"
azmcp_is none "an Azure MCP call by id with no profile is none" "{\"subscription\":\"$PROD_ID\"}"
write_profile stg

# Wrappers are stripped to find the command word, and a prod host in a Bash command makes only that call full.
source_is full Bash 'timeout 30 psql -h x-prod.postgres.database.azure.com -U u'
source_is full Bash 'nice -n 5 az ssh vm --name bastion-prod-01'
rm -f "$STATE/gh1" "$STATE/curl1"
sticky_is full "a prod host in a gh command is full for that call" Bash gh1 'gh pr create --body "see https://manage-case.platform.hmcts.net"'
[ ! -e "$STATE/gh1" ] && ok "...and starts no sticky window" || no "a prod host in a Bash command created a flag"
sticky_is none "so a later untracked-file cat is none" Bash gh1 'cat /tmp/x.log'
sticky_is full "a bare curl to a prod host is full" Bash curl1 'curl https://manage-case.platform.hmcts.net/x'
[ ! -e "$STATE/curl1" ] && ok "...and starts no sticky window" || no "curl to a prod host created a flag"
sticky_is full "psql to a prod database starts a window" Bash ps1 'psql -h pcs-prod.postgres.database.azure.com -U u'
sticky_is full "a localhost psql after it is full" Bash ps1 "$LOCAL_PSQL"
# Base64 payloads are not rewritten; ordinary text still is.
head -c 200000 /dev/urandom | base64 >"$T/b64wrapped"
tr -d '\n' <"$T/b64wrapped" >"$T/b64flat"
for form in wrapped flat; do
    jq -nc --rawfile b "$T/b64$form" '{tool_name:"Read",cwd:"/work",tool_input:{file_path:"/tmp/shot.csv"},tool_response:{type:"image",file:{base64:$b,type:"image/png"}}}' \
        | bash "$GUARD" tool >"$T/out" 2>/dev/null
    [ ! -s "$T/out" ] && ok "a 270 KB $form base64 string is unchanged" || no "$form base64 string was rewritten"
    jq -nc --rawfile b "$T/b64$form" '{tool_name:"Read",cwd:"/work",tool_input:{file_path:"/tmp/shot.csv"},tool_response:{content:[{type:"text",text:$b}]}}' \
        | bash "$GUARD" tool >"$T/out" 2>/dev/null
    [ ! -s "$T/out" ] && ok "a long $form base64 text block is unchanged" || no "$form base64 text block was rewritten"
done
jq -nc --arg p "$POSTCODE" '{tool_name:"Read",cwd:"/work",tool_input:{file_path:"/tmp/shot.csv"},tool_response:{file:{base64:"SW1A1AA+/SW1A1aa==",note:("at " + $p)}}}' \
    | bash "$GUARD" tool >"$T/out" 2>/dev/null
[ "$(jq -c '.hookSpecificOutput.updatedToolOutput' <"$T/out")" = '{"file":{"base64":"SW1A1AA+/SW1A1aa==","note":"at [POSTCODE]"}}' ] \
    && ok "a base64 key value is kept and a sibling postcode is redacted" || no "base64 key: $(cat "$T/out")"
redacted bash "$(prod_src bash)" "$(printf 'lorem ipsum %.0s' $(seq 1 30)) $POSTCODE"
case "$REDACTED" in *"[POSTCODE]") ok "a long ordinary text with a postcode is still redacted" ;; *) no "long text postcode: '$REDACTED'" ;; esac

# camelCase date-of-birth labels, as JSON keys and in text.
printf '%s' "$(jq -nc '{tool_name:"mcp__x__y",cwd:"/w",tool_input:{url:"https://manage-case.platform.hmcts.net"},tool_response:{applicantDateOfBirth:"1985-03-12",defendantDob:"12/03/1985",respondent_date_of_birth:"1985-03-12",DOB:"1985-03-12",adobe:"1985-03-12"}}')" \
    | bash "$GUARD" tool >"$T/out" 2>/dev/null
[ "$(jq -c '.hookSpecificOutput.updatedToolOutput' <"$T/out")" = '{"applicantDateOfBirth":"[DOB]","defendantDob":"[DOB]","respondent_date_of_birth":"[DOB]","DOB":"[DOB]","adobe":"1985-03-12"}' ] \
    && ok "camelCase, snake_case and upper-case DOB keys are redacted, adobe is not" || no "DOB keys: $(cat "$T/out")"
changes prod "a camelCase applicantDateOfBirth label" "applicantDateOfBirth: 12/03/1985" "applicantDateOfBirth: [DOB]"
changes prod "a camelCase defendantDob label" "defendantDob=12/03/1985" "defendantDob=[DOB]"
changes prod "a snake_case respondent_date_of_birth label" "respondent_date_of_birth: 12/03/1985" "respondent_date_of_birth: [DOB]"
changes prod "an upper-case DOB label" "DOB: 12/03/1985" "DOB: [DOB]"
redacted bash "$(prod_src bash)" '{"applicantDateOfBirth":"1985-03-12"}'
[ "$REDACTED" = '{"applicantDateOfBirth":"[DOB]"}' ] && ok "a camelCase DOB label in JSON text is redacted" || no "camelCase JSON text: '$REDACTED'"
keeps prod "a date after the word adobe" "adobe 12/03/1985"

# A spaced CCD case reference, and UK phone formats.
REF_SPACED="${REF:0:4} ${REF:4:4} ${REF:8:4} ${REF:12:4}"
changes prod "a spaced CCD case reference" "$REF_SPACED" "[CASE_REF]"
keeps prod "a spaced reference with a bad check digit" "$(bad_check "$REF_SPACED")"
changes prod "a bracketed dashed landline" "(0161) 496-0000" "[PHONE]"
changes prod "a dashed landline" "0161-496-0000" "[PHONE]"
changes prod "a bracketed London number" "(020) 7946 0000" "[PHONE]"
changes prod "a +44 number with (0)" "+44 (0)161 496 0000" "[PHONE]"
keeps prod "an ISO date" "2026-12-15"
keeps prod "a long digit id" "0161496000012345"
keeps prod "a dashed dd-mm-yyyy date with a time" "03-12-2026 1030"

# Prod classification ignores the Bash description and any prod host in a Bash command makes that call full.
desc_class() {
    jq -nc --arg c "$1" --arg d "$2" --arg p "$PHONE_MOBILE" --arg s "${3:-}" \
        '{tool_name:"Bash",session_id:$s,cwd:"/work",tool_input:{command:$c,description:$d},tool_response:{stdout:$p}}' \
        | bash "$GUARD" tool >"$T/out" 2>/dev/null
    if grep -q '\[PHONE\]' "$T/out"; then echo full; else echo none; fi
}
desc_is() {
    local want="$1" label="$2" got
    shift 2
    got="$(desc_class "$@")"
    [ "$got" = "$want" ] && ok "$label" || no "$label: got $got"
}
desc_is none "a description mentioning prod does not make psql localhost prod" 'psql -h localhost' "Query the prod database"
desc_is none "a description naming a prod host is ignored" 'ls' "curl https://manage-case.platform.hmcts.net"
rm -rf "$STATE/search1"
desc_is none "a grep for a prod host is none" './scripts/grep hmcts-access.service.gov.uk' "search" search1
[ ! -e "$STATE/search1" ] && ok "...and starts no sticky window" || no "grep for a prod host created a flag"
desc_is none "scripts/grep for a prod host is none" 'scripts/grep manage-case.platform.hmcts.net apps' ""
desc_is none "rg for a prod host is none" 'rg manage-case.platform.hmcts.net' ""
desc_is none "git log --grep for a prod host is none" 'git log --grep=manage-case.platform.hmcts.net' ""
desc_is none "find for a prod host is none" 'cd apps && find . -name manage-case.platform.hmcts.net' ""
desc_is full "echo of a bare prod host is full" 'echo manage-case.platform.hmcts.net' ""
desc_is full "curl to a prod host is full" 'curl https://manage-case.platform.hmcts.net/x' ""
desc_is full "curl to a bare prod host is full" 'curl -k manage-case.platform.hmcts.net' ""
desc_is full "ssh to a prod host is full" 'ssh x@y -J manage-case.platform.hmcts.net' ""
desc_is full "a grep piped from curl to prod is full" 'curl https://manage-case.platform.hmcts.net/x | grep foo' ""
desc_is full "a prod URL in another command is full" 'open https://manage-case.platform.hmcts.net/x' ""
desc_is none "curl to build.hmcts.net is none" 'curl https://build.hmcts.net/job/x' ""
desc_is none "curl to a tools.hmcts.net subdomain is none" 'curl https://a.tools.hmcts.net/x' ""
desc_is none "curl to sandbox-build.hmcts.net is none" 'curl https://sandbox-build.hmcts.net/x' ""
desc_is none "curl to github.com is none" 'curl https://github.com/hmcts/x' ""
desc_is full "curl to xbuild.hmcts.net is full" 'curl https://xbuild.hmcts.net/x' ""
source_is none WebFetch "https://build.hmcts.net/job/x"
source_is full Bash "curl https://x.build.hmcts.net.platform.hmcts.net/x"

# Sticky mode keeps tracked files and git reads exempt.
sticky_is full "a prod call primes the session" Bash st1 "$PROD_CMD"
sticky_is none "a cat of a tracked file in a sticky session is none" Bash st1 "cat $REPO/tracked.txt"
sticky_is none "a cat of a tracked csv in a sticky session is none" Bash st1 "cat $REPO/fixture.csv"
sticky_is none "a relative tracked path in a sticky session is none" Bash st1 "cat tracked.txt" "$REPO"
sticky_is none "git diff in a sticky session is none" Bash st1 "git diff"
sticky_is none "git log piped through nothing else is none" Bash st1 "git -C $REPO log --oneline -5 2>&1"
sticky_is none "cd then git status in a sticky session is none" Bash st1 "cd $REPO && git status && git diff"
sticky_is full "a cat of an untracked file in a sticky session is full" Bash st1 "cat $REPO/other.txt"
sticky_is full "a cat of tracked and untracked files is full" Bash st1 "cat $REPO/tracked.txt $REPO/other.txt"
sticky_is full "psql localhost in a sticky session is full" Bash st1 "$LOCAL_PSQL"
sticky_is none "git diff piped to head is none" Bash st1 "git diff | head"
sticky_is none "cat of a tracked file piped to head is none" Bash st1 "cat $REPO/tracked.txt | head"
sticky_is full "node on a tracked file is full" Bash st1 "node $REPO/tracked.txt"
sticky_is full "sed -i on a tracked file is full" Bash st1 "sed -i s/a/b/ $REPO/tracked.txt"
sticky_is none "sed without -i on a tracked file is none" Bash st1 "sed -n 1p $REPO/tracked.txt"
sticky_is full "git diff piped to an untracked file viewer is full" Bash st1 "git diff | head $REPO/other.txt"
sticky_is full "a network client on a tracked file is full" Bash st1 "curl -d @$REPO/tracked.txt http://localhost:1"
sticky_is full "ls of a directory is full" Bash st1 "ls $REPO"
grep_sticky() {
    local want="$1" label="$2" path="$3" file="$4" got=none
    jq -nc --arg d "$path" --arg f "$file" --arg p "$PHONE_MOBILE" \
        '{tool_name:"Grep",session_id:"st1",cwd:"/work",tool_input:{pattern:"x",path:$d},tool_response:{mode:"files_with_matches",numFiles:1,filenames:[$f],content:$p}}' \
        | bash "$GUARD" tool >"$T/out" 2>/dev/null
    [ -s "$T/out" ] && got=full
    [ "$got" = "$want" ] && ok "$label" || no "$label: got $got"
}
grep_sticky none "a sticky Grep matching only tracked files is none" "$REPO" "$REPO/tracked.txt"
grep_sticky full "a sticky Grep matching an untracked file is full" "$REPO" "$REPO/other.txt"
grep_sticky none "a sticky Grep of one tracked file is none" "$REPO/tracked.txt" "$REPO/tracked.txt"
grep_sticky full "a sticky Grep of one untracked file is full" "$REPO/other.txt" "$REPO/other.txt"
sticky_is full "a prod call is not exempted by tracked files" Bash st1 "curl https://manage-case.platform.hmcts.net/x $REPO/tracked.txt"

# A cd earlier in the command anchors later relative paths.
source_is full Bash "cd $DATA && cat report.csv"
source_is full Bash "cd \"$DATA\" && cat people.XLSX"
source_is full Bash "cd data && cat report.csv" "$T"
source_is full Bash "cd ../data; wc -l meeting.vtt" "$REPO"
source_is full Bash "cd ~/Downloads && cat export.txt"
source_is full Bash "cd $REPO && cat untracked.csv"
source_is none Bash "cd $REPO && cat fixture.csv"
source_is none Bash "cd $DATA && cat nomatch.csv"
source_is none Bash "cd $DATA && echo done"

# A column of values one per line is text, not a base64 payload.
phones=""
for i in $(seq 1 20); do phones="${phones}07700900123"$'\n'; done
refs=""
for i in $(seq 1 15); do refs="$refs$(luhn_complete "$(printf '12345678%07d' "$i")")"$'\n'; done
redacted bash "$(prod_src bash)" "$refs"
[ "$(printf '%s\n' "$REDACTED" | grep -c '^\[CASE_REF\]$')" = 15 ] && ok "15 case references one per line are all redacted" || no "case reference column: '$REDACTED'"
redacted bash "$(prod_src bash)" "$phones"
[ "$(printf '%s\n' "$REDACTED" | grep -c '^\[PHONE\]$')" = 20 ] && ok "20 phone numbers one per line are all redacted" || no "phone column: '$REDACTED'"
ninos=""
for i in $(seq 1 20); do ninos="${ninos}AB1234$(printf '%02d' "$i")C"$'\n'; done
redacted bash "$(prod_src bash)" "$ninos"
[ "$(printf '%s\n' "$REDACTED" | grep -c '^\[NINO\]$')" = 20 ] && ok "20 National Insurance numbers one per line are all redacted" || no "NINO column: '$REDACTED'"
head -c 3000 /dev/urandom | base64 -w 76 >"$T/b64small"
jq -nc --rawfile b "$T/b64small" '{tool_name:"Read",cwd:"/work",tool_input:{file_path:"/tmp/shot.csv"},tool_response:{content:[{type:"text",text:$b}]}}' \
    | bash "$GUARD" tool >"$T/out" 2>/dev/null
[ ! -s "$T/out" ] && ok "a wrapped base64 block with no postcode-like run is unchanged" || no "wrapped base64 block changed"
jq -nc --arg b "AAAA+SW1A1AA/BBBB
CCCC/SW1A 1AA+DDDD" '{tool_name:"Read",cwd:"/work",tool_input:{file_path:"/tmp/shot.csv"},tool_response:{content:[{type:"text",text:$b}]}}' \
    | bash "$GUARD" tool >"$T/out" 2>/dev/null
[ ! -s "$T/out" ] && ok "a postcode-like run between + and / is not a postcode" || no "postcode inside base64: $(cat "$T/out")"

# git -C with no further argument ends.
if command -v timeout >/dev/null 2>&1; then
    runner="timeout 5"
else
    runner=""
fi
jq -nc --arg c 'git -C `pwd` log' '{tool_name:"Bash",cwd:"/work",tool_input:{command:$c},tool_response:{stdout:"x"}}' \
    | $runner bash "$GUARD" tool >"$T/out" 2>/dev/null
rc=$?
[ $rc = 0 ] && ok "git -C with a trailing option finishes" || no "git -C hung or failed"
jq -nc --arg c 'git -C' '{tool_name:"Bash",cwd:"/work",tool_input:{command:$c},tool_response:{stdout:"x"}}' \
    | $runner bash "$GUARD" tool >"$T/out" 2>/dev/null
rc=$?
[ $rc = 0 ] && ok "a bare git -C finishes" || no "bare git -C hung or failed"

# Searches and git reads are not connections or prod table matches.
source_is full Bash 'python3 fetch.py https://manage-case.platform.hmcts.net/cases | grep -i email'
source_is none Bash 'rg -n bastion-prod docs/'
source_is none Bash "git log --grep 'psql.*prod'"
source_is none Bash 'grep -rn "az ssh bastion-prod" docs'
source_is full Bash 'az network bastion ssh --name bastion-prod --resource-group rg'
source_is full Bash 'rg x docs && az network bastion ssh --name bastion-prod --resource-group rg'
source_is none Read "/work/docs/bastion-prod/notes.md"
source_is none Grep "/work/docs/kubectl --context prod"
rm -rf "$STATE/rg1"
desc_is none "rg for bastion-prod leaves no flag" 'rg -n bastion-prod docs/' "" rg1
[ ! -e "$STATE/rg1" ] && ok "...and starts no sticky window for it" || no "rg for bastion-prod created a flag"

# WebFetch never counts as prod and sets no flag, but sticky mode still covers it.
rm -f "$STATE/wf1" "$STATE/wf2"
for u in https://design-system.service.gov.uk/components https://manage-case.platform.hmcts.net/cases; do
    jq -nc --arg u "$u" --arg p "$PHONE_MOBILE" '{tool_name:"WebFetch",session_id:"wf1",cwd:"/work",tool_input:{url:$u,prompt:"x"},tool_response:{result:$p}}' \
        | bash "$GUARD" tool >"$T/out" 2>/dev/null
    [ ! -s "$T/out" ] && [ ! -e "$STATE/wf1" ] && ok "WebFetch of $u is none and sets no flag" || no "WebFetch of $u: $(cat "$T/out")"
done
sticky_is full "a prod call primes the WebFetch session" Bash wf2 "$PROD_CMD"
jq -nc --arg p "$PHONE_MOBILE" '{tool_name:"WebFetch",session_id:"wf2",cwd:"/work",tool_input:{url:"https://design-system.service.gov.uk/x",prompt:"x"},tool_response:{result:$p}}' \
    | bash "$GUARD" tool >"$T/out" 2>/dev/null
grep -q '\[PHONE\]' "$T/out" && ok "WebFetch in a sticky session is full" || no "sticky WebFetch"
source_is none Bash 'curl https://sds-build.hmcts.net/x'
source_is none Bash 'curl https://design-system.service.gov.uk/x'
source_is full Bash 'curl https://manage-case.platform.hmcts.net/x'

# The kubectl context fallback runs only when kubectl is the command.
FAKEBIN="$T/fakebin"
mkdir -p "$FAKEBIN"
printf '#!/bin/sh\ntouch "%s/kubectl-ran"\necho cft-prod-00-aks\n' "$T" >"$FAKEBIN/kubectl"
chmod +x "$FAKEBIN/kubectl"
PATH_SAVE="$PATH"
PATH="$FAKEBIN:$PATH"
rm -f "$T/kubectl-ran"
source_is none Bash 'rg kubectl docs/'
source_is none Read "/work/docs/kubectl.md"
source_is none Grep "/work/docs/kubectl"
source_is none Bash 'echo kubectl'
[ ! -e "$T/kubectl-ran" ] && ok "kubectl is not run for a mention" || no "kubectl was run for a mention"
source_is full Bash 'kubectl get pods'
[ -e "$T/kubectl-ran" ] && ok "kubectl is run for a kubectl command" || no "kubectl was not run"
source_is none Bash 'kubectl get pods --context cft-preview-00-aks'
source_is full Bash 'timeout 30 kubectl get pods'
source_is full Bash 'watch -n 5 kubectl get pods'
source_is full Bash 'xargs -n1 kubectl get pods'
source_is none Bash 'timeout 30 kubectl get pods --context cft-preview-00-aks'
PATH="$PATH_SAVE"

# kubectl honours the kubeconfig the command names.
KCFG="$HOME/kube/prod-config"
printf '#!/bin/sh\n[ "$KUBECONFIG" = "%s" ] && echo cft-prod-00-aks || echo cft-aat-00-aks\n' "$KCFG" >"$FAKEBIN/kubectl"
PATH="$FAKEBIN:$PATH"
source_is full Bash "KUBECONFIG=$KCFG kubectl get pods"
source_is full Bash "kubectl --kubeconfig $KCFG get pods"
source_is full Bash "kubectl --kubeconfig=$KCFG get pods"
source_is full Bash 'KUBECONFIG=kube/prod-config kubectl get pods' "$HOME"
source_is full Bash 'kubectl --kubeconfig ~/kube/prod-config get pods'
source_is full Bash 'KUBECONFIG=$HOME/kube/prod-config kubectl get pods'
source_is none Bash 'kubectl get pods'
PATH="$PATH_SAVE"

# Backslash-newline continuations are joined before the command is split.
source_is full Bash "psql \\
  -h db-prod -c \"select 1\""
source_is full Bash "az postgres flexible-server list \\
  --subscription DCD-CFTAPPS-PROD"

# An -s value that is no known subscription, such as a slot, leaves the default subscription to decide.
write_profile prod
source_is full Bash 'az webapp config appsettings list -g rg -n app -s staging'
write_profile stg
source_is none Bash 'az webapp config appsettings list -g rg -n app -s staging'
source_is none Bash "az group list -s $STG_ID"
source_is none Bash 'az group list -s dcd-cftapps-stg'

# Real-data names inside quoted script arguments.
: >"$DATA/Hearing Data.xlsx"
: >"$REPO/Tracked Data.xlsx"
git -C "$REPO" add "Tracked Data.xlsx"
git -C "$REPO" -c user.name=test -c user.email=test@example.com commit -q -m tracked
source_is full Bash "python3 -c \"import openpyxl; wb=openpyxl.load_workbook('Hearing Data.xlsx'); print(wb)\"" "$DATA"
source_is full Bash "duckdb -c \"select * from 'Hearing Data.xlsx'\"" "$DATA"
source_is full Bash "python3 -c 'import pandas; pandas.read_csv(\"report.csv\")'" "$DATA"
source_is none Bash "python3 -c \"import openpyxl; wb=openpyxl.load_workbook('Tracked Data.xlsx'); print(wb)\"" "$REPO"
source_is none Bash "duckdb -c \"select * from 'Tracked Data.xlsx'\"" "$REPO"
source_is none Bash "duckdb -c \"select * from 'Missing Data.xlsx'\"" "$DATA"

# Redirects to /dev do not count as untracked files read in a sticky session.
sticky_is full "a prod call opens the window for redirects" Bash rd1 "$PROD_CMD"
sticky_is none "a tracked cat with 2>/dev/null is none" Bash rd1 "cat $REPO/tracked.txt 2>/dev/null"
sticky_is none "a tracked cat redirected to /dev/null is none" Bash rd1 "cat $REPO/tracked.txt > /dev/null"
sticky_is full "an untracked cat with 2>/dev/null is full" Bash rd1 "cat $REPO/other.txt 2>/dev/null"


printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
