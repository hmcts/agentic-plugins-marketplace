#!/usr/bin/env bash
# Scan a file for the secret-shaped strings listed in support/secret-patterns.
# Usage: source "$HERE/support/_secret_scan.sh"; secret_scan_file <file>, or secret_scan_text <text>
#
# Returns grep's status: 0 a match, 1 clean, anything else an error. A missing
# or empty pattern list returns 2, so a caller that blocks on any status but 1
# fails closed. secret_scan_file uses grep -q on a file; secret_scan_text pipes the text
# to grep without -q, so grep reads it all: -q exiting early would SIGPIPE the writer and
# pipefail would hide the match. LC_ALL=C so an invalid byte can't
# hide a line.

SECRET_PATTERNS_FILE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/secret-patterns"

# _secret_args: fill SECRET_ARGS with one -e per pattern. Returns 2 if there are none.
_secret_args() {
    local line
    SECRET_ARGS=()
    [[ -r "$SECRET_PATTERNS_FILE" ]] || return 2
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            '' | '#'*) continue ;;
        esac
        SECRET_ARGS+=(-e "$line")
    done < "$SECRET_PATTERNS_FILE"
    [[ ${#SECRET_ARGS[@]} -gt 0 ]] || return 2
}

secret_scan_file() {
    _secret_args || return 2
    LC_ALL=C grep -Eq "${SECRET_ARGS[@]}" "$1"
}

# secret_scan_text <text>: same statuses, but the text never touches disk. grep reads all of
# its input (no -q), so the writer is never SIGPIPEd.
secret_scan_text() {
    _secret_args || return 2
    printf '%s\n' "$1" | LC_ALL=C grep -E "${SECRET_ARGS[@]}" >/dev/null
}
