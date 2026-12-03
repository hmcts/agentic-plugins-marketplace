# Recipe: hmcts/external-entra-id (A1, B1, A4)

Default branch: `main`. Examples: #48 (pcd sbox+stg), #52 (dl sbox+stg), #50/#53 (prod).

## Files
- `tenants/sbox/config/apps.yaml` — for sbox and preview
- `tenants/stg/config/apps.yaml` — for demo (and aat)
- `tenants/prod/config/apps.yaml` — for prod

Include only the tenants the chosen environments need. Prod may go in the same PR or its own;
ask the user (past practice: separate PR).

## Detect (idempotency)
```bash
for t in sbox stg prod; do
  f=$(gh api "repos/hmcts/external-entra-id/contents/tenants/$t/config/apps.yaml?ref=main" --jq .content | base64 -d)
  # Match the application declarations only ("- name:"), not "resource_app_name:" grants.
  api=$(echo "$f" | grep -cE "^\s*- name: \"amp-api-$CODE_L\"$")
  try=$(echo "$f" | grep -cE "^\s*- name: \"amp-api-try-$CODE_L\"$")
  echo "$t apps: amp-api=$api amp-api-try=$try"      # DONE when both are 1
  if [ "$t" != prod ]; then                           # prod has no test client
    echo "$f" | grep -cE "^\s*- resource_app_name: \"amp-api(-try)?-$CODE_L\"$" | sed "s/^/$t test-client grants: /"   # DONE when 2
  fi
done
gh pr list --repo hmcts/external-entra-id --head "onboard/$CODE_L-entra" --state all
```

## Change 1 — two resource apps per tenant
Insert after the last existing `amp-api-try-*` application block (anchor: that block's last line,
asserted exactly once). Keep the indentation of the surrounding list.

```yaml
  - name: "amp-api-<code>"
    sign_in_audience: "AzureADMyOrg"
    app_roles:
      - value: "app.read"
        display_name: "app.read"
        description: "Read access to <API title> (<code>)"
        allowed_member_types: ["Application"]

  - name: "amp-api-try-<code>"
    sign_in_audience: "AzureADMyOrg"
    app_roles:
      - value: "app.read"
        display_name: "app.read"
        description: "Read access to Try it now <API title> (try-<code>)"
        allowed_member_types: ["Application"]
```

No `identifier_uris`, no `secret_validity`, no secret readers: consumers use the client id (bare
GUID) as the audience, and these apps have no secret.

## Change 2 — test-client grants (sbox and stg only; prod has no test client)
Under the `amp-test-external-client` application's `custom_api_permissions`, append:

```yaml
      - resource_app_name: "amp-api-<code>"
        application_permissions: ["app.read"]
      - resource_app_name: "amp-api-try-<code>"
        application_permissions: ["app.read"]
```

## Validate
```bash
make validate-config TENANT=sbox
make validate-config TENANT=stg
make validate-config TENANT=prod
```
(`TENANT` defaults to sbox, so pass it explicitly.)

## PR
- Branch: `onboard/<code>-entra` (prod alone: `onboard/<code>-entra-prod`)
- Title: `AMP: register amp-api-<code> and amp-api-try-<code> in <sbox, demo[, prod]>`
- Body:
  ```
  Registers the Entra resource apps for <API title> (<code>): amp-api-<code> for the API (A1) and
  amp-api-try-<code> for its Try It Now sandbox (B1), each with the app.read role. In sbox and stg,
  grants amp-test-external-client app.read on both (A4), for the Bruno collection and end-to-end checks.

  Mirrors #52 (dl).

  Needed by: the spec repo's APIM policy, the producer's token trust, amp-try-it-now, cnp-flux-config
  and the Bruno collection — all pin these client ids.

  How to test: the plan shows two new applications per tenant, and two role assignments on
  amp-test-external-client in sbox and stg. `make validate-config TENANT=<t>` passes.
  ```

## After apply
Collect the ids (see `environments.md` → Reading client ids) and confirm them with the user. Record
them in the run's status output as:

| Directory | amp-api-<code> | amp-api-try-<code> |
|---|---|---|
| sbox | … | … |
| stg | … | … |
| prod | … | … |
