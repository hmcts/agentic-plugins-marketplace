# Correlation ID Tracing Standard

The single rule set for how a `service-cp-*` service carries a correlation ID. Every agent and
skill in this plugin that mentions tracing defers to this file. Nothing here names a particular
service: apply it to whichever repo is in front of you, and discover that repo's classes rather
than assuming them.

## What the platform already does

- **Header:** `X-Correlation-Id`. It is the only tracing header. Custom `traceId` / `spanId`
  request headers are legacy: nothing upstream sends them.
- **Gateway:** the APIM global policy sets `X-Correlation-Id` from `context.RequestId` when the
  caller sends none (`exists-action="skip"`), and echoes it on the response and on errors. So a
  service behind APIM always receives one, and it is also the value APIM logs as its request ID.
- **Optional at the edge:** consumers may send their own ID; they are never required to. A
  mandatory header would turn a missing value into a 400 and break the developer portal's Try it
  panel.
- **W3C `traceparent`** is enabled at the gateway for Application Insights correlation. It is for
  machines; `X-Correlation-Id` is the value people quote to support. Keep both.
- **Micrometer/OpenTelemetry `traceId` and `spanId`** are put in MDC by Spring's own tracing and
  appear in logs and in `ErrorResponse.traceId`. They are not the correlation ID and are out of
  scope here: don't remove them, and don't write a filter value into those MDC keys (it would
  overwrite Spring's). Only custom `traceId`/`spanId` **request headers** are legacy.

## Rules

Each rule has an ID so reviews and reports can cite it.

| ID | Rule |
|---|---|
| CT1 | One inbound filter (`OncePerRequestFilter`) reads `X-Correlation-Id`. No other tracing header is read. It runs before any filter that can reject a request (authentication, client ID), normally at `HIGHEST_PRECEDENCE`, so rejections carry the ID too. |
| CT2 | When the header is missing **or blank**, the filter generates a new ID (UUID via an injectable generator, so tests are deterministic) and logs at INFO that it generated one. |
| CT3 | The ID is resolved **once** per request, and that same value goes to MDC (key `X-Correlation-Id`, the header name), the response and any log line. It is removed from MDC in a `finally` block, never cleared earlier, and never leaks between requests. The JSON log encoder emits MDC (for example `<mdc/>` in `logback.xml`). |
| CT4 | The ID is set on every response from filtered paths, including errors. Actuator and `/` may be skipped. |
| CT5 | Every outbound call to another service's HTTP API carries the ID: one interceptor adds it from MDC (`ClientHttpRequestInterceptor` for `RestClient`/`RestTemplate`, `ExchangeFilterFunction` for `WebClient`, `RequestInterceptor` for Feign), **registered on every** client bean or builder the clients use, built from Spring's injected `RestClient.Builder`/`RestTemplateBuilder`/`WebClient.Builder` so Spring's own `traceparent` propagation is kept (a client built without the injected builder but with the interceptor registered still carries the ID; that is an Info note, not a failure). A client created with `RestClient.create()`, `new RestTemplate()` or a raw `java.net.http.HttpClient` and no interceptor bypasses it. An interceptor class that exists but is not registered fails this rule. Out of scope: Azure SDK clients, token/JWKS fetches, databases and caches. |
| CT6 | The interceptor never sends a null or blank value. If MDC has no ID (a non-request thread, such as a message consumer or a scheduled job), it generates one, puts it in MDC for the rest of that unit of work, and logs that it did so. |
| CT7 | Messages (Service Bus or similar) carry the ID as a string, in the message's native correlation ID field or an `X-Correlation-Id` application property, and consumers restore it into MDC before processing and remove it afterwards. A missing or blank value on receipt is treated as in CT2. Never parse it as a UUID: a caller-supplied ID may not be one. |
| CT8 | Tests prove it with no conditional assertions (no `if (...)` wrapped around an assertion): filter unit tests for present, missing and blank values, asserting MDC and response agree; an interceptor unit test, including the empty-MDC case; and an integration test that sends a request through the real client bean and asserts the response header, the log/MDC field, and the outbound header on a backend stub (WireMock `verify(... withHeader("X-Correlation-Id", ...))`, or `MockRestServiceServer` bound to the bean). A mocked client doesn't count: it skips the interceptor. Assert the log field by capturing log output (for example a Logback `ListAppender` or captured stdout). Fixtures use fixed values, not `UUID.randomUUID()`. |
| CT9 | The paired `api-cp-*` spec declares `X-Correlation-Id` as an **optional** request header and as a response header on every response, errors included, typed as a string (not `format: uuid`). It may instead be added only to the copy imported into APIM, through the spec repo's Terraform import override, so the generated interface is unchanged. Use whichever the spec repo already uses for other headers; if it uses neither, declare it in the spec. |
| CT10 | Any API policy that returns early with `return-response` (for example a 401) sets `X-Correlation-Id` itself, because an early return does not run the global outbound policy. Failures raised by policies such as `validate-jwt` go through `on-error`, which is covered by the global policy as long as `on-error` contains `<base />`. |
| CT11 | The repo's tracked `CLAUDE.md` and `docs/*.md` don't describe the filter's behaviour (it is standard, see `claude-md-standards.md`), or describe it accurately. Naming the filter, for example to explain filter order, is fine. |
| CT12 | The ID is handled as a string everywhere. Controllers don't bind the header as `UUID` (`@RequestHeader ... UUID`, often from a generated interface whose spec says `format: uuid`), and nothing calls `UUID.fromString` on it: a caller-supplied ID that isn't a UUID must not turn into a 400 or an exception. |

## Shape of a conforming implementation

Use the repo's own package layout and naming; these are shapes, not files to copy blindly.

```java
// Inbound (CT1–CT4)
@Component
@Order(Ordered.HIGHEST_PRECEDENCE)
public class TracingFilter extends OncePerRequestFilter {
    public static final String CORRELATION_ID_KEY = "X-Correlation-Id";
    private final UUIDService uuidService;

    @Override
    protected boolean shouldNotFilter(final HttpServletRequest request) {
        final String path = request.getRequestURI();
        return "/".equals(path) || path.startsWith("/actuator");
    }

    @Override
    protected void doFilterInternal(final HttpServletRequest request, final HttpServletResponse response,
                                    final FilterChain chain) throws ServletException, IOException {
        try {
            final String correlationId = correlationIdFrom(request);
            MDC.put(CORRELATION_ID_KEY, correlationId);
            response.setHeader(CORRELATION_ID_KEY, correlationId);
            chain.doFilter(request, response);
        } finally {
            MDC.remove(CORRELATION_ID_KEY);
        }
    }

    private String correlationIdFrom(final HttpServletRequest request) {
        final String inbound = request.getHeader(CORRELATION_ID_KEY);
        if (inbound == null || inbound.isBlank()) {
            final String generated = uuidService.randomString();
            log.info("No X-Correlation-Id header, generated {}", generated);
            return generated;
        }
        return inbound;
    }
}
```

```java
// Outbound (CT5): one interceptor, registered on every client bean. Use Spring's injected
// builder, not the static RestClient.builder(), so Spring's traceparent propagation is kept.
@Bean
public RestClient restClient(final RestClient.Builder builder,
                             final OutboundTracingInterceptor outboundTracingInterceptor) {
    return builder.requestInterceptor(outboundTracingInterceptor).build();
}
```

```java
// Outbound (CT6): never send an empty value
@Override
public ClientHttpResponse intercept(final HttpRequest request, final byte[] body,
                                    final ClientHttpRequestExecution execution) throws IOException {
    String correlationId = MDC.get(CORRELATION_ID_KEY);
    if (correlationId == null || correlationId.isBlank()) {
        correlationId = uuidService.randomString();
        MDC.put(CORRELATION_ID_KEY, correlationId);
        log.info("No correlation ID in MDC for {}, generated {}", request.getURI(), correlationId);
    }
    request.getHeaders().set(CORRELATION_ID_KEY, correlationId);
    return execution.execute(request, body);
}
```

## Migrating a legacy service

A service whose filter reads `traceId` / `spanId`:

1. Replace the filter with the shape above (CT1–CT4). Keep any extra MDC fields it sets that are
   not tracing (for example `applicationName`), keep it ahead of any authentication filter, and
   stop it writing `traceId`/`spanId` into MDC (Spring's tracing owns those keys).
2. Add and register the outbound interceptor on every client bean (CT5, CT6). Check each client
   class: one that builds its own `RestClient.create()` or `new RestTemplate()` bypasses the bean.
3. Rewrite the tracing tests to the CT8 set. Delete conditional assertions rather than keeping
   them alongside.
4. Remove or correct the filter description in `CLAUDE.md` (CT11).
5. Search dashboards, KQL queries and alert rules for the old field names before removing them.

## Out of scope

- Generating IDs anywhere other than the inbound filter and the CT6 fallback.
- Validating the format of an inbound ID beyond blank: the gateway already bounds header sizes,
  and rejecting an ID would break tracing for that request.
