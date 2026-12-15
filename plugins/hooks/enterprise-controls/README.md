# enterprise-controls

HMCTS policy controls for AI coding agents, as Claude Code hooks that work in any repository: container-only sessions, a secret filter, a PII filter and agent-hub action logging.

These are best-effort guards against accidents, not against deliberate evasion. Each control has an off switch that any user can set (see Configuration).

## Controls

| Control | What it does | Events |
|---------|--------------|--------|
| Containerisation | Refuses every tool call unless the session runs inside a container, and tells the person why when the session starts. | `SessionStart`, `PreToolUse` (all tools) |
| Secret filter | Refuses a prompt that contains a secret-shaped string, and tool calls that read credential files, print credentials or search credential directories. Using a credential is allowed; printing it is not. | `UserPromptSubmit`, `PreToolUse` (`Bash\|Read\|Grep`) |
| PII filter | Redacts personal data (NINO, NHS number, card, CCD case reference, phone, postcode, email, date of birth) from the output of calls that can hold real data: production hosts and sessions, untracked `.vtt`, `.csv`, `.xlsx` and `.xls` files, and `~/Downloads`. Test data and git-tracked files are left exact. | `PostToolUse` (`Bash\|Read\|Grep\|WebFetch\|mcp__.*`, timeout 30) |
| Action logging | Forwards each tool result to the `agent-hub` client so the agent's actions are logged. | `PostToolUse`, `PostToolUseFailure` (async, timeout 5) |

A `PreToolUse` or `UserPromptSubmit` hook blocks by exiting 2 with the reason on stderr; the plugin uses that form throughout. The PII filter replaces the tool output through `updatedToolOutput`.

### Containerisation

A session counts as containerised when any of these holds:

- `/.dockerenv` or `/run/.containerenv` exists
- `KUBERNETES_SERVICE_HOST` is set
- `/proc/1/cgroup` mentions `docker`, `containerd`, `kubepods`, `lxc` or `podman`
- `/proc/1/mountinfo` or `/proc/self/mountinfo` shows `/` mounted from `overlay`
- `CODESPACES=true` or `REMOTE_CONTAINERS=true`
- `IS_SANDBOX=1`

The microVM Docker sandbox is recognised by `IS_SANDBOX=1`, which its image sets.

macOS has no `/proc`, so only the file and environment checks apply there. The verdict is cached per session in `${TMPDIR:-/tmp}/enterprise-controls-<uid>/`, keyed by `session_id`; with no `session_id` nothing is cached. `jq` is only needed to read `session_id`; without it the detection still runs, uncached.

## Prerequisites

- `bash` (3.2 or later, so the macOS system bash works), `jq` and `git`
- `node` and `npm` for the action log, with `@hmcts-cft/agent-hub` on `PATH`. A hook never installs it; without it there is no logging and the hook exits 0:

  ```bash
  npm install -g --@hmcts-cft:registry=https://pkgs.dev.azure.com/hmcts/Artifacts/_packaging/hmcts-lib/npm/registry/ @hmcts-cft/agent-hub
  ```

## Installation

```
/plugin marketplace add hmcts/agentic-plugins-marketplace
/plugin install enterprise-controls@agentic-plugins-marketplace
```

Codex is not covered: these are Claude Code hooks only.

## Configuration

| Variable | Effect |
|----------|--------|
| `ENTERPRISE_CONTROLS_ALLOW_HOST=1` | Allow sessions outside a container. |
| `ENTERPRISE_CONTROLS_SECRET_GUARD_DISABLE=1` | Turn the secret filter off. |
| `ENTERPRISE_CONTROLS_PII_GUARD_DISABLE=1` | Turn the PII filter off. |
| `ENTERPRISE_CONTROLS_PII_PROD_TTL` | Seconds a session stays in redact-everything mode after clear production access. Default 7200; 0 turns the sticky mode off. Flag files live in `${TMPDIR:-/tmp}/enterprise-controls-pii-<uid>/`. |
| `ENTERPRISE_CONTROLS_ACTION_LOG_DISABLE=1` | Turn action logging off. |

`ENTERPRISE_CONTROLS_TEST_ROOT` redirects the container probes into a fake root and exists for the tests only.

## Usage example

Outside a container, any tool call is refused and the model sees the reason:

```bash
echo '{"session_id":"demo","tool_name":"Bash","tool_input":{"command":"ls"}}' \
  | plugins/hooks/enterprise-controls/hooks/container-guard.sh check
# container-guard: this session is not running inside a container, so tool calls are refused. ... (exit 2)
```

A prompt or command that would expose a credential is refused the same way, without echoing the matched text.

## Installing it for everyone

To install the plugin for every user, put this in `managed-settings.json` (`/etc/claude-code/` on Linux and WSL, `/Library/Application Support/ClaudeCode/` on macOS, `C:\Program Files\ClaudeCode\` on Windows), or deliver it through MDM or server-managed settings:

```json
{
  "extraKnownMarketplaces": {
    "agentic-plugins-marketplace": {
      "source": { "source": "github", "repo": "hmcts/agentic-plugins-marketplace" },
      "autoUpdate": true
    }
  },
  "enabledPlugins": {
    "enterprise-controls@agentic-plugins-marketplace": true
  },
  "strictKnownMarketplaces": [
    { "source": "github", "repo": "hmcts/agentic-plugins-marketplace" },
    { "source": "skills-dir" }
  ]
}
```

`strictKnownMarketplaces` is an allowlist of marketplace sources and is honoured only from managed settings. The allowlist does not register anything, which is why `extraKnownMarketplaces` is set too. The `skills-dir` entry keeps skills-directory plugins loading; drop it to stop them.

## Known gaps

Both filters guard against accidents, not deliberate evasion. The hooks see a command or a path, never the whole of what a process does.

Secret filter: it is a denylist of known exposures, so a command it does not recognise is not checked. It judges the text of a Bash command, not the output.

PII filter:

- Production is recognised from the call's text, so some routes are missed. Other CLIs and wrappers it does not parse (`find -exec`, `stern`, `helm` with a production current context) pass through.
- Background commands that read real-data files, and Monitor output, are not covered.
- Output large enough to exceed the hook timeout passes through unredacted.
- Chained `cd` and `pushd` are not followed.
- Lines over 2000 characters are cut into chunks, so a value split at a chunk edge, or a partial value on a very long line with no spaces or punctuation, can be missed.
- In sticky mode new untracked files are redacted too, deliberately, so output written to a file and read back is covered.
- Its parsing is separate from the secret filter's.

Containerisation: the signals are heuristics. A host with a container-like `/proc/1/cgroup`, or an `overlay` root, passes; so does anyone who sets `ENTERPRISE_CONTROLS_ALLOW_HOST=1`.

Also:

- `IS_SANDBOX=1`, or any other container signal, can also be present or set on a host.
- The agent-hub action log keeps the full hook payload, tool output included, in its local spool until the shipper takes it, and ships `tool_input` scrubbed for secrets but not for PII.
- The secret patterns and the scripts also exist in cft-workspace (for Codex) and in `@hmcts-cft/agent-hub`, with no automatic check that the copies stay in step.

## Tests

```bash
for t in plugins/hooks/enterprise-controls/tests/*.test.sh; do bash "$t"; done
```
