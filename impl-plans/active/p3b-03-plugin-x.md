# IMPL-03B Wave 4: X Official Plugin (`crates/plugins/x`, `bins/noko-x-{reader,writer}`)

**Plan ID**: `p3b-03-plugin-x`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-x-instagram.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §2.1, §7.2(1), §8 W4-D21-01..02); `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the full X official plugin (`noko-plugin-x-{core,read,write,cli}`) and both tier-isolated binaries (`bins/noko-x-reader`, `bins/noko-x-writer`) with 100% parity for all 82 Query operations, 65 Mutation operations, byte-level CRLF/LF streaming, and all 3 read-only workflow adapter engines (`sdk_reader`, `collect`, `digest`) inside `noko-x-reader`.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any other plugin/foundation crate.
- Do NOT make live calls to `api.twitter.com`/`api.x.com` unless `NOKO_TEST_LIVE_X=1` is set in an explicitly opt-in test.
- Do NOT hardcode `@tacogips` or any personal account default anywhere (W4-D21-02 / `F5`).

### Write Ownership

- **writePaths**: `crates/plugins/x/noko-plugin.toml`, `crates/plugins/x/core/src`, `crates/plugins/x/core/tests`, `crates/plugins/x/read/src`, `crates/plugins/x/read/tests`, `crates/plugins/x/write/src`, `crates/plugins/x/write/tests`, `crates/plugins/x/cli/src`, `crates/plugins/x/cli/tests`, `bins/noko-x-reader/src`, `bins/noko-x-writer/src`, `impl-plans/active/p3b-03-plugin-x.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/{core,read,write,cli}/src` and `bins/noko-notion-reader/src/main.rs` (composition-root `EnvMap` snapshot + zero ambient `std::env` in libs + `noko-httpx` + `noko-redact` + `noko-cliargs` + `noko-buildinfo`).

1. **`crates/plugins/x/core/src/`**:
   - `error.rs`: `XError` + exit-code map (`VALIDATION_ERROR`=2, `AUTH_MISSING`=3, `AUTH_INVALID`/`EXPIRED`/`REVOKED`=4, `PERMISSION_DENIED`=5, `RESOURCE_NOT_FOUND`=6, `CONFLICT`=7, `RATE_LIMITED`=8, `UPSTREAM_FAILURE`/`NETWORK_FAILURE`=9, `UNSUPPORTED`/`INTERNAL_ERROR`=10).
   - `env.rs` / `redact.rs`: internal compatibility keys (`X_GW_*`, `NOKO_X_DIGEST_ACCOUNT_USERNAME`, `RIELA_X_DIGEST_ACCOUNT_USERNAME`, `X_GW_ACCOUNT_USERNAME`, `X_GW_USER_MEMORY_JSON[_n]`/`_PARTS`) with fail-closed conflict detection when canonical and legacy keys disagree; `Zeroizing<String>` secrets; full-text redaction (verbatim + URL-encoded + `Authorization` + sensitive query/JSON fields) before truncation.
   - `gqlscan.rs` + `schema.graphql` + `catalog.rs`: textual GraphQL scanner (balanced literals, argument extraction, single-operation enforcement, directive/fragment-spread rejection), embedded public SDL, and names-only 82-query + 65-mutation capability table.
   - `auth.rs` + `http.rs` + `memory.rs`: RFC 5849 OAuth 1.0a signer via `ring::hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY` + `base64`, OAuth 2.0 PKCE loopback via `noko-oauth` + `noko-kinko`, `noko-httpx` transport with `RefuseRedirects`, `GET`-only retry (`AutomaticRetryCount == 0` for mutations, `--retry 0` for workflow reads/collect), `ResourceUsage`, `UserMemory`, `XExecutor` trait (fail-closed default test stub), `doctor`.
2. **`crates/plugins/x/read/src/`**:
   - `queries.rs`: all 82 Query operations (timelines, bounded `followingTimeline`, posts, users, search, lists, DMs, reply hydration capped at 25 expansions, 38 OpenAPI parity queries, 2 file-download queries via `noko-fsafe` root-pinned `O_NOFOLLOW` + atomic rename, extended/MCP queries).
   - `stream.rs`: `/2/tweets/sample/stream` and `/2/tweets/search/stream` (`max_events` 1..=1000 default 100, `duration` 1s..=86400s default 30s, reconnect backoff). **W4-D21-01**: split raw bytes on `\r\n` and `\n` immediately without buffering until EOF; pre-response transport failure returns `NETWORK_FAILURE` (exit 9).
   - `sdk_reader.rs`: `noko/x-read`, legacy `riela/x-gateway-read` (`config.operation` vs `config.queryTemplate` mutual exclusion, `legacyDocumentByteLimit`, `config.providerFailure` `"fail"|"output"`, `{ok:true,data}` -> `xGateway.{data,response,runtime}`), and legacy `riela/x-gateway-reader` (`{operation,arguments,select,postprocess,userCache,usageCache,usageScope}`, strict credential allowlist, `NOKO_PLUGIN_STATE_DIR` bounded cache via `noko-sqlitex`/`noko-fsafe`, `extensions.{resourceUsage,userCacheStatus,usageCacheStatus}`), pinned `--retry 0` with step-deadline cap.
   - `collect.rs`: `noko/x-collect` / `riela/x-collect` (strict config keys subset, 8 MiB caps, `XLookupCollection` budget `8_000_000 - context_bytes - 64`, `XAuthorCollector` `accountMe == options.expected` or `policyBlocked`, cursor pre-validation before paid search, 11s `searchEndLag`, 6 MiB post ceiling, `fresh_head_receipt`, deterministic `authorSampling`, `when: { always: true }`).
   - `digest.rs`: all 5 `noko/x-digest` / `riela/x-digest` operations (`read-state`, `normalize-fetched-posts`, `validate-summary-output`, `persist-state`, `no-digest-output`), private file prefixes confined by `noko-fsafe` or SQLite KV under `NOKO_PLUGIN_STATE_DIR`, explicit `accountUsername` resolution failing closed with `VALIDATION_ERROR` if unset (W4-D21-02 `F5`), `maxPosts` clamped `5..=50`, hallucinated topic ID dropping, `when: { should_send_telegram }`.
3. **`crates/plugins/x/write/src/`**:
   - All 65 Mutation operations (posts, social, lists, DMs, 33 OpenAPI parity mutations, 3 file uploads, extended/MCP mutations, article draft/publish), chunked `INIT`/`APPEND`/`FINALIZE`/`STATUS` media uploads, configurable upload byte ceiling (default 512 MiB rejected before buffering per W4-D21-02).
4. **`crates/plugins/x/cli/src/` + `bins/noko-x-{reader,writer}/src/main.rs`**:
   - Global flags (`--json`, `--pretty`, `--trace-id`, `--timeout-ms`, `--retry`, `--retry-backoff`, `--retry-base-ms`, `--retry-max-ms`, `--media-root-dir`, auth flags) and commands (`auth verify|scopes|oauth2`, `doctor`, `graphql query|schema`, `stream sample|filtered`, `collect`, `digest`, `sdk-query`, `capabilities list|get`, `health`, `version`).
   - `version` (note `units.toml` `version_command = "version"`) reports `runtime: "rust"` and `noko-x-reader` / `noko-x-writer` with zero `"gateway"` or `"Swift"` text.
   - `noko-x-writer` rejects queries, `stream`, `collect`, `digest`, and `sdk-query` with `UNSUPPORTED` (exit 10).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never split stream chunks as UTF-8 `lines()` until EOF — parse raw byte buffer incrementally on `\r\n` and `\n`. Never allow `config.operation` + `config.queryTemplate` together on `riela/x-gateway-read`. Keep every `.rs` file `< 1000` lines (split 82 queries / 65 mutations across domain submodules).
- **Required Tests**:
  - Split `\r\n` and `\n` across chunk boundaries -> each NDJSON event emitted immediately.
  - Pre-response stream connection failure -> `NETWORK_FAILURE` exit 9.
  - `riela/x-gateway-read` `queryTemplate` + `providerFailure: "output"` -> structured failure payload; conflicting `arguments` -> rejected.
  - Workflow read/collect -> effective retry count is 0 and per-request timeout bounded by remaining deadline.
  - `x-digest` `read-state` with no account env/input -> `VALIDATION_ERROR`, zero default username.
  - Symlink media/digest download -> rejected by `noko-fsafe`; upload > 512 MiB -> rejected before buffering.
  - `noko-x-writer` invoked with query/stream/collect/digest -> `UNSUPPORTED` exit 10.
  - Canonical + legacy env conflict -> invalid-config error; verbatim + URL-encoded secret in provider error -> redacted before truncation.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-x-core -p noko-plugin-x-read -p noko-plugin-x-write -p noko-plugin-x-cli -p noko-x-reader -p noko-x-writer -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-x-core -p noko-plugin-x-read -p noko-plugin-x-write -p noko-plugin-x-cli -p noko-x-reader -p noko-x-writer --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-x-core -p noko-plugin-x-read -p noko-plugin-x-write -p noko-plugin-x-cli -p noko-x-reader -p noko-x-writer --locked` -> exit 0.

