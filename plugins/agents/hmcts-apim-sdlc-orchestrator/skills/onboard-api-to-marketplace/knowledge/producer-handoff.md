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
   If APIM sends the consumer's token on (every environment of a non-CP producer):
     AUTH_TENANT_ID: "<directory id>"          # API Marketplace directory for <env>
     AUTH_AUDIENCE: "<amp-api-<code> id>"      # bare GUID
   If APIM swaps it for a CP token (CP producers; token-exchange.md):
     AUTH_TENANT_ID: "e2995d11-9947-4e78-9de6-d44e0603518e"   # dev/SIT (sbox, preview): CP nonlive (mdv)
                   or "77f54315-6dde-4fe7-9e17-74762c3eb096"   # prp/prd (aat, prod): CP live (mpd)
     AUTH_AUDIENCE: "<spn_amp_api_<code>_publisher id in that directory>"
   CP producers on demo: no trust change. demo and preview reach the same SIT pods, which already
   trust mdv. Token exchange isn't supported on demo, so demo's amp/<code> answers 401 for a
   CP producer (known limitation; Try It Now still works).
   One instance accepts one tenant and audience, so every APIM instance in front of it must send
   the same kind of token.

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

- CP trust is the **expected** setup in every environment, because APIM swaps the token. Apply the
  CP branch of the template; nothing to raise. The manual's "trust the marketplace directory" is
  superseded for CP services.
- Where an environment's token exchange isn't in place yet (status in `token-exchange.md`), don't move the pods to the marketplace directory. List the missing layers from
  `token-exchange.md` instead.

- Branch: `onboard/<code>-cnp-auth-<env>`
- Title: `AMP-<n> <code> cnp: <what> on <env>`
- Body: cite the external-entra-id PR, name the APIM instance that validates, and warn that tokens
  for the old tenant or audience will get 401.

## Never
- Raise `shared-platform-services-infra` (network) changes. Tell the user to agree the path with the
  platform team.
