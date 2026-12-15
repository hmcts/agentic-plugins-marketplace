## JIRA integration

Scope: how the orchestrator's agents/skills interact with JIRA in this workspace. This
complements the pipeline's "Raise PR" stage (Path B, stage 10) — once a PR exists for a story's
linked Jira ticket, a comment on that ticket is how the pipeline's outcome reaches JIRA. It is
never a substitute for the ticket's own description, status, or fields.

### Access

- AMP tickets live in Atlassian Cloud at `https://hmcts.atlassian.net`.
- Read and write through the `twg` CLI only (`twg jira workitem ...`, `--site hmcts.atlassian.net`).
  Do not call the Jira REST API with curl, and do not use the Atlassian MCP connector.
- Comment and description bodies are markdown (`--body-format markdown`,
  `--description-format markdown`). Jira wiki markup is rejected.
- Pass the body inline. A body built by the shell (`$(cat file)`) cannot be checked by the
  `guard-jira` hook.

### Hard rule: create-only

The only permitted JIRA-writing actions are:
- Posting a **new** comment on an existing ticket
- Creating a **new** ticket

Never edit or delete existing ticket content: no editing existing comments/descriptions, no
transitioning/changing status, no overwriting fields, no deleting comments or tickets. JIRA
history is a shared audit trail across teams — mutating or removing existing content destroys
that record for everyone else relying on it. If a task implies editing or deleting existing
JIRA content, stop and confirm explicitly with the user first — prior approval to post a comment
is not approval to edit anything.

### When to post a comment

Only when the user explicitly asks for a JIRA update, or approves one you've proposed — never
proactively. A natural point is once a PR (or PRs, for a cross-repo change) exists for the
story's linked ticket: summarise the change and link the PR(s) so the ticket reflects what
shipped, without duplicating the ticket's own description/ACs.

### Writing tickets and comments

Use the `jira-update` skill. It reads the ticket and checks every PR first, drafts from a fixed
template, shows the text, posts through `twg`, and reads the ticket back. The `guard-jira` hook
asks for approval on every `twg jira workitem` write and lists any problems.

**New ticket** — summary at most 120 characters; description at most 250 words with
**Problem**, **Outcome**, **Scope**, **Acceptance criteria** (Given / When / Then) and **Links**.

**Comment** — one type per comment, at most 80 words (**Done** at most 150):

- **Progress** — what changed, with PR or environment evidence.
- **Decision** — the decision, the reason, who decided.
- **Blocker** — what is blocked, by what or whom, what is needed.
- **Done** — each acceptance criterion and how it was checked.
- **Summary** / **RCA** / **Implementation** / **PR** — the PR update once a PR exists: what
  changed or the root cause and fix, key technical decisions, and every relevant PR linked.

Rules for every write:

- State the current outcome, not the history of the discussion ("we discussed", "I tried",
  "earlier" do not belong in Jira).
- Don't repeat what the description or an earlier comment already says.
- Only name PRs, statuses and environments checked in the same session.
- Out-of-scope findings become a suggested new ticket, not extra text.
- No AI attribution, personal data, secrets, or dates the user did not give.