- [ ] All 82 queries, 65 mutations, stream, sdk-reader, collect, digest, CLI, and tier binaries implemented with every `.rs` file `< 1000` lines.
- [ ] All offline tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 (implementation)
- **Status**: In Progress. Implemented an incremental byte-level stream framing seam and focused tests.
- **Remaining**: X operation catalog and execution, authentication, transport, workflow adapters, CLI, tier binaries, and the remaining required regression tests.
- **Verification**: Package-scoped offline fmt and clippy passed; nextest passed 2 tests. Logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-03-plugin-x/{fmt,clippy,nextest}-final.log`. These checks cover only the current partial implementation.

### Session: 2026-11-29 (continuation 1)
- Added error exit mappings, explicit environment alias conflict checks, SDK request validation and retry/deadline policy, bounded upload input, and fail-closed tier CLI identity and rejection behavior, with unit tests.
- These components are not connected to provider execution. Operation parity, authentication, transport, redaction, workflow engines, and full CLI remain incomplete. Completion criteria remain unchecked.
- Scoped offline fmt and clippy passed; nextest passed 11 tests. Complete logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-03-plugin-x/fmt-continuation1-rerun.log`, `clippy-continuation1.log`, and `nextest-continuation1.log` in that directory. These gates cover the partial source only.

