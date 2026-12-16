# Onboarding manual — HMCTS API Marketplace and Try It Now

The manual for putting any producer's API on the HMCTS API Marketplace, and for giving it a Try It
Now sandbox. Every change is a pull request against infrastructure as code; nothing is done by hand
in the Azure portal. Values in angle brackets are yours to fill in: `<code>` is the API's short
code, `<producer host>` the producer's gateway host.

## Two tenants
Every onboarding spans two tenants.

| Tenant | What lives there | Who changes it |
|---|---|---|
| **API Marketplace** — the HMCTS CNP tenant, where the producer is onboarded | APIM (`sps-api-mgmt-<env>`) and its public application gateway, the developer portal, the marketplace service and website, Try It Now, and the Entra directories that issue consumers' tokens (managed by external-entra-id) | The AMP team, through the repositories in this manual |
| **Producer API Host** — the producer's own tenant, where the service runs | The service behind the API, the gateway or ingress in front of it, its network and its deployment configuration | The producer team |

Two things connect them, and both are set up in A3. **Trust:** the producer's service accepts only
tokens issued by the API Marketplace directory for that environment, for the API's own resource
app. **Network:** APIM reaches the producer's gateway over a private path agreed for that producer.

## What you are building
A consumer gets an app-only token from the API Marketplace's Entra directory, then calls APIM with
that token and a subscription key. APIM checks the subscription first, then its validate-jwt policy
checks the token, and only then forwards to the producer's gateway in the Producer API Host, where
the service checks the token again. Each step below builds one piece of that path.

Onboarding has two parts, and you need both:
- **Part A — the API itself.** Steps A1–A6, including the producer-side route, token trust and network path (A3).
- **Part B — its Try It Now sandbox.** Steps B1–B6. Try It Now is one shared service,
  amp-try-it-now, inside the API Marketplace tenant. It serves mock data for every API it knows;
  adding yours is configuration, not code.

Steps that change the same repository can share one pull request. Expect one in each of
external-entra-id, the API's spec repository, amp-try-it-now, service-api-marketplace,
web-api-marketplace, cnp-flux-config and amp-bruno-collection, the producer's own changes in the
Producer API Host, and an administrators import after each new product's first apply.

Two rules cost the most when discovered late:
- **One Entra resource app per API.** A token's `aud` claim names the app it was minted for, and
  APIM checks it before anything else. A shared app would make a token for one API valid for
  another. The sandbox gets its own app too, so a sandbox token is never valid against the real API.
- **Order matters.** The Entra apps must exist before anything can pin their audience: the client
  ids are generated when external-entra-id applies, and the APIM policies, the producer's service,
  Try It Now and the marketplace all need them.

## Network architecture
A consumer reaches APIM through a public application gateway; APIM sits on an internal VNet in the
API Marketplace tenant. A Try It Now call stays inside that tenant and goes through the hub
firewall into CNP. A call to the real API leaves it for the Producer API Host over a private path
agreed for each producer (A3).

`amp/<code>` goes to the producer's API in the Producer API Host; `amp/try/<code>` goes to Try It
Now inside the API Marketplace.

## Onboarding checklist
An API must meet every condition below before A1. If one fails, the producer fixes it in their own
repositories first; onboarding cannot work around it.

