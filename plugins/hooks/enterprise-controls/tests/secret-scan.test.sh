#!/usr/bin/env bash
# hooks/support/_secret_scan.sh and the pattern list it reads (hooks/support/secret-patterns):
#
#   bash tests/secret-scan.test.sh
#
# The pattern list must stay valid in both POSIX ERE and JavaScript RegExp. No secret-shaped
# literal sits in this file; each is built at runtime.

# ok and no always succeed, so `test && ok || no` never runs both.
# shellcheck disable=SC1090,SC2015
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
LIB="$ROOT/hooks/support/_secret_scan.sh"
PATTERNS="$ROOT/hooks/support/secret-patterns"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf 'FAIL %s\n' "$1"; }

rep() {
    local i=0 out=""
    while [ "$i" -lt "$2" ]; do
        out="$out$1"
        i=$((i + 1))
    done
    printf '%s' "$out"
}

# scan <text> [lib] -> prints secret_scan_file's status: 0 a match, 1 clean, anything else an error.
scan() {
    local file="$T/scan.txt" lib="${2:-$LIB}" s=0
    printf '%s\n' "$1" >"$file"
    # shellcheck disable=SC1090
    (set -euo pipefail; source "$lib"; s=0; secret_scan_file "$file" || s=$?; echo "$s")
}

# catches <name> <secret>: the secret is found on a line of its own among prose.
catches() {
    [ "$(scan "some prose
$2
more prose")" = 0 ] && ok "the bash scan catches $1" || no "the bash scan missed $1"
}

catches github "gh""p_$(rep A1b2C3d4 4)"
catches "a fine-grained GitHub token" "github""_pat_11ABCDEFG0123456789_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRS"
catches jwt "ey""J$(rep a 24).payload.sig"
catches "an Azure account key" "DefaultEndpointsProtocol=https;Account""Key=abc"
catches "a private key header" "-----BEGIN"" RSA PRIVATE KEY-----"
catches "an assigned password" "pass""word: \"$(rep Zx9 6)\""
catches "a long-term Bedrock key" "AB""SK$(rep A1b2C3d4 6)"
catches "a short-term Bedrock key" "bedrock""-api-key-$(rep A1b2C3d4 6)"

# Prose that names the shapes without carrying one must not match.
is_clean() {
    [ "$(scan "$1")" = 1 ] && ok "the bash scan calls \"$1\" clean" ||
        no "the bash scan called \"$1\" a secret"
}

is_clean 'nothing to see here'
is_clean 'password: short'
is_clean 'the api key lives in Key Vault'
is_clean 'eyJshort.'
is_clean 'long-term Bedrock keys start ABSK and short-term ones bedrock-api-key-'

# A caller that blocks on any status but 1 then fails closed.
mkdir -p "$T/lib"
cp "$LIB" "$T/lib/_secret_scan.sh"
[ "$(scan harmless "$T/lib/_secret_scan.sh")" = 2 ] && ok "the bash scan fails closed with no pattern list" ||
    no "the bash scan did not fail closed with no pattern list"
printf '# only a comment\n\n' >"$T/lib/secret-patterns"
[ "$(scan harmless "$T/lib/_secret_scan.sh")" = 2 ] && ok "the bash scan fails closed on a pattern list of comments only" ||
    no "the bash scan did not fail closed on a pattern list of comments only"

# grep -e takes the pattern verbatim, so a trailing space would silently stop matching.
grep -q ' $' "$PATTERNS" && no "secret-patterns has a line with a trailing space" ||
    ok "secret-patterns has no trailing spaces"
patterns=$(grep -cEv '^(#|$)' "$PATTERNS")
[ "$patterns" = 8 ] && ok "secret-patterns parses to 8 patterns" ||
    no "secret-patterns parses to $patterns patterns, not 8"

# secret_scan_text scans a string without a temp file, and its match survives pipefail.
text_status() { (set -euo pipefail; source "$LIB"; s=0; secret_scan_text "$1" || s=$?; echo "$s"); }
TEXT_SECRET="gh""p_$(rep A1b2C3d4 4)"
[ "$(text_status "plain prose")" = 1 ] && ok "secret_scan_text: clean text is status 1" || no "secret_scan_text clean text"
[ "$(text_status "line one
line two $TEXT_SECRET
$(rep 'filler line ' 20000)")" = 0 ] \
    && ok "secret_scan_text: a secret early in a long text is status 0 under pipefail" || no "secret_scan_text missed a secret"


printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
