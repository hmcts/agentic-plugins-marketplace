# Recipe: the API's spec repository (A2 and its administrators import)

`hmcts/api-cp-*`. Examples: api-cp-crime-prosecution-case-details #57 (sbox+demo), #58 (demo admin
import), #61 (prod); api-cp-crime-defendant-details #25 (sbox pin), #27 (demo), #28 (demo admin
import), #29 (prod).

## Files
- `infrastructure/<env>.tfvars` — one per environment: `sbox`, `preview`, `demo`, `aat`, `prod`
  (aat example: api-cp-crime-schedulingandlisting-courtschedule `amp/infrastructure/aat.tfvars`)
- `infrastructure/apis.tf` — check, and add `api_description` if missing
- `infrastructure/imports.tf` — administrators group imports (Step 9)
- `.github/workflows/terraform-*.yaml` — read only; check how the matrix is built and whether prod
  applies on release

## Pre-check — workflow variables (per environment)
```bash
gh variable list --repo "hmcts/$SPEC_REPO" --json name --jq '.[].name' | sort
```
First find which variables each environment really uses, by reading the Terraform workflows:
```bash
for w in $(gh api "repos/hmcts/$SPEC_REPO/contents/.github/workflows" --jq '.[].name' | grep -i terraform); do
  gh api "repos/hmcts/$SPEC_REPO/contents/.github/workflows/$w" --jq .content | base64 -d \
    | grep -oE 'vars\.[A-Z0-9_]+|[A-Z][A-Z0-9_]*_\$\{[a-z_]+\}' | sort -u | sed "s/^/$w: /"
done
```
Two forms appear: fixed names (`vars.AZURE_CLIENT_ID_PROD`, e.g. in `terraform-release.yaml`) and
names built per tfvars file (`"AZURE_SUBSCRIPTION_${env_upper}"` in `terraform-infra.yaml`, where
`env_upper` is the tfvars filename in upper case). For the second form, substitute each
environment being added.
Usually `AZURE_CLIENT_ID_<ENV>`, `AZURE_SUBSCRIPTION_<ENV>` and `AZURE_SUBSCRIPTION_ID_<ENV>`
(prod may also use `TFSTATE_STORAGE_ACCOUNT_PROD`, and may run from a release workflow).

`gh variable list --repo` shows **repo-level variables only**. Variables can also come from the
org or a GitHub environment, which it doesn't show. For example api-cp-crime-defendant-details
has `prod.tfvars` and a release workflow reading `vars.AZURE_*_PROD`, but no `*_PROD` repo variables,
and `TFSTATE_STORAGE_ACCOUNT_NONPROD` is org-level everywhere.

These variables are **not managed as code** (no Terraform or config repo defines them); the team
sets them by hand, and they aren't secrets. The workflow builds its matrix from the tfvars
filenames, so adding `<env>.tfvars` without its variables breaks the pipeline. When one is missing:
1. Check the repo is trusted for that environment: `hmcts/azure-github-federation-config`
   `app-registrations.yaml` lists `repo:hmcts/<spec repo>:pull_request` and `…:ref:refs/heads/main`
   (or the numeric `repo:hmcts@22817111/<repo>@<id>:…` form) under "DTS AMp <Env>". If not, that's a
   PR there first, and Azure takes ~5 minutes after its merge to accept the login (`AADSTS700213`).
2. Show the user the values from a sibling spec repo that has them (api-cp-crime-defendant-details
   has sbox, preview and demo), and on their agreement copy them:
   ```bash
   for v in AZURE_CLIENT_ID_<ENV> AZURE_SUBSCRIPTION_<ENV> AZURE_SUBSCRIPTION_ID_<ENV>; do
     gh variable set "$v" --repo "hmcts/$SPEC_REPO" --body "$(gh variable get "$v" --repo hmcts/api-cp-crime-defendant-details)"
   done
   ```
   Ask first: it changes another repo's settings.

