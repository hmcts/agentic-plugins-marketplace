# enterprise-controls

HMCTS policy controls for AI coding agents, as Claude Code hooks that work in any repository: container-only sessions, a secret filter, a PII filter and agent-hub action logging.

These are best-effort guards against accidents, not against deliberate evasion. To opt out, do not enable the plugin.

## Controls

| Control | What it does | Events |
|---------|--------------|--------|
| Containerisation | Refuses every tool call unless the session runs inside a container, and tells the person why when the session starts. | `SessionStart`, `PreToolUse` (all tools) |
| Secret filter | Refuses a prompt that contains a secret-shaped string, and tool calls that read credential files, print credentials or search credential directories. Using a credential is allowed; printing it is not. | `UserPromptSubmit`, `PreToolUse` (`Bash\|Read\|Grep\|Monitor`) |
| PII filter | Redacts personal data (NINO, NHS number, card, CCD case reference, phone, postcode, email, date of birth) from the output of calls that can hold real data: production hosts and sessions, untracked `.vtt`, `.csv`, `.xlsx` and `.xls` files, and `~/Downloads`. Test data and git-tracked files are left exact. | `PostToolUse` (`Bash\|Read\|Grep\|WebFetch\|mcp__.*`, timeout 30) |
| Action logging | Ships each tool call to agent-hub as an action record: tool, a one-line summary, the input scrubbed of secrets, the repo and whether it failed. A send the hub does not take is queued and retried. Records go to agent-hub in AAT (`https://agent-hub.aat.platform.hmcts.net`) unless `AGENT_HUB_URL` is set. | `PostToolUse`, `PostToolUseFailure` (async, timeout 30) |

The PII filter has no off switches and a fixed two-hour sticky window. The secret filter differs from the filter it was ported from:

- it also checks Monitor commands;
- a Grep with no path, or an `rg` or `grep -r` with no path, is checked against the session's working directory;
- the credential-directory match is anchored and canonicalised;
- the `github_pat_` pattern was added.

The action log redacts PII-shaped values (the PII filter's patterns, applied always, not only for production) from the summary and input it sends.

A `PreToolUse` or `UserPromptSubmit` hook blocks by exiting 2 with the reason on stderr; the plugin uses that form throughout. The PII filter replaces the tool output through `updatedToolOutput`.

### Containerisation

A session counts as containerised when any of these holds:

- `/.dockerenv` or `/run/.containerenv` exists
- `KUBERNETES_SERVICE_HOST` is set
- `/proc/1/cgroup` mentions `docker`, `containerd`, `kubepods`, `lxc` or `podman`
- `CODESPACES=true` or `REMOTE_CONTAINERS=true`
- `IS_SANDBOX=1`
- `container` is set to a non-empty value (`systemd-nspawn`, `podman` and LXC set it)

The microVM Docker sandbox is recognised by `IS_SANDBOX=1`, which its image sets.

macOS has no `/proc`, so only the file and environment checks apply there. The detection runs on every call and needs no `jq`.

## Prerequisites

- `bash` (3.2 or later, so the macOS system bash works) and `git`
- `jq` 1.6 or later is required. Without it the secret filter and the PII filter let everything through, because they cannot parse the hook input, and the action log ships nothing. The container guard does not need it.
- `curl` for the action log, and one way to authenticate to agent-hub: the Azure CLI (`az`) signed in, or, in a virtual-agent pod, `AGENT_HUB_LAUNCH_TOKEN` with `AGENT_HUB_VIRTUAL_AGENT_ID`, or, against a development hub, `AGENT_HUB_DEV_USER`. Without them the action log does nothing and the hook exits 0.

## Installation

```
/plugin marketplace add hmcts/agentic-plugins-marketplace
/plugin install enterprise-controls@agentic-plugins-marketplace
```

## Configuration

| Variable | Effect |
|----------|--------|
| `AGENT_HUB_URL` | The hub to ship actions to. Default `https://agent-hub.aat.platform.hmcts.net`. |
| `AGENT_HUB_SCOPE` | The scope of the Azure token. Default `api://dtsse-agent-hub/.default`. |
| `AGENT_HUB_CONVERSATION_ID` | When set, sent with each action as the `X-Agent-Hub-Conversation` header. |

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

Secret filter: it is a denylist of known exposures, so a command it does not recognise is not checked. It judges the text of a Bash command, not the output. A tracked `.env` file inside a Claude worktree under `.claude/` cannot be read, and searches of a `.claude` directory are always refused.

PII filter:

- Production is recognised from the call's text, so some routes are missed. Other CLIs and wrappers it does not parse (`find -exec`, `stern`, `helm` with a production current context) pass through.
- Background commands that read real-data files, and Monitor output, are not covered.
- Output large enough to exceed the hook timeout passes through unredacted.
- Chained `cd` and `pushd` are not followed.
- Lines over 2000 characters are cut into chunks, so a value split at a chunk edge, or a partial value on a very long line with no spaces or punctuation, can be missed.
- A session stays in redact-everything mode for two hours after clear production access (flag files in `${TMPDIR:-/tmp}/enterprise-controls-pii-<uid>/`). In sticky mode new untracked files are redacted too, deliberately, so output written to a file and read back is covered.
- Its parsing is separate from the secret filter's.

Containerisation: the signals are heuristics. A host with a container-like `/proc/1/cgroup` passes.

Also:

- `IS_SANDBOX=1`, or any other container signal, can also be present or set on a host.
- toolbox and distrobox create `/run/.containerenv` but share the host's home directory, so they count as containers.
- The action log sends `input` scrubbed for secrets and redacted for PII, and never the tool output. A send the hub does not take is queued, as the scrubbed record only, in `${TMPDIR:-/tmp}/enterprise-controls-<uid>/outbox.jsonl` (newest 500) and retried after the next successful send.
- When a tool call fails, for example a Bash command exits non-zero, Claude Code passes its output as the error of `PostToolUseFailure`. Hooks cannot rewrite that, so output from a failed command is not redacted.
- The secret patterns catch known token and key shapes, not generic `NAME=value` secrets such as `DB_PASSWORD=...`, so those can appear in the action log's `input`.
- `repo` is the lowercased name of the git repository containing the working directory, and is empty outside one or without `git`.

## Tests

```bash
for t in plugins/hooks/enterprise-controls/tests/*.test.sh; do bash "$t"; done
```
