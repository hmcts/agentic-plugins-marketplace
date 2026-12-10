# Recipe: token exchange (token swap) per APIM instance

Common Platform pods trust CP tokens only: dev and SIT trust the CP nonlive directory (mdv) since
cp-vp-aks-deploy #174/#181, and the prp/prd ingress trusts the CP live directory (mpd). A
marketplace token sent on unchanged gets 401. So, for a CP producer, APIM swaps the consumer's
validated token for a CP token before it calls the backend.

The swap is an **APIM inbound policy**: the API's `api-policy.xml` (spec repo) validates the
consumer's JWT, maps its `azp` to a backend-access app, and includes the shared `token-exchange`
policy fragment. The fragment signs in to the CP directory as that app, using APIM's user-assigned
managed identity as a federated credential (no secret), and replaces the `Authorization` header.
The CP token is cached per app.

## The five layers (in this order)

| # | Layer | Repo / file | Scope | Who raises it |
|---|---|---|---|---|
| 1 | APIM identity `sps-api-mgmt-token-exchange-<sub>` and fragment `token-exchange` | `hmcts/shared-platform-services-infra` `environments/<platform env>/<platform env>.tfvars`: `apim_token_exchange_identity_enabled = true` and `token_exchange = {}` | Once per APIM instance | **Never the skill.** Report it and ask the user to take it to the platform team. Its apply outputs `token_exchange_identity.principal_id`; ask the user to paste it |
| 2 | Backend-access app `amp-cpaccess-consumer-<env>` | `hmcts/central-app-registration` `apps.yaml` | Once per APIM instance, shared by every API | The skill, if missing and no open PR. Needs layer 1's `principal_id`. Ask the user for the app's client id from the apply |
| 3 | CP grant: backend-access app gets the API's roles on `spn_amp_api_<code>_publisher` | `hmcts/cpp-terraform-federation-credentials` `vars/<cp dir>.tfvars` → `spn_external_consumers` (create the entry for a new app, else add `<code>` to its `publisher_permissions`) | Per APIM instance × API | The skill. Applied by Azure DevOps: ask the user to confirm the apply |
| 4 | `token_exchange` block | spec repo `infrastructure/<env>.tfvars` (see `api-spec-repo.md`) | Per API × environment | The skill (Step 4). **Only after layer 1 is applied**: APIM rejects a policy that includes a fragment the instance doesn't have |
| 5 | Producer trust | producer hand-off (`producer-handoff.md`) | Per API × producer environment | The skill writes the hand-off |

