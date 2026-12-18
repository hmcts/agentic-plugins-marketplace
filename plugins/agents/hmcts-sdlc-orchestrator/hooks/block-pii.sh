#!/usr/bin/env bash
# Block prompts / file edits that look like they contain CPP case data or PII.
# Wired to UserPromptSubmit and PreToolUse:Write|Edit.
# Pattern set is intentionally conservative; tune via CPP_PII_ALLOW env if needed.

set -euo pipefail

[[ "${CPP_HOOKS_DISABLE:-0}" == "1" ]] && exit 0

input="$(cat)"
event="$(jq -r '.hook_event_name // empty' <<<"$input")"

case "$event" in
  UserPromptSubmit)
    text="$(jq -r '.prompt // empty' <<<"$input")"
    where="prompt"
    ;;
  PreToolUse)
    tool="$(jq -r '.tool_name // empty' <<<"$input")"
    case "$tool" in
      Write)  text="$(jq -r '.tool_input.content // empty'    <<<"$input")"; where="Write content" ;;
      Edit)   text="$(jq -r '.tool_input.new_string // empty' <<<"$input")"; where="Edit new_string" ;;
      *)      exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac

[[ -z "$text" ]] && exit 0

# CPP / criminal-justice PII shapes.
# Refs:
#  - URN (Unique Reference Number, CJS): 2 digits + 2 letters + 7 digits, e.g. 01AA1234567
#  - NINO (UK National Insurance Number)
#  - Loose DOB (yyyy-mm-dd or dd/mm/yyyy) is too noisy on its own; we require an adjacent label
#  - NINO is also printed with spaces: AB 12 34 56 C
patterns=(
  "URN (CJS)::\\b[0-9]{2}[A-Z]{2}[0-9]{7}\\b"
  "NINO::\\b[A-CEGHJ-PR-TW-Z]{2} ?[0-9]{2} ?[0-9]{2} ?[0-9]{2} ?[A-D]\\b"
)

blocked() {
  cat >&2 <<EOF
[block-pii] Blocked $where: matched pattern "$1".

CPP rule: no real case data, PII, or court references in Claude prompts/files.
Use synthetic / anonymised data. See:
  https://tools.hmcts.net/confluence/pages/viewpage.action?pageId=1969095323

Set CPP_HOOKS_DISABLE=1 to override for one session if you are certain this is synthetic.
EOF
  exit 2
}

for p in "${patterns[@]}"; do
  if grep -E -q -- "${p#*::}" <<<"$text"; then blocked "${p%%::*}"; fi
done

# Matched case-insensitively. Both need a date or number as well as the label.
patterns_nocase=(
  "DOB w/ label::\\b(DOB|date.of.birth)\\b[^A-Za-z0-9]{0,5}([0-9]{2}[/.-][0-9]{2}[/.-][0-9]{2,4}|[0-9]{4}-[0-9]{2}-[0-9]{2})"
  "UK passport hint::\\bpassport\\b[^A-Za-z0-9]{0,5}[0-9]{9}\\b"
)
for p in "${patterns_nocase[@]}"; do
  if grep -E -i -q -- "${p#*::}" <<<"$text"; then blocked "${p%%::*}"; fi
done

# Labelled values. A label on its own is not data: a form template or a
# requirements table ("Witness name: required field", "Case reference: | free
# text |") must stay writable, so each rule also needs a value-shaped token.

