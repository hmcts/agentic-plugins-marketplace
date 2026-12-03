# Recipe: hmcts/web-api-marketplace (A5) — no PR needed

Default branch: `master`.

**There is nothing to change in this repo.** The onboarding manual (A5) and the older pcd/dl PRs
(#205, #212) added the API to `catalogue.listedApis` and `applications.shortCodes` in
`config/default.json`. Commit 54df5e9 ("Read the API catalogue from the marketplace backend",
6 Nov 2026) removed both: the website now reads the catalogue from service-api-marketplace's
`/catalogue` and `/catalogue/{shortCode}`, and catalogue pages live at `/api-catalogue/<short code>`.

So the website lists an API as soon as service-api-marketplace serves it, which needs:
- the `marketplace_api` row with `listed = true` (Step 7), and
- the API published on that environment's developer portal (A2 applied, product visible to `guests`).

## Check (read-only, before reporting A5 done)
Confirm the config really has no catalogue list, in case it comes back:
```bash
gh api "repos/hmcts/web-api-marketplace/contents/config/default.json?ref=master" --jq .content \
  | base64 -d | grep -qE '"listedApis"|"shortCodes"' && echo "LIST IS BACK — read the file and ask the user" || echo "NO WEB CHANGE NEEDED"
```
If the list is back, stop and ask the user how the website lists APIs now; don't guess.

## Verify after deploy
Open `https://<marketplace web host>/api-catalogue/<code>`; it should show the title and the spec's
`info.description`.
