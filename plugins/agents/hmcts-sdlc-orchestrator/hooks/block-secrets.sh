#!/usr/bin/env bash
# Block prompts / file edits that contain likely secrets.
# Wired to UserPromptSubmit and PreToolUse:Write|Edit.
# Exit 2 + stderr -> Claude Code blocks the action and shows the reason.

set -euo pipefail

[[ "${CPP_HOOKS_DISABLE:-0}" == "1" ]] && exit 0

input="$(cat)"
event="$(jq -r '.hook_event_name // empty' <<<"$input")"
file=""

case "$event" in
  UserPromptSubmit)
    text="$(jq -r '.prompt // empty' <<<"$input")"
    where="prompt"
    ;;
  PreToolUse)
    tool="$(jq -r '.tool_name // empty' <<<"$input")"
    file="$(jq -r '.tool_input.file_path // empty' <<<"$input")"
    case "$tool" in
      Write)  text="$(jq -r '.tool_input.content // empty'    <<<"$input")"; where="Write content" ;;
      Edit)   text="$(jq -r '.tool_input.new_string // empty' <<<"$input")"; where="Edit new_string" ;;
      *)      exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac

[[ -z "$text" ]] && exit 0

# Patterns: secret-shaped strings we never want pasted.
# Each entry: "label::regex". Regexes are POSIX ERE: inside [...] use
# [[:space:]], not \s (which there means a literal backslash or 's').
# A bare Key Vault endpoint is allowed: the Key Vault starter recommended in
# azure-sdk-guide.md needs it in config, and it grants nothing without RBAC.
patterns=(
  "Azure Key Vault secret URI::[a-z0-9-]+\\.vault\\.azure\\.net(:[0-9]+)?/+secrets/"
  "Azure Storage key::AccountKey=[A-Za-z0-9+/=]{40,}"
  "Azure SharedAccessKey::SharedAccessKey=[A-Za-z0-9+/=]{20,}"
  "Azure SAS token::[?&]sig=[A-Za-z0-9%]{20,}"
  "Azure connection string::DefaultEndpointsProtocol=https;AccountName="
  "Azure SP secret env::AZURE_CLIENT_SECRET\\s*=\\s*\\S+"
  "Service principal password::--password[= ][A-Za-z0-9~._-]{16,}"
  "JWT::eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}"
  "Private key block::-----BEGIN (RSA |EC |OPENSSH |PGP |DSA )?PRIVATE KEY-----"
  "PEM certificate body::-----BEGIN CERTIFICATE-----"
  "Kubeconfig marker::client-certificate-data:|client-key-data:"
  "AWS access key::AKIA[0-9A-Z]{16}"
  "GitHub PAT::gh[pousr]_[A-Za-z0-9]{30,}"
  "GitHub fine-grained PAT::github_pat_[A-Za-z0-9_]{30,}"
  "Anthropic API key::sk-ant-[A-Za-z0-9_-]{20,}"
  "Atlassian API token::ATATT[A-Za-z0-9_=-]{20,}"
  "Entra client secret::(^|[^A-Za-z0-9_~.-])[A-Za-z0-9_.-]{3}[A-Za-z0-9]Q~[A-Za-z0-9_~.-]{31,}"
  "Slack token::xox[baprs]-[A-Za-z0-9-]{10,}"
)

blocked() {
  cat >&2 <<EOF
[block-secrets] Blocked $where: matched pattern "$1".

CPP rule: never paste secrets into Claude. See:
  https://tools.hmcts.net/confluence/pages/viewpage.action?pageId=1969095323

If this is a false positive, redact the value or set CPP_HOOKS_DISABLE=1 for this session.
EOF
  exit 2
}

for p in "${patterns[@]}"; do
  if grep -E -q -- "${p#*::}" <<<"$text"; then blocked "${p%%::*}"; fi
done