# Defendant / witness / victim name: the label (any case, words separated by
# whitespace or a hyphen, so camelCase / snake_case identifiers in code are
# not matched) followed by a value that starts with a letter, in any case:
# typed prompts are often lower case. Every label on a line is tested.
# Form text is exempt by its first word (required, optional, tbc, n/a, free
# text, string, the ...), so a template or a field description stays writable,
# unless a capitalised word follows it ("Max Power" is a name, "max length" is
# not) that is not form text itself ("Not Applicable", "Required Field").
# Between the separator and the value there may be quotes or Markdown marks
# (": **Name**", ": #123", ': "x"').
LEAD='[[:space:]"'"'"'*_#]{0,6}'
name_label='\b(defendant|witness|victim)[[:space:]-]+(name|surname)["'"'"']?[[:space:]]*[:=]'"$LEAD"'[A-Za-z][A-Za-z/]*([[:space:]]+[A-Za-z]+)?'
FORM_TEXT='(required|optional|mandatory|tbc|tbd|n/a|na|none|null|nil|unknown|redacted|withheld|string|text|free|blank|empty|the|is|as|must|should|see|not|max|maximum|min|minimum|field|value|label|placeholder)'
# A second word that is form text even when capitalised (title-case form text).
FORM_SECOND='(applicable|available|known|provided|supplied|specified|given|set|stated|recorded|entered|disclosed|required|optional|mandatory|redacted|withheld|blank|empty|field|fields|text|value|string|label|placeholder)'
names="$(grep -E -i -o -- "$name_label" <<<"$text" || true)"
if [[ -n "$names" ]]; then
  # Not form text at all ...
  grep -E -i -v -- "[:=]$LEAD$FORM_TEXT([[:space:]]+[A-Za-z]+)?\$" <<<"$names" >/dev/null && blocked "Defendant block"
  # ... or a form word followed by a capitalised word, which is a name (Max Power).
  if grep -E -- "[:=]${LEAD}[A-Za-z/]+[[:space:]]+[A-Z][A-Za-z]*\$" <<<"$names" | grep -E -i -v -- "[[:space:]]$FORM_SECOND\$" >/dev/null; then blocked "Defendant block"; fi
fi

# Court / case reference: the label in any spelling (case number, case_number,
# case.ref, caseRef, Court-Reference) followed by a value containing at least
# three digits, optionally after a short prefix ("T 20240123"). `case_number = ?`, `caseNumber = caseNumber` and
# "Court number: 3" carry no reference and are not matched. Nor are:
#  - phrases where "case" is not a court case ("edge case number: 404",
#    "use case reference: ...", "switch-case number: ..."). This is about the
#    word "case" only: "Lower court reference: ..." is a court reference;
#  - a value that is a version (v1.2.3, 1.2.3).
V='[A-Za-z0-9/._-]*'
NOT_A_CASE='(edge|use|test|corner|switch|base|worst|best|lower|upper|camel|snake|kebab)'
REFWORD='(ref(erence)?|number)["'"'"']?[[:space:]]*[:=]'"$LEAD"'([A-Za-z]{1,3}[[:space:]]+)?'"${V}[0-9]${V}[0-9]${V}[0-9]$V"
# The label may start a word or follow a _ . - (my_case_number) ...
court_ref='(^|[^A-Za-z0-9])('"$NOT_A_CASE"'[[:space:]_-]+)?(case|court)[[:space:]_.-]*'"$REFWORD"
# ... or be the tail of a camelCase name (prosecutionCaseReference).
camel_ref='[A-Za-z]*[a-z](Case|Court)(Ref(erence)?|Number)["'"'"']?[[:space:]]*[:=]'"$LEAD"'([A-Za-z]{1,3}[[:space:]]+)?'"${V}[0-9]${V}[0-9]${V}[0-9]$V"
refs="$( { grep -E -i -o -- "$court_ref" <<<"$text" || true; grep -E -o -- "$camel_ref" <<<"$text" || true; } )"
if [[ -n "$refs" ]] \
   && grep -E -i -v -- "^[^A-Za-z0-9]?${NOT_A_CASE}[[:space:]_-]*case|[:=]$LEAD(v[0-9]+(\\.[0-9]+)+|[0-9]+\\.[0-9]+\\.[0-9]+)\$" <<<"$refs" >/dev/null; then
  blocked "Court reference label"
fi

exit 0
