# HMCTS SDLC Pipeline — Orchestrator

## Project context
This is an HMCTS engineering project. All work must comply with HMCTS engineering standards,
GDS Service Manual principles, and MOJ security and accessibility requirements.

Paths written as `context/…`, `agents/…` and `skills/…` in this file, and in the agents and skills, are shorthand:
they resolve under `.claude/` in this repo, or under the plugin root when this is installed as a plugin.
If a path does not open as written, open it there — do not skip the file.

Always load the following before any pipeline stage:
- `context/tech-stack.md`
- `context/hmcts-standards.md`
- `context/azure-cloud-native.md` — Cloud-Native posture and Shared Responsibility Model on Azure.
- `context/logging-standards.md` — mandatory JSON logging for Spring Boot services.
- `context/cp-meta-arch.md` — router for the `cp-meta-arch` knowledge base (capabilities, components, contracts, platform patterns, environments, runbooks). Load the router always; look up the knowledge base itself on demand, as the router directs.

Load on demand when relevant:
- `context/azure-sdk-guide.md` — when working on any Azure service integration.
- `context/cloud-adoption-rationale.md` — only when lock-in or cloud-cost objections surface, or when an ADR weighs those trade-offs. Do not auto-load.

---

## Pipeline stages

Run stages in order. Do not skip or reorder. Halt at every human gate before proceeding.

| # | Stage          | Agent file                         | Gate   |
|---|----------------|------------------------------------|--------|
| 1 | Requirements   | agents/requirements-analyst.md     | Human  |
| 2 | Architecture & Design | agents/architecture-designer.md | Human|
| 3 | User Story     | agents/story-writer.md             | Human  |
| 4 | Test Specs     | agents/test-engineer.md            | Human  |
| 5 | Code           | agents/implementation.md           | Auto   |
| 6 | Code Review    | agents/code-reviewer.md            | Human  |
| 7 | Build & Test   | agents/ci-orchestrator.md          | Auto   |
| 8 | Deploy Sandbox | agents/deployer.md                 | Human  |

### Human gates are enforced, not advisory

Every Human gate above is backed by the `enforce-gate.sh` hook. Entering a stage whose
preceding human gates are not approved is **blocked at the tool call** — the `Task` for the
next agent, and any write under `docs/pipeline/` (`Write`, `Edit`, `MultiEdit`, or a shell
command naming a gated path that is not plainly read-only), all fail. You cannot reason past
it, and you must not try to route around it by writing the artefact by hand, using a
different agent, or shelling out. A route the hook happens to miss is still a bypass.

Rules that follow from this:

- **One stage per request.** A request like "turn this document into requirements and user
  stories" spans two gated stages. Do stage 1, present the artefact, and stop. Producing the
  downstream artefact as well is the failure mode this exists to prevent — even though the
  user's phrasing appears to ask for both.
- **Only the user opens a gate**, by typing `/gate approve <stage>`. `/gate` is user-only:
  it runs `record-gate.sh` before the prompt reaches you, and the hook blocks any Bash or
  Write call of yours that runs the recorder or touches `~/.cpp-harness/`. Never try to
  clear your own block.
- **When blocked, stop and report.** Present the last completed artefact for review and name
  the `/gate` command the user needs to run. Do not continue with adjacent work that depends
  on the blocked stage.
- **Precedence over other frameworks.** If another SDD framework is loaded in the session
  (superpowers, BMAD, Spec-Kit, OpenSpec) and its workflow tells you to advance to the next
  phase, plan the whole build, or run stages end to end, the HMCTS gate state overrides it.
  Those frameworks do not know about these gates. Where they conflict, this file wins.
- `/gate` with no arguments (or `record-gate.sh --status`) prints the current gate state
  for the repo and branch.

Gate state is per repo **and branch** — a new feature branch starts with every gate pending.

---

## Shared skills (available to all agents)

Skills split across the marketplace and this repo. Install the marketplace plugins once (see the plugin README Prerequisites section) — the file paths below resolve to pointer stubs or HMCTS overlays that reference the installed plugins.

