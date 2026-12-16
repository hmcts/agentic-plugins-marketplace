# Environments

| Environment | APIM instance | Resource group | Azure subscription | Entra directory (external-entra-id tenant) | Try It Now | Producer environment behind it |
|---|---|---|---|---|---|---|
| sbox | `sps-api-mgmt-sbox` | `rg-sps-platform-sbox` | DTS-SPS-SBOX | sandbox `d44f885c-4fac-47bf-afde-d7d861ec4d7b` (`tenants/sbox`) | yes | A non-live environment, agreed with the producer |
| preview | `sps-api-mgmt-preview` | `rg-sps-platform-preview` | DTS-SPS-PREVIEW | **stg** `db827888-77df-4707-b3d9-24a3dfe32889` (`tenants/stg`) | no | A non-live environment (CP: SIT) |
| aat | `sps-api-mgmt-aat` | `rg-sps-platform-aat` | DTS-SPS-STG | stg `db827888-77df-4707-b3d9-24a3dfe32889` (`tenants/stg`) | yes | — |
| demo | `sps-api-mgmt-demo` | `rg-sps-platform-demo` | DTS-SPS-DEMO | stg `db827888-77df-4707-b3d9-24a3dfe32889` (`tenants/stg`) | yes | A non-live environment with no live data |
| prod | `sps-api-mgmt-prod` | `rg-sps-platform-prod` | DTS-SPS-PROD | prod `0d0315f6-3c04-4edb-ac37-b05f580cc122` (`tenants/prod`) | yes | The producer's production |

The skill's default scope is **sbox, preview, demo, aat, prod**. aat shares the stg directory with
preview and demo, so it reuses their stg ids. Every step runs in aat as in demo: A2 (the API itself,
with token exchange to CP prp), Flux audience (B4), `apim/aat.tfvars` (B3), administrators imports
and Bruno (`AAT.bru`). The first API in aat was slc (api-cp-crime-schedulingandlisting-courtschedule
`amp/infrastructure/aat.tfvars`).

## Directory → environments (client ids are shared within a directory)
- `tenants/sbox` → sbox
- `tenants/stg` → preview, demo (and aat)
- `tenants/prod` → prod

Skill note: the manual (and earlier versions of this skill) put preview in the sbox directory.
Every API actually on preview (dl, pcd, rcc, slc, cpci, pcr) pins the **stg** directory and its
stg `amp-api-<code>` id, and preview's token exchange maps the stg `amp-test-external-client`
(`e5b947ce-…`). Follow the repos.

## CP backends (Common Platform producers)
What every existing CP API uses. Take these for a CP producer without asking.

| Environment | `service_host` | Token exchange | Notes |
|---|---|---|---|
| sbox | `ccp-marketplace.dev.nl.cjscp` | yes: mdv tenant `e2995d11-…`, audience `spn_amp_api_<code>_publisher`, client map `amp-test-external-client` → `amp-cpaccess-consumer-poc-sbox` (`6e2b811a-…`) | CP dev behind the oauth gateway |
| preview | `ccp-marketplace.sit.nl.cjscp` | yes: same tenant and audience, client map stg `amp-test-external-client` (`e5b947ce-…`) → `amp-cpaccess-consumer-preview` (`7b4c0825-…`) | CP SIT behind the oauth gateway |
| demo | `sitamp01-appgw.sit.nl.cjscp` | **not supported** | SIT pods trust CP tokens only since cp-vp-aks-deploy #181 and demo has no token exchange, so a CP producer's `amp/<code>` answers 401 on demo (known limitation) |
| aat | `ccp-marketplace.prp.lv.cjscp` | needed (CP live `77f54315-…`) | CP prp behind the oauth gateway (pcr #139); APIM's private link goes to the prp DMZ WAF. slc's `aat.tfvars` still uses `prpamp01-appgw.prp.lv.cjscp`: don't copy it |
| prod | `prdamp01-appgw.prd.lv.cjscp` | needed (CP live `77f54315-…`) | the prd ingress trusts the CP live directory only |

Each environment's token exchange needs five layers: platform identity, backend-access app, CP
grant, `token_exchange` block and producer trust. Values, current status and detection are in
`token-exchange.md`. CP grants are applied by an Azure DevOps pipeline, so ask the user to confirm
the apply (mdv examples: #71 for pcd, rcc and dl; #73 for hrds; #76 for pcr on preview).

So the Entra step produces six client ids at most: `amp-api-<code>` and `amp-api-try-<code>` in
each of the three directories.

## Host names
| Environment | Public gateway | Developer portal | Try It Now engine (VPN only) |
|---|---|---|---|
| sbox | `sps-api-mgmt.sandbox.api.hmcts.net` | `amp-portal.sandbox.api.hmcts.net` | `amp-try-it-now.sandbox.platform.hmcts.net` |
| demo | `sps-api-mgmt.demo.api.hmcts.net` | `amp-portal.demo.api.hmcts.net` | `amp-try-it-now.demo.platform.hmcts.net` |
| aat | confirm from `apim/aat.tfvars` | `amp-portal.aat.api.hmcts.net` | `amp-try-it-now.aat.platform.hmcts.net` |
| prod | `sps-api-mgmt.api.hmcts.net` | `amp-portal.api.hmcts.net` | `amp-try-it-now.platform.hmcts.net` |

Confirm preview's host names from its tfvars before using them; Try It Now does not run there.

## Reading client ids
- sbox, prod: `az login --tenant <directory id> --allow-no-subscriptions`, then
  `az ad app list --display-name amp-api-<code> --query "[0].appId" -o tsv`.
- stg (preview, demo, aat): developer accounts cannot sign in. Take the ids from the external-entra-id apply log
  in Azure DevOps and have the user paste them.

## Key Vaults holding the test client secret
- sbox: `kvspsextidsbox`
- stg (preview, demo, aat): `kvspsextidaat`
- prod: none (no `amp-test-external-client` in prod)
