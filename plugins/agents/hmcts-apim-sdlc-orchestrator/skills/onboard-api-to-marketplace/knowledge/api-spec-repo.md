# Recipe: the API's spec repository (A2 and its administrators import)

`hmcts/api-cp-*`. Examples: api-cp-crime-prosecution-case-details #57 (sbox+demo), #58 (demo admin
import), #61 (prod); api-cp-crime-defendant-details #25 (sbox pin), #27 (demo), #28 (demo admin
import), #29 (prod).

## Files
- `infrastructure/<env>.tfvars` — one per environment: `sbox`, `preview`, `demo`, `prod`
- `infrastructure/apis.tf` — check, and add `api_description` if missing
- `infrastructure/imports.tf` — administrators group imports (Step 9)
- `.github/workflows/terraform-*.yaml` — read only; check how the matrix is built and whether prod
  applies on release

## Pre-check — workflow variables (per environment)
```bash
gh variable list --repo "hmcts/$SPEC_REPO" --json name --jq '.[].name' | sort
```
Must contain, for each `<ENV>` (upper case) being added: `AZURE_CLIENT_ID_<ENV>`,
`AZURE_SUBSCRIPTION_<ENV>`, `AZURE_SUBSCRIPTION_ID_<ENV>`. If any is missing, **stop**: the
workflow builds its matrix from the tfvars filenames, so adding the file without the variables
breaks the pipeline. Tell the user to set them and to make sure the repo is trusted by the DTS AMp
identities in `hmcts/azure-github-federation-config`.

## Detect
```bash
for e in sbox preview demo prod; do
  gh api "repos/hmcts/$SPEC_REPO/contents/infrastructure/$e.tfvars" --jq .content 2>/dev/null \
    | base64 -d | grep -q "entra_client_id *= *\"$AMP_API_ID_FOR_ENV\"" && echo "$e DONE" || echo "$e TODO"
done
```
A tfvars file that exists but pins a different `entra_client_id` (e.g. the old shared
`hmcts-api-marketplace` app) is TODO: repoint it.

## Change — `infrastructure/<env>.tfvars`
Copy the shape of the repo's existing sbox tfvars, then set:

```hcl
api_mgmt_rg   = "<resource group from environments.md>"
api_mgmt_name = "sps-api-mgmt-<env>"
apim_product = {
  name                          = "<product id>"
  subscription_required         = true
  subscriptions_limit           = 20
  approval_required             = false
  published                     = true
  product_access_control_groups = ["developers", "administrators", "guests"]
}
entra_tenant_id = "<directory id for env>"
entra_client_id = "<amp-api-<code> id in that directory>"   # bare GUID, not api://
apis = {
  <api key> = {
    openapi_spec_path = "../src/main/resources/openapi/openapi-spec.yml"
    display_name      = "<API title> (<code>)"
    path              = "amp/<code>"
    service_host      = "<producer host for env>"
    service_path      = "/<code>"
    revision          = "1"
    subscription_required = true
  }
}
```

Checks on `apis.tf` (fix in the same PR if wrong):
- The backend URL is composed as `https://<service_host><service_path>` → `https://<host>/<code>`.
- The API resource sets `subscription_required` (product alone is not enough).
- `api_description = try(local.api_specs[each.key].info.description, null)` is passed.
- The policy's validate-jwt pins `aud` = `entra_client_id`, `iss` =
  `https://login.microsoftonline.com/<tenant>/v2.0`, role `app.read`, and is unconditional.

Run `terraform fmt -check -recursive infrastructure` (re-align `=` after any edit).

## PR
- Branch: `onboard/<code>-apim` (prod alone: `onboard/<code>-apim-prod`)
- Title: `AMP-<n>: register <code> in APIM for <envs>`
- Body: What (product, API, path `amp/<code>`, backend `https://<host>/<code>`, audience per env with
  the external-entra-id PR), Why (A2), How to test (Terraform plan per env; after apply,
  `/developer/apis` on the portal lists it), and a warning that the first apply will fail on the
  administrators group and needs the import PR.

## Administrators import (Step 9)
After the first apply of a new product fails with "already exists", add for each env:

```hcl
import {
  to = <resource address from the error>
  id = "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ApiManagement/service/sps-api-mgmt-<env>/products/<product id>/groups/administrators"
}
```
Follow the existing pattern in `imports.tf` (it may be keyed by APIM instance). Branch
`onboard/<code>-apim-admin-import`.