| # | Condition | How to check |
|---|---|---|
| 1 | **An OpenAPI spec with a variety of examples.** A released spec with `info.title` and `info.description`, and examples on every operation: several successful responses and each documented error (400, 401, 403, 404, 500). Synthetic data only. Try It Now's scenarios and the catalogue entry are built from it. | The `openapi-spec-reviewer` skill, run in the spec repository. |
| 2 | **Token validation in the service.** The service validates the Entra token itself: signature, `aud`, v2 `iss`, `exp`, `tid`, app-only, and the role `app.read`. | The `entra-token-validation` skill (`/entra-token-validation`), part of the hmcts-apim-sdlc-orchestrator plugin in agentic-plugins-marketplace. It audits the validation and adds or fixes it in HMCTS Spring Boot services; a service on another stack must show the same checks pass. |
| 3 | **Deployed and working** in every environment the marketplace fronts, and in production before production onboarding. | The service's health endpoint, then a call through the producer's gateway on `/<code>`. |
| 4 | **Supports OAuth 2.0.** Accepts app-only Entra v2 tokens from the client credentials flow, with no user sign-in. The spec declares a bearer JWT security scheme and applies it to every operation. | The spec's global `security` and `components.securitySchemes`; a client-credentials token accepted end to end (Verify end to end). |
| 5 | **Cleared for external exposure** and listed in amp-catalog. | The eligibility check in the `publish-api-to-catalog` skill. |
| 6 | **Reachable from APIM.** A private network path from the API Marketplace's APIM to the producer's gateway, a hostname APIM can resolve, and a TLS certificate APIM trusts. | Agreed with the platform team before A2 (A3), then proved by a call through APIM. |

**Already decided — apply these without asking:**
- Every API gets its own Entra resource apps, `amp-api-<code>` (A1) and `amp-api-try-<code>` (B1),
  even if the API's repository currently pins a shared app.
- The producer's service in each environment trusts the APIM instance that fronts it (A3: that
  directory's tenant and `amp-api-<code>`), whatever it trusts today. Nothing should be calling it,
  because the API is being onboarded for the first time.
- The backend path is the short code: `https://<producer host>/<code>` in every environment.
- Try It Now scenarios come from the examples in the API's OpenAPI spec (B2), not invented data.

## Before you start — decide four things

| Decision | Why it matters |
|---|---|
| **Short code** — a few lowercase letters | It becomes the APIM path (`amp/<code>`), the Try It Now path (`amp/try/<code>`), the display-name suffix, the catalogue key and every `<CODE>` variable. Expensive to change, so pick it once. |
| **APIM product id** | The sandbox's product is `try-it-now-` plus this. The marketplace stores both rather than deriving them. |
| **Backend host per environment** | The producer's gateway that APIM forwards to, one per producer environment. Put a non-live producer environment behind demo, so demo shows no live data. |
| **Environments** | Each environment needs its own APIM registration, subscription keys and workflow variables, and its own producer-side trust (A3). See Promoting to other environments. |

---

# Part A — Onboard the API

## A1. Register the API's Entra resource app
Repo: `hmcts/external-entra-id` — an entry in `tenants/<tenant>/config/apps.yaml` for each directory
the API runs in, usually in the same pull request as B1 and A4.

```yaml
- name: "amp-api-<code>"
  sign_in_audience: "AzureADMyOrg"
  app_roles:
    - value: "app.read"
      display_name: "app.read"
      description: "Read access to <API title> (<code>)"
      allowed_member_types: ["Application"]
```

- The client id is generated when the pipeline applies. Read it per tenant with
  `az ad app list --display-name amp-api-<code>`; A2, A3, A6 and the marketplace all need it.
  Developer accounts cannot sign in to the stg tenant (`db827888`, demo), so read demo's ids from
  the external-entra-id apply log in Azure DevOps instead.
- Token version 2 is set by the module (`requested_access_token_version = 2`). A v1 token has an
  `sts.windows.net` issuer and the policy refuses it.
- Once per directory, not per environment: sbox and preview share one directory, aat and demo
  another, prod its own.

> **Out of date (skill note, Dec 2026).** Every API on preview APIM pins the **stg** directory,
> not sbox's: preview, demo and aat share stg; sbox has its own. See `environments.md`.

## A2. Register the API in APIM
Repo: the API's spec repository — Terraform under `infrastructure/`, one `<env>.tfvars` per
environment, declaring the product, the API and its policy.

```hcl
api_mgmt_rg   = "rg-sps-platform-sbox"
api_mgmt_name = "sps-api-mgmt-sbox"
apim_product = {
  name                          = "<product id>"
  subscription_required         = true
  subscriptions_limit           = 20
  approval_required             = false
  published                     = true
  product_access_control_groups = ["developers", "administrators", "guests"]
}
entra_tenant_id = "d44f885c-4fac-47bf-afde-d7d861ec4d7b"
entra_client_id = "<amp-api-<code> client id in the sbox tenant, from A1>"
apis = {
  <api key> = {
    openapi_spec_path = "../src/main/resources/openapi/openapi-spec.yml"
    display_name      = "<API title> (<code>)"
    path              = "amp/<code>"
    service_host      = "<producer host>"
    service_path      = "/<code>"
    revision          = "1"
  }
}
```