### Session: 2026-11-29 (continuation 2)
- Added OAuth 1 signing and a conservative GraphQL lexical guard, partial digest processing, chunked upload orchestration, and request mappings for 14 mutations. These components are not integrated with authenticated provider transport or workflow dispatch.
- Scoped offline fmt and clippy passed; nextest passed 23 tests. Logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-03-plugin-x/{fmt,clippy,nextest}-continuation2-final.log`.
- The full operation catalog, remaining mutations and queries, provider execution, workflow engines, and CLI remain incomplete. Completion criteria remain unchecked.

### Upstream fixes to carry into the Rust port

The upstream remote was checked against snapshot `dedf215` (v0.1.27).
Its source matches local `3609db1`. The snapshot adds only the license.

- [ ] `0ef93cc` and `04097df`: Treat optional null pagination arguments as omitted, preserve a literal string `"null"`, emit an explicit JSON null cursor on terminal pages, and send opaque cursor values using the same logical parameters that OAuth signs. The SDK reader and query encoder are in progress.
- [ ] `6941356` and `64cd196`: Preserve bounded recent searches for selected authors and distinguish unavailable IDs from returned posts in batch lookups. Verify in query planning and projection.
- [ ] `edd680f`, `243e8ae`, and `8f4d874`: Resolve unknown authors without dropping referenced posts or declared media/reference coverage. Verify fixtures with mixed cached and uncached authors.
- [ ] `65da95b`, `fd56e54`, and `14b3bc5`: The two implemented reader routes now expose spend-cap classification, failed-attempt diagnostics, and preprojection upstream observations. Verify these contracts on the remaining operation catalogue as its transport is implemented.
- [ ] `7586732`: Verify request/client lifetime for Linux embedded reads once authenticated provider transport is wired.

The transport, cache, and visibility cases remain part of the full X
port. Rust-specific dependencies and transport can differ from the
Swift implementation while preserving these observable results.

The X core query encoder now preserves repeated parameters and opaque
continuation tokens. Three focused OAuth tests passed, including a
form-decoder round trip that verified the provider receives the
values used for signing. Recent-search request integration and the
full transport still need verification against that encoder.

The structured SDK recent-search planner and page projection passed
five focused tests. Optional null and omitted cursor arguments are
equivalent, literal `"null"` remains a string, and terminal pages
serialize `nextToken: null`. The request target uses the RFC 5849
encoder. The exact-ID availability projector separately passed five
tests, covering typed diagnostics, ordering and deduplication,
projection filtering, and the error inventory limit. Legacy
GraphQL argument handling, the exact-ID request route, and live
provider composition still need integration.

The X reader now exposes its bounded recent-search transport through
`noko-x-reader graphql query '<document>'` for one literal
`searchPosts` field and supported post and pagination selections. The
binary reads bearer credentials only after validating the request.
Thirty targeted X tests passed with the live smoke ignored, plus 28
architecture tests, formatting, and strict Clippy. The exact-ID
projection is implemented, and its request/CLI route is still open.

The reader now accepts literal `posts(ids: [...])` through the normal
GraphQL command and uses the same typed plan as the SDK reader. The
loopback regression `exact_lookup_dispatches_one_read_and_projects_partial_results`
observed one GET to `/2/tweets` and checked the distinction between
returned and unavailable IDs with invented values. The process
regression `exact_lookup_accepts_only_supported_literals_before_requesting_auth`
checked credential-free validation. The retained-client regression
also passed repeated embedded reads across response statuses and
credentials in the macOS isolated run. Linux lifetime verification
and the rest of the upstream operation inventory remain open.

The Rust reader now carries the monthly spend-cap classification from
upstream 65da95b. The CLI preserves permission-denied exit behavior
and exposes only the allowlisted provider code. Loopback tests covered
known and foreign problem types, a bounded response body, and a stalled
body that preserved the HTTP error. The scoped read and binary run
passed 35 tests with the live smoke ignored. Formatting and strict
Clippy passed. Retry accounting and resource observations are open.

Upstream fd56e54 scopes retry diagnostics to the failed HTTP request:
attempt and retry counts, cumulative backoff, and the stop reason.
Upstream 14b3bc5 observes provider rows before GraphQL projection and
cache hydration. It emits hashes and UTC response dates through
success extensions and the error envelope. The current Rust read
executor exposes neither report. Implement each at the actual
transport boundary and verify that discarded or hydrated rows cannot
distort the observations.

The failed-request envelope now reports the actual transport attempt count,
retry count, cumulative backoff, and stop reason for both supported read
routes. The workflow still owns retry policy. A missing credential
reports zero attempts and not-started. Invalid command inputs and other
uninstrumented errors retain their existing output. The initial X gate
passed 38 tests with the live smoke ignored. Independent review reran
seven focused tests and found a remaining upstream-parity difference
when a response body transfer is interrupted after headers. That
classification repair is in progress alongside resource observations.

The interrupted-body correction now preserves the observed status and
existing exit code while marking the failed transfer retryable. The
read executor also captures upstream resource observations before
filtering and projection. Recent search and exact-ID lookup include
kind-separated SHA-256 identifiers, UTC observation dates, and counts
without raw identifiers in the observation report. The CLI emits
GraphQL success extensions and the error resourceUsage field as
appropriate. Frozen formatting, strict Clippy, and 42 X tests passed.
The live smoke stayed ignored. Evidence is in
target/IMPL-03B-X/resource-observations-final.

X upstream main was rechecked and remains at dedf215. Both current
GraphQL reader routes now request and project declared post text,
available author metadata, media, and references. Synthetic loopback tests
exercise mixed and missing authors, explicit coverage, nested depth
limits, invalid declarations, and output bounds. The original wire
resource observations stay independent of the projection. The 45
reader tests passed with the live smoke ignored.

The core user-memory codec now validates bounded direct and multipart
input, returns sorted unknown IDs, and represents a bounded delta for
new valid users. All 14 core tests passed and an independent gate
matched the source. The current reader still needs to consume this
codec, bind and fetch only missing users in bounded batches while
retaining posts on lookup failure, and expose the delta to the
durable embedding runtime. This also covers authors unique to a
referenced post when the provider omits that author's metadata from
the initial result. Duplicate valid rows in an auxiliary response
must be resolved before admission to the core's first-in cache.
Structured SDK field selection still uses the default fields and
needs separate parity verification.

The normal GraphQL reader now reads opt-in direct or multipart author
memory after plan and bearer validation. It preserves reference and
media expansion, skips IDs already known, and queries missing authors
in batches of at most 100 within the original deadline. Optional
lookup failure keeps the primary posts available. Raw observations
include actual auxiliary responses before cache hydration. Successful
opted-in output provides a validated delta and unavailable count to the
embedding caller. The 75-test isolated X run passed with the live
smoke ignored. Independent review identified an optional provider-name
compatibility gap. A regression reproduced it and verified that a null
or non-string provider name leaves the valid author ID and username
available. Overlong string names and invalid persisted metadata still
fail validation. The corrected package gate passed all 52 tests with
the live smoke ignored, and an independent focused gate passed eight
tests on matching fingerprints. At that checkpoint, SDK field selection
and durable persistence were still open.

Structured SDK reads now accept nested select objects and legacy
dotted selection paths for searchPosts and posts. They reuse the
GraphQL projection and provider-field validation, with legacy typed
output when callers omit the selection. Actual loopback typed
execution verified the selected output and the exact single provider
request for each route. The frozen 41-test scope passed with the live
smoke ignored. The separate author-cache concurrency case remains
under verification. The Phase 6 workflow host still owns installation
of the SDK dispatcher and the supplied plugin state directory.

The combined SDK planner also validates selected legacy queryTemplate
fields and supplies their exact projection, including aliases. The
configured timeout and provider failure mode remain on the typed plan.
The 120,000-byte limit belongs to structured documents compiled for
legacy subprocess arguments. Native literal plans keep the toolkit's
parser bounds. The 42-test reader scope and independent 13-test
structured and narrow planner gate passed.

The reusable author-cache caller now loads a host-provided private
snapshot, releases the lock before provider I/O, and merges validated
deltas atomically. The snapshot is limited to 512 KiB with a 30-day
TTL. Concurrent merges preserve newer observations, and corruption
falls back to a read with the cache marked unavailable. A two-run
structured loopback fixture observes a post and author request on
the first run, then a post request only after reopening the cache.
The runtime report strips the internal delta. Thirty fresh contention
trials and twenty independent stress trials passed after bounded
recovery at first lock creation. The cached read now shares the
workflow budget across disk preload, provider I/O, and the optional
merge wait. Held-lock regressions confirmed that expired or cancelled
preloads dispatch no HTTP, completed preload time reduces the provider
budget, and a delayed merge leaves the successful provider page
available. Pending cache work is stopped before entry to an atomic
write when possible. An atomic write already underway can finish in
the background. The frozen reader gate passed 52 tests with the live
smoke ignored. Phase 6 still owns host dispatch.

The reader now supports accountMe through GraphQL and both SDK input
forms. It sends one user-context GET to /2/users/me and projects only
selected profile fields. The account path bypasses author caches and
records a user hash from the wire response. Invalid requests are
rejected before dispatch. Simulated 401, 403, and malformed responses
retain static diagnostics. The reader and binary passed 55 and 17
default tests respectively, with independent scope verification.

The accountMe smoke has its own opt-in and dedicated user-context
bearer. Four rejected-input cases stopped before I/O, and the default
suite ignores the live case.

The standalone reader now binds sdk-query to the same typed executor
for searchPosts, posts, and accountMe. It accepts one config object
on stdin, capped at 8 MiB, and emits the documented JSON envelope.
The command caps the read and opted-in author cache work at 30 seconds
with zero retries. Config and credential checks precede provider
dispatch. Caching requires host state supplied through NOKO_PLUGIN_ID
and an absolute, private NOKO_PLUGIN_STATE_DIR. The account read
continues to bypass the cache.

The output failure policy preserves static diagnostics and resource
observations for failures after a provider attempt. Preflight and
cancellation keep nonzero exits. Five shared argv tests and 23
standalone reader tests passed with strict Clippy and formatting.
Tests cover synthetic provider failure, process preflight, and JSON
selection. Evidence is in sdk-query-argv and sdk-query-bin. The
workflow host wrapper, usage-cache exchange, and postprocessing
remain open.

The upstream postprocess contract runs in the outer workflow adapter
after the provider response is formed. It reads the whole addon
payload, skips shaping when the provider failed, and keeps a completed
provider result if shaping fails. The standalone SDK command keeps
that host-owned config outside its input until the workflow dispatcher
supplies the adapter envelope and transform runtime.

The standalone SDK command now implements `usageCache` and `usageScope`
for `accountMe`, `searchPosts`, and `posts`. The store uses an owner-only
atomic snapshot and retains up to 35 days and 10 MiB of typed observations.
The request credential or configured application identifier is represented
by its SHA-256 fingerprint. The same deadline covers the provider attempt
and the cache write. A write failure preserves the provider result, and
a failure before transport leaves the cache untouched. Independent checks
passed six store tests and nine SDK tests on the same source as the
960-test offline API run. Workflow adapter dispatch and its collector's
usage-cache exchange are still open.

The lookup collector checks account ownership before requesting post
bodies and leaves missing, deferred, and oversized IDs pending. The
read-only Riela Astra intake identified an auxiliary author-lookup
path that could add a paid request. The collector now uses only
local author data and the provider's post expansions. Optional cache
writes follow collection so deadline pressure cannot discard a paid
result. The Lean lookup model proves the logical request bound and
pending-ID rules. It abstracts Rust admission, transport, and byte
accounting. Evidence for the intake and build is under
`target/social-api-policy-review/rollout-x-lookup-collector`.

The real reader binary exposes `collect` for exact-ID lookup. The
frozen offline suite passed 972 tests with 30 live smokes ignored.
Loopback tests proved the account and post calls are the only two
requests with either a cold or a warm author cache. A delayed-cache
regression preserves a completed lookup. The default author collection
engine and workflow dispatch are open.

The default author collector's read-only Astra intake checked the
upstream tests for cursor restart, closed-head receipt reuse, UTC
billing coverage, and deterministic sampling. The accompanying Lean
model checks owner and cursor admission before search, clips reusable
coverage to both windows and the UTC billing-day boundary, and preserves
the saved post ID on failed or unfinished scans. It models those policy
decisions separately from provider I/O and JSON serialization.
The review and formal build are under
`target/social-api-policy-review/rollout-x-author-collector`.

The reader now dispatches author collection when `options.mode` is
omitted. It resumes each admitted shard independently, bounds search
and optional cache work by one deadline, reuses matching historical
head receipts, and emits rolling sampling state when requested.
Synthetic Swift and Rust fixtures match the canonical receipt hash
from decoded JSON. An invalid provider envelope preserves the prior
cursor. The focused offline suites also check retained exact-ID mode,
UTC coverage restart, cursor cycles, search lag, and one paid search
per requested page with either cold or warm author state.

The X digest Astra intake identified state namespace isolation,
watermark ordering, and model-proposed source IDs as contract checks.
The Lean digest model proves that retained topics cite an inspected
post, delivery requires a retained topic, and an empty cursor or failure
before atomic publication keeps the prior cursor. The model abstracts JSON
parsing and storage durability after publication. The intake and Lean
build are under `target/social-api-policy-review/rollout-x-digest`.

`noko-x-reader digest` exposes all five local stages and keeps writer
dispatch unsupported. Synthetic command round trips cover both the
file and SQLite backends with networking disabled. KV names preserve
the legacy store, scope, and key limits. Runtime paths require a
host-authorized root, and an oversized result is rejected before
publishing a new cursor. The digest still needs a native
`followingTimeline` producer and workflow host dispatch.

The following-timeline Astra intake traced one account lookup, one
following-page read, and one read per admitted followed user. The Lean
model bounds the base plan to 102 requests and the result to 100 rows.
It also distinguishes a completed empty result from an incomplete
aggregate. The intake and proof build are under
`target/social-api-policy-review/rollout-x-following-timeline`.

Both `sdk-query` and literal GraphQL dispatch `followingTimeline`.
Loopback tests cover the required provider sequence, ordering across an
empty user page, late failure, and the deadline. The SDK fixture feeds
the projected page into digest normalization. The feature uses the
upstream request spelling and also reads newer provider response aliases.
Author cache, media downloads, reply expansion, and workflow host
dispatch remain open. The offline API suite passed 1,027 tests with
32 live smokes ignored.

Following-timeline author caching now works in `sdk-query` with private
host state and in the literal GraphQL memory exchange. Only validated
primary profiles used by projected posts can be learned. Cached profiles
can fill missing expansions without appearing as provider observations.
Late cancellation, denied shards, and malformed shards publish no author
delta. The same deadline covers preload, provider reads, and the optional
cache write. The Astra intake, Lean build, and 1,033-test offline run are
under `target/social-api-policy-review/rollout-x-timeline-cache`.

The OpenAPI media mutations now have production-transport loopback tests
for multipart upload and both append routes, synthetic bearer credentials
and bytes, response error mapping, the 1 MiB response limit, single-dispatch
failure behavior, and redirect refusal. The X write suite passed 38 tests
locked and offline; evidence is in `target/media-wire-verification/`.
The separately opted-in live X smoke remains read-only; no live upload or
post was performed.

### Session: 2026-12-03 — P11-REST-X-UPLOAD

Consolidated the attachment and OAuth 1 chunked upload paths on the shared
upload engine. Processing now polls STATUS with bounded attempts and delay;
segments remain bounded and observable source-size mismatches prevent finalization.
The pinned-file reader caps reads at the admitted size, so subsequent file growth
is not observable by the engine and remains unresolved. The OpenAPI multipart upload uses the shared bounded reader. Added synthetic
loopback coverage for provider-stage failures and processing failure, plus
source-size and polling-bound tests. Verification evidence is recorded under
`target/IMPL-07/evidence/P11-REST-X-UPLOAD/`.

### Session: 2026-12-03 — P11-REST-X-UPLOAD review repair

Restored the direct-message processing delay behavior with a per-transport
polling cap: direct messages allow up to 60 seconds while posts and legacy
uploads retain the five-second cap. Restored the writer timing assertions and
added coverage for the configurable cap and error mappings. The pinned-reader
file-growth limitation remains open as described above. Verification is recorded
in the P11-REST-X-UPLOAD evidence directory.
