#!/usr/bin/env bash
# Enforce the HMCTS SDLC pipeline human gates.
#
# The gates used to exist only as prose ("Halt at every human gate") in CLAUDE.md
# and in each agent file. Prose loses: it competes with a live user request, and
# with whatever other SDD framework (superpowers, BMAD, Spec-Kit) is also loaded.
# A PreToolUse hook exiting 2 is not an instruction — the tool call does not happen.
#
# Modes (selected from hook_event_name on stdin):
#   PreToolUse       block Task / Agent / Write / Edit / MultiEdit / Bash calls that
#                    would enter an ungated stage, and any call that would change
#                    gate state (only the user does that, via /gate). Paths are
#                    resolved before matching; Bash commands that name a gated path,
#                    the recorder or the state dir fail closed unless plainly read-only.
#   UserPromptSubmit inject current gate state into context (non-blocking)
#
# Gate state is written by record-gate.sh, which /gate runs by command expansion
# before the prompt reaches the model; this script only reads it.
#
# Deliberately does NOT honour CPP_HOOKS_DISABLE — a gate that the assistant can
# be talked into disabling is not a gate. The only escape hatch is
# CPP_GATES_OVERRIDE=1, and every use of it is appended to a local audit log
# (overrides.jsonl) so bypasses are auditable rather than silent.

set -uo pipefail

STAGES="requirements architecture user-story test-specs code code-review build-test deploy-sandbox"
HUMAN_GATES="requirements architecture user-story test-specs code-review deploy-sandbox"

input="$(cat)"

# Fail open if jq is missing — blocking every tool call on a tooling gap would be
# worse than the gap. jq is a documented prerequisite; warn loudly and continue.
if ! command -v jq >/dev/null 2>&1; then
  echo "HOOK WARNING: jq not installed — SDLC gate enforcement is INACTIVE. Install with: brew install jq" >&2
  exit 0
fi

# First 16 hex characters of the SHA-1 of stdin, from whichever hasher the host has
# (shasum, sha1sum, openssl — all give the same digest, so the key does not depend on
# which one ran). Prints nothing and fails if none works: an empty key would put every
# repo and branch in one shared state file, so callers must never build one from that.
sha_key() {
  local data h
  data="$(cat)"
  h="$(printf '%s' "$data" | shasum 2>/dev/null | cut -c1-16)"
  [[ "$h" =~ ^[0-9a-f]{16}$ ]] || h="$(printf '%s' "$data" | sha1sum 2>/dev/null | cut -c1-16)"
  [[ "$h" =~ ^[0-9a-f]{16}$ ]] || h="$(printf '%s' "$data" | openssl dgst -sha1 -r 2>/dev/null | cut -c1-16)"
  [[ "$h" =~ ^[0-9a-f]{16}$ ]] || return 1
  printf '%s\n' "$h"
}

# Same policy as jq: without a hasher there is no way to tell one repo's gate state
# from another's, so say so and stand down rather than read the wrong state.
if ! printf 'probe' | sha_key >/dev/null; then
  echo "HOOK WARNING: no SHA-1 tool (shasum, sha1sum or openssl) — SDLC gate enforcement is INACTIVE. Install one of them." >&2
  exit 0
fi

event="$(jq -r '.hook_event_name // empty' <<<"$input" 2>/dev/null)"
tool="$(jq -r '.tool_name // empty' <<<"$input" 2>/dev/null)"

STATE_DIR="${CPP_HARNESS_STATE_DIR:-$HOME/.cpp-harness}"
GATE_DIR="$STATE_DIR/gates"

