# hmcts-sdlc-orchestrator

Bundled Claude Code plugin that ships the **HMCTS SDLC pipeline** for the Crime Common Platform (CPP) — agents, skills, hooks, commands, context docs, and the orchestrator `CLAUDE.md` in one installable plugin.

## What's inside

| Component | Items |
|---|---|
| **Agents** (`agents/`) | requirements-analyst, architecture-designer, story-writer, test-engineer, implementation, code-reviewer, ci-orchestrator, deployer, plus auxiliaries (doc-generator, event-flow-mapper, helm-config-validator, migration-reviewer, rbac-auditor, research, test-analyzer) |
| **Skills** (`skills/`) | springboot-service-from-template, springboot-api-from-template, cpp-test-authoring, context-service-guide, context-scaffold, api-contract-check, architecture-design, dependency-audit, pipeline-debug, review-pr, export-design-artifact, terraform-validate, openspec-* |
| **Hooks** (`hooks/`) | guard-bash, guard-paths, block-pii, block-secrets, enforce-gate (with its recorder, record-gate) |
| **Commands** (`commands/`) | opsx/*, gate |
| **Context** (`context/`) | tech-stack, hmcts-standards, azure-cloud-native, azure-sdk-guide, cloud-adoption-rationale, coding-standards, logging-standards, cp-meta-arch (knowledge-base router) |
| **Orchestration** | `CLAUDE.md` — the 8-stage pipeline definition |

## Prerequisites

- Claude Code with the [agentic-plugins-marketplace](https://github.com/hmcts/agentic-plugins-marketplace) registered
- For `openspec-*` commands: the `openspec` CLI on your `PATH` (see `commands/opsx/` for details)
- GitHub MCP or Jenkins MCP configured if using the CI/CD pipeline agents
- For the human gates: `jq`, and one SHA-1 tool (`shasum`, `sha1sum` or `openssl`). Without them gate enforcement warns and stands down
- A checkout of [`hmcts/cp-meta-arch`](https://github.com/hmcts/cp-meta-arch), the read-only CPP knowledge base the agents consult and cite. It is found via `$CP_META_ARCH_HOME`, or as a `cp-meta-arch` directory beside the repo being worked on. Without it the agents carry on and mark the affected facts as unverified. See `context/cp-meta-arch.md`.

## Human gates

The pipeline's human gates are enforced by the `enforce-gate.sh` hook, not left to the model. In a repo that uses the pipeline (it has a `docs/pipeline/` directory or recorded gate state), starting a stage whose earlier human gates are not approved is blocked at the tool call: dispatching the stage's agent, and any `Write`, `Edit` or non-read-only shell command on a `docs/pipeline/` artefact.

- Only you open a gate, by typing `/gate approve <stage>` (also `edit`, `reject` and `skip`). `/gate` with no arguments prints the state.
- State is kept per repo and branch under `~/.cpp-harness/gates/`; a new branch starts with every gate pending.
- Repos that do not use the pipeline, and other plugins' agents with the same names, are not gated.
- `CPP_GATES_OVERRIDE=1` lets a blocked stage through and records it in `~/.cpp-harness/gates/overrides.jsonl`.

See `CLAUDE.md` in this plugin for the rules the agents follow when blocked.

## Installation

```
/plugin install hmcts-sdlc-orchestrator@agentic-plugins-marketplace
```

To enable the SDLC orchestrator in a repo, copy `CLAUDE.md` from the plugin into your project root after installation:
```bash
cp ~/.claude/plugins/hmcts-sdlc-orchestrator/CLAUDE.md ./CLAUDE.md
```
This loads the 8-stage pipeline definition, context file references, and hard rules into every Claude session for that project.

## Usage example

After copying `CLAUDE.md` into your project root, start the pipeline by describing what you need:

> "Here's the brief for the new custody hearing widget — turn it into requirements, stories, tests, and implementation."

Claude will invoke the `requirements-analyst`, `story-writer`, `test-engineer`, and `implementation` agents in sequence, pausing at each human gate for review.

For standalone skills:
> "Review this PR against CPP standards" — triggers `review-pr`
> "Validate the Helm chart for cpp-hearing" — triggers `helm-config-validator`
> "Trace the CaseOpened event" — triggers `event-flow-mapper`

## Source

Mirrored from `github.com/hmcts/cpp-claude` (`.claude/` + root `CLAUDE.md`).

Agents and skills refer to the bundled context docs and skill files as `${CLAUDE_PLUGIN_ROOT}/context/…` and `${CLAUDE_PLUGIN_ROOT}/skills/…`, so they resolve wherever the plugin is installed. The source repo writes these as `context/…` and `skills/…`; its `scripts/rewrite_plugin_paths.py` adds the prefix when the plugin is synced here. Do not hand-edit the prefix.
