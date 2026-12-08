# Recipe: producer hand-off (A3)

The producer team makes these changes in the Producer API Host. The skill writes the hand-off and
does not raise PRs in producer repos, except the optional cp-vp-aks-deploy case below.

## Hand-off template (one section per producer environment)

```
<API title> (<code>) — onboarding to the HMCTS API Marketplace, <env>

APIM instance fronting you: sps-api-mgmt-<env>
Your host APIM will call:   https://<producer host>/<code>

1. Route
   Route /<code> on <producer host> to the service (strip the prefix if the service expects it).
   Until this is done APIM gets a 404 from your gateway.

2. Token trust — set on the service in this environment
   AUTH_MODE: ENFORCE
   AUTH_TENANT_ID: "<directory id>"          # API Marketplace directory for <env>
   AUTH_AUDIENCE: "<amp-api-<code> id>"      # bare GUID
   AUTH_ROLES: "app.read"
   One instance accepts one tenant and audience, so it can be fronted by only one APIM instance.

3. Network
   APIM (SPS VNet, API Marketplace tenant) must reach <producer host> over the private path agreed
   with the platform team, resolve the name, and trust its TLS certificate.
   A 500 at once = DNS; a 500 after ~20 s = routing or firewall.

How we'll check: GET https://<public gateway>/amp/<code>/<operation> with an amp-api-<code> token
and a subscription key returns 200.
```

## Optional — CP services deployed from hmcts/cp-vp-aks-deploy
Only if the producer is a Common Platform service with a `-cnp` overlay there and the user asks.

- Files: `vp-config/services/service-cp-<name>-cnp/<env>.yml` (dev, sit, …), and
  `vp-config/services_values.yml` if the service needs `ingressGateway`.
- Change the `AUTH_*` env block as in the template above.

**A CP service trusts CP tokens, not the marketplace directory.** dl and pcd were first pointed
at the marketplace directory (#146, #147, #152, #156), then moved back: #174 (dev) and #181 (sit)
set `AUTH_TENANT_ID` to the CP tenant, `AUTH_AUDIENCE` to the CP publisher app
(`spn_amp_api_<code>_publisher`), and added `ingressGateway: oauth`, because APIM swaps the
consumer token for a CP token and the oauth gateway only passes CP tokens. hrds, pcr, rcc, pcd, dl
and cpci all work this way now. The hand-off template above describes the non-CP case; for a CP
producer, hand over the CP tenant and publisher audience instead, and configure the swap in APIM
with `knowledge/cp-token-exchange.md`.

- Branch: `onboard/<code>-cnp-auth-<env>`
- Title: `AMP-<n> <code> cnp: <what> on <env>`
- Body: cite the external-entra-id PR, name the APIM instance that validates, and warn that tokens
  for the old tenant or audience will get 401.

## Never
- Raise `shared-platform-services-infra` **network** changes (`networking`, `hub_app_gw_*`,
  `apim_appgw_*`). Tell the user to agree the path with the platform team. The token exchange
  identity and fragment in that repo are APIM configuration and are in scope — see
  `knowledge/cp-token-exchange.md`.