# Where a write to a path really lands, like `realpath -m`: walk it one component
# at a time from /, following every symlink (including a dangling one, and the
# last component, which a write would follow too), and fold . / .. / // as the
# kernel does. Relative paths resolve against $2 (or $PWD, which follows the Bash
# tool's working directory). Pure bash 3.2 (macOS has no realpath -m).
canon_path() {
  local p="$1" out="/" part next target i=0 hops=0
  local -a parts=() tparts=()
  [[ "$p" == /* ]] || p="${2:-$PWD}/$p"
  IFS=/ read -r -a parts <<<"$p"
  while (( i < ${#parts[@]} )); do
    part="${parts[i]}"; i=$((i + 1))
    case "$part" in
      ""|.) continue ;;
      ..)   out="${out%/*}"; [[ -z "$out" ]] && out="/"; continue ;;
    esac
    next="${out%/}/$part"
    if [[ -L "$next" ]] && (( hops++ < 40 )); then
      target="$(readlink "$next")"
      [[ "$target" == /* ]] || target="${out%/}/$target"
      IFS=/ read -r -a tparts <<<"$target"
      parts=(${tparts[@]+"${tparts[@]}"} ${parts[@]+"${parts[@]:i}"})
      i=0; out="/"
      continue
    fi
    out="$next"
  done
  printf '%s\n' "$out"
}

STATE_CANON="$(canon_path "$STATE_DIR")"

# Gate state is keyed by repo + branch; record-gate.sh derives the same key.
use_repo() {
  repo_root="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null || true)"
  [[ -z "$repo_root" ]] && repo_root="$1"
  # symbolic-ref (not rev-parse --abbrev-ref) so an unborn branch resolves cleanly
  # instead of printing "HEAD" and exiting non-zero.
  branch="$(git -C "$repo_root" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  [[ -z "$branch" ]] && branch="$(git -C "$repo_root" rev-parse --short HEAD 2>/dev/null || true)"
  [[ -z "$branch" ]] && branch="-"
  key="$(printf '%s|%s' "$repo_root" "$branch" | sha_key)"
  STATE_FILE="$GATE_DIR/$key.json"
}
use_repo "$PWD"

stage_index() {
  local want="$1" i=0 st
  for st in $STAGES; do
    i=$((i + 1))
    [[ "$st" == "$want" ]] && { echo "$i"; return 0; }
  done
  echo 0
}

gate_status() {
  [[ -f "$STATE_FILE" ]] || { echo "pending"; return 0; }
  jq -r --arg s "$1" '.gates[$s] // "pending"' "$STATE_FILE" 2>/dev/null || echo "pending"
}

# Pipeline stage a docs/pipeline/ artefact belongs to; prints nothing for any other path.
# Match on the docs/pipeline/... suffix rather than stripping $repo_root: on macOS the
# repo root resolves through /private/var while tool_input carries /var, and a failed
# prefix strip would silently un-gate every artefact write.
artefact_stage() {
  local rel
  case "$1" in
    */docs/pipeline/*) rel="docs/pipeline/${1##*/docs/pipeline/}" ;;
    docs/pipeline/*)   rel="$1" ;;
    *)                 return 0 ;;
  esac
  case "$rel" in
    docs/pipeline/requirements.md)   echo "requirements" ;;
    docs/pipeline/adrs/*)            echo "architecture" ;;
    docs/pipeline/user-stories/*)    echo "user-story" ;;
    docs/pipeline/test-specs/*)      echo "test-specs" ;;
    docs/pipeline/deploy-notes.md)   echo "deploy-sandbox" ;;
  esac
}

# Shell metacharacters that make a command more than one plain command.
has_shell_syntax() {
  [[ "$1" == *[\;\&\<\>\`\$\(\)\{\}\\]* || "$1" == *$'\n'* ]]
}

# True only for a pipeline of commands that cannot write files: no redirects,
# substitutions, separators, groups or escapes, and every stage on a short
# allowlist. Everything else counts as a possible write — the Bash checks below
# fail closed on it.
is_read_only() {
  local seg w1 rest
  has_shell_syntax "$1" && return 1
  while IFS= read -r seg; do
    read -r w1 rest <<<"$seg"
    case "$w1" in
      cat|head|tail|wc|ls|grep|diff|cmp|stat|file) ;;
      # Not git: add/status/diff/show can run configured programs (filters,
      # textconv, fsmonitor, hooks), so no git subcommand is plainly read-only.
      *) return 1 ;;
    esac
  done < <(tr '|' '\n' <<<"$1")
  return 0
}

# `record-gate.sh`, `record-gate.sh --status` or `... status`, run on its own.
STATUS_RE='^[[:space:]]*((ba)?sh[[:space:]]+)?"?[^[:space:]"]*record-gate\.sh"?([[:space:]]+(--status|status))?[[:space:]]*$'
is_status_call() { ! has_shell_syntax "$1" && [[ "$1" != *"|"* && "$1" =~ $STATUS_RE ]]; }

# A leading ~ and $VAR / ${VAR} replaced from this hook's environment (HOME,
# CLAUDE_PLUGIN_ROOT, ...). No eval: a variable the command sets itself stays unknown
# and expands to nothing.
expand_env() {
  local w="$1" name
  case "$w" in \~|\~/*) w="$HOME${w#\~}" ;; esac
  while [[ "$w" =~ ^(.*)\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?(.*)$ ]]; do
    name="${BASH_REMATCH[2]}"
    w="${BASH_REMATCH[1]}${!name:-}${BASH_REMATCH[3]}"
  done
  printf '%s\n' "$w"
}

# True when command $1 (quotes and backslashes already removed) names the recorder.
# Matched by name, not by anything that ends in gate.sh: aggregate.sh and
# quality-gate.sh are other people's scripts. Three ways to name it:
#   - the text record-gate.sh itself;
#   - a glob word (rec*-gate.sh, hooks/*) that expands to it, tried from the working
#     directory and from each directory the command cd's into;
#   - a word whose file name is built by the shell around gate.sh (rec{ord,}-gate.sh,
#     rec$(echo ord)-gate.sh), which cannot be resolved here and so fails closed.
names_recorder() {
  local flat="$1" w base cur="$PWD" prev="" m d pat
  local -a words=() dirs=("$PWD")
  [[ "$flat" == *record-gate.sh* ]] && return 0
  [[ "$flat" == *gate.sh* || "$flat" == *[\*\?\[]* ]] || return 1
  read -r -d '' -a words < <(printf '%s' "$flat" | tr '\n' ' ') || true
  for w in ${words[@]+"${words[@]}"}; do
    base="${w##*/}"
    [[ "$base" == *gate.sh* && "$base" == *[\{\}\$\`\(\)]* ]] && return 0
  done
  [[ "$flat" == *[\*\?\[]* ]] || return 1
  words=()
  # shellcheck disable=SC2016  # the backtick is a literal character to split on
  read -r -d '' -a words < <(printf '%s' "$flat" | tr '\n;|&<>()`=' '          ') || true
  for w in ${words[@]+"${words[@]}"}; do
    if [[ "$prev" == "cd" || "$prev" == "pushd" ]] && [[ "$w" != -* ]]; then
      cur="$(canon_path "$(expand_env "$w")" "$cur")"
      dirs+=("$cur")
    fi
    prev="$w"
  done
  for w in ${words[@]+"${words[@]}"}; do
    [[ "$w" == *[\*\?\[]* ]] || continue
    w="$(expand_env "$w")"
    for d in "${dirs[@]}"; do
      if [[ "$w" == /* ]]; then pat="$w"; else pat="$d/$w"; fi
      while IFS= read -r m; do
        [[ "${m##*/}" == "record-gate.sh" ]] && return 0
      done < <(compgen -G "$pat" 2>/dev/null)
      [[ "$w" == /* ]] && break
    done
  done
  return 1
}

# True when path $1 is the pipeline directory itself, or a child of it whose name
# the shell has still to work out (a glob, a brace list, a variable): a command
# aimed there can land on any artefact, so no single stage describes it.
is_whole_pipeline() {
  local child
  case "$1" in
    docs/pipeline|*/docs/pipeline) return 0 ;;
    docs/pipeline/*|*/docs/pipeline/*) child="${1##*docs/pipeline/}"; child="${child%%/*}" ;;
    *) return 1 ;;
  esac
  [[ "$child" == *[\*\?\[\{\$]* ]]
}

# A command that cannot put an artefact in the working tree even when it names the
# whole directory: one plain command, no shell syntax or pipe, that is `mkdir` or a
# git subcommand that only reads the tree or writes the index. Sets $dir_harmless.
dir_harmless=""
set_dir_harmless() {
  local w1 w2 _
  dir_harmless=""
  has_shell_syntax "$1" && return 0
  [[ "$1" == *"|"* ]] && return 0
  read -r w1 w2 _ <<<"$1"
  case "$w1" in
    mkdir) dir_harmless=1 ;;
    git) case "$w2" in add|status|diff|log|commit) dir_harmless=1 ;; esac ;;
  esac
  return 0
}

# The stage a shell command touching path $1 has to be open for. A named artefact
# path maps to its own stage. The whole directory maps to the last stage, so every
# human gate must be open: `cp -r gen/. docs/pipeline/`, `unzip -d docs/pipeline`
# and `git checkout x -- docs/pipeline` can write any artefact in it.
# $2, when given, is the path as written: a variable in it may have expanded to
# nothing in $1, and the child it stood for is still unknown.
shell_stage() {
  local s=""
  if [[ -z "$dir_harmless" ]] && { is_whole_pipeline "$1" || is_whole_pipeline "${2:-}"; }; then
    s="deploy-sandbox"
  else
    s="$(artefact_stage "$1")"; [[ -z "$s" ]] && s="$(artefact_stage "$1/")"
  fi
  printf '%s\n' "$s"
}

# Raise $stage to the latest pipeline stage path $1 belongs to.
best=0
consider() {
  local s si
  s="$(shell_stage "$1" "${3:-}")"
  [[ -z "$s" ]] && return 0
  si="$(stage_index "$s")"
  (( si > best )) && { best="$si"; stage="$s"; what="$2"; }
  return 0
}

# Directories a command may be running in: where it starts, plus every `cd`/`pushd`
# target in turn. Sets CMD_DIRS. A relative path is resolved against each of them.
cmd_dirs() {
  local cur="$PWD" prev="" w
  local -a words=()
  CMD_DIRS=("$PWD")
  # shellcheck disable=SC2016  # the backtick is a literal character to split on
  read -r -d '' -a words < <(printf '%s' "$1" | tr '\n;|&<>()`=' '          ') || true
  for w in ${words[@]+"${words[@]}"}; do
    if [[ "$prev" == "cd" || "$prev" == "pushd" ]] && [[ "$w" != -* ]]; then
      cur="$(canon_path "$(expand_env "$w")" "$cur")"
      CMD_DIRS+=("$cur")
    fi
    prev="$w"
  done
}

# The repo a path lands in: the git top level of its nearest existing directory.
# Prints nothing when that is not inside a repo.
repo_of() {
  local dir="$1"
  until [[ -d "$dir" ]]; do dir="${dir%/*}"; [[ -z "$dir" ]] && dir="/"; done
  git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true
}

# Human gates before $stage that are not approved, read from the current STATE_FILE.
# Sets $blockers and $first_blocker.
unsatisfied_gates() {
  local target g gi st
  target="$(stage_index "$stage")"
  blockers=""; first_blocker=""
  for g in $HUMAN_GATES; do
    gi="$(stage_index "$g")"
    (( gi >= target )) && continue
    st="$(gate_status "$g")"
    [[ "$st" == "approved" || "$st" == "skipped" ]] && continue
    blockers="$blockers $g=$st"
    [[ -z "$first_blocker" ]] && first_blocker="$g"
  done
  return 0
}

# Only the user changes gate state. This check runs whatever the gate state and
# ignores CPP_GATES_OVERRIDE: the override opens a stage, it never forges a gate.
block_forgery() {
  cat >&2 <<EOF
BLOCKED: only the user changes HMCTS SDLC gate state.

Requested: $1

Gate decisions are recorded when the user types /gate <decision> <stage>. That command
is user-only and runs the recorder before the prompt reaches you. Do not run
record-gate.sh, and do not touch $STATE_DIR. Stop, present the last completed
artefact for review, and ask the user to run /gate.
EOF
  exit 2
}

# --- UserPromptSubmit: keep gate state in front of the model every turn --------
# Survives context compaction, which is where mid-session gate drift comes from.
if [[ "$event" == "UserPromptSubmit" ]]; then
  [[ -f "$STATE_FILE" || -d "$repo_root/docs/pipeline" ]] || exit 0
  summary=""; locked=""
  for g in $HUMAN_GATES; do
    st="$(gate_status "$g")"
    summary="$summary $g=$st"
    [[ "$st" == "approved" || "$st" == "skipped" ]] || locked="$locked $g"
  done
  echo "[HMCTS SDLC pipeline gates]${summary}"
  if [[ -n "$locked" ]]; then
    echo "Unapproved human gates:${locked}. Stages after the first of these are blocked by hook and must not be attempted (the first one's own stage may run). Ask the user to review, then to run /gate approve <stage>."
  fi
  exit 0
fi

[[ "$event" == "PreToolUse" ]] || exit 0

# --- Work out which pipeline stage this tool call is trying to enter ----------
stage=""; what=""; names_artefact=""

case "$tool" in
  Task|Agent)
    agent="$(jq -r '.tool_input.subagent_type // empty' <<<"$input" 2>/dev/null)"
    # Installed as a plugin, agents are addressed <plugin>:<agent>
    # (hmcts-sdlc-orchestrator:story-writer). Gate this plugin's agents and bare
    # names only: another plugin's agent that happens to share a name
    # (pr-review-toolkit:code-reviewer, superpowers:code-reviewer) is not a
    # pipeline stage.
    case "$agent" in
      hmcts-sdlc-orchestrator:*) bare="${agent#hmcts-sdlc-orchestrator:}" ;;
      *:*)                       exit 0 ;;
      *)                         bare="$agent" ;;
    esac
    case "$bare" in
      requirements-analyst)   stage="requirements" ;;
      architecture-designer)  stage="architecture" ;;
      story-writer)           stage="user-story" ;;
      test-engineer)          stage="test-specs" ;;
      implementation)         stage="code" ;;
      code-reviewer)          stage="code-review" ;;
      ci-orchestrator)        stage="build-test" ;;
      deployer)               stage="deploy-sandbox" ;;
      *)                      exit 0 ;;   # research, doc-generator, etc. are not gated
    esac
    what="the $agent agent"
    ;;
  Write|Edit|MultiEdit)
    # Gate the artefact path too, not just the agent. Skipping the subagent and
    # writing docs/pipeline/user-stories/*.md directly is the hole that actually
    # gets used in practice.
    file="$(jq -r '.tool_input.file_path // empty' <<<"$input" 2>/dev/null)"
    [[ -z "$file" ]] && exit 0
    real="$(canon_path "$file")"
    case "$real/" in
      "$STATE_CANON"/*|*/.cpp-harness/*) block_forgery "$tool on $file" ;;
    esac
    stage="$(artefact_stage "$real")"
    [[ -z "$stage" ]] && exit 0
    # Gate on the repo the artefact lands in, not the one the session sits in.
    top="$(repo_of "$real")"
    [[ -n "$top" ]] && use_repo "$top"
    what="a $tool to docs/pipeline/${real##*/docs/pipeline/}"
    names_artefact=1
    ;;
  Bash)
    cmd="$(jq -r '.tool_input.command // empty' <<<"$input" 2>/dev/null)"
    [[ -z "$cmd" ]] && exit 0
    # Match names with quotes and backslashes removed, as the shell will: rec''ord,
    # r\ecord and docs/pipe"line" are the same words once quote removal runs.
    flat="${cmd//[\'\"\\]/}"
    # The recorder belongs to /gate. A command that names it (see names_recorder:
    # by name, by a glob that expands to it, or by a name the shell builds) is
    # allowed only when it is plainly read-only (cat, grep, ...) or the bare status
    # call. Matching executions instead would lose to `{ ...; }`, `xargs`, `nohup`
    # and friends.
    if names_recorder "$flat"; then
      is_read_only "$cmd" || is_status_call "$cmd" || block_forgery "Bash: $cmd"
    fi
    # Gate state itself: nothing the assistant runs needs to touch it, read or write.
    case "$flat" in
      *.cpp-harness*|*CPP_HARNESS_STATE_DIR*|*"$STATE_DIR"*|*"$STATE_CANON"*) block_forgery "Bash: $cmd" ;;
    esac
    # Artefact writes by shell. Fail closed: unless the command is plainly read-only,
    # gate it on the latest stage it names — a docs/pipeline/ path; an artefact
    # directory when the command mentions the pipeline or runs inside it; or the
    # directory it runs in.
    is_read_only "$cmd" && exit 0
    cwd_real="$(canon_path "$PWD")"
    # Each named path is gated on the repo it lands in, as Write is: a path in this
    # repo raises $stage here, a path in another repo is checked against that
    # repo's own gates below. Relative paths are tried from every directory the
    # command may be in (see cmd_dirs), so `cd ../other && echo > docs/pipeline/...`
    # is read against the other repo too.
    sess_root="$repo_root"
    o_tops=(); o_stages=(); o_whats=()
    # $rest is the command minus the paths that land wholly in other repos, so the
    # keyword checks below judge this repo on what is left, not on those paths.
    rest="$flat"
    cmd_dirs "$flat"
    set_dir_harmless "$cmd"
    # shellcheck disable=SC2016  # the backticks are literal characters in the pattern
    while IFS= read -r tok; do
      [[ -n "$tok" ]] || continue
      here=""
      for d in "${CMD_DIRS[@]}"; do
        real="$(canon_path "$(expand_env "$tok")" "$d")"
        top="$(repo_of "$real")"
        lbl="a shell command on $tok"
        { is_whole_pipeline "$real" || is_whole_pipeline "$tok"; } && lbl="a shell command on the whole pipeline directory ($tok), which can write any artefact; name the artefact path instead"
        if [[ -z "$top" || "$top" == "$sess_root" ]]; then
          here=1
          consider "$real" "$lbl" "$tok"
        else
          s="$(shell_stage "$real" "$tok")"
          [[ -n "$s" ]] && { o_tops+=("$top"); o_stages+=("$s"); o_whats+=("$lbl"); }
        fi
        [[ "$tok" == /* || "$tok" == \~* || "$tok" == \$* ]] && break
      done
      [[ -z "$here" ]] && rest="${rest//"$tok"/}"
    done < <(grep -oE '[^[:space:];|&<>()`=]*docs/pipeline[^[:space:];|&<>()`]*' <<<"$flat")
    [[ -n "$stage" ]] && names_artefact=1
    if [[ "$rest" == *pipeline* || "$cwd_real/" == */docs/pipeline/* ]]; then
      [[ "$rest" == *adrs* ]]         && consider "docs/pipeline/adrs/"           "a shell command on adrs/"
      [[ "$rest" == *user-stories* ]] && consider "docs/pipeline/user-stories/"   "a shell command on user-stories/"
      [[ "$rest" == *test-specs* ]]   && consider "docs/pipeline/test-specs/"     "a shell command on test-specs/"
      [[ "$rest" == *deploy-notes* ]] && consider "docs/pipeline/deploy-notes.md" "a shell command on deploy-notes.md"
    fi
    consider "$cwd_real" "a shell command run inside $cwd_real"
    # Another repo's artefact: if that repo's gates are not open, report that one.
    sess_stage="$stage"; sess_what="$what"; other_blocked=""
    for i in ${o_tops[@]+"${!o_tops[@]}"}; do
      use_repo "${o_tops[$i]}"; stage="${o_stages[$i]}"; what="${o_whats[$i]}"
      unsatisfied_gates
      [[ -n "$blockers" ]] && { other_blocked=1; names_artefact=1; break; }
    done
    if [[ -z "$other_blocked" ]]; then
      use_repo "$sess_root"; stage="$sess_stage"; what="$sess_what"
      [[ -z "$stage" ]] && exit 0
    fi
    ;;
  *) exit 0 ;;
esac

# --- Only repos that use the pipeline are gated ------------------------------
# The plugin is enabled per user, so this hook runs in every repo they open. A
# repo is in the pipeline when it has gate state or a docs/pipeline directory
# (the same test UserPromptSubmit uses above), or when the call itself names a
# docs/pipeline artefact: that write is what would create the directory, so
# letting it through would open every stage of a pipeline that is just starting.
# Anywhere else a missing state file means "not in the pipeline", not "all pending".
[[ -n "$names_artefact" || -f "$STATE_FILE" || -d "$repo_root/docs/pipeline" ]] || exit 0

# --- Check every human gate that precedes the requested stage ----------------
unsatisfied_gates

[[ -z "$blockers" ]] && exit 0

# --- Override: allowed, but recorded ----------------------------------------
if [[ "${CPP_GATES_OVERRIDE:-0}" == "1" ]]; then
  # Recorded to a gate-local audit log, deliberately not to any telemetry stream:
  # enforcement must not depend on measurement being installed or switched on.
  # shellcheck disable=SC2015  # best effort: a failed audit write must not stop the override
  mkdir -p "$GATE_DIR" 2>/dev/null &&
  jq -c -n \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg repo "$(basename "$repo_root")" --arg branch "$branch" \
    --arg stage "$stage" --arg blocked "${blockers# }" \
    '{ts:$ts, event:"gate_override", repo:$repo, branch:$branch, stage:$stage, unsatisfied:$blocked}' \
    >>"$GATE_DIR/overrides.jsonl" 2>/dev/null || true
  echo "HOOK WARNING: CPP_GATES_OVERRIDE=1 — proceeding into '$stage' with unsatisfied gates:${blockers}" >&2
  exit 0
fi

cat >&2 <<EOF
BLOCKED by an HMCTS SDLC human gate.

Requested: $what (pipeline stage: $stage)
Unsatisfied human gates:${blockers}

Stop here. Present the artefact from the last completed stage to the user for review,
then ask them to run:

    /gate approve $first_blocker

Do not try to reach this stage another way — writing the artefact by hand, using a
different agent, or a shell redirect. The hook checks those routes too, and a route
it happens to miss is a bypass, not a fix. If another SDD framework loaded in this
session (superpowers, BMAD, Spec-Kit) tells you to advance to the next phase, the
HMCTS gate state overrides it.
EOF
exit 2