## Detect
Step 0 runs before Step 3's ids are collected, so don't compare against an id you don't have.
Read what each file pins instead:
```bash
for e in sbox preview demo aat prod; do
  pin=$(gh api "repos/hmcts/$SPEC_REPO/contents/infrastructure/$e.tfvars" --jq .content 2>/dev/null \
    | base64 -d 2>/dev/null | sed -nE 's/^entra_client_id *= *"([0-9a-f-]{36})".*/\1/p')
  echo "$e ${pin:-MISSING}"
done
```
Then classify each environment:
- **MISSING**: TODO.
- **Pinned, ids confirmed** (Step 3 done in this conversation): DONE if the pin equals that
  directory's `amp-api-<code>` id, else TODO (repoint).
- **Pinned, ids not confirmed yet**: "present (id unconfirmed)". Never DONE. Cross-check it:
  preview, demo and aat (all stg) must pin the **same** id; it must differ from the sbox and prod
  pins; it must not be a known shared app (`hmcts-api-marketplace`, or the shared demo app
  `30288840-…`); and it should match the A1 id elsewhere (the Bruno `cpAudience<Code>` in that
  environment's file, or the `# amp-api-<code>` comment). Any mismatch is TODO.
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

For a CP producer, take `service_host` from `environments.md` ("CP backends"), and add the token
exchange in every environment whose APIM instance has layer 1 applied (status in
`token-exchange.md`). Where it isn't applied, leave the block out and report the environment as TODO:
APIM rejects a policy that includes a fragment the instance doesn't have. The repo's `variables.tf`
must declare `token_exchange` (dl, pcr and hrds do); if it doesn't, copy the variable and the policy
fragment wiring from dl first:

```hcl
# Swap the consumer's token for a CP token before calling <dev|SIT|prp|prd>.
token_exchange = {
  tenant_id = "<CP directory>" # mdv e2995d11-9947-4e78-9de6-d44e0603518e (sbox, preview); live 77f54315-6dde-4fe7-9e17-74762c3eb096 (aat, prod)
  audience  = "<spn_amp_api_<code>_publisher client id in that directory>" # mdv: from the repo's sbox.tfvars; live: ask the user
  # "<external consumer client ID>" = "<backend-access app client ID>"
  client_map = {
    "<consumer client id>" = "<backend-access app client id>" # one line, for this environment only
  }
}
```
`client_map` line for **sbox**:
```hcl
    "378a2954-c99b-4f8d-a35b-e0e70ecd3ea5" = "6e2b811a-29f0-40a3-9af8-2ad42c62d0cd" # amp-test-external-client => amp-cpaccess-consumer-poc-sbox
```
`client_map` line for **preview**:
```hcl
    "e5b947ce-a761-4373-a437-2e21447d4808" = "7b4c0825-444b-42fd-a2a1-08316b566194" # amp-test-external-client (stg) => amp-cpaccess-consumer-preview
```
`client_map` for **aat**: the stg `amp-test-external-client` (`e5b947ce-…`) →
`amp-cpaccess-consumer-aat` `ef4a0734-74dc-463f-80e0-a960cac8054b`. **demo** gets no `token_exchange`
(not supported). For **prod**:
one line per real prod consumer → `amp-cpaccess-consumer-prod`, plus `reject_unmapped = true`.
Ask the user for both.

The publisher itself is `spn_publishers.<code>` in `hmcts/cpp-terraform-federation-credentials`,
in `vars/mdv.tfvars` for sbox and preview and `vars/mpd.tfvars` for aat and prod (pcr's:
`spn_amp_api_pcr_publisher`; both files have it). If the API has none yet, add it in the same PR
as the grant below and ask the user for its client id from the apply (Azure DevOps). Never guess
the audience, and never reuse an mdv id for live.

Then check the backend-access app has the API's roles on the publisher in that file's
`spn_external_consumers`; if not, raise that PR too (pcr on preview: #76). Without it the backend
answers 401/403.

Demo (`sitamp01-appgw.sit.nl.cjscp`) is copied from dl's #27 / pcd's #57, and **never** has
`token_exchange`: it isn't supported on demo (`token-exchange.md`). SIT answers 401 to demo's
`amp/<code>` for a CP producer, because its pods trust CP tokens only (cp-vp-aks-deploy #181). The newest demo example is pcr's
#134 (7 Dec 2026). Prod is copied from dl's #29; it gets `token_exchange` once its layers are in place.

Checks on `apis.tf` (fix in the same PR if wrong):
- The backend URL is composed as `https://${service_host}.org.uk${service_path}`, so
  `service_host` has no `.org.uk` (dl, pcr, hrds and slc all do this). Don't change a working
  `apis.tf`.
- The API resource sets `subscription_required` (product alone is not enough).
- `api_description = try(local.api_specs[each.key].info.description, null)` is passed.
- The policy's validate-jwt pins `aud` = `entra_client_id`, `iss` =
  `https://login.microsoftonline.com/<tenant>/v2.0`, role `app.read`, and is unconditional.

Run `terraform fmt -check -recursive infrastructure` (re-align `=` after any edit).

## PR
- Branch: `onboard/<code>-apim` (prod alone: `onboard/<code>-apim-prod`)
- Title: `AMP-<n>: register <code> in APIM for <envs>`
- Body: What (product, API, path `amp/<code>`, backend `https://<host>.org.uk/<code>`, audience per env with
  the external-entra-id PR), Why (A2), How to test (Terraform plan per env; after apply,
  `/developer/apis` on the portal lists it), and a warning that the first apply will fail on the
  administrators group and needs the import PR.

## `imports.tf` — re-key it the first time you add an environment
Repos made from the template import the hand-made sbox product and its three groups with sbox ids
and **no condition**. Any other environment's plan then tries to import sbox resources and fails.
In the same PR as the first non-sbox tfvars, replace it with this (pcr #132, keyed by instance):

```hcl
locals {
  # Add an APIM instance here only after its first apply has created the product.
  product_id = {
    "sps-api-mgmt-sbox" = "/subscriptions/bd2864ed-4f3e-45ed-9c6a-8d179674bab1/resourceGroups/rg-sps-platform-sbox/providers/Microsoft.ApiManagement/service/sps-api-mgmt-sbox/products/<product id>"
  }
}

import {   # sbox only: hand-made product, already in state, so a no-op there
  for_each = var.api_mgmt_name == "sps-api-mgmt-sbox" ? toset(["sbox"]) : toset([])
  to       = module.product.azurerm_api_management_product.product
  id       = local.product_id[var.api_mgmt_name]
}

import {
  for_each = var.api_mgmt_name == "sps-api-mgmt-sbox" ? toset(["developers", "guests"]) : toset([])
  to       = module.product.azurerm_api_management_product_group.access_control_groups[each.key]
  id       = "${local.product_id[var.api_mgmt_name]}/groups/${each.key}"
}

import {
  for_each = contains(keys(local.product_id), var.api_mgmt_name) ? toset(["administrators"]) : toset([])
  to       = module.product.azurerm_api_management_product_group.access_control_groups[each.key]
  id       = "${local.product_id[var.api_mgmt_name]}/groups/administrators"
}
```
Needs Terraform ≥ 1.7 (`for_each` on `import`); check `infrastructure/.terraform-version` (pcr: 1.16.2). Expected plans: sbox
no changes; the new environment only adds.

## Administrators import (Step 9)
After the first apply of a new product fails with "already exists" on the administrators group,
add that instance to `local.product_id` (the id is the error's, minus `/groups/administrators`).
**Not before**: importing an object that doesn't exist yet fails the plan with "Cannot import
non-existent remote object". Expected plan: `1 to import`. Branch
`onboard/<code>-apim-admin-import`; examples pcr #133 (preview), dl #28 (demo).
