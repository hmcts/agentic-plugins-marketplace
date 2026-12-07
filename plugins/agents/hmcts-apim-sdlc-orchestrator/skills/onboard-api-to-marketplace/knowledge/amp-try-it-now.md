# Recipe: hmcts/amp-try-it-now (B2, B3 and its administrators import)

Default branch: `master`. Examples: #32 (pcd), #36 (dl), #33/#37 (admin imports, response merge),
#39 (never set `name`), #43 (unique display names, `try_it_auth_headers`), #44 (prod), #52 (aat).

**Run only when the cnp-flux-config PR (B4) is on `master` for every environment where
amp-try-it-now runs with `AUTH_KEY_SOURCE: ENTRA` (sbox, demo, aat and prod today)** — not just the
ones being added. The image is shared and Flux deploys each `master` merge to all of them, prod
included; an environment without `AUTH_AUDIENCE_<CODE>` refuses to start. Check with:

```bash
for e in sbox demo aat prod; do
  f=$(set -o pipefail; gh api "repos/hmcts/cnp-flux-config/contents/apps/amp/amp-try-it-now/$e.yaml?ref=master" --jq .content | base64 -d) \
    && [ -n "$f" ] || { echo "$e fetch failed — stop"; exit 1; }
  echo "$f" | grep -q 'AUTH_KEY_SOURCE: "ENTRA"' || { echo "$e not ENTRA"; continue; }
  echo "$f" | grep -q "AUTH_AUDIENCE_$CODE_U:" && echo "$e OK" || echo "$e MISSING — stop"
done
```

## Files
- `src/main/resources/registry/apis.yaml`
- `src/main/resources/fixtures/<code>.json`
- `contracts/<code>-<slug>.openapi.yml`
- `src/test/java/uk/gov/hmcts/amp/tin/auth/EntraRealmConfigTest.java`
- `apim/<env>.tfvars` for each Try It Now env: `sbox`, `demo`, `aat` and `prod` (prod once its Entra apps exist)
- `apim/imports.tf` — later, Step 9

## Detect
```bash
gh api "repos/hmcts/amp-try-it-now/contents/src/main/resources/registry/apis.yaml?ref=master" \
  --jq .content | base64 -d | grep -q "shortCode: $CODE_L$" && echo "registry DONE" || echo "registry TODO"
for e in sbox demo aat prod; do
  gh api "repos/hmcts/amp-try-it-now/contents/apim/$e.tfvars?ref=master" --jq .content 2>/dev/null \
    | base64 -d | grep -q "path *= *\"amp/try/$CODE_L\"" && echo "$e DONE" || echo "$e TODO"
done
```

## Change 1 — registry
```yaml
- shortCode: <code>
  title: <API title>
  catalogueName: <spec repo name>
  productId: <product id>
  role: app.read
  audienceEnv: AUTH_AUDIENCE_<CODE>
  operations:
    - id: <operationId>
      method: GET
      path: /<path as in the spec, params named as in the spec>
```
One `operations` entry per operation in the spec.

## Change 2 — contract
Copy the spec at a **released tag** (ask which; list with `gh release list --repo hmcts/<spec repo>`):
```bash
gh api "/repos/hmcts/<spec repo>/contents/src/main/resources/openapi/openapi-spec.yml?ref=<tag>" \
  --jq '.content' | base64 -d > contracts/<code>-<slug>.openapi.yml
```
Prepend the same source header the other contracts have (source repo, tag, this command).
Then scan the `$ref`s:
- **File refs** (e.g. `./examples/*.yaml`) — APIM can't resolve them. Inline their content from the
  same tag, unchanged, and say so in the header (pcr #69).
- **Component refs** — `apim/apis.tf`'s merge must carry every `components` section used:
  `schemas`, `responses` (#37) and `parameters` (#69) today. Anything else (`headers`,
  `requestBodies`, …): extend the merge in the same PR, as #37 and #69 did.

## Change 3 — fixtures
`{"apiId":"<code>","scenarios":[…]}`, one scenario per case, built **only** from the spec's named
examples: active (200), restricted, not found (404), bad request (400). Use the repo's synthetic
reference style (`TIN-ACTIVE-01`, `TIN-NOMATCH-01`, `TIN-NOTFOUND-01`). Copy the field layout from
`fixtures/dl.json`. If the spec lacks an example for a case, stop and tell the user (checklist item 1).

## Change 4 — `EntraRealmConfigTest`
Add `.withProperty("AUTH_AUDIENCE_<CODE>", "api://<code>-resource-app")` and a matching
`registry.byShortCode("<code>")` assertion, following the existing codes.

## Change 5 — `apim/<env>.tfvars`
```hcl
apim_products = {
  <code> = {
    name                          = "try-it-now-<product id>"
    subscription_required         = true
    subscriptions_limit           = 20
    approval_required             = false
    published                     = true
    product_access_control_groups = ["developers", "administrators", "guests"]
  }
}
apis = {
  <code> = {
    openapi_spec_path     = "../contracts/try-it-now-sandbox.openapi.yml"
    expose_paths          = ["/scenarios"]
    merge_spec_path       = "../contracts/<code>-<slug>.openapi.yml"
    display_name          = "Try It Now — <API title>"
    path                  = "amp/try/<code>"
    service_url           = "https://<try it now host for env>/<code>"
    subscription_required = true
    # amp-api-try-<code>, created by hmcts/external-entra-id#<n>.
    entra_audience        = "<amp-api-try-<code> id for env>"
    required_roles        = ["app.read"]
    try_it_auth_headers   = true
  }
}
```
- Add as new keys inside the existing maps; don't create second `apim_products`/`apis` blocks.
- **Never set `name`** — it is derived as `try-it-now-<code>`, which the marketplace's portal link expects.
- `display_name` must be unique across the file.
- `entra_audience` is the B1 id, never A1.
- Try It Now hosts are in `environments.md`; aat reuses the stg ids.

## Validate
`./gradlew check` and `terraform fmt -check -recursive apim`.

## PR
- Branch: `onboard/<code>-try-it-now`
- Title: `Add the <code> sandbox`
- Body: a scenarios table (Request | Status | Example); per env, the product, path and audience with
  the external-entra-id PR; "Merged after" the cnp-flux-config PR (link); How to test `./gradlew check`;
  a warning that each env's first apply fails on the administrators group and needs the import PR.

## Administrators import (Step 9)
Under `administrators_product_group_ids` in `apim/imports.tf`, keyed by short code then APIM instance:
```hcl
"<code>" = {
  "sps-api-mgmt-aat"  = "…"
  "sps-api-mgmt-sbox" = "/subscriptions/<sub>/resourceGroups/rg-sps-platform-sbox/providers/Microsoft.ApiManagement/service/sps-api-mgmt-sbox/products/try-it-now-<product id>/groups/administrators"
  "sps-api-mgmt-demo" = "…"
  "sps-api-mgmt-prod" = "…"
}
```
Take each id from the failed apply's error (`gh run view <run> --repo hmcts/amp-try-it-now
--log-failed`); add only envs whose first apply has failed — sbox, demo **and aat** fail together
after B3. Expected plan per env: `1 to import, 2 to add` (the API policy and the product link the
failed apply never reached). Branch `onboard/<code>-try-it-now-admin-import`; example #78 (pcr).
