---
name: onboard-api-to-marketplace
description: >
  Onboard any producer's API onto the HMCTS API Marketplace and give it a Try It Now sandbox,
  in sbox, preview, demo, aat and prod. Follows the AMP onboarding manual (Part A: A1–A6 the API,
  Part B: B1–B6 the sandbox): runs the pre-onboarding checklist, then raises the pull requests in
  order across external-entra-id, the API's spec repository, central-app-registration,
  cpp-terraform-federation-credentials, cnp-flux-config, service-api-marketplace, amp-try-it-now
  and amp-bruno-collection, and
  writes the producer team's hand-off. Resumable and idempotent: re-run with the same short code
  to see what is done and raise the next PRs. Use when someone asks to "onboard an API", "add an
  API to the marketplace", "add <code> to Try It Now" or "promote <code> to prod".
---

# Skill: Onboard an API to the Marketplace and Try It Now

## When to invoke
- A producer's API is ready for the marketplace (checklist in Step 2) and has no short code yet.
- Re-run with an existing short code to continue: after an apply, after a merge, or to add an
  environment (e.g. prod).

Invocation command: `/onboard-api-to-marketplace`

Needs: `gh` with write access to the hmcts repos named below; `az` signed in to the sbox and prod
directories (demo/stg ids come from the apply log, see Step 3); Python 3.

## Background
Read `knowledge/onboarding-manual.md` (resolve relative to this SKILL.md) before Step 1. It is the
source of truth; this skill only automates it. Where the repos have moved on since the manual was
written, the manual carries a marked "skill note" and the recipe says what to do instead. Environment facts are in `knowledge/environments.md`,
per-repo recipes in `knowledge/<repo>.md`, failure diagnosis in `knowledge/troubleshooting.md`.

Three rules cost the most when found late:
- **One Entra resource app per API, and a separate one for its sandbox** (`amp-api-<code>`,
  `amp-api-try-<code>`), even if the spec repo pins a shared app today.
- **Order.** Entra apps before anything that pins an audience; cnp-flux-config (B4) before
  amp-try-it-now's registry (B2), or the Try It Now pod will not start.
