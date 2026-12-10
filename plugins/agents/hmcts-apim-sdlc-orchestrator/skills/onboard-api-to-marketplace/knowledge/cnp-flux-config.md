# Recipe: hmcts/cnp-flux-config (B4)

Default branch: `master`. Examples: #48867 (pcd sbox+demo), #48951 (dl sbox+demo); prod:
#49028 (blanks), #49030 (values), #49211 (correction), #49101 (prod Try It Now to ENTRA).

## Files (every environment amp-try-it-now runs in: sbox, demo, aat, prod — not preview)
- `apps/amp/amp-try-it-now/<env>.yaml` — `AUTH_AUDIENCE_<CODE>`
- `apps/amp/amp-marketplace/<env>.yaml` — `ENTRA_RESOURCE_APP_ID_<CODE>`

Both carry the same value: the **B1** (`amp-api-try-<code>`) client id for that environment's
directory (aat uses demo's stg ids). Never the A1 id — the marketplace would grant on the wrong
app and Try It Now would refuse the token on its audience.

**Every ENTRA environment before B2, not only the chosen ones.** amp-try-it-now runs one image
everywhere and Flux rolls each `master` merge out to prod too, so a registered API without its
`AUTH_AUDIENCE_<CODE>` stops that environment's pods starting. Wherever the directory's apps don't
exist yet (prod before its own Entra PR; demo and aat if stg wasn't done), set the fail-closed
placeholder (no token carries it) in its own PR, and replace it after Step 3 in that directory:

```yaml
        # Placeholder until amp-api-try-<code> exists in <env> (hmcts/external-entra-id#<n>). No token carries
        # this audience, so <code> calls in <env> fail closed; <code> is not published in <env> APIM yet.
        AUTH_AUDIENCE_<CODE>: "00000000-0000-0000-0000-000000000000"
```
Example: #49615 (pcr, prod). Leave `ENTRA_RESOURCE_APP_ID_<CODE>` out of that environment until the
real id exists.

## Pre-check (per env)
`apps/amp/amp-try-it-now/<env>.yaml` must already have `AUTH_KEY_SOURCE: "ENTRA"` and
`AUTH_TENANT_ID`. If not, **stop** and report: switching an environment to ENTRA is its own change.

## Detect
```bash
for e in sbox demo aat prod; do
  f="apps/amp/amp-try-it-now/$e.yaml"
  y=$(set -o pipefail; gh api "repos/hmcts/cnp-flux-config/contents/$f?ref=master" --jq .content | base64 -d) \
    && [ -n "$y" ] || { echo "$e fetch failed — stop"; exit 1; }
  v=$(echo "$y" | sed -n "s/^ *AUTH_AUDIENCE_$CODE_U: *\"\([^\"]*\)\".*/\1/p")
  case "$v" in
    "") echo "$e TODO" ;;
    00000000-0000-0000-0000-000000000000) echo "$e placeholder — TODO" ;;
    *) echo "$e DONE ($v)" ;;
  esac
done
```

## Change
Append one line after the last existing `AUTH_AUDIENCE_*` (or `ENTRA_RESOURCE_APP_ID_*`) line in
the env block, before `keyVaults:`, matching indentation:

```yaml
        AUTH_AUDIENCE_<CODE>: "<amp-api-try-<code> id for env>"
```
```yaml
        ENTRA_RESOURCE_APP_ID_<CODE>: "<amp-api-try-<code> id for env>"
```

## Prod
Before writing the prod value, compare it with the `aud` the live `try-it-now-<code>` policy on
`sps-api-mgmt-prod` validates (once B3 has applied there). In the past the prod marketplace was
pointed at ids that did not match the gateway (#49211), so tokens were rejected with
"Your JWT token failed CNP validation". If they differ, stop and ask.

## PR
- Branch: `onboard/<code>-flux`
- Title: `AMP-<n>: add <code> Entra audience to try-it-now and marketplace`
- Body:
  ```
  What: AUTH_AUDIENCE_<CODE> (amp-try-it-now) and ENTRA_RESOURCE_APP_ID_<CODE> (amp-marketplace) in
  <envs>, set to amp-api-try-<code> from hmcts/external-entra-id#<n>: sbox <id>, demo <id>, prod <id>.

  Why: B4. Must merge before amp-try-it-now registers <code> — in the ENTRA realm the engine refuses
  to start without the audience. Until ENTRA_RESOURCE_APP_ID_<CODE> is set, a marketplace grant
  for <code> answers 503.

  How to test: after Flux reconciles, pods restart cleanly; once amp-try-it-now is applied,
  amp/try/<code>/… returns 200 with an amp-api-try-<code> token.
  ```
