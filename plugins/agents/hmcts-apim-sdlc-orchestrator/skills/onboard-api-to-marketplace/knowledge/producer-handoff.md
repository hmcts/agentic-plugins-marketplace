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
   AUTH_ROLES: "app.read"
   If APIM sends the consumer's token on (prod, and every environment of a non-CP producer):
     AUTH_TENANT_ID: "<directory id>"          # API Marketplace directory for <env>
     AUTH_AUDIENCE: "<amp-api-<code> id>"      # bare GUID
   If APIM swaps it for a CP token (CP producers on sbox and preview):
     AUTH_TENANT_ID: "e2995d11-9947-4e78-9de6-d44e0603518e"   # CP nonlive (mdv)
     AUTH_AUDIENCE: "<spn_amp_api_<code>_publisher id>"
   CP producers on demo: no trust change. demo and preview reach the same SIT pods, so this would
   conflict with preview's. Raise the open demo token-exchange issue instead (troubleshooting.md).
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

**History, and when to raise a conflict.** dl and pcd were first pointed at the marketplace
directory (#146, #147, #152, #156), then moved back to CP tokens: #174 (dev) and #181 (sit) set
`AUTH_TENANT_ID` to the CP tenant, `AUTH_AUDIENCE` to the CP publisher app
(`spn_amp_api_<code>_publisher`), and added `ingressGateway: oauth`, because "APIM swaps the
consumer token for a CP token, and the oauth gateway only passes CP tokens".

- dev and SIT behind sbox and preview: CP trust is the **expected** setup (token exchange). Apply
  the CP branch of the template; nothing to raise.
- A CP service's **demo or prod** path, where APIM sends the marketplace token on: the manual says
  the service trusts the marketplace directory, but demo reaches the same SIT pods as preview.
  Raise this with the user and let them decide; do not guess.

- Branch: `onboard/<code>-cnp-auth-<env>`
- Title: `AMP-<n> <code> cnp: <what> on <env>`
- Body: cite the external-entra-id PR, name the APIM instance that validates, and warn that tokens
  for the old tenant or audience will get 401.

## Never
- Raise `shared-platform-services-infra` (network) changes. Tell the user to agree the path with the
  platform team.
