---
name: correlation-id-tracing
description: Use when the user wants to audit, add or fix correlation ID tracing (X-Correlation-Id) in a service-cp-* Spring Boot service, or asks why a request can't be followed from the APIM gateway through a service to its backend. Discovers the repo's inbound filter, outbound clients and interceptors, message producers and consumers, tests, paired api-cp-* spec and APIM policies, checks them against the estate tracing standard (CT1–CT12), reports PASS/FAIL per rule with file references, then offers to apply the fixes.
---

# Skill: Correlation ID Tracing

Checks that one `X-Correlation-Id` follows a request from the APIM gateway, through the service,
to every backend it calls, and fixes the gaps. The standard is in
`knowledge/tracing-standard.md`; read it first and cite its rule IDs (CT1–CT12) in every finding.

## Trigger

Invoke when a user asks to:

- Audit, review or check correlation ID, trace ID or request tracing in a `service-cp-*` repo
- Add tracing to a new service, or migrate one that reads `traceId` / `spanId`
- Explain why logs for one request can't be joined across the gateway, the service and the backend

Invocation command: `/correlation-id-tracing`

**Scope:** one `service-cp-*` repo per run, plus its paired `api-cp-*` repo when it is checked
out alongside. Never assume a class name, package or sibling repo; discover them.

---

## Prerequisites

1. Read `knowledge/tracing-standard.md`.
2. Work from the repo's default branch as fetched now: `git fetch` (it only updates remote-tracking
   refs), find the branch with `git ls-remote --symref origin HEAD`, then read files with
   `git show origin/<branch>:<path>`.
   Use the current branch only when the user says they are reviewing their own change. Say which
   one in the report.
3. Look in `src/main` for production code; tests are only for CT8.

---

## Discovery

Find each of these by searching, and record the file and line you relied on. If something is
not found, that is a finding, not a reason to stop.

| What | How to find it |
|---|---|
| Inbound filter | Classes extending `OncePerRequestFilter` (or implementing `Filter`) that call `getHeader(`; note every header name they read and whether they generate a value |
| ID generator | What the filter calls to create an ID (for example a `UUIDService` or `UUID.randomUUID()`) |
| Outbound clients | Every `RestClient`, `RestTemplate` and `WebClient` bean, builder and direct construction (`RestClient.create()`, `new RestTemplate()`, `WebClient.create()`); then every class that injects or builds one |
| Outbound interceptor | Classes implementing `ClientHttpRequestInterceptor` or `ExchangeFilterFunction`, and **where each is registered** (`requestInterceptor(`, `interceptors(`, `getInterceptors().add(`, `filter(`). An interceptor with no registration is unwired |
| Messaging | Service Bus or other message senders and processors; how the ID is set on a message and restored on receipt |
| Non-request work | `@Scheduled`, message listeners, `@Async`: threads where MDC starts empty |
| Tests | Tests that mention the filter, the interceptor or the header; look for conditional assertions (`if (...) { assert...`) and for whether the outbound header is verified on a backend stub |
| Paired spec | The `api-cp-*` artefact whose generated interface the service's controllers implement (a service may also depend on specs it only calls). Judge CT9 and CT10 on that repo's default branch (it is what deploys and what the next release pins); if the service pins an older version, say whether it differs. Find its OpenAPI spec and its Terraform APIM import (search the whole repo, the folder varies) |
| APIM policies | Every policy XML in the spec or service repo (every API it defines, not only the main one), and every `<return-response>` and `on-error` block in them. Policy fragments included from another repo, and rejections from policies such as `rate-limit-by-key` or `quota-by-key`, are out of reach: name them as not checked |
| Docs | `CLAUDE.md` and `docs/*.md` lines describing tracing or the filter |

---

## Checks

For each rule CT1–CT12, record PASS, FAIL or N/A with evidence. Read the code, not just names:
a filter that resolves the ID twice can pass a quick grep and still put different values in MDC
and the response (CT3).