# Database URL with credentials: scheme://user:password@host. The password
# may contain a / and may start with digits (admin:12345/abc@db). Not
# credentials: a port, with or without a path, then a ?key= query that holds
# the @ (host:5432/db?user=a@b), and a password that is a whole ${NAME} / $VAR
# reference.
db_urls="$(grep -E -o -- '(postgres(ql)?|jdbc:postgresql|mysql|jdbc:mysql)://[^/@[:space:]:]+:[^@[:space:]]+@' <<<"$text" || true)"
if [[ -n "$db_urls" ]] && grep -E -v -- '://[^/@:]+:[0-9]{1,5}(/[^@?]*)?\?[A-Za-z_.-]+=|:(\$\{[A-Za-z_][A-Za-z0-9_.-]*\}|\$[A-Za-z_][A-Za-z0-9_]*)@$' <<<"$db_urls" >/dev/null; then
  blocked "DB connection w/ creds"
fi

# Password assignments, matched case-insensitively so PASSWORD / DB_PASSWORD
# are caught. Each candidate is then checked against the exemptions below.

# 1. Quoted value of 8+ characters: password = "..." / "password": "..."
#    Exempt only when the whole value is a reference, not a literal:
#      - one placeholder: "${NAME}", "{{ ... }}" or "${{ ... }}";
#      - one shell variable, all upper or all lower case: "$DB_PASSWORD";
#      - one command substitution: "$(cat /run/secrets/pw)";
#      - a stand-in: "<your-password>", "********", "${NAME:}", "@token@";
#      - a path with no digits ("/auth/reset-password");
#      - in a source file (.ts, .java, .py ...) or a UI label file only: a
#        key with no digits and at least one . / - _ separator, as in
#        resetPassword: 'reset-password', INVALID_PASSWORD = "error.invalid.password".
#        In config and in a prompt such a value ("correct-horse-battery") is
#        treated as a password;
#      - the key's own name: confirmPassword: 'confirmPassword';
#      - a sentence of words with no digits, but only in a UI label file
#        (under i18n / locales / translations / labels, or named
#        messages* / labels* / translations*): "confirmPassword": "Passwords
#        must match". Anywhere else, and in a prompt, a quoted run of plain
#        words is treated as a passphrase and blocked;
#      - a directory held in a key that is exactly PWD / OLDPWD / pwd:
#        PWD="/usr/local/app", "pwd": "~/x" (db_pwd and adminPwd are not exempt).
#    A secret that starts with $ or {, sits beside a placeholder
#    ("${USER}s3cret"), or is a ${NAME:default} default is still blocked.
Q="['\"]"; NQ="[^'\"]"   # a quote character / anything but a quote
VAR='\$[A-Z_][A-Z0-9_]*|\$[a-z_][a-z0-9_]*'
# Stand-ins that hold no secret: <your-password>, ********, ${NAME:} (empty
# default) and @maven.filter@ tokens. Only placeholder-like text counts:
# letters, with no digits or symbols inside the < > or @ @.
STANDIN='<[A-Za-z][A-Za-z _-]*>|\*+|\$\{[A-Za-z_][A-Za-z0-9_.-]*:\}|@[A-Za-z_]+([.-][A-Za-z_]+)*@'
quoted='[A-Za-z0-9_.-]*(password|passwd|pwd)'"$Q"'?[[:space:]]*[:=][[:space:]]*'"$Q$NQ"'{8,}'"$Q"
LABEL_FILE='/(i18n|l10n|locales?|lang|translations?|labels?)/|(^|/)(messages|labels|translations|i18n|locale|lang)([._-][^/]*)?\.(json|properties|ya?ml)$'
SOURCE_FILE='\.(ts|tsx|js|jsx|mjs|cjs|java|kt|kts|groovy|scala|py|rb|go|cs|php|html|njk|feature)$'
sentence=""; keyish=""; srcid=""
if [[ -n "$file" ]] && grep -E -i -q -- "$LABEL_FILE" <<<"$file"; then
  sentence='|[A-Za-z]+([ ][A-Za-z,.!?-]+)+'; keyish='|[A-Za-z]*[_./-][A-Za-z_./-]*'
fi
if [[ -n "$file" ]] && grep -E -i -q -- "$SOURCE_FILE" <<<"$file"; then
  keyish='|[A-Za-z]*[_./-][A-Za-z_./-]*'; srcid='|[A-Za-z_][A-Za-z0-9_]*'
