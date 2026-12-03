# Recipe: hmcts/amp-bruno-collection (A6, B6)

Default branch: `main`. Examples: #27 (dl — the template), #23/#26 (pcd), #29 (key naming).
Check open PRs that rename variables (e.g. #30, #31) and follow whatever naming is on `main`.

Run after the external-entra-id PR has applied (the audiences are needed).

## Files
- `cnp/.env.example` — new secret names, empty values
- `cnp/environments/<ENV>.bru` — every environment file present (SANDBOX, DEMO, …)
- `cnp/CP/<CODE>/` — the real API (A6): `folder.bru`, `Entra Token - <CODE>.bru`, one request per operation
- `cnp/try-it-now/<CODE>/` — the sandbox (B6): `folder.bru`, `Entra Token - <CODE>.bru`, scenarios,
  gateway calls, 401/403 cases

## Detect
```bash
gh api "repos/hmcts/amp-bruno-collection/contents/cnp/try-it-now/$CODE_U?ref=main" >/dev/null 2>&1 \
  && echo DONE || echo TODO
```

## Change
Copy the `DL` folders and rename, then:
- Environment files: add `<code>`-prefixed variables to **every** environment: the sandbox audience
  (B1 id for that directory), the API audience (A1 id), the gateway base URLs
  (`https://<public gateway>/amp/try/<code>` and `/amp/<code>`), synthetic test references, and
  subscription keys as `{{process.env.<NAME>}}`.
- `.env.example`: one line per new secret, no values.
- `folder.bru` docs: what the API is and what credentials it needs.
- Token requests: scope `{{<audience var>}}/.default`; set the token variable; assert the decoded
  `aud`.
- Gateway requests: send bearer and subscription key; assert the **body** (no "subscription key"
  error, expected fields), not just 200.
- 401/403 cases: no token, wrong audience, no role — assert each body as in `troubleshooting.md`.
- `seq` numbers continue from the last folder.

Never commit a secret; every secret comes from `.env`.

## PR
- Branch: `onboard/<code>-bruno`
- Title: `AMP-<n> <code>: CNP APIM and Try It Now requests`
- Body: What, Why (mirrors #27 for dl), How to test (which environment to select, which token
  request to run first), and that it needs the external-entra-id and amp-try-it-now PRs applied.
