# Recipe: hmcts/web-api-marketplace (A5)

Default branch: `master`. Examples: #205 (pcd), #212 (dl).

## File
`config/default.json` only.

## Detect
```bash
gh api "repos/hmcts/web-api-marketplace/contents/config/default.json?ref=master" --jq .content \
  | base64 -d | python3 -c 'import json,os,sys; c=json.load(sys.stdin); r=os.environ["SPEC_REPO"]; print("DONE" if r in c["catalogue"]["listedApis"] else "TODO")'
```

## Change
Edit with Python's `json` module, preserving key order and the file's indentation (check whether
it is 2 spaces), then assert the diff is exactly two added lines.

```json
"catalogue": { "listedApis": [ …, "<spec repo name>" ] },
…
"shortCodes": { …, "<spec repo name>": "<code>" }
```

The repo name must match the amp-catalog `apis.json` entry and the service's `catalogue_name`.
Check where `shortCodes` sits (the manual calls it `applications.shortCodes`) and follow the file.

## Validate
`yarn install --frozen-lockfile && yarn test:unit` (and `yarn jest -c jest.routes.config.js` if present).

## PR
- Branch: `onboard/<code>-listing`
- Title: `AMP-<n>: list <code> in the catalogue`
- Body: what was added, that it pairs with the service-api-marketplace PR (link), How to test.