- CT1: the filter reads `X-Correlation-Id` and no other tracing header.
- CT2: missing **and** blank values both produce a generated ID (a `== null` check alone fails).
- CT3: the ID is resolved once and the same value goes to MDC (key `X-Correlation-Id`) and the
  response; it is removed in `finally`; the log encoder emits MDC.
- CT4: the response always carries the ID, not only when the caller sent one.
- CT5: every client path found in discovery goes through a registered interceptor. List any
  client that bypasses it.
- CT6: the interceptor never sends `null` or a blank value. N/A only when no interceptor class
  exists (CT5 already fails); an interceptor that exists but isn't registered is still checked.
- CT7: messages carry the ID as a string property and consumers restore it to MDC; flag any
  `UUID.fromString` on the ID. N/A if the service sends no messages.
- CT8: present / missing / blank filter tests, an interceptor test, and an integration test
  asserting response header, log field and outbound header, with no conditional assertions.
- CT9: the spec declares the header (optional on requests, on every response, typed as a plain
  string), or the APIM import adds it. N/A if the paired spec repo isn't available; say so.
- CT10: every `<return-response>` sets `X-Correlation-Id`. N/A if no policy is in the repos.
- CT11: the tracked `CLAUDE.md` and `docs/*.md` are silent on the filter's behaviour, or accurate.
  A gitignored `.claude/CLAUDE.md` that only holds imports is out of scope.
- CT12: search `src/main` for `@RequestHeader` bindings of the header typed `UUID` and for
  `UUID.fromString` on the ID.

**Severity:** CT1, CT2 (missing case), CT4 and CT5 are Critical: the ID is lost. CT2 (blank case),
CT3, CT6, CT7, CT8 and CT12 are Warning. CT9, CT10 and CT11 are Info. A blank inbound value is
counted under CT2 only, not CT4. A client bean that nothing uses goes in the evidence, not in a
verdict. When a rule fails for more than one reason, give the highest severity and name each
failing case in the evidence. Leave the severity cell empty for PASS and N/A rows.

**Conditional assertions:** an `if` (or ternary) that decides whether an assertion runs, or a
`try`/`catch` that swallows an assertion failure. Fixture builders and teardown null checks don't
count.

---

## Output Format

```markdown
### Correlation ID Tracing Report

**Service:** `<repo>` (`<branch>` at `<short sha>`)
**Paired spec:** `<api-cp-* repo or "not checked out">`

| Rule | Verdict | Severity | Evidence | Fix |
|---|---|---|---|---|
| CT1 Header read | PASS / FAIL | Critical | `path/File.java:NN` reads `traceId`, `spanId` | Read `X-Correlation-Id` only |
| ... | | | | |

**Result:** N of M applicable rules pass (N/A rules are left out of M); open: N Critical, N Warning, N Info.

#### What this means
One or two sentences: where today an ID is lost or missing, in plain words.
```

Keep the evidence column to file and line plus a few words. Don't paste code into the report.

---

## Remediation

After the report, offer to apply the fixes in this order, one commit, on a new branch:

1. Inbound filter (CT1–CT4), following the shape in the standard and the repo's own packages,
   ahead of any filter that can reject a request.
2. Outbound interceptor and its registration on every client path found (CT5, CT6).
3. Messaging (CT7), if present.
4. Tests (CT8): replace conditional assertions; verify the outbound header on the backend stub.
5. `CLAUDE.md` (CT11).

Then run `./gradlew build` (tests, PMD, `-Werror`) and report the result. CT9 and CT10 live in
other repos (spec, APIM policy); list them as follow-ups with the exact file to change rather
than editing those repos unasked.

## Rules for the fix

- Keep any non-tracing MDC fields the old filter set.
- Don't introduce a second filter; replace the legacy one.
- Don't hard-code environment names, URLs or repo names in code or tests.
- Follow `context/shared-code-rules.md` for tests (fixed fixture values, naming).