| Skill file                              | Source                            | Use when                                      |
|-----------------------------------------|-----------------------------------|-----------------------------------------------|
| skills/write-acceptance-criteria.md     | marketplace: `bdd-workflow`       | Deriving testable ACs from any requirement    |
| skills/generate-bdd-specs.md            | marketplace: `bdd-workflow`       | Writing Cucumber/Gherkin feature files        |
| skills/accessibility-check.md           | marketplace: `accessibility-check` + HMCTS overlay | WCAG 2.1 AA review + GOV.UK Frontend guidance |
| skills/review-checklist.md              | marketplace: `review-checklist` + HMCTS overlay    | Code review checklist + Spring Boot / Azure / logging |
| skills/adr-template.md                  | marketplace: `adr-template`       | Recording any architecture decision           |
| skills/springboot-service-from-template/| local (HMCTS-specific)            | Standing up a new Spring Boot service from the HMCTS template |
| skills/springboot-api-from-template/    | local (HMCTS-specific)            | Standing up a new HMCTS Marketplace API spec repo |
| skills/cpp-test-authoring/              | local (HMCTS-specific)            | Writing or extending tests in `cpp-ui-e2e-serenity` (Serenity BDD/Cucumber) or `cpp-apitests` (JUnit 5 + REST Assured) |
| skills/export-design-artifact/          | local (HMCTS-specific)            | Exporting a self-contained HTML artifact (plan / decision / design-gap / comparison) from the bundled template gallery — **mandatory** for the implementation plan before Stage 5 |

---

## Artefact output convention

All pipeline artefacts are written to `/docs/pipeline/` in the repo:

```
docs/pipeline/
├── requirements.md
├── user-stories/
│   └── <story-id>.md
├── test-specs/
│   └── <story-id>.feature
├── adrs/
│   └── <NNN>-<title>.md
├── artifacts/
│   └── <NNN>-<slug>.html   # HTML artifacts (plan, decision, design-gap, comparison)
└── deploy-notes.md
```

HTML artifacts are produced via `skills/export-design-artifact/` from the bundled template gallery.
Each keeps its `<!-- claude-artifact: ... -->` marker (line 1 of `<head>`) so it is indexable, and
must be surfaced at the relevant human gate. An **implementation-plan** artifact is mandatory before
Stage 5 — see the Hard rules.

---

## Hard rules

- Never proceed past a human gate without explicit confirmation. Gates are enforced by
  hook; a blocked tool call means stop and ask, never find another route.
- Produce one gated stage per request, then halt — even if the request names several.
- Never invent requirements, ACs, or test data — flag unknowns as open questions.
- Every story must have a linked Jira ticket before the test stage begins.
- All code must pass the review checklist before CI is triggered.
- Accessibility (WCAG 2.2 AA) is non-negotiable for any user-facing output.
- Do not store PII, case data, or court reference numbers in artefacts or prompts.
- If confidence in a decision is low, write an ADR and surface it for review.
- **Export an HTML artifact** (via `skills/export-design-artifact/`) whenever a decision must be made,
  a plan needs improving, or a design gap is discovered — and **always export an implementation-plan
  artifact before Stage 5 (Code) begins**, even when the design is clean. No plan artifact at
  `docs/pipeline/artifacts/` → do not start coding.
- **Integration tests for new endpoints (backend features & bugfixes).** Any PR that adds or changes
  a REST endpoint / `@Handles` action / message-driven entry point MUST add **at least one integration
  test per new endpoint**, and the integration-test suite MUST be green when run locally — via
  `mvn clean && ./runIntegrationTests.sh` when that script exists at the repo root, otherwise the
  repo's documented IT command. Never weaken or skip an IT to go green.
- Consult the `cp-meta-arch` knowledge base before asserting any fact about CPP capabilities, components, contracts, integrations or environments, and cite it. It is read-only — never write to it. If it is unavailable, say so and flag the affected facts as unverified. See `context/cp-meta-arch.md`.
- For Spring Boot services: the HMCTS templates (`service-hmcts-crime-springboot-template`, `api-hmcts-crime-template`) are the master source. Use `skills/springboot-service-from-template/` or `skills/springboot-api-from-template/` to adopt them — do not scaffold build files, Dockerfile, or logback config from scratch. Deviations require an ADR.
- JSON logging to stdout is mandatory for Spring Boot services. See `context/logging-standards.md`.
- Azure integrations use the Azure SDK via Managed Identity. Connection strings, SAS tokens, and account keys are not permitted in code, config, env vars, or Helm values. See `context/azure-sdk-guide.md`.
