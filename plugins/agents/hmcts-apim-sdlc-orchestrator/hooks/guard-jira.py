#!/usr/bin/env python3
"""Guard `twg jira workitem` writes: create-only, template-shaped, no history or sensitive data.

JIRA_GUARD_MODE=warn (default) asks for approval on every write and lists any problems.
JIRA_GUARD_MODE=block denies writes with problems and anything that is not create-only.
"""

import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent

READ_ONLY = {
    "get", "bulk-get", "search", "query", "similar", "transitions", "field",
    "custom-fields", "types", "statuses", "changelog", "priorities",
    "link-types", "project-link-candidates", "property",
    "link", "unlink", "watcher", "vote", "worklog", "attachment",
}
FORBIDDEN = {
    "update": "edits an existing ticket",
    "transition": "changes ticket status",
    "bulk-transition": "changes ticket status",
    "delete": "deletes a ticket",
    "archive": "archives tickets",
    "unarchive": "changes archived tickets",
    "create-bulk": "creates tickets outside the template",
    "clone": "creates a ticket outside the template",
}
COMMENT_FORBIDDEN = {
    "update": "edits an existing comment",
    "delete": "deletes a comment",
}

DESCRIPTION_HEADINGS = ["problem", "outcome", "scope", "acceptance criteria"]
COMMENT_TYPES = ["progress", "decision", "blocker", "done",
                 "summary", "rca", "implementation", "pr"]
MAX_DESCRIPTION_WORDS = 250
MAX_COMMENT_WORDS = 80
MAX_DONE_WORDS = 150
ENVIRONMENTS = {"sandbox", "sbox", "preview", "dev", "aat", "stg", "staging",
                "ithc", "perftest", "perf", "test", "demo", "prod", "production"}

NARRATION = re.compile(
    r"\b(we discussed|as discussed|as mentioned|as per (our|the) (chat|conversation|discussion)"
    r"|i tried|i have tried|i've tried|we tried|earlier (today|we|i)|later we"
    r"|in this (chat|conversation|session|thread)|after (some|much) back and forth"
    r"|first we|then we|then i)\b", re.I)
ATTRIBUTION = re.compile(
    r"\b(claude|anthropic|co-authored-by|generated (by|with)|ai[- ]generated|chatgpt|copilot)\b", re.I)
EMAIL = re.compile(r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b")
DATE_PROMISE = re.compile(
    r"\b(go[- ]?live|release|deploy\w*|prod(uction)?|launch)\b[^.\n]{0,40}\b(by|on|before)\s+"
    r"(\d{1,2}(st|nd|rd|th)?\b|\d{4}-\d{2}|(mon|tues|wednes|thurs|fri)day|next week|end of"
    r"|(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[a-z]*)", re.I)
ENV_MENTION = re.compile(r"\b([a-z][a-z0-9-]{1,15})\s+env(ironment)?s?\b", re.I)


def mode():
    return "block" if os.environ.get("JIRA_GUARD_MODE", "").lower() == "block" else "warn"


def emit(decision, reason):
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": decision,
        "permissionDecisionReason": reason,
    }}))
    sys.exit(0)


def find_twg(tokens):
    """Index just after `twg jira workitem`, or None."""
    for i, t in enumerate(tokens):
        if os.path.basename(t) in ("twg", "twg.exe") and tokens[i + 1:i + 3] == ["jira", "workitem"]:
            return i + 3
    return None


def flag(tokens, *names):
    for i, t in enumerate(tokens):
        for n in names:
            if t == n and i + 1 < len(tokens):
                return tokens[i + 1]
            if t.startswith(n + "="):
                return t[len(n) + 1:]
    return None


def plain(text):
    text = re.sub(r"<br\s*/?>|</(p|li|h\d|div)>", "\n", text, flags=re.I)
    text = re.sub(r"<[^>]+>", " ", text)
    text = text.replace("&nbsp;", " ").replace("&amp;", "&")
    return text


def first_heading(text):
    for line in plain(text).splitlines():
        s = re.sub(r"^[\s#*_>\-|]+", "", line).strip().lower()
        if s:
            return s
    return ""


def words(text):
    return len(re.findall(r"\b\w[\w'-]*\b", plain(text)))


def sensitive_data(text):
    payload = json.dumps({"hook_event_name": "PreToolUse", "tool_name": "Write",
                          "tool_input": {"content": text}})
    found = []
    for script in ("block-pii.sh", "block-secrets.sh"):
        path = HERE / script
        if not path.exists():
            continue
        try:
            r = subprocess.run(["bash", str(path)], input=payload, capture_output=True, text=True, timeout=10)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if r.returncode == 2:
            m = re.search(r'matched pattern "([^"]+)"', r.stderr)
            found.append(f"Sensitive data: {m.group(1) if m else script}")
    return found