fi
whole_reference='[:=][[:space:]]*'"$Q"'(\$\{[A-Za-z_][A-Za-z0-9_.-]*\}|\$?\{\{[^{}]*\}\}|'"$VAR"'|'"$STANDIN"'|\$\('"$NQ"'*\)|(/[A-Za-z_.-]+)+/?'"$keyish$sentence"')'"$Q"'$'
pwd_directory='^(old)?pwd'"$Q"'?[[:space:]]*[:=][[:space:]]*'"$Q"'[/~.]'
# Drop a candidate whose value is the key's own name (awk: no backreferences in ERE).
not_same_as_key() { awk '{ k = $0; sub(/["\047]?[ \t]*[:=].*$/, "", k); v = $0; sub(/^[^:=]*[:=][ \t]*["\047]/, "", v); sub(/["\047]$/, "", v); if (k != v) print }'; }
cands="$(grep -E -i -o -- "$quoted" <<<"$text" | grep -E -i -v -- "$pwd_directory" | not_same_as_key || true)"
if [[ -n "$cands" ]] && grep -E -v -- "$whole_reference" <<<"$cands" >/dev/null; then
  blocked "Generic password assignment"
fi

# 2. Unquoted value in config: `password: value` / `export DB_PASSWORD=value`
#    as the whole line (a trailing `# comment` is allowed). `pwd` is not a key
#    here: PWD and OLDPWD are shell variables holding a directory. Values
#    containing ; ( ) [ ] are code, not config, and are not matched.
#    Exempt when the value is not a literal secret (a trailing comma, as in an
#    object literal or an argument list, is allowed):
#      - a plain identifier with no digits (`password`, `db_password`); in a
#        source file, any single identifier (`password1`, `sha256_digest`);
#      - an attribute path (`self.password`, `process.env.DB_PW`, `args.pw1`);
#        also with TypeScript ?. and ! (`user?.password`, `form.password!`);
#      - a generic type with no digits (`FormControl<string>`);
#      - a variable reference ($DB_PASSWORD, $db_password), a ${NAME}
#        placeholder or a {{...}} / ${{...}} template expression;
#      - a stand-in (<your-password>, ********, ${NAME:}, @token@);
#      - a URL path with no digits (`reset-password: /auth/reset-password`)
#        or an http(s) URL with no user:password@ part;
#      - an expansion with an empty default or a required check
#        (`${PGPASSWORD:-}`, `${DB_PASSWORD:?}`).
#    The exemption is anchored to the key, so a : or = inside the value
#    cannot stand in for the separator.
unquoted='^[[:space:]]*(export[[:space:]]+)?[A-Za-z0-9_.-]*(password|passwd)[[:space:]]*[:=][[:space:]]*[^'"'\""'[:space:]][^][:space:];()]{7,}([[:space:]]+#.*)?[[:space:]]*$'
ID='[A-Za-z_][A-Za-z0-9_]*'
KEY='^[[:space:]]*(export[[:space:]]+)?[A-Za-z0-9_.-]*[Pp][Aa][Ss][Ss][Ww]([Oo][Rr])?[Dd]'
not_literal="$KEY"'[[:space:]]*[:=][[:space:]]*([A-Za-z_.]+'"$srcid"'|'"$ID"'!?(\??\.'"$ID"'!?)+|'"$ID"'(\.'"$ID"')*<[A-Za-z_.,|<>?]+>|'"$VAR"'|\$\{[A-Za-z_][A-Za-z0-9_.-]*(:?[-?])?\}|\$?\{\{[^{}]*\}\}|'"$STANDIN"'|https?://[^@[:space:]]+|(/[A-Za-z_.{}:-]+)+/?),?([[:space:]]+#.*)?[[:space:]]*$'
cands="$(grep -E -i -- "$unquoted" <<<"$text" || true)"
if [[ -n "$cands" ]] && grep -E -v -- "$not_literal" <<<"$cands" >/dev/null; then
  blocked "Unquoted password in config"
fi

exit 0
