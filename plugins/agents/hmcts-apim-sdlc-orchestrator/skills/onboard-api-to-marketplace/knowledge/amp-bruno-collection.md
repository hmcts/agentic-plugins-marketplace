# Recipe: hmcts/amp-bruno-collection (A6, B6)

Default branch: `main`. Examples: #27 (dl — the template), #23/#26 (pcd), #29 (key naming).
Check open PRs that rename variables (e.g. #30, #31) and follow whatever naming is on `main`.

Run after the external-entra-id PR has applied (the audiences are needed).

## Files
- `cnp/.env.example` — new secret names, empty values
- `cnp/environments/<ENV>.bru`: `SANDBOX.bru` (sbox), `PREVIEW.bru` (preview: real API only),
  `DEMO.bru` (demo), `AAT.bru` (aat), `PROD.bru` (prod, once the file exists). Not
  `AAT-STAGING.bru` or `LOCAL.bru`.
- `cnp/CP/<CODE>/` — the real API (A6): `folder.bru`, `Entra Token - <CODE>.bru`, one request per operation
- `cnp/try-it-now/<CODE>/` — the sandbox (B6): `folder.bru`, `Entra Token - <CODE>.bru`, scenarios,
  gateway calls, 401/403 cases

## Detect
The folders alone aren't enough: each environment needs its variables. Variables are named
`cp<Code>…` / `cpAudience<Code>` (real API) and `tin<Code>…` / `tinAudience<Code>` (Try It Now),
where `<Code>` is the short code with an initial capital (`Pcr`).
```bash
for d in CP try-it-now; do
  gh api "repos/hmcts/amp-bruno-collection/contents/cnp/$d/$CODE_U?ref=main" >/dev/null 2>&1 \
    && echo "folder $d DONE" || echo "folder $d TODO"
done
for f in SANDBOX PREVIEW DEMO AAT PROD; do
  body=$(gh api "repos/hmcts/amp-bruno-collection/contents/cnp/environments/$f.bru?ref=main" --jq .content 2>/dev/null | base64 -d 2>/dev/null) \
    || { echo "$f: no file"; continue; }
  cp=$(grep -c "cpAudience$CODE_C" <<<"$body"); tin=$(grep -c "tinAudience$CODE_C" <<<"$body")
  echo "$f cp=$cp tin=$tin"
done
```
(`CODE_C` = the code with an initial capital.) An environment is DONE when its file has the
`cp` variables, plus the `tin` variables everywhere except PREVIEW. A missing `PROD.bru` is TODO
only when prod is chosen; say the file has to be created.

## Change
Copy the `DL` folders and rename, then:
- Environment files: add the variables to the file of **every** chosen environment
  (`SANDBOX`, `PREVIEW` real-API only, `DEMO`, `AAT`, `PROD`): the sandbox audience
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