- **Subscription required on both the product and the API.** The product setting alone leaves the
  API open to anyone who can reach the gateway.
- **The policy pins three things:** `aud` = the A1 client id as a bare GUID (not `api://…`),
  `iss` = `https://login.microsoftonline.com/<tenant>/v2.0` exactly, and the role `app.read`.
- `entra_tenant_id` and `entra_client_id` are required. The policy always carries validate-jwt and
  refuses a request with no Authorization header, in every environment.
- Check how `apis.tf` builds the backend URL from `service_host` and `service_path`, and that it
  comes out as `https://<producer host>/<code>`.
- `product_access_control_groups` must include `guests`, or the API is invisible on the developer
  portal and in the catalogue.
- **Pass the API description:** `api_description = try(local.api_specs[each.key].info.description, null)`
  in `apis.tf`. The import carries `info.description` into APIM only when the API is created;
  without this every later apply writes it back empty.
- **Workflow variables first.** The Terraform workflow builds its matrix from the `*.tfvars`
  filenames and reads `AZURE_CLIENT_ID_<ENV>`, `AZURE_SUBSCRIPTION_<ENV>` and
  `AZURE_SUBSCRIPTION_ID_<ENV>` as repository variables. Set them before adding an environment's
  tfvars, and make sure the repository is trusted by the DTS AMp identities in
  `hmcts/azure-github-federation-config`.
- **The first apply of a new product fails on the administrators group.** APIM attaches that group
  the moment a product is created, so Terraform finds a resource it was about to create. An import
  block for an object that does not exist yet fails at plan, so it cannot be written in advance:
  apply, copy the id from the error into `imports.tf`, apply again. Once per product per environment.

## A3. Producer API Host: route, token trust and network
This is the producer's side of the onboarding, done in the Producer API Host by the producer team,
plus the network path between the two tenants. APIM gets a 404 or a 500 until all three are in place.

1. **Route.** The producer's gateway routes `/<code>` to the service, stripping the prefix if the
   service expects it. Until it does, APIM's calls get a 404 from the producer.