def check_text(text, kind):
    problems = []
    if not text:
        return ["Missing text: pass the body inline with --body / --description."]
    if "$(" in text or "`" in text or re.fullmatch(r"\$\w+|\$\{\w+\}", text.strip()):
        return ["Unreadable text: the body is built by the shell, so it cannot be checked. Pass it inline."]

    head = first_heading(text)
    low = plain(text).lower()
    n = words(text)
    if kind == "description":
        missing = [h for h in DESCRIPTION_HEADINGS if not re.search(rf"(^|\n)[\s#*_>]*{h}\b", plain(text), re.I)]
        if missing:
            problems.append("Template: description is missing section(s): " + ", ".join(missing))
        if n > MAX_DESCRIPTION_WORDS:
            problems.append(f"Length: description is {n} words (limit {MAX_DESCRIPTION_WORDS})")
    else:
        ctype = next((c for c in COMMENT_TYPES if re.match(rf"{c}\b", head)), None)
        if not ctype:
            problems.append("Template: comment must start with one of: "
                            + ", ".join(c.upper() if c in ("pr", "rca") else c.title() for c in COMMENT_TYPES))
        limit = MAX_DONE_WORDS if ctype == "done" else MAX_COMMENT_WORDS
        if n > limit:
            problems.append(f"Length: comment is {n} words (limit {limit})")

    m = NARRATION.search(low)
    if m:
        problems.append(f'Narration: "{m.group(0)}" - state the outcome, not the history')
    m = ATTRIBUTION.search(text)
    if m:
        problems.append(f'Attribution: "{m.group(0)}" - no AI or tool attribution')
    if EMAIL.search(text):
        problems.append("Personal data: email address present")
    m = DATE_PROMISE.search(plain(text))
    if m:
        problems.append(f'Date promise: "{m.group(0)}" - only include dates the user gave')
    for em in ENV_MENTION.finditer(plain(text)):
        name = em.group(1).lower()
        if name not in ENVIRONMENTS and name not in {"all", "every", "each", "the", "this", "that", "other", "lower", "non-prod", "nonprod", "same", "any"}:
            problems.append(f'Environment: "{em.group(1)}" is not a known environment')
    problems += sensitive_data(plain(text))
    return problems


def main():
    if os.environ.get("CPP_HOOKS_DISABLE") == "1":
        sys.exit(0)
    try:
        data = json.load(sys.stdin)
    except ValueError:
        sys.exit(0)
    if data.get("tool_name") != "Bash":
        sys.exit(0)
    cmd = (data.get("tool_input") or {}).get("command") or ""
    if "twg" not in cmd or "jira" not in cmd:
        sys.exit(0)
    try:
        tokens = shlex.split(cmd, comments=False)
    except ValueError:
        tokens = cmd.split()
    start = find_twg(tokens)
    if start is None:
        sys.exit(0)
    rest = tokens[start:]
    sub = rest[0] if rest else ""
    if sub in ("-h", "--help") or "--help" in rest or "-h" in rest:
        sys.exit(0)

    m = mode()
    if sub == "comment":
        csub = rest[1] if len(rest) > 1 else ""
        op = f"comment {csub}".strip()
        if csub in COMMENT_FORBIDDEN:
            reason = (f"[guard-jira] {op} {COMMENT_FORBIDDEN[csub]}. Team rule: Jira is create-only.")
            decision = "deny" if m == "block" else "ask"
            emit(decision, reason + ("" if m == "block" else " Approve only if you asked for this explicitly."))
        if csub != "create":
            sys.exit(0)
        problems = check_text(flag(rest, "--body"), "comment")
    elif sub in FORBIDDEN:
        op = sub
        reason = f"[guard-jira] {op} {FORBIDDEN[sub]}. Team rule: Jira is create-only."
        decision = "deny" if m == "block" else "ask"
        emit(decision, reason + ("" if m == "block" else " Approve only if you asked for this explicitly."))
    elif sub == "create":
        op = "create"
        problems = []
        summary = flag(rest, "--summary") or ""
        if not summary.strip():
            problems.append("Template: --summary is missing")
        elif len(summary) > 120:
            problems.append(f"Length: summary is {len(summary)} characters (limit 120)")
        problems += check_text(flag(rest, "--description"), "description")
    else:
        sys.exit(0)  # read-only or not text-changing

    if problems:
        decision = "deny" if m == "block" else "ask"
        lines = "\n".join(f"  - {p}" for p in problems)
        emit(decision, f"[guard-jira] {op}: {len(problems)} problem(s) ({m} mode)\n{lines}")
    emit("ask", f"[guard-jira] {op}: passed checks. Review the text before approving.")


if __name__ == "__main__":
    main()
