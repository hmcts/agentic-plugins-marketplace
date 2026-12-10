# Troubleshooting

## Verify end to end — what each result means

| Result | Body says | Cause | Owning step |
|---|---|---|---|
| 401 | `Access denied due to missing subscription key` / `invalid subscription key` | No key, or a key from another APIM instance. Not a token problem | — (consumer) |
| 401 | `Missing CNP Authorization header.` | No token sent | — (consumer) |
| 401 | `Your JWT token failed CNP validation!` | Wrong `aud`, `iss` or expired — decode it | A2 / B3 / B4 |
| 401 from the producer | the service's own body | The gateway accepted the token but the service trusts another tenant or audience. CP producer with no token exchange in that environment: see the demo and aat / prod rows below, not A3 | A3, or token exchange |
| 403 | — | Valid token, no role | A4 |
| 404 from APIM | `Resource not found` | Operation not registered | A2 / B3 |
| 404 from the producer | the producer gateway's body | No `/<code>` route | A3 |
| 404 from Try It Now | `No API is registered at this path` | Pods still run an image from before B2 | B2 (wait for Jenkins + Flux) |
| 500 immediately | an activityId, no app body | APIM cannot resolve the producer host — DNS | A3 |
| 500 after ~20 s | — | Routing or firewall between the tenants | A3 |

For consumers: 401 and 403 are almost always theirs; 404 and 500 are almost always ours or the producer's.

## What goes wrong

| Symptom | Cause | Fix |
|---|---|---|
| A token with no `roles` and no error anywhere | The consumer has no grant on the app (A4). Entra returns 200; the API returns 403 | Add the grant; after it merges, mint a fresh token (propagation can take minutes) |
| Every call 401s and the token looks fine | `iss` is `sts.windows.net` — a v1 token | The app must request v2 tokens (module default) |
| APIM accepts the token but the producer answers 401 | The service still trusts another tenant or audience (non-CP producer, or CP producer whose token exchange is live) | A3 token trust. CP producer without token exchange there: see the demo and aat / prod rows below |
| A sandbox client is refused in demo | Each directory has its own resource apps | Expected: use the demo directory's client |
| A marketplace-registered consumer cannot call Try It Now | `ENTRA_RESOURCE_APP_ID_<CODE>` names the API's app instead of `amp-api-try-<code>` | B4: set it to the B1 id |
| The Try It Now pod will not start | A registered API has no `AUTH_AUDIENCE_<CODE>` in the ENTRA realm — B2 merged before B4 | Merge B4, or revert B2 |
| Try It Now answers 404 `No API is registered at this path` | Pods run an image from before B2 | Check the Jenkins master build and the image tag |
| The Try It Now gateway 401s every token in a new environment | The pod still runs `SELF_ISSUED` | Switch it to `ENTRA` (B4) before the APIM apply |
| The developer portal shows no APIs | Product not visible to `guests`, or the portal was never published in that env | A2: add `guests`; publish the portal |
| The catalogue page has no description | `api_description` not passed in A2, so each apply blanks it | A2: pass `api_description` in `apis.tf` |
| First apply of a new product fails with "already exists" | APIM auto-attaches the administrators group | Add the id to `imports.tf`, apply again (Step 9) |
| Plan fails "Cannot import non-existent remote object" on the administrators group | The instance was added to `imports.tf` before its first apply created the product | Remove it; merge without it, let the first apply fail, then add it (Step 9) |
| A new environment's plan tries to import sbox ids | The spec repo's template `imports.tf` imports sbox with no condition | Re-key it per APIM instance (`api-spec-repo.md`) |
| Prod Try It Now pods won't start after a B2 merge that didn't touch prod | One image for every environment: prod loads the new registry entry and has no `AUTH_AUDIENCE_<CODE>` | B4 in prod first, or the fail-closed placeholder (cnp-flux-config #49615) |
| APIM returns 403 "The backend has not granted this client access to this API." | The CP sign-in failed: the backend-access app (`amp-cpaccess-consumer-<env>`) has no role on `spn_amp_api_<code>_publisher`, or its federated credential doesn't match APIM's identity | Layer 3 grant in cpp-terraform-federation-credentials `vars/mdv.tfvars` / `vars/mpd.tfvars` (#76 for pcr on preview), applied by ADO; or fix layer 2 (`token-exchange.md`) |
| APIM returns 403 "This client is not enabled for this API." | `reject_unmapped = true` and the consumer's `azp` isn't in `client_map` | Add the consumer to layer 4's `client_map` (`token-exchange.md`) |
| APIM returns 502 "Could not get a token for the backend." or 503 "Token service is busy. Retry later." | The Entra token endpoint was unreachable, errored or throttled APIM | Usually transient: retry. If it persists, check APIM's outbound access to `login.microsoftonline.com` |
| APIM returns 500 "Token exchange is not configured for this API." | `token_exchange` block missing `tenant_id` or `audience` | Complete layer 4 in the spec repo's `<env>.tfvars` |
| Spec repo apply fails: the policy names fragment `token-exchange`, which doesn't exist | `token_exchange` was added before the APIM instance's layer 1 was applied | Remove the block until shared-platform-services-infra has applied (status in `token-exchange.md`) |
| demo: the backend answers 401 to every call (CP producer) | Token exchange isn't supported on demo, so the stg token reaches SIT pods that trust CP tokens only (cp-vp-aks-deploy #181) | Expected; nothing to fix. Use preview for real-API calls against SIT |
| aat / prod: the backend answers 401 to every call | No token exchange there yet, so APIM sends the marketplace token on and the CP pods trust CP tokens only (cp-vp-aks-deploy #181; prp/prd trust CP live) | Work through the missing layers in `token-exchange.md`; never move the pods to the marketplace directory |
| The demo website lists `<code>` but `amp/<code>` 404s on demo | Only the Try It Now product exists in demo; A2 demo (`demo.tfvars`) was never added | Step 4 for demo. Check `https://amp-portal.demo.api.hmcts.net/developer/apis?api-version=2022-04-01-preview` lists `amp/<code>`, not just `amp/try/<code>` |
| The Terraform job fails to sign in to Azure for a new environment | `AZURE_*_<ENV>` repo variables missing, or the repo isn't under "DTS AMp <Env>" in azure-github-federation-config | Copy the variables from a sibling repo; add the federation subjects (`api-spec-repo.md`) |
| APIM import fails `400 ValidationError` on `$ref` | The merged contract references components the merge doesn't carry (amp-try-it-now #37 fixed `responses`) | Extend the merge in `apim/apis.tf` |
| APIM apply fails on duplicate display name | Two APIs share a `display_name` (amp-try-it-now #43) | Make `display_name` unique |
| Prod marketplace grant gives tokens the gateway rejects | `ENTRA_RESOURCE_APP_ID_<CODE>` doesn't match the audience in the live `try-it-now-<code>` policy (cnp-flux-config #49211) | Read `aud` from the live policy and match it |
| Flyway fails or skips the migration in aat | Version already used by another PR's preview in the shared aat DB | Pick a higher version; gaps are fine |
| `terraform fmt -check` fails after deleting a comment | Removing a comment or blank line merges alignment groups | Re-align every `=` |
| `host`/`dig` say NXDOMAIN while `curl` works | They bypass macOS split DNS | Test with `curl` |
| `AADSTS7000215` minting a test token | Client secret older than its `secret_validity` | Read the rotated secret from the Key Vault |