2. **Token trust.** APIM passes the caller's token through, and the service validates it again
   (checklist item 2). In each producer environment, set it to the directory and A1 app of the APIM
   instance that fronts it. Otherwise the gateway accepts the token and the service answers 401.
   The HMCTS Spring Boot services read it from:
   ```yaml
   AUTH_MODE: ENFORCE
   AUTH_TENANT_ID: "<API Marketplace directory for this environment>"   # sbox d44f885c, demo db827888, prod 0d0315f6
   AUTH_AUDIENCE: "<amp-api-<code> client id in that directory>"
   AUTH_ROLES: "app.read"
   ```
   A service instance accepts one tenant and audience, so each producer environment can be fronted
   by only one APIM instance per API.

   > **Skill note:** superseded for Common Platform services. Their pods trust CP tokens only
   > (cp-vp-aks-deploy #174/#181; prp/prd trust the CP live directory), and APIM swaps the
   > consumer's token for a CP token. Set `AUTH_TENANT_ID` to the environment's CP directory and
   > `AUTH_AUDIENCE` to `spn_amp_api_<code>_publisher`. See `token-exchange.md` and `producer-handoff.md`.
3. **Network.** APIM sits on the SPS VNet in the API Marketplace tenant. Reaching a gateway in the
   producer's tenant needs a private path agreed with the platform team before any pull request —
   typically a cross-tenant VNet peering declared in `shared-platform-services-infra`, with matching
   routes and firewall rules on the producer side. APIM must also resolve `<producer host>` and
   trust its TLS certificate. Prove it with a call through APIM: a 500 at once is DNS, a 500 after
   about 20 seconds is routing or a firewall.

## A4. Grant each consumer access
Repo: `hmcts/external-entra-id` — an `application_permissions` entry on the consumer, naming your
resource app: grant the test client `amp-test-external-client` `app.read` on `amp-api-<code>` and
`amp-api-try-<code>` in each directory.

- This grant is for the test client only. `amp-test-external-client` is the consumer the Bruno
  collection and Verify end to end use; nothing deployed uses it. Real consumers need no
  external-entra-id change: they register through the Marketplace, and service-api-marketplace
  grants their roles at registration on the app named by `ENTRA_RESOURCE_APP_ID_<CODE>` (B4).
- Without a grant the token request still succeeds: Entra returns a valid token with no `roles`
  claim, and the API answers 403. After a grant merges, Entra can keep issuing tokens without the
  role for a few minutes; requesting a fresh token fixes it.

## A5. Get the API into the marketplace catalogue
The catalogue is read from the developer portal: service-api-marketplace reads the portal of its
environment's APIM instance and serves it at `GET /catalogue`. There is no catalogue pull request —
an API appears once A2 has applied with its product published and visible to guests. Its title is
the APIM display name and its description is the spec's `info.description`. The portal must also
have been published in that environment.

```bash
curl -s "https://amp-portal.sandbox.api.hmcts.net/developer/apis?api-version=2022-04-01-preview"
```

For self-service subscription, the marketplace holds one row per API in `marketplace_api`
(`hmcts/service-api-marketplace`, a Flyway migration), plus its resource app id per environment as
`ENTRA_RESOURCE_APP_ID_<CODE>`.

| Field | Value | Notes |
|---|---|---|
| `short_code` | `<code>` | The key |
| `product_id` | `try-it-now-<product id>` | The product keys are issued against — the sandbox's |
| `gateway_path` | `amp/try/<code>` | The path consumers call — the sandbox's |
| `role` | `app.read` | What a grant assigns |
| `apim_api_name` | the API's name in APIM | Read from the portal's `/developer/apis` |
| `domain`, `platform` | the producer's domain and platform | Not null |

Self-service issues Try It Now access: a consumer who registers is subscribed to the sandbox
product and granted on `amp-api-try-<code>` (B4). Access to the real API is requested separately.

The website reads the amp-catalog feed, filtered by `catalogue.listedApis`, so a new API also needs
its repository name there and its short code in `applications.shortCodes` in `hmcts/web-api-marketplace`.

> **Out of date (skill note, Dec 2026).** web-api-marketplace commit 54df5e9 (6 Nov 2026) removed
> `listedApis` and `shortCodes`; the website now reads the catalogue from service-api-marketplace's
> `/catalogue`. No web-api-marketplace change is needed — see `web-api-marketplace.md`.

## A6. Add the API to the Bruno collection
Repo: `hmcts/amp-bruno-collection` — a folder named for the short code in the producer's collection,
with a `folder.bru` whose docs block says what the API is and what credentials it needs.

- Prefix every environment variable with the short code (`<code>BaseUrl`, `<code>Audience`) and add
  it to every environment file.
- Secrets come from `.env` as `{{process.env.NAME}}`, documented in `.env.example`. Never commit one.
- Assert the response body, not just the status — three different refusals all return 401 (see
  Verify end to end).

---

# Part B — Add the API to Try It Now
Try It Now is where a consumer builds their integration, OAuth flow included, before asking for the
real API. It serves only recorded mock data that matches the OpenAPI contract, and it validates
real tokens. One service, amp-try-it-now, serves every sandbox from inside the API Marketplace
tenant: it reads the API from the first path segment (`/<code>/…`), so adding an API is
configuration in that repository plus the same Entra, APIM and marketplace pieces as Part A.
Nothing changes in the Producer API Host.

sbox and demo use the ENTRA realm (real Entra tokens); local, preview and the AAT staging slot use
SELF_ISSUED. `GET /scenarios` lists the test data a consumer can use.

> **Out of date (skill note, Dec 2026).** aat and prod run ENTRA too (cnp-flux-config
> `apps/amp/amp-try-it-now/{aat,prod}.yaml`), and Try It Now doesn't run in preview. Every
> registered API needs `AUTH_AUDIENCE_<CODE>` in sbox, demo, aat and prod before B2 — see `cnp-flux-config.md`.

## B1. Register the sandbox's own Entra resource app
Repo: `hmcts/external-entra-id`, named `amp-api-try-<code>`, with `app.read`. Once per directory, in
the same pull request as A1.

## B2. Register the API in the engine
Repo: `hmcts/amp-try-it-now` — three files, no Java.
- `src/main/resources/registry/apis.yaml` — short code, title, catalogue name, product id, role,
  audienceEnv and the operations, with path parameters named as in the spec.
- `src/main/resources/fixtures/<code>.json` — the recorded scenarios: an active record, a restricted
  one, a not-found (404) and a bad request (400). Build the response bodies from the examples in
  the spec, keeping references synthetic.
- `contracts/<name>.openapi.yml` — a vendored copy of the spec at a released tag, merged into the
  sandbox API that APIM imports.

```yaml
- shortCode: <code>
  title: <API title>
  catalogueName: <spec repository name>
  productId: <product id>
  role: app.read
  audienceEnv: AUTH_AUDIENCE_<CODE>
  operations:
    - id: <operationId>
      method: GET
      path: /<path as in the spec>
```

**Merge after B4.** In the ENTRA realm the engine refuses to start if a registered API has no
`AUTH_AUDIENCE_<CODE>`, so the Flux audience must be live in every ENTRA environment first.
`EntraRealmConfigTest` needs the new variable added too.

## B3. Register the sandbox in APIM
Repo: `hmcts/amp-try-it-now`, Terraform under `apim/` — one entry in `apim_products` and one in
`apis` in each environment's tfvars. Product `try-it-now-<product id>`, path `amp/try/<code>`.

- `service_url` ends in `/<code>`: `https://amp-try-it-now.<env>.platform.hmcts.net/<code>`. The
  engine resolves the API from that segment; the bare host 404s every operation.
- `entra_audience` is the B1 app, never the A1 one.
- `expose_paths = ["/scenarios"]` and `merge_spec_path` pointing at the vendored contract, so
  consumers see one API. `/scenarios` is exempt from validate-jwt but still needs a subscription key.
- **Two applies per environment, as in A2.** The sandbox product's first apply fails on the
  administrators group. Add the id from the error to `administrators_product_group_ids` in
  `apim/imports.tf`, keyed by short code and then APIM instance, and apply again.
- **Entra validation is always on.** Every environment's tfvars must set `entra_tenant_id` and every
  API its `entra_audience`; both are required and validate-jwt is unconditional. The pod in that
  environment must run `AUTH_KEY_SOURCE: "ENTRA"`, or the gateway rejects every token it issues.

## B4. Point the engine and the marketplace at the sandbox audience
Repo: `hmcts/cnp-flux-config`, two files per environment carrying the same GUID (the B1 client id
for that directory):
- `apps/amp/amp-try-it-now/<env>.yaml` — `AUTH_AUDIENCE_<CODE>`.
- `apps/amp/amp-marketplace/<env>.yaml` — `ENTRA_RESOURCE_APP_ID_<CODE>`. Until it is set, a grant
  for the API answers 503; the pod still starts.

`AUTH_KEY_SOURCE: "ENTRA"` and `AUTH_TENANT_ID` must already be set in that environment (B3). sbox
and demo run ENTRA; prod still runs SELF_ISSUED until its resource apps exist.

## B5. Point the marketplace catalogue at Try It Now
Repo: `hmcts/service-api-marketplace` — `try_it_now_product_id` on the A5 row, with `product_id` and
`gateway_path` pointing at the sandbox. Usually the same migration as A5.

## B6. Add the sandbox to the Bruno collection
Repo: `hmcts/amp-bruno-collection`, `cnp/try-it-now/`: scenarios, a token request, the API direct and
through the gateway, and the 401/403 cases. Raise it together with A6 once B1 has applied.

**Credentials for `.env`.** The test client's client id and secret are in the directory's Key Vault
(`kvspsextidsbox` for sbox, `kvspsextidaat` for demo), readable by the users listed in its
`secret_reader_users` in external-entra-id. Subscription keys come from the developer portal, or
from the product's subscriptions in that environment's APIM. A secret older than its
`secret_validity` stops working: Entra answers `AADSTS7000215`.

---

# Verify end to end
1. **The engine runs your code.** B2 reaches the pods only after amp-try-it-now's Jenkins master
   build promotes a `prod-<sha>` image, which needs every stage green, prod Terraform plan included,
   and Flux rolls it out. Compare the image tag on `amp-try-it-now-java` with B2's merge commit.
   Until then the engine answers 404 `No API is registered at this path`.
2. **Through the gateway, the unauthenticated endpoint** —
   `GET https://sps-api-mgmt.sandbox.api.hmcts.net/amp/try/<code>/scenarios` with only a
   subscription key. A 200 proves DNS, routing, the product, the API and the subscription.
3. **Mint a token** — `client_credentials`, scope `<amp-api-try-<code> client id>/.default`. A 200 proves B1.
4. **Decode it.** `aud` is the bare GUID, `iss` ends `/v2.0`, `roles` contains `app.read`. No
   `roles` means the grant (A4) is missing or still propagating.
5. **Call a real operation** on `amp/try/<code>` with token and key. A 200 is the whole sandbox
   chain. Repeat against `amp/<code>` with an `amp-api-<code>` token: a 200 there proves the route,
   token trust and network path into the Producer API Host (A3).

See `troubleshooting.md` for the result table.

**VPN.** Run the gateway requests with the VPN down and the requests straight to the Try It Now
engine with it up: `sps-api-mgmt.<env>.api.hmcts.net` does not resolve on the VPN, and
`amp-try-it-now.<env>.platform.hmcts.net` resolves only on it.

# Promoting to other environments
See `environments.md` for the environment table.

| Piece | How often |
|---|---|
| Resource apps (A1, B1) and consumer grants (A4) | Once per directory; reuse the client id across environments that share one |
| APIM registration (A2, B3), administrators import, workflow variables | Every environment |
| Producer route, token trust and network path (A3) | Every producer environment behind an APIM instance |
| Flux audiences (B4) | Every environment Try It Now runs in |
| Bruno environment values | Every environment — credentials do not carry across directories |
| Catalogue row (A5) | Once |

# Every PR, in order

| # | Repo | What it does | Blocks |
|---|---|---|---|
| A1, A4, B1 | external-entra-id | `amp-api-<code>`, `amp-api-try-<code>`, test-client grants | Everything with an audience |
| A3 | Producer API Host (the producer's repositories) | `/<code>` route; the service trusts A1's app in the fronting directory | Any call reaching the producer |
| A3 | shared-platform-services-infra, if agreed | The private network path between the tenants | Any call reaching the producer |
| A2 | API spec repository | APIM product, API, policy pinning A1's audience, description | Any call |
| A5, B5 | service-api-marketplace | `marketplace_api` row, pointed at Try It Now | Self-service |
| A5 | web-api-marketplace | `listedApis` and `shortCodes` — **no longer needed** (skill note: see A5) | The website listing |
| B4 | cnp-flux-config | `AUTH_AUDIENCE_<CODE>`, `ENTRA_RESOURCE_APP_ID_<CODE>` | B2 merging; any sandbox token working |
| B2, B3 | amp-try-it-now | Registry, scenarios, contract; sandbox product and API | Gateway access to the sandbox |
| A6, B6 | amp-bruno-collection | The API's and the sandbox's requests | Nothing |
| A2, B3 | API spec repository, amp-try-it-now | administrators import, after each new product's first apply fails | That environment's apply |

The external-entra-id pull request comes first: its client ids are needed by A2, A3, B3, B4 and the
Bruno collection. The network path in A3 is agreed before A2, because nothing past APIM works
without it. The marketplace and website pull requests need no client id and can merge at any time.
B4 must merge before B2.
