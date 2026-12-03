# Recipe: hmcts/service-api-marketplace (A5, B5)

Default branch: `master`. Examples: #207 (pcd), #211 (dl), #217 (`apim.try-it-now-apis`).

## Files
- `src/main/resources/db/migration/V1.0NN__add_<code>.sql`
- `src/main/resources/application.yaml`
- Tests: `CatalogueIntegrationTest`, `ProductIntegrationTest` (list indices and `$.length()`),
  `WireMockPortalInitialise` (portal stub)

No chart change: per-environment values live in cnp-flux-config (B4).

## Detect
```bash
gh api "repos/hmcts/service-api-marketplace/contents/src/main/resources/db/migration?ref=master" \
  --jq '.[].name' | grep -q "__add_$CODE_L.sql" && echo DONE || echo TODO
```
Also grep the migrations for `'$CODE_L'` as a short_code, in case the file was named differently.

## Choosing the migration version
The aat database is shared by every PR's preview, and Flyway runs with
`ignore-migration-patterns: "*:missing,*:future"`. A version another open PR has already applied
in aat clashes.
1. Highest version on master: list `db/migration`.
2. Versions used by open PRs:
   `gh pr list --repo hmcts/service-api-marketplace --state open --json number --jq '.[].number' | xargs -I{} gh pr diff {} --repo hmcts/service-api-marketplace --name-only | grep db/migration`
3. Pick a number above all of them. Gaps are fine (pcd moved 1.024 → 1.025; dl skipped to 1.026).

## Change 1 — migration
```sql
insert into marketplace_api (short_code, title, catalogue_name, product_id, try_it_now_product_id, gateway_path, role,
                             team, domain, platform, docs_url, repo_url, listed, apim_api_name)
  values
    ('<code>', '<API title>', '<spec repo name>',
     'try-it-now-<product id>', 'try-it-now-<product id>', 'amp/try/<code>', 'app.read',
     'api-marketplace', '<domain>', '<platform>',
     'https://hmcts.github.io/<spec repo name>/',
     'https://github.com/hmcts/<spec repo name>',
     true, '<APIM API name>');
```
- `product_id` and `try_it_now_product_id` are both the sandbox product (self-service issues Try It Now access).
- `apim_api_name` is the real API's name in APIM, read from the portal's `/developer/apis`
  (dl: `crime-defendant-details-api`). Ask the user if A2 has not applied yet.
- Check the current column list in the latest migration touching `marketplace_api`; add any new
  not-null column.

## Change 2 — `application.yaml`
```yaml
entra:
  resource-app-ids:
    <code>: ${ENTRA_RESOURCE_APP_ID_<CODE>:<sbox amp-api-try-<code> id>}
apim:
  try-it-now-apis:
    <code>: ${APIM_TRY_IT_NOW_API_<CODE>:try-it-now-<code>}
```
The default is the sbox sandbox app, so a local grant works before Flux is set.

## Change 3 — tests
- Catalogue and product lists are ordered by title and short code: shift indices and bump
  `$.length()`.
- `WireMockPortalInitialise`: `public static final String <CODE> = "<apim_api_name>";` and a
  `publish(<CODE>, """<info.description>""")`.

## Validate
`./gradlew check`

## PR
- Branch: `onboard/<code>-catalogue`
- Title: `AMP-<n>: add <code> to the catalogue`
- Body: the row and why each value; why this migration version; the default app id and its
  external-entra-id PR; the test changes; How to test (`./gradlew check`, `GET /catalogue`,
  `GET /catalogue/<code>` shows `resourceAppId`). The website lists the API from this row, so
  there is no paired web-api-marketplace PR.
