#!/usr/bin/env bash
# container-guard: refuse every tool call unless the session runs inside a container.
#
# Usage (hook JSON on stdin):
#   container-guard.sh check    PreToolUse, no matcher: exit 2 with the reason on stderr when the
#                               session is not in a container. Claude Code shows stderr to the model.
#   container-guard.sh notice   SessionStart: print a one-line systemMessage when outside a container,
#                               so the person knows why tools will be refused.
#
# A container is any of: /.dockerenv, /run/.containerenv, KUBERNETES_SERVICE_HOST, a container name in
# /proc/1/cgroup, an overlay root in /proc/1/mountinfo or /proc/self/mountinfo, CODESPACES=true,
# REMOTE_CONTAINERS=true or IS_SANDBOX=1 (set by the Docker sandbox image, which runs in a microVM).
# macOS has no /proc, so only the file and environment signals apply there.
#
# The verdict is cached per session in ${TMPDIR:-/tmp}/enterprise-controls-<uid>/, keyed by session_id;
# without a session_id nothing is cached. Only the detection fails closed: a missing jq warns and
# allows, so a session is never bricked. ENTERPRISE_CONTROLS_ALLOW_HOST=1 turns the guard off.
# ENTERPRISE_CONTROLS_TEST_ROOT is for the tests: it prefixes every probed file path.
#
# Bash 3.2 compatible: macOS runs hooks under /bin/bash.

set -u

MODE="${1:-}"
case "$MODE" in
    check | notice) ;;
    *) printf 'usage: container-guard.sh check|notice  (hook JSON on stdin)\n' >&2; exit 64 ;;
esac

[[ "${ENTERPRISE_CONTROLS_ALLOW_HOST:-}" == 1 ]] && exit 0

if ! command -v jq >/dev/null 2>&1; then
    [[ "$MODE" == check ]] && printf 'container-guard: jq not found; skipping the check\n' >&2
    exit 0
fi

PFX="${ENTERPRISE_CONTROLS_TEST_ROOT:-}"

# overlay_root <mountinfo>: the file shows / mounted from an overlay filesystem. Field 5 is the mount
# point and the filesystem type follows the lone "-" separator.
overlay_root() {
    awk '{
        for (i = 6; i < NF; i++) {
            if ($i == "-") {
                if ($5 == "/" && $(i + 1) == "overlay") found = 1
                break
            }
        }
    } END { exit !found }' "$1" 2>/dev/null
}

in_container() {
    [[ "${CODESPACES:-}" == true || "${REMOTE_CONTAINERS:-}" == true ]] && return 0
    [[ -n "${KUBERNETES_SERVICE_HOST:-}" ]] && return 0
    [[ "${IS_SANDBOX:-}" == 1 ]] && return 0
    [[ -e "$PFX/.dockerenv" || -e "$PFX/run/.containerenv" ]] && return 0
    grep -Eq 'docker|containerd|kubepods|lxc|podman' "$PFX/proc/1/cgroup" 2>/dev/null && return 0
    overlay_root "$PFX/proc/1/mountinfo" && return 0
    overlay_root "$PFX/proc/self/mountinfo"
}

REASON="this session is not running inside a container, so tool calls are refused. Run Claude Code in a devcontainer or a Docker sandbox, or set ENTERPRISE_CONTROLS_ALLOW_HOST=1 to opt out."

INPUT="$(cat)"

if [[ "$MODE" == notice ]]; then
    in_container && exit 0
    printf '{"systemMessage":"container-guard: %s"}\n' "$REASON"
    exit 0
fi

SID="$(printf '%s' "$INPUT" | jq -r '.session_id // "" | if type == "string" then . else "" end' 2>/dev/null)"
SID="${SID//[^A-Za-z0-9_-]/}"

CACHE_DIR="${TMPDIR:-/tmp}/enterprise-controls-$(id -u)"
CACHE=""
[[ -n "$SID" ]] && CACHE="$CACHE_DIR/container-$SID"

if [[ -n "$CACHE" && -O "$CACHE_DIR" && -f "$CACHE" ]]; then
    case "$(cat "$CACHE" 2>/dev/null)" in
        yes) exit 0 ;;
        no) printf 'container-guard: %s\n' "$REASON" >&2; exit 2 ;;
    esac
fi

verdict=no
in_container && verdict=yes

if [[ -n "$CACHE" ]]; then
    [[ -d "$CACHE_DIR" ]] || (umask 077 && mkdir -p "$CACHE_DIR") 2>/dev/null
    [[ -O "$CACHE_DIR" ]] && printf '%s\n' "$verdict" >"$CACHE" 2>/dev/null
fi

[[ "$verdict" == yes ]] && exit 0
printf 'container-guard: %s\n' "$REASON" >&2
exit 2
