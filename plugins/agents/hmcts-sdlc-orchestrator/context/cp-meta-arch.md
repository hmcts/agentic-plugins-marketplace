# cp-meta-arch — CPP Knowledge Base (router)

`cp-meta-arch` (`hmcts/cp-meta-arch`) is the evidenced knowledge base for the Crime Common Platform: the capability map, one folder per deployable component with its contracts, the event and API catalogues, platform patterns, standards, the programme ADR register, environments, release routes, runbooks and a register of known gaps. Every doc states what it was verified against and with what confidence.

All agents and skills must consult it before asserting any fact about CPP capabilities, components, contracts, integrations or environments. It is far too large to load (about 1,000 markdown files) — this file tells you where to look.

---

## Where it is

Resolve the knowledge base root (written `<kb>` below) in this order:

1. `$CP_META_ARCH_HOME`, if set.
2. A `cp-meta-arch` directory beside the repo being worked on (`../cp-meta-arch`).

**If neither exists:** say so once in the stage output ("cp-meta-arch not available — facts below are unverified against the knowledge base"), fall back to the other context files and the source code, and record affected facts as open questions. Do not halt the stage. Never clone the repo unasked.

---

## Rules

- **Read-only.** Never write, edit, move or commit anything under `<kb>`, and never run its generators or maintenance scripts. Its own `kb-*` and `sdlc-*` skills, work orders and write-back process are not part of this pipeline — do not invoke them from a pipeline stage. Pipeline artefacts still go to `docs/pipeline/` in the product repo.
- **Query, never read whole.** Start from the directory's `README.md` index, then open the one doc you need. The lookup surfaces listed below are large: grep for the term, repo or event name and read only the matching section.
- **Authority order when sources conflict:** source code at the pinned version (`<kb>/registry/fleet.md`) → `cp-meta-arch` → the C4 model (`cp-c4-architecture`, may lag) → Confluence and Jira (indicative only). If code and the knowledge base disagree, code wins — report the discrepancy in your output.
- **Pipeline policy stays here.** The other context files in this repo remain authoritative for how the pipeline behaves. If `<kb>/standards/` disagrees with them, flag the conflict for a human; do not silently pick one.
- **Do not answer from:** `<kb>/publish/` (rendered site and reports), `<kb>/sessions/` (meeting intake), any `<kb>/changes/` workspace whose status is not `folded-back`, or an ADR in `<kb>/decisions/` whose status is not Approved (Draft and Proposed ADRs are context, not binding decisions).
- **Carry the confidence through.** Each doc's front-matter has `confidence:` — `validated`, `indicative` or `drafted`. Anything below `validated` must be stated as such in your artefact. If the doc is listed in `<kb>/registry/reverify.yaml`, add that re-verification is pending.
- **Cite what you used** as `cp-meta-arch:<path>` (for example `cp-meta-arch:components/cpp-context-hearing/contracts.md`), so a reviewer can check it.
- **Hard rules still apply.** Never copy PII, case data or court reference numbers into artefacts, whatever the source.

---

## Where to look, by pipeline stage

| Stage | Look up first |
|---|---|
| 1 Requirements | `<kb>/capabilities/capability-map.md` (business → repos index), then `<kb>/capabilities/<slug>/README.md` and `flows/`; `<kb>/GLOSSARY.md` for terms; `<kb>/registry/gaps.md` — each relevant gap becomes an open question |
| 2 Architecture & Design | `<kb>/platform/framework.md`, `modern-by-default.md`, `messaging.md`, `security.md`, `event-store.md`, `ui-architecture.md`; `<kb>/decisions/`; `<kb>/components/<repo>/interfaces.md` and `contracts.yaml`; `<kb>/integrations/<partner>.md`; blast radius via `cite.py refs` (below) |
| 3 User Story | The capability `README.md` for actors and value; `<kb>/GLOSSARY.md` for domain wording |
| 4 Test Specs | `<kb>/platform/testing.md`, `<kb>/operations/qa-execution.md`, `<kb>/qa/` (question-and-answer evidence corpus, grep by capability) |
| 5 Code | `<kb>/components/<repo>/engineering.md` (build, release, cross-cutting), `contracts.yaml` (what the repo provides and consumes), `<kb>/platform/` for the pattern in use |
| 6 Code Review | `<kb>/components/<repo>/contracts.md` § Consumed by — who breaks if this contract changes; `<kb>/standards/` |
| 7 Build & Test | `<kb>/components/<repo>/engineering.md`, `<kb>/operations/release-and-deployment/` |
| 8 Deploy Sandbox | `<kb>/operations/environments.md`, `<kb>/operations/release-and-deployment/deploy-estates.md`, `<kb>/operations/runbooks/`, `<kb>/operations/observability.md`, `<kb>/registry/infra.md` |

## Where to look, by question

| Question | Source |
|---|---|
| Which repo owns X? / What is this repo? | `<kb>/registry/repos.json` (grep the name), `<kb>/components/<repo>/README.md`, or `repo-info.py` (below) |
| Who consumes this event, command, query or API? | `<kb>/components/<repo>/contracts.md` § Consumed by, or the capability's `interactions.md` — prefer these to the raw catalogues |
| What public events and APIs exist? | `<kb>/integrations/event-catalogue.md`, `<kb>/integrations/api-index.md` (grep, do not read whole) |
| How does an external partner integrate? | `<kb>/integrations/<partner>.md` |
| What does this term mean? | `<kb>/GLOSSARY.md` (grep the term) |
| Is this a known gap or unknown? | `<kb>/registry/gaps.md` (grep) |
| Feature toggles | `<kb>/platform/feature-toggles.md`, `feature-toggle-inventory.md` |
| Infrastructure | `<kb>/platform/infrastructure/`, `<kb>/registry/infra.md` |

---

## Read-only lookup tools

Run from the knowledge base root. Both only read.

```bash
cd <kb> && python3 tools/repo-info.py <repo>            # registry entry, version pin, C4 product, capabilities, infra for one repo
cd <kb> && python3 tools/cite.py refs <repo>            # every doc that references a repo
cd <kb> && python3 tools/cite.py refs event:<name>      # blast radius of a contract (also command:, query:, api:)
```

Do not run any other script under `<kb>/tools/` — several of them rewrite the knowledge base.

---

## Related context

- `context/tech-stack.md` — the technology baseline this pipeline builds on.
- `context/hmcts-standards.md` — engineering standards every artefact is checked against.
- `context/coding-standards.md` — code-level conventions.
