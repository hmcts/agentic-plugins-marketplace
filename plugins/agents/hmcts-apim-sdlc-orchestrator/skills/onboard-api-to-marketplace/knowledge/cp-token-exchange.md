# Recipe: CP token exchange (A2, for Common Platform backends)

A Common Platform backend will not accept a marketplace token. APIM validates the consumer's token,
then signs in as a backend-access app and swaps it for a token from the CP directory before calling
the backend. The swap lives in a shared APIM policy fragment named `token-exchange`; each API's own
policy sets the tenant, audience and consumer map and includes the fragment.

Applies when the backend host is a CP environment (`*.cjscp`, e.g. `ccp-marketplace.sit.nl.cjscp`,
`sitamp01-appgw.sit.nl.cjscp`). A producer on HMCTS AKS does not need any of this.

## The chain
Four repos, in order. Each step needs an id the previous apply creates, so they cannot be batched
and each one has to be applied before the next is written.

| # | Repo | Change | Hands on |
|---|---|---|---|
| 1 | shared-platform-services-infra | `environments/<env>/<env>.tfvars`: `apim_token_exchange_identity_enabled = true` and `token_exchange = {}` | the identity's principal id |
| 2 | central-app-registration | `apps.yaml`: `amp-cpaccess-consumer-<env>`, federated credential `subject` = that principal id | its client id |
| 3 | cpp-terraform-federation-credentials | `vars/mdv.tfvars`: that app in `spn_external_consumers`, with each API's `app.read` | role assignments in CP |
| 4 | the spec repo | `infrastructure/<env>.tfvars`: the `token_exchange` block | — |

Step 1 is the exception to "never raise shared-platform-services-infra": the rule is about
**network** changes. The token exchange identity and fragment are APIM configuration and are in
scope for this skill. Still never touch `networking`, `hub_app_gw_*` or `apim_appgw_*`.

## Detect
```bash
# Which environments have the fragment at all
gh api repos/hmcts/shared-platform-services-infra/contents/environments/<env>/<env>.tfvars \
  --jq .content | base64 -d | grep -c apim_token_exchange_identity_enabled
# Which backend-access apps exist
gh api repos/hmcts/cpp-terraform-federation-credentials/contents/vars/mdv.tfvars \
  --jq .content | base64 -d | sed -n '/spn_external_consumers/,$p'
```
As of 8 Dec 2026: sbox and dev (preview) have the identity; demo does not. `mdv.tfvars` has
`amp-cpaccess-consumer-poc-sbox` and `amp-cpaccess-consumer-preview` and no demo equivalent.

**An API policy that includes a fragment the instance does not have is rejected by APIM**, so
writing step 4 before steps 1–3 have applied fails the apply. Check the fragment exists first.

## Step 1 — shared-platform-services-infra
```hcl
apim_token_exchange_identity_enabled = true
token_exchange = {}
```
Creates the user-assigned identity `sps-api-mgmt-token-exchange-<subscription>`, attaches it to
APIM alongside the system-assigned identity, and creates the `token-exchange` fragment. The apply
outputs `token_exchange_identity.principal_id` and `.client_id`; the fragment signs in with the
client id, step 2 needs the principal id. `components/apim/imports.tf` imports the identity for
preview only, where it pre-existed — a new environment needs no import.

## Step 2 — central-app-registration
In `apps.yaml`, alongside `amp-cpaccess-consumer-poc-sbox` and `amp-cpaccess-consumer-preview`:

```yaml
  - name: "amp-cpaccess-consumer-<env>"
    description: "API Marketplace token exchange: sps-api-mgmt-<env> signs in as this app to get Common Platform tokens"
    signInAudience: "AzureADMultipleOrgs"
    clientSecretEnabled: false
    federatedCredentials:
      - name: "sps-api-mgmt-token-exchange-<env>"
        description: "User-assigned managed identity sps-api-mgmt-token-exchange-<env> on sps-api-mgmt-<env>"
        issuer: "https://login.microsoftonline.com/531ff96d-0ae9-462a-8d2d-bec7c0b42082/v2.0"
        subject: "<principal id from step 1>"
```
`AzureADMultipleOrgs` and no secret are both required: the app is created in HMCTS.NET and used in
the CP directory, and it authenticates by federation.

## Step 3 — cpp-terraform-federation-credentials
`vars/mdv.tfvars` is the CP nonlive directory `e2995d11-9947-4e78-9de6-d44e0603518e`, which serves
SIT. Add the step 2 app to `spn_external_consumers` with one entry per API it will call:

```hcl
  "amp-cpaccess-consumer-<env>" = {
    client_id = "<client id from step 2>"
    publisher_permissions = {
      <code> = ["app.read"]
    }
  }
```
Keys match `spn_publishers`, where each API is `spn_amp_api_<code>_publisher`. A publisher must
already exist for the code; if it does not, the producer team adds it in the same repo.

## Step 4 — the spec repo
In `infrastructure/<env>.tfvars`, after `apis`:

```hcl
token_exchange = {
  tenant_id = "e2995d11-9947-4e78-9de6-d44e0603518e" # CP nonlive (mdv)
  audience  = "<spn_amp_api_<code>_publisher client id>"
  # "<external consumer client ID>" = "<backend-access app client ID>"
  client_map = {
    "<amp-test-external-client id in this env's directory>" = "<step 2 client id>"
  }
}
```
- `tenant_id` and `audience` are the same in every environment that points at the same CP estate.
  `audience` is per API, `client_map` is per environment.
- `client_map` keys are the **`azp` claim** of the consumer's token, not the audience. For the test
  client that is `378a2954-c99b-4f8d-a35b-e0e70ecd3ea5` in the sbox directory and
  `e5b947ce-a761-4373-a437-2e21447d4808` in stg.
- `reject_unmapped` defaults to false, so a consumer missing from the map is forwarded with its
  **external** token and is refused by the backend, not by APIM. Set it to true to get a 403 at the
  gateway instead, which is far easier to diagnose.
- Omitting `token_exchange` entirely renders the policy without the swap: the consumer's own token
  reaches the CP backend. A demo environment configured this way looks healthy in Terraform and
  fails every call.

## Verify
A 401 from the gateway is the consumer's token failing `validate-jwt`. A 500 naming `statusCode`
and `activityId` is usually the swap: the identity cannot sign in as the app (step 2 subject wrong),
or the app holds no role on the publisher (step 3 missing).
