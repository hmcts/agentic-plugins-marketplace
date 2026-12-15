---
name: jira-update
description: Use whenever Claude is about to create a Jira ticket or add a Jira comment on hmcts.atlassian.net, including pipeline stage 10b - drafts a short, valid synopsis from fixed templates instead of the conversation history, checks facts first, and posts through twg only after the user approves. Use for "update the Jira", "comment on AMP-123", "raise a ticket", "tag the PRs on the ticket".
---

# jira-update

Write Jira so a reader understands the ticket in 30 seconds. The ticket shows the
current state, not how we got there.

## Hard rules

1. **Create-only.** Only `twg jira workitem create` and `twg jira workitem comment create`.
   Never update, transition, delete, archive or edit comments unless the user explicitly
   asks for that exact action on that exact ticket.
2. **twg only.** No curl, no MCP connector for Jira writes.
3. **Post only when asked**, and only after the user has seen the final text.
4. **Facts are checked, not remembered.** Every PR, status and environment named has been
   checked in this turn (`gh pr view`, `twg jira workitem get`, Azure).
5. **No history.** Never "we discussed", "I tried", "earlier", "then we". Say the outcome.
6. **No repetition.** Nothing already in the description or an earlier comment.
7. **Stay in scope.** Off-scope findings become a suggested new ticket, not extra text.
8. **No attribution, no personal data, no secrets, no dates the user did not give.**

## Steps

1. **Read first**:
   `twg jira workitem get <KEY> --site hmcts.atlassian.net --comments --remote-links`
2. **Check facts**: `gh pr view <n> --repo hmcts/<repo> --json state,mergedAt,title` for every PR;
   any environment claim against Azure or the pipeline run.
3. **Pick one template** (below). Fill only what changed since the last comment.
4. **Self-check**: drop any line that repeats the ticket, narrates, or is off scope.
5. **Show the user** the final text and the exact command.
6. **Post** with the body inline (the guard cannot read `$(cat file)`):
   - comment: `twg jira workitem comment create --issue-id <KEY> --site hmcts.atlassian.net --body-format markdown --body '<text>'`
   - ticket: `twg jira workitem create --space AMP --type <Type> --site hmcts.atlassian.net --summary '<summary>' --description-format markdown --description '<text>'`
7. **Read back** the ticket and give the user the link.

The `guard-jira` hook checks every `twg jira workitem` write and asks for approval.
If it lists problems, fix the text; do not argue past it.

## Templates

### New ticket (description, at most 250 words; summary at most 120 characters)

```
**Problem**
<who is affected and what goes wrong; component and environment>

**Outcome**
<what better looks like; the signal that proves it>

**Scope**
- In: <...>
- Out: <...>

**Acceptance criteria**
1. Given <...> When <...> Then <...>

**Links**
- <PRs, related tickets>
```

### Comments (one type per comment; at most 80 words, Done at most 150)

```
**Progress**
- <what changed> (<PR or env evidence>)
```
```
**Decision**
<decision> - <reason> - decided by <name/role>
```
```
**Blocker**
<what is blocked> - by <what/who> - needs <action>
```
```
**Done**
- AC1: met - <how checked>
- AC2: met - <how checked>
```
The team's PR-update format is also accepted: start with **Summary**, **RCA**,
**Implementation** or **PR**, using only the headings that apply.

## Example

Bad: "We looked at preview and found the trace failing, then I added a fix, then we also wanted ithc..."

Good:
```
**Progress**
- Token-exchange tracing live in sbox, aat, demo, prod (#98)
- Empty-value fix for preview (#103)
- ithc and perftest policies added (#104)
```

## Guard mode

`JIRA_GUARD_MODE=warn` (default): every write asks for approval and lists any problems.
`JIRA_GUARD_MODE=block`: writes with problems, and anything that is not create-only, are denied.
`CPP_HOOKS_DISABLE=1` turns the guard off, like the other guard hooks.