- **amp-try-it-now has one image for every environment.** Flux rolls each `master` merge out to
  sbox, demo, aat **and prod** within minutes, whichever environments the onboarding chose. So B4
  must be on `master` for every environment where amp-try-it-now runs `AUTH_KEY_SOURCE: ENTRA`
  (today sbox, demo, aat and prod) before B2 merges, even when prod is not being onboarded yet.
  Any ENTRA environment whose directory has no `amp-api-try-<code>` yet (prod before its own Entra
  PR; demo and aat if stg wasn't chosen) gets the fail-closed placeholder `00000000-0000-0000-0000-000000000000` for
  `AUTH_AUDIENCE_<CODE_U>` (cnp-flux-config #49615 for pcr). A placeholder is **not done**: Step 0
  reports it as TODO, and it is replaced once Step 3 has applied in that directory.

Already decided — apply without asking: own resource apps per API; backend path is
`https://<service_host>.org.uk/<code>` (`apis.tf` appends `.org.uk`); Try It Now scenarios come from the spec's examples. Producer token trust
for Common Platform services is settled: since cp-vp-aks-deploy #174 (dev, 30 Nov 2026) and
#181 (SIT, 1 Dec 2026) the pods trust CP tokens only (the prp/prd ingress trusts the CP live
directory), so for a CP producer APIM must swap the consumer's token for a CP token in **every**
environment. The swap is an APIM inbound policy built from five layers (platform identity,
backend-access app, CP grant, the spec repo's `token_exchange` block, producer trust): see
`knowledge/token-exchange.md` for what each environment needs and how far it has got.

| Environment | APIM instance | Entra directory (external-entra-id tenant) | CP backend | Token exchange (status: `knowledge/token-exchange.md`) | Try It Now |
|---|---|---|---|---|---|
| sbox | sps-api-mgmt-sbox | sbox `d44f885c-4fac-47bf-afde-d7d861ec4d7b` | `ccp-marketplace.dev.nl.cjscp` | needed (CP mdv) | yes |
| preview | sps-api-mgmt-preview | **stg** `db827888-77df-4707-b3d9-24a3dfe32889` | `ccp-marketplace.sit.nl.cjscp` | needed (CP mdv) | no |
| aat | sps-api-mgmt-aat | stg `db827888-77df-4707-b3d9-24a3dfe32889` | `ccp-marketplace.prp.lv.cjscp` (CP prp) | needed (CP live) | yes |
| demo | sps-api-mgmt-demo | stg `db827888-77df-4707-b3d9-24a3dfe32889` | `sitamp01-appgw.sit.nl.cjscp` | **not supported** | yes |
| prod | sps-api-mgmt-prod | prod `0d0315f6-3c04-4edb-ac37-b05f580cc122` | `prdamp01-appgw.prd.lv.cjscp` | needed (CP live) | yes |

The CP backends are what every existing CP API uses (dl, pcd, rcc, slc, cpci, pcr); use them for
a CP producer without asking, and ask only for a non-CP producer.

---

## Step 0 — Status (every run)
Collect inputs if not already given in this conversation (Step 1). Then, for each row below, run
the detection in that repo's knowledge file: a read of the default branch with
`gh api "repos/hmcts/<repo>/contents/<path>?ref=<default>" --jq .content | base64 -d`, plus a
search for PRs **by short code, not by exact branch**. People name branches freely
(`onboard/pcr-entra-prod`, `pcr-flux-demo`, `feat/amp-api-pcr`), so an exact `--head` match misses
open PRs, and the skill then raises duplicates (it missed pcr's open prod Entra PR #88):

```bash
gh pr list --repo "hmcts/$REPO" --state all --limit 200 \
  --json number,title,headRefName,state,isDraft,mergedAt \
  | jq --arg c "$CODE_L" '.[] | select((.headRefName | test("(^|[/_-])" + $c + "([/_-]|$)"; "i"))
                                    or (.title | test("\\b" + $c + "\\b"; "i")))'
```

A draft counts as open. Read each match's title and changed files to place it in the right row
and environment, and report it there as "PR #n open" (or merged). Never raise a PR for a row that
already has an open one. For the shared token-exchange repos (shared-platform-services-infra,
central-app-registration) the PR names the environment, not the API: search by `cpaccess` or
`token exchange in:title` instead (`knowledge/token-exchange.md`).

Print:

| Step | Repo | sbox | preview | demo | aat | prod |
|---|---|---|---|---|---|---|
| A1/B1/A4 | external-entra-id | done / PR #n open / to do | stg | stg (shared) | stg (shared) | … |
| CI vars | <spec repo> settings | `AZURE_*_SBOX` | `AZURE_*_PREVIEW` | `AZURE_*_DEMO` | `AZURE_*_AAT` | `AZURE_*_PROD` |
| A2 | <spec repo> | … | … | … | … | … |
| TX 1 platform identity + fragment | shared-platform-services-infra (report only) | … | … | n/a | … | … |
| TX 2 backend-access app | central-app-registration `amp-cpaccess-consumer-<env>` | … | … | n/a | … | … |
| TX 3 CP grant | cpp-terraform-federation-credentials | mdv … | mdv … | n/a | mpd … | mpd … |
| TX 4 `token_exchange` | <spec repo> `<env>.tfvars` | … | … | n/a | … | … |
| A3 | producer | hand-off sent? (ask) | … | … | … | … |
| B4 | cnp-flux-config | … | n/a | … | … | … |
| A5/B5 | service-api-marketplace | once | | | | |
| B2/B3 | amp-try-it-now | … | n/a | … | … | … |
| admin import | spec repo / amp-try-it-now | … | … | … | … | … |
| A6/B6 | amp-bruno-collection | `SANDBOX.bru` | `PREVIEW.bru` (A6 only) | `DEMO.bru` | `AAT.bru` | `PROD.bru` once it exists |

A1/B1 are shared by preview, demo and aat (same stg directory). Every other row is per APIM
instance, and every row is required in every chosen environment, aat included. Detection for
every TX row is in `knowledge/token-exchange.md` (demo's TX rows are always "n/a (not supported)"); for A2 in `knowledge/api-spec-repo.md`; for
A6/B6 in `knowledge/amp-bruno-collection.md`.
Report a B4 value of `00000000-0000-0000-0000-000000000000` as "placeholder — TODO", never as
done.

Then go to the first step whose prerequisites are met. Never redo a row marked done.

---

## Step 1 — Decisions and inputs
Ask for these, then validate them. Re-validate at the top of every later step, because shell
state does not persist between tool calls.

| Input | Rule |
|---|---|
| short code `CODE_L` | `^[a-z]{2,6}$`; upper-case form `CODE_U` derived |
| APIM product id | `^[a-z0-9-]{3,60}$`; sandbox product is `try-it-now-<product id>` |
| backend host per env | hostname, no scheme or path; demo must be a non-live producer env. For a CP producer take the CP backend column above and don't ask. If a non-CP host is unknown, ask, and carry on with the other environments meanwhile; list the parked one in every status table until answered |
| environments | subset of `sbox preview demo aat prod` (default all; aat is required whenever demo is chosen, because amp-try-it-now runs there) |
| API title, spec repo (`hmcts/api-cp-*`), domain, platform, Jira key | non-empty; spec repo must exist (`gh repo view`) |

Pass every value into scripts via `export` and read it with `os.environ` inside a quoted
`<<'EOF'` heredoc. Never interpolate user input into code.

## Step 2 — Pre-onboarding checklist (gate)
1. Spec with varied examples → invoke the `openapi-spec-reviewer` skill against the spec repo. No Critical findings.
2. Token validation in the service → if it is an HMCTS Spring Boot service, invoke the
   `entra-token-validation` skill in its repo; otherwise ask the producer for evidence.
3. Deployed in every producer environment → ask; optionally `curl` the health endpoint.
4. OAuth 2.0 client credentials, bearer scheme on every operation → check the spec's `security`
   and `components.securitySchemes`.
5. Cleared for external exposure → run the eligibility check from the `publish-api-to-catalog` skill.
6. Network path from APIM to each producer host agreed with the platform team → ask.

Any failure: **stop**, list what the producer must fix, and do not raise any PR.

## Step 3 — Entra apps and test-client grants (A1, B1, A4)
Recipe: `knowledge/external-entra-id.md`. One PR covering the directories the chosen environments
use (sbox for sbox, stg for preview, demo and aat, prod for prod):
- `amp-api-<code>` and `amp-api-try-<code>`, `app.read` app role, `allowed_member_types: ["Application"]`.
- sbox and stg only: grants on both apps in `amp-test-external-client.custom_api_permissions`.
- `make validate-config TENANT=<t>` for each tenant touched.

Branch `onboard/<code>-entra`, title `AMP: register amp-api-<code> and amp-api-try-<code> (<tenants>)`.
**Stop** until it is merged and applied.

Then collect the client ids (A1 and B1 for each directory):
- sbox, prod: `az login --tenant <id>` then
  `az ad app list --display-name amp-api-<code> --query "[0].appId" -o tsv` (and the same for `amp-api-try-<code>`).
- stg (preview, demo, aat): developers cannot sign in to this directory, so ask the user to paste
  the ids from the external-entra-id apply log in Azure DevOps.

Validate each against `^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$`, echo them back in a table and
get confirmation. Never write an unconfirmed id.

## Step 4 — APIM registration of the API (A2)
Recipe: `knowledge/api-spec-repo.md`. In the spec repo, one `infrastructure/<env>.tfvars` per environment:
- Product `<product id>`; `subscription_required = true` on the product **and** the API; `guests`
  in `product_access_control_groups`.
- `entra_tenant_id` = the environment's directory; `entra_client_id` = that directory's
  `amp-api-<code>` id, as a bare GUID.
- `service_host = "<host>"` **without** `.org.uk`, `service_path = "/<code>"`; confirm `apis.tf`
  composes `https://${service_host}.org.uk${service_path}`, as dl, pcr and hrds do. Don't "fix" it
  to drop `.org.uk`.
- CP producers, every environment: a `token_exchange` block, following
  `knowledge/token-exchange.md` layer by layer:
  0. **demo: skip token exchange entirely** (not supported): no layers, no `token_exchange` in
     `demo.tfvars`.
  1. Layer 1 (platform identity and fragment) must be **applied** on that APIM instance. If it
     isn't, leave `token_exchange` out of that environment, report layers 1–4 as TODO for it, skip
     items 2–4 there (layer 2 needs layer 1's `principal_id`, layer 3 needs layer 2's client id),
     and never raise the shared-platform-services-infra PR yourself. Current status per instance
     is in `knowledge/token-exchange.md`.
  2. Layer 2: `amp-cpaccess-consumer-<env>` exists in central-app-registration (one per instance,
     shared by every API). If it's missing, raise it with layer 1's `principal_id`.
  3. Layer 3: the API's CP publisher (`spn_publishers.<code>`) exists in the right CP directory
     (`vars/mdv.tfvars` for sbox and preview; `vars/mpd.tfvars` for aat and prod; create it
     if missing), and the backend-access app has the API's roles on it. pcr's preview grant was
     missing until #76; without it the backend answers 401/403.
  4. Layer 4: the `token_exchange` block, with `tenant_id`, `audience` (the publisher's id **in
     that directory**: mdv and mpd ids differ) and `client_map` taken from the table.
- `apis.tf` passes `api_description = try(local.api_specs[each.key].info.description, null)`.
- `imports.tf`: repos made from the template import the hand-made sbox product with **sbox ids
  and no condition**, so the first plan of any other environment fails. Re-key it per APIM
  instance in the same PR (recipe), and add an instance only after its first apply.
- Before adding an environment, read the repo's Terraform workflows to see which variables that
  environment uses (usually `AZURE_CLIENT_ID_<ENV>`, `AZURE_SUBSCRIPTION_<ENV>`,
  `AZURE_SUBSCRIPTION_ID_<ENV>`), then look for them with `gh variable list --repo hmcts/<spec repo>`.
  These are **not** managed as code: they are set by hand, copied from a sibling spec repo
  (`gh variable get … | gh variable set …`), and they aren't secrets. If one is missing, check
  that `hmcts/azure-github-federation-config` lists the repo under the matching "DTS AMp <Env>"
  identity, show the user the values from the sibling repo, and set them only once the user agrees
  for that environment: it writes the spec repo's settings directly, outside any PR or review.
  Org-level variables (e.g. `TFSTATE_STORAGE_ACCOUNT_NONPROD`) don't show in the list; that's expected.
- `terraform fmt -check -recursive infrastructure`.

## Step 5 — Producer hand-off (A3)
Recipe: `knowledge/producer-handoff.md`. For each producer environment, write the three things the
producer team must do:
1. Route `/<code>` to the service.
2. Token trust: `AUTH_MODE: ENFORCE`, `AUTH_ROLES: "app.read"`, and
   - where APIM sends the consumer's token on (every environment of a non-CP producer):
     `AUTH_TENANT_ID` = the fronting marketplace directory, `AUTH_AUDIENCE` = its `amp-api-<code>` id;
   - where APIM swaps it for a CP token (CP producers): `AUTH_TENANT_ID` = that environment's CP
     directory (mdv `e2995d11-…` for dev/SIT behind sbox and preview; live `77f54315-…` for
     prp/prd behind aat and prod), `AUTH_AUDIENCE` = `spn_amp_api_<code>_publisher` in that
     directory;
   - CP producers on **demo**: send no trust change. demo and preview reach the same SIT pods,
     which trust mdv for preview. Token exchange isn't supported on demo, so demo's `amp/<code>`
     answers 401 for a CP producer: state that as a known limitation (Try It Now still works).
3. The network path agreed with the platform team.

Print it for the user to send. If the producer is a CP service deployed from
`hmcts/cp-vp-aks-deploy` and the user asks, raise that PR too. CP trust on the CP pods is the
expected setup in every environment (token exchange; cp-vp-aks-deploy #174/#181), not a conflict
with the manual. Where an environment's token exchange isn't in place yet (aat, prod today;
demo never, as it's not supported), say so in the hand-off and list the missing layers from `knowledge/token-exchange.md`. Never
raise `shared-platform-services-infra` changes.

## Step 6 — Flux audiences (B4)
Recipe: `knowledge/cnp-flux-config.md`. For each environment where amp-try-it-now runs (sbox,
demo, aat, prod; not preview), set both of these to the **B1** (`amp-api-try-<code>`) id for that
directory (aat shares demo's stg ids):
- `AUTH_AUDIENCE_<CODE_U>` in `apps/amp/amp-try-it-now/<env>.yaml`
- `ENTRA_RESOURCE_APP_ID_<CODE_U>` in `apps/amp/amp-marketplace/<env>.yaml` — except where the
  directory has no `amp-api-try-<code>` yet: there, set only the placeholder audience and leave
  this one out until the real id exists.

First check that the environment already has `AUTH_KEY_SOURCE: "ENTRA"` and `AUTH_TENANT_ID`; if
not, stop and report. This PR must merge before Step 8 — for **every** ENTRA environment, not
only the chosen ones (see "one image for every environment" above). Any ENTRA environment whose
directory has no `amp-api-try-<code>` yet gets the fail-closed placeholder (above).

## Step 7 — Marketplace row (A5, B5)
Recipe: `knowledge/service-api-marketplace.md`. One PR, which can merge at any time:
- **service-api-marketplace**: a Flyway `V1.0NN__add_<code>.sql` inserting the `marketplace_api`
  row (`product_id` and `try_it_now_product_id` = `try-it-now-<product id>`,
  `gateway_path` = `amp/try/<code>`, `role` = `app.read`, `apim_api_name`, domain, platform).
  Choose NN above every version on master **and** in open PRs, because aat shares one database;
  gaps are fine. Add `entra.resource-app-ids.<code>` and `apim.try-it-now-apis.<code>` to
  `application.yaml` and update the catalogue and product test expectations. Run `./gradlew check`.
- **web-api-marketplace: no PR.** The website reads the catalogue from service-api-marketplace's
  `/catalogue` (since web-api-marketplace 54df5e9, 6 Nov 2026), so the manual's `listedApis` /
  `shortCodes` change no longer exists. See `knowledge/web-api-marketplace.md` for the check.

## Step 8 — Try It Now registry and APIM (B2, B3)
Recipe: `knowledge/amp-try-it-now.md`. Run this only when Step 6 is on the default branch for
every environment where amp-try-it-now runs with `AUTH_KEY_SOURCE: ENTRA` (sbox, demo, aat and
prod today), not just the ones being added: the merge reaches all of them. A placeholder
audience satisfies this gate (the pods start); it stays TODO in the status table only until it's
replaced with the real id. One PR:
- `src/main/resources/registry/apis.yaml` entry.
- `fixtures/<code>.json` scenarios built from the spec's examples: active, restricted, 404 and
  400, with synthetic references.
- `contracts/<name>.openapi.yml` copied from a released tag, with its source header.
- `EntraRealmConfigTest` updated.
- In `apim/<env>.tfvars` for **sbox, demo, aat and prod** (prod once its Entra apps exist):
  - `apim_products.<code>` = `try-it-now-<product id>`
  - `apis.<code>` with `path = "amp/try/<code>"`, `service_url = "https://amp-try-it-now.<env host>/<code>"`,
    `entra_audience` = the **B1** id, `expose_paths = ["/scenarios"]`, `merge_spec_path`, a unique
    `display_name` and `try_it_auth_headers = true`
  - never set `name`
- Scan the contract for `$ref`s: inline any that point at files (e.g. `./examples/*.yaml`; APIM
  can't resolve them), and check `apim/apis.tf`'s merge carries every `components` section they
  use (`schemas` and `responses` since #37, `parameters` since #69).
- Run `./gradlew check` and `terraform fmt -check -recursive apim`.

## Step 9 — Administrators imports (A2, B3), after each first apply fails
A new product's first apply fails with "already exists" on the administrators group. For each
product and environment where that happened:
1. Take the id from the error: `gh run view <id> --log-failed` for GitHub Actions, or ask the user
   to paste it for Jenkins/ADO runs.
2. Check that it starts with `/subscriptions/`.
3. Add it to `imports.tf`: `administrators_product_group_ids["<code>"]["<apim instance>"]` in
   amp-try-it-now (sbox, demo, **aat** and prod each fail once), and `local.product_id` in the
   spec repo. Never add an instance before its first apply: an import of an object that doesn't
   exist yet fails the plan ("Cannot import non-existent remote object").

One PR per repo, batching the environments that are ready.

## Step 10 — Bruno collection (A6, B6)
Recipe: `knowledge/amp-bruno-collection.md`. Once Step 3 has applied, add:
- `cnp/CP/<CODE_U>` (the real API, A6) and `cnp/try-it-now/<CODE_U>` (the sandbox, B6) folders,
  each with a `folder.bru` docs block: token, gateway calls, scenarios, and the 401/403 cases
- variables in the environment file of **every** chosen environment: `SANDBOX.bru`, `PREVIEW.bru`,
  `DEMO.bru`, `AAT.bru`, and `PROD.bru` for prod once that file exists. `PREVIEW.bru` gets only the
  real-API (`cp*`) variables, because preview has no Try It Now. A later PR that adds an
  environment adds that environment's file.
- `.env.example` entries for every new secret
- assertions on response bodies, not just status codes

Follow whatever naming is on the default branch at the time.

## Step 11 — Verify end to end (read-only)
For each environment, print the commands from the manual's "Verify end to end", with values filled in:
1. `/scenarios` with a subscription key only
2. mint a token
3. decode it and check `aud`, `iss` and `roles`
4. call `amp/try/<code>` (not preview) and `amp/<code>`, in sbox, preview, demo, aat and prod
5. the developer portal of every environment lists the **real** API, not just the sandbox:
   `curl -s "https://<portal>/developer/apis?api-version=2022-04-01-preview"` shows `amp/<code>`
   as well as `amp/try/<code>`. The marketplace website lists an API as soon as its catalogue row
   and Try It Now product exist, so a missing A2 in one environment (pcr's demo) is easy to miss.

Check that the amp-try-it-now image tag includes the Step 8 merge commit. Map any failure through
`knowledge/troubleshooting.md` to the step that owns it.

---

## Every PR
1. Detect (Step 0). If the change is done or an open PR exists, report it and skip.
2. `gh repo clone hmcts/<repo> /tmp/onboard-<repo>` (or fetch an existing clone), then
   `git checkout -B onboard/<code>-<step> origin/HEAD`.
3. Patch with a Python script that asserts each anchor occurs exactly once. If an assert fails,
   **stop** and report; never patch blind.
4. Run the repo's checks, show `git diff`, and ask the user to confirm.
5. Commit, push, and `gh pr create` with What / Why / How to test, linking the PRs it depends on.
6. Report the URL.

## Rules
- **Never merge, never approve, never act in the Azure portal.**
- **Never write an id the user has not confirmed.** Validate every GUID and resource id.
- **Prod is confirmed separately**, even when it was in the chosen environments.
- **Never commit secrets.** Bruno secrets go only in `{{process.env.*}}`.
- **No AI-attribution lines** in commits or PR bodies in target repos.
- **Respect the order:** Step 3 before any audience; Step 6 merged before Step 8.
- **Repo variables are the only write outside a PR.** Show the values and their source repo, and
  set them only after explicit confirmation for that environment.
- On a `gh` permission error, tell the user which repo failed and stop.
- End every run with the status table, every PR URL, and what to wait for next.
