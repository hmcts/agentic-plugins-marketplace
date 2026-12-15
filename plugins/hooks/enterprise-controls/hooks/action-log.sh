#!/usr/bin/env bash
# action-log: forward PostToolUse and PostToolUseFailure to the agent-hub client, which logs the
# agent's actions to agent-hub (hmcts/dtsse-agent-hub).
#
# Usage: action-log.sh PostToolUse|PostToolUseFailure   (hook JSON on stdin)
#
# A hook never installs anything: when @hmcts-cft/agent-hub is not on PATH there is no logging and the
# exit status is 0. Install it with:
#   npm install -g --@hmcts-cft:registry=https://pkgs.dev.azure.com/hmcts/Artifacts/_packaging/hmcts-lib/npm/registry/ @hmcts-cft/agent-hub
# ENTERPRISE_CONTROLS_ACTION_LOG_DISABLE=1 turns the hook off.
#
# Bash 3.2 compatible: macOS runs hooks under /bin/bash.

set -u

case "${1:-}" in
    PostToolUse | PostToolUseFailure) ;;
    *) printf 'usage: action-log.sh PostToolUse|PostToolUseFailure  (hook JSON on stdin)\n' >&2; exit 64 ;;
esac

# Drain stdin on an early exit so the writer is not killed by SIGPIPE.
if [[ "${ENTERPRISE_CONTROLS_ACTION_LOG_DISABLE:-}" == 1 ]] || ! command -v agent-hub >/dev/null 2>&1; then
    cat >/dev/null
    exit 0
fi

agent-hub hook "$1" || true
exit 0
