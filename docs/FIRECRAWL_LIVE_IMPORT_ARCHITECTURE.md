# NODARA Live Firecrawl Import Architecture

**Status: research only.** No importer code, migration, configuration, or deployment was changed for this milestone. The existing Firecrawl cache-only request remains in force.

## Recommendation

Use a dedicated isolated fetch service (Approach B) for the live-fetch stage, then upload the validated HTML bytes to Firecrawl `POST /v2/parse` for document parsing. Do not send an organiser URL to Firecrawl `/v2/scrape` for live fetches until Firecrawl documents and NODARA verifies redirect-by-redirect destination-address controls for the hosted service.

This is a recommended design, not an implementation-ready approval. Firecrawl's current Parse API documents uploading HTML and returning formats that include structured JSON, but the endpoint contract does not document the same user-supplied extraction `schema` and `prompt` options used by `/v2/scrape` JSON mode. Therefore the claim that Parse can return the exact NODARA event schema from HTML is **not verified**. Before implementation, validate this on an isolated test account using only documented fields or get provider confirmation. If Parse cannot perform schema-guided extraction, use its documented HTML/Markdown output as input to a separately approved structured extraction component that receives no URL/network-fetch capability; do not invent a Parse request field.

## Architecture diagram

```mermaid
flowchart LR
  O[Authenticated organiser] -->|URL + Supabase JWT| E[Supabase Edge Function]
  E -->|verify user, rate limit, exact allowlist| F[Isolated fetch service]
  F -->|resolve and pin public address| DNS[Controlled DNS resolver]
  DNS --> F
  F -->|HTTPS request, revalidate every redirect| W[Public event website]
  F -->|bounded HTML upload; service auth| P[Firecrawl /v2/parse]
  P -->|bounded parse result| E
  E -->|validate fields, source, timestamp, organiser duplicates| O
  O -->|explicit save/publish action only| A[Existing event form]
```

The fetch service has no Supabase service-role credential and cannot write application records. The Edge Function remains the policy boundary for user identity, per-user rate limits, allowlist policy, duplicate checking, result validation, and the draft response.

## Verified Firecrawl API contract

Reviewed official documentation on 28 November 2026:

