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
# /proc/1/cgroup, CODESPACES=true, REMOTE_CONTAINERS=true or IS_SANDBOX=1 (set by the Docker sandbox
# image, which runs in a microVM). macOS has no /proc, so only the file and environment signals apply
# there.
#
# The detection runs on every call and needs no jq. ENTERPRISE_CONTROLS_ALLOW_HOST=1 turns the guard
# off. ENTERPRISE_CONTROLS_TEST_ROOT is for the tests: it prefixes every probed file path.
#
# Bash 3.2 compatible: macOS runs hooks under /bin/bash.

set -u

MODE="${1:-}"
case "$MODE" in
    check | notice) ;;
    *) printf 'usage: container-guard.sh check|notice  (hook JSON on stdin)\n' >&2; exit 64 ;;
esac

[[ "${ENTERPRISE_CONTROLS_ALLOW_HOST:-}" == 1 ]] && exit 0

PFX="${ENTERPRISE_CONTROLS_TEST_ROOT:-}"

in_container() {
    [[ "${CODESPACES:-}" == true || "${REMOTE_CONTAINERS:-}" == true ]] && return 0
    [[ -n "${KUBERNETES_SERVICE_HOST:-}" ]] && return 0
    [[ "${IS_SANDBOX:-}" == 1 ]] && return 0
    [[ -e "$PFX/.dockerenv" || -e "$PFX/run/.containerenv" ]] && return 0
    grep -Eq 'docker|containerd|kubepods|lxc|podman' "$PFX/proc/1/cgroup" 2>/dev/null
}

REASON="this session is not running inside a container, so tool calls are refused. Run Claude Code in a devcontainer or a Docker sandbox, or set ENTERPRISE_CONTROLS_ALLOW_HOST=1 to opt out."

cat >/dev/null

if [[ "$MODE" == notice ]]; then
    in_container && exit 0
    printf '{"systemMessage":"container-guard: %s"}\n' "$REASON"
    exit 0
fi

in_container && exit 0
printf 'container-guard: %s\n' "$REASON" >&2
exit 2