Layer 2 template (copy `amp-cpaccess-consumer-preview`, central-app-registration #310):

```yaml
  - name: "amp-cpaccess-consumer-<env>"
    description: "API Marketplace token exchange: sps-api-mgmt-<sub> signs in as this app to get Common Platform (<CP env>) tokens for the consumer"
    signInAudience: "AzureADMultipleOrgs"
    clientSecretEnabled: false
    federatedCredentials:
      - name: "sps-api-mgmt-token-exchange-<sub>"
        description: "User-assigned managed identity sps-api-mgmt-token-exchange-<sub> on sps-api-mgmt-<sub>"
        issuer: "https://login.microsoftonline.com/531ff96d-0ae9-462a-8d2d-bec7c0b42082/v2.0"
        subject: "<principal_id from layer 1>"
```

Layer 3 entry for a new app (copy the preview one in `vars/mdv.tfvars`):

```hcl
  "amp-cpaccess-consumer-<env>" = {
    client_id = "<layer 2 client id>"
    publisher_permissions = {
      <code> = ["app.read"]   # the API's roles: hrds and cpci also have "app.write"
    }
  }
```
Every `publisher_permissions` key must exist in that file's `spn_publishers` (Terraform validation).
`vars/mpd.tfvars` has fewer publishers than mdv (no `cpci`, for example): add the API's publisher
there first if it's missing.

## Per APIM instance

**demo is not supported for token exchange** (decided Dec 2026; shared-platform-services-infra #81
was closed unmerged). Never plan, detect as TODO or raise any layer for demo, and never add
`token_exchange` to a `demo.tfvars`. Report demo's TX rows as "n/a (not supported)".

| | sbox | preview | aat | prod |
|---|---|---|---|---|
| APIM instance | `sps-api-mgmt-sbox` | `sps-api-mgmt-preview` | `sps-api-mgmt-aat` | `sps-api-mgmt-prod` |
| Layer 1: platform env file | `environments/sbox/sbox.tfvars` | `environments/dev/dev.tfvars` | `environments/stg/stg.tfvars` (`subscription = "aat"`) | `environments/prod/prod.tfvars` |
| Layer 1 status (10 Dec 2026) | done (#68, #73, #74) | done (#76) | done (#84; identity `sps-api-mgmt-token-exchange-aat`, principal_id `94712423-fb0d-4bae-94a3-e3868df9af6c`) | PR #80 open; it also switches `azure-pipeline.yaml` to the `-WIF` service connections (not yet on master) and overlaps open #82 (`azurerm-sandbox`) |
| Layer 2: backend-access app | `amp-cpaccess-consumer-poc-sbox` `6e2b811a-29f0-40a3-9af8-2ad42c62d0cd` | `amp-cpaccess-consumer-preview` `7b4c0825-444b-42fd-a2a1-08316b566194` | `amp-cpaccess-consumer-aat` `ef4a0734-74dc-463f-80e0-a960cac8054b` (central-app-registration #312) | `amp-cpaccess-consumer-prod` (to create) |
| CP directory (`tenant_id`) | mdv `e2995d11-9947-4e78-9de6-d44e0603518e` | mdv | **live (mpd)** `77f54315-6dde-4fe7-9e17-74762c3eb096` | **live (mpd)** `77f54315-6dde-4fe7-9e17-74762c3eb096` |
| Layer 3 file | `vars/mdv.tfvars` | `vars/mdv.tfvars` | `vars/mpd.tfvars` (`spn_external_consumers` created by #78 for aat: add to it) | `vars/mpd.tfvars` (same) |
| `audience` | mdv `spn_amp_api_<code>_publisher` id | same | **mpd** `spn_amp_api_<code>_publisher` id: a different app from mdv's, ask the user | same as aat |
| CP environment behind it | dev | SIT | prp (pre-prod; APIM's private link goes to the prp DMZ WAF) | prd |
| `client_map` consumer | `amp-test-external-client` `378a2954-c99b-4f8d-a35b-e0e70ecd3ea5` | stg `amp-test-external-client` `e5b947ce-a761-4373-a437-2e21447d4808` | stg `e5b947ce-…` | each real prod consumer's client id (prod has no `amp-test-external-client`): ask the user |

Notes:
- **demo**: not supported (above). APIM sends the consumer's stg token to `sitamp01-appgw.sit.nl.cjscp`
  unchanged, and SIT pods trust CP tokens only (cp-vp-aks-deploy #181), so for a CP producer demo's
  `amp/<code>` answers 401. That's expected: say so in the report and hand-off, don't try to fix it.
- **aat**: required, like every other environment. Backend `ccp-marketplace.prp.lv.cjscp` (CP prp oauth gateway, which passes CP tokens only).
  Until layer 3 is applied and the mpd publisher id is known, write `token_exchange = null` with a
  comment (pcr #137, hrds #132) and report the missing layers as TODO.
- **prod**: required. Prefer `reject_unmapped = true`, so a consumer with no backend-access app mapping gets 403
  instead of a CP 401. Ask the user to confirm it. Prod is confirmed separately (Rules).

## Detection (Step 0)
- Layer 1: `apim_token_exchange_identity_enabled = true` in the platform env file on the default
  branch, plus `gh pr list --repo hmcts/shared-platform-services-infra --state open --search "token exchange in:title"`.
  Merged isn't enough: ask the user to confirm the apply.
- Layer 2: `amp-cpaccess-consumer-<env>` in central-app-registration `apps.yaml` with a
  `federatedCredentials` subject.
- Layer 3: the app's `client_id` in `spn_external_consumers` of the right `vars/<cp dir>.tfvars`,
  with `<code>` in its `publisher_permissions`.
- Layer 4: `token_exchange` in the spec repo's `<env>.tfvars` whose `tenant_id`, `audience` and
  `client_map` match this table.

## Verify
After layer 4 applies: call `amp/<code>` with a consumer token. 200 = swap works. A 403 with
"The backend has not granted this client access" means the CP sign-in failed: layer 3 is missing
or not applied, or layer 2's federated credential doesn't match layer 1's identity.
"Token exchange is not configured" (500) means layer 4 is incomplete. A 401 from the backend means
layer 5 is wrong (producer trust) or the CP token went to the wrong directory.