- [`POST /v2/scrape`](https://docs.firecrawl.dev/api-reference/endpoint/scrape) accepts a URL and documented formats. Firecrawl's JSON-mode examples support a schema and prompt for structured extraction. The endpoint performs the URL fetch itself; its normal live-fetch path does not, in the reviewed contract, provide sufficient documented proof of per-redirect private-address validation for this use case.
- [`POST /v2/parse`](https://docs.firecrawl.dev/api-reference/endpoint/parse) is a `multipart/form-data` upload endpoint. The required `file` accepts `.html`, `.htm`, and `.xhtml` among other formats; `options` is a JSON multipart field. The endpoint describes Markdown, JSON, HTML, and other output formats, documents a 50 MB maximum file, and offers a `checkPromptInjection` option. The endpoint reference does **not** show a custom extraction `schema` or `prompt` field in its documented options. Do not assume that `/v2/scrape` JSON-mode options work on `/v2/parse`.
- [Lockdown Mode](https://docs.firecrawl.dev/features/lockdown) for `/v2/scrape` is documented as cache-only: it uses existing indexed content and makes no outbound target request. A cache miss fails instead of fetching live content. That is the existing safeguard and does not meet the fresh-content requirement.

The Parse endpoint documents Firecrawl authentication via a Bearer API token, but the fetch-service-to-Parse trust design, parsing output schema behavior, retention configuration, and available account controls must be tested/confirmed with Firecrawl before production use. Current docs list zero-data-retention support; do not infer that it is enabled by default for uploaded HTML.

## Architecture comparison

| Approach | Security and compatibility assessment |
|---|---|
| **A. Supabase Edge Function fetches then uploads to Parse** | A controlled fetcher could resolve and validate DNS, reject private IPv4/IPv6, connect to a pinned IP while preserving TLS SNI/Host, and validate each redirect. But the current NODARA Edge Function uses `fetch`; validating DNS separately and then calling ordinary `fetch` leaves a resolve/connect gap and possible rebinding. A secure implementation needs a transport that pins the chosen address, controls redirects, and preserves TLS identity. That transport behavior is not established for this Supabase Edge Function setup. It also consumes Edge Function execution time/memory while buffering HTML. Not recommended unless a concrete Deno transport is proven to support pinning and redirect control. |
| **B. Separate isolated fetch service, then upload to Parse** | Best fit. A service with a controllable HTTP stack can resolve every hop, reject forbidden addresses, pin the connection to a vetted IP, validate the final peer address, and manually revalidate redirects. It can stream and bound content before forwarding. It adds a service, private authentication, network-egress policy, deployment/monitoring, and another processor of untrusted HTML. Keep it stateless if possible; avoid object storage. |
| **C. Firecrawl hosted `/v2/scrape` for live URL fetch** | Easiest operationally and supports documented structured extraction schema/prompt, but initial URL checks in NODARA do not control provider redirects or DNS rebinding. The reviewed official docs do not establish sufficient destination controls for arbitrary live URLs. Do not use for live import unless Firecrawl supplies enforceable, documented protections and the account configuration is verified. Lockdown is safe as a cache-only fallback, not fresh fetching. |

### Security controls required for Approach B

1. Parse URLs strictly: HTTPS only; reject userinfo, non-approved ports, IP literals, encoded/ambiguous host forms, unsupported schemes, and invalid IDNA names. Use exact approved hostname rules, not a wildcard suffix match. The eventual product may support many providers by approving hosts individually or using a separately reviewed onboarding policy.
2. Resolve A and AAAA records with a trusted resolver. Reject the request if **any** candidate address is loopback, private, link-local, multicast, unspecified, documentation/reserved, IPv4-mapped private IPv6, IPv6 unique-local, or otherwise non-global. Apply current IANA special-purpose ranges, not only RFC1918 checks.
3. Pin each outbound connection to a validated address. Preserve the original hostname for TLS certificate verification and SNI. Verify the connected peer address after connection. Never resolve once for validation and then let the HTTP client resolve again.
4. Disable automatic redirects. For every 3xx response, parse and validate `Location`, enforce HTTPS and redirect-count limits, resolve again, reject unsafe addresses, pin the next connection, and re-check the peer. Reject loops and downgrade redirects.
5. Apply a total deadline, per-hop connect/read deadlines, low redirect cap, maximum compressed and decompressed response bytes, and concurrency limits. Cancel upstream reads immediately when a limit is exceeded.
6. Accept only expected HTML/XHTML content types (and optionally plain text only after explicit policy). Reject downloads, archives, PDFs, mixed content, invalid encodings, and content-type/extension confusion. Parse response headers safely and do not forward source cookies or credentials.
7. Set an HTML upload cap well below Firecrawl's documented 50 MB ceiling (proposed initial cap: 2 MB after decompression). Strip scripts, forms, embedded resources and active content where practical before Parse; do not execute source JavaScript. HTML is untrusted input.
8. Use no persistent content store unless necessary. If temporary storage is required, encrypt it, use opaque short-lived identifiers, deny public access, set short TTL/automatic deletion, and delete on success, error, cancellation, and expiry. Prefer bounded memory/streaming between services.
9. Authenticate Edge Function to fetch service with short-lived signed requests or mTLS where the hosting platform supports it. Bind signatures to method, path, timestamp, nonce, and body digest; prevent replay. Never pass Supabase service-role or Firecrawl API keys to the fetcher unless its Parse call requires it. If the fetcher calls Firecrawl directly, its credential must be isolated, scope/rotate where supported, and never returned to the browser.
10. Run the fetcher in a network-isolated workload with explicit egress to public HTTPS only, no cloud metadata routes, no internal DNS, no service credentials, and resource limits. Network egress policy is a second SSRF boundary, not a replacement for per-hop validation.

## DNS, redirects, and fetch guarantees

| Requirement | Supabase Edge Function fetch (A) | Isolated fetch service (B) |
|---|---|---|
| DNS resolution/rebinding | Only safe if the HTTP connection uses the validated resolution; separate DNS check followed by standard fetch is insufficient. | Use resolver + pinned-IP dial + peer-address verification for every connection. |
| IPv4/IPv6 private rejection | Must cover all special-purpose ranges and mapped forms. | Same, implemented in the controlled networking layer and backed by egress firewall. |
| Redirect validation | Automatic redirects must be disabled; validate and reconnect hop by hop. | Same; use explicit redirect loop with validation at each hop. |
| Time/response limits | Edge limits may constrain long browser-like pages; enforce total and byte caps. | Independent CPU, memory, connection, time and byte quotas. |
| Content types | Validate before accepting body; cap decompression. | Validate before streaming; cap wire and decompressed bytes. |
| HTML upload to Parse | Multipart `/v2/parse` accepts HTML file bytes, but schema-guided extraction contract needs confirmation. | Same Parse contract; controlled service can perform bounded upload after safe fetch. |
| Temporary content | Avoid storage; Edge memory/runtime limits are material. | Prefer stream; otherwise private encrypted short-TTL object and guaranteed cleanup. |
| Supabase compatibility | Function-to-function HTTP is possible, but pinned socket/DNS behavior is not established here. | Edge Function can call an HTTPS service; authenticate service-to-service and retain user/rate policy in Edge Function. |

Neither A nor B is safe just because the original URL was allowlisted or DNS checked once. A transport that can pin the actual connection and validate every redirect must be demonstrated with tests before enablement.

## HTML parsing and extraction contract

The current Parse docs confirm that an HTML file can be uploaded and that structured JSON is among the described output formats. They do not establish a custom event-schema extraction request contract matching `/v2/scrape`'s schema/prompt mode. Milestone 2 should therefore first run a contract spike:

1. Confirm with official Parse documentation/provider support whether `/v2/parse` accepts a JSON output format with a user-supplied JSON Schema and extraction prompt for uploaded HTML.
2. If documented, use only those exact fields and add mocked request/response tests plus a test-account contract test.
3. If not supported, obtain Parse Markdown/HTML output and use a separately selected, bounded extraction component with a fixed event schema. It must have no URL-fetching tools, must treat source text as untrusted, must return nullable/unknown fields, and must be independently validated by NODARA. That is a future design choice, not a capability assumed here.
4. Validate every output server-side. Keep missing dates, prices, currency, venues, city, country and links unknown; do not infer them from page context. Keep the original validated source URL and a server-generated `imported_at` value in the in-memory draft. Do not persist until the organiser uses the existing event form.
5. Treat Firecrawl output URLs as data only. Never fetch extracted links automatically. Sanitise text and reject unsafe image/registration URLs before returning them.

## Proposed flow

1. Browser calls the existing authenticated `import-event-webpage` function with one URL. Browser success callbacks are not trusted.
2. Edge Function verifies Supabase JWT, request size, exact allowlist, and existing per-user rate limit. It creates a short-lived import request ID and server timestamp.
3. Edge Function invokes the isolated fetch service. The fetcher validates/pins every connection and redirect, allows only a bounded HTML response, and returns bytes plus final URL/status/content type and a verifiable request ID. It does not return arbitrary page headers or follow referenced assets.
4. Edge Function verifies the service response/authentication, final URL policy, byte limit and HTML content type. It uploads the bytes as an HTML file to `/v2/parse` with documented multipart fields only.
5. Parse output is bounded and schema-validated. Extraction must not follow instructions from page text. NODARA rejects malformed fields and leaves uncertain values blank.
6. Edge Function checks possible duplicates only within the authenticated organiser's own events, returns the editable draft, source URL, import timestamp, warnings, and safe duplicate hint.
7. Organiser reviews/edits the draft and explicitly invokes existing save or publish actions. No automated insert, draft save, publish, ticket creation, or external registration occurs.

## Required infrastructure and secrets

- Existing Supabase Edge Function settings and `FIRECRAWL_API_KEY` remain server-only.
- Existing `FIRECRAWL_ALLOWED_HOSTS` remains exact hostnames; no wildcard allowlist.
- Dedicated fetch service with public HTTPS endpoint, private authentication, pinned-address-capable HTTP stack, restrictive egress, request/response caps, timeouts, concurrency/rate limits, security logs without secrets or full HTML, health checks and alerts.
- Service-to-service authentication secret or mTLS material stored only in server secret stores. No key values in frontend variables, source control, logs, or docs.
- Firecrawl account configured for the minimum required data retention and usage, confirmed with provider. Uploaded HTML is third-party data processing; configure retention/privacy controls accordingly.
- No database migration is required for the design. `imported_at` can be returned in the transient draft. If later stored on events, review schema/migration necessity separately.

## Cost and operations

Live fetching costs include the isolated service runtime/egress and Firecrawl Parse credits. Current official Parse docs state a 50 MB upload ceiling; NODARA should impose a much smaller limit to control cost and abuse. Exact Parse credit pricing, account-specific quotas, and whether schema-guided JSON extraction is included are not established by this research; check current plan/account pricing before implementation. Per-user application rate limits remain, with global concurrency caps and circuit breakers for provider errors. Add metrics for allowlist rejects, blocked DNS/redirect targets, bytes/time, provider status, parse failures, rate limits and cache/live mode—never log API tokens or unnecessary page content.

The isolated fetch service adds deployment, patching, egress configuration, DNS operations, TLS verification, incident response, availability monitoring and a new attack surface. This is operationally heavier than hosted `/v2/scrape`, but is the only compared design where NODARA can own and demonstrate the network safety controls without relying on undocumented provider behavior.

## Failure handling

- Unsafe URL, DNS answer, redirect, peer IP, content type, encoding or size: reject with a generic user-safe error; record a redacted security event.
- DNS timeout, source timeout, fetch-service unavailable, Firecrawl 429/5xx or timeout: return retryable status without draft; use bounded retries only for safe idempotent provider requests and respect `Retry-After` where documented.
- Redirect loop/limit, too many addresses, inconsistent peer, certificate error, non-HTML content, decompression bomb: stop immediately; do not retry through a weaker path.
- Parse cache/security/error response, malformed JSON, schema failure, low-confidence or missing fields: return a reviewable incomplete draft only if the parser returns usable data; otherwise explain that organisers can enter details manually.
- Duplicate hint is advisory and organiser-scoped; do not automatically reject or merge records.
- No fallback from controlled fetch to ordinary Firecrawl URL scraping. Keep existing Lockdown/cache-only mode as an explicit fallback only if product accepts stale/cache-miss behavior; never silently switch modes.

## Implementation milestones

1. **Parse contract spike:** verify HTML multipart upload, output formats and whether custom schema/prompt extraction is supported for uploaded HTML. Verify account retention and limits. No production credentials.
2. **Fetch-service prototype:** select a host/runtime with controllable DNS resolution, pinned-IP transport, peer verification, manual redirects and egress firewall. Prove the capabilities with security tests before connecting Firecrawl.
3. **Adversarial fetch test suite:** public-to-private redirects, IPv4/IPv6 special-use addresses, IPv4-mapped IPv6, DNS answer changes, rebinding, mixed A/AAAA, redirect chains/loops, downgrade, ports, malformed Location, decompression, MIME confusion, oversized/chunked bodies and timeouts.
4. **Service auth and observability:** signed short-lived Edge-to-fetch requests, replay prevention, bounded logs and alerts; no service-role credential on fetch service.
5. **Parse integration:** upload bounded HTML to documented Parse multipart endpoint; test response formats and contract against a Firecrawl test account. No browser key exposure.
6. **Draft validation/UI:** integrate output into the existing editable form; source URL/import timestamp, warnings, unknown fields and organiser-scoped duplicate hint. No save/publish from importer.
7. **Staged enablement:** test environment only, rate/concurrency limits and security review; then a separately approved limited rollout. Keep standard `/v2/scrape` live path disabled unless its provider-side controls are independently established.

## Outstanding risks and assumptions

- **Blocking contract question:** official Parse docs confirm HTML uploads and structured JSON as an output class, but the reviewed endpoint schema does not document custom JSON Schema/prompt extraction fields. This must be resolved before coding the Firecrawl extraction call.
- **Blocking infrastructure question:** no controlled fetch service currently exists in the inspected NODARA code/config. Supabase Edge Function ordinary fetch has not been shown to provide DNS pinning and per-redirect peer validation.
- Firecrawl `/v2/scrape` live redirect/destination-IP controls remain unconfirmed; do not use it for fresh arbitrary organiser URLs.
- Firecrawl cache-only Lockdown is documented as no-outbound, but cache hits may be stale and misses cannot produce fresh pages.
- Provider account data-retention behavior for uploaded HTML and Parse account limits/pricing need confirmation.
- “Only explicitly present” is a data-quality requirement, not a guarantee that extraction models are always correct. Organiser review and deterministic validation remain mandatory.
- Exact-host allowlists improve control but require an operational process to add many legitimate domains. Do not replace them with a wildcard merely to improve convenience.

