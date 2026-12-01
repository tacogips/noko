# External API test policy rollout

**Status**: In Progress
**Design reference**: [External API test policy in Lean](../../formal/NokoSpec/Common/ExternalApiTestPolicy.lean) and [test usage](../../README.md#external-api-tests)

## Acceptance criteria

- Default tests that exercise an external API integration dispatch only to loopback mocks or injected fakes. They cover request shape and a meaningful provider failure where the operation supports it.
- Fixtures use invented credentials and values, including identifiers, text, URLs, and pagination tokens. Production responses are never stored as fixtures or test output.
- A live smoke runs only when selected explicitly and its provider-specific flag is enabled. Read-only smokes use a dedicated test credential, an approved HTTPS destination, and response-shape or status assertions. The explicitly opted-in TTS smokes below are limited to one synthetic synthesis operation and may incur cost. VoiceVox uses an operator-provided trusted endpoint, without credentials, subject to production origin validation. VoiceVox requires the two-request trace described below; other TTS smokes make one request.
- Every active outbound integration has a coverage row with exact test and smoke evidence. Inbound webhooks and local-only paths are recorded separately from outbound providers.
- Lean models admission and diagnostic rules. Executable tests and a separate review establish their correspondence to implementation and runner configuration.

## Coverage and rollout

| Component | Default API coverage | Opt-in live smoke |
| --- | --- | --- |
| X and Instagram | Verified loopback read tests. Instagram upload also has loopback coverage. | Implemented and verified with opt-in disabled and missing credentials. |
| Notion | `test:api` runs nine reader tests. Loopback command-handler tests cover authenticated pagination and image and file downloads, with no Notion authorization on signed-file requests. Built-executable tests cover command validation, tier denial, workflow events, and authentication on the loopback GraphQL server. Scoped strict Clippy passed (`target/p6-notion-reader-entry.log`, `target/p6-notion-reader-entry-clippy.log`). Outbound provider I/O from the built process remains unverified. | Live read smoke is opt-in. |
| Resend | Single-read loopback, redirect/failure, and response-bound coverage passed. | Implemented. |
| Google Calendar | Reader and writer loopback tests cover list, mutation request shapes, provider errors, redirect refusal, cancellation during an incomplete response, and a truncated connection. The writer reports an unknown outcome and sends no second mutation when the body is interrupted. All ten default tests passed, and both plugin crates and CLI targets passed strict Clippy without dependency warnings. Evidence is `target/p6-calendar-final-default.log`, `target/p6-calendar-final-clippy.log`, and `target/p6-calendar-cli-final-clippy.log`. | The read-only list smoke is opt-in. |
| Gmail | Production-client loopback tests cover profile, rate limit, and redirect refusal. `test:api` also passed five workflow and subprocess tests using the production reader command helper. They cover response filtering, authentication failure, unsuccessful status, and propagation of a size error from the test transport (`target/p6-gmail-reader-default-combined.log`). Installed CLI verification and the authored fixture with nested sandboxing remain open. | The read smoke is opt-in. |
| Google Analytics | Production read, provider rejection, and opaque pagination passed against loopback. | Implemented and guarded. |
| Google Documents | Production read, rate limit, and redirect refusal passed against loopback. Resumable upload also rejects duplicate progress and session headers, with no replay after an ambiguous acknowledgement. All 12 writer tests and strict Clippy passed. Evidence is `target/p6-docs-upload-and-archtest.log` and `target/p6-docs-upload-final-clippy.log`. | The read-only smoke is opt-in. |
| Google Marketing | Loopback tests cover every supported read request variant through the production builder and transport. They verify account collections, API versions, reports, exact routes and bodies, single dispatch, and Ads-only developer tokens. All ten reader tests passed, with the live test skipped. Strict scoped Clippy passed (`target/p6-marketing-remaining-loopback.log`, `target/p6-marketing-remaining-clippy.log`). | The metadata smoke is opt-in. |
| Google Document AI | Processor listing, provider failure, and redirect checks use synthetic loopback fixtures. Selected write/delete paths also have loopback coverage. | US processor-list smoke implemented and guarded. |
| Google Service | Bounded state reads and four writer dispatch tests use synthetic loopback. The writer tests use the production request builder and cover exact batch enable and encoded quota updates, response bounds, redaction, rate limiting and redirect refusal. The `test:api` task runs the tests in the writer package to preserve tier isolation. All four loopback tests, strict scoped Clippy and all 28 architecture checks passed. Evidence is `target/p6-gservice-writer-tier-wire.log`, `target/p6-gservice-writer-tier-clippy.log` and `target/p6-tier-arch-recheck.log`. | The state read smoke is opt-in. |
| YouTube | Loopback tests exercise the production CLI dispatch for subscription insert/delete, video privacy, and caption upload. They verify single mutation dispatch, cancellation, and redacted provider errors. All 30 selected tests passed and the live test was skipped (`target/p6-youtube-dispatch-policy-nextest.log`). Video upload CLI dispatch and stored-token refresh are open. | The read smoke is opt-in. |
| Wrike | Production transport loopback verified for invented contacts and single dispatch on redirects and provider failures. | Implemented for the standard region and guarded. |
| Threads | Synthetic profile and rate-limit loopback tests each verify one request. | Implemented and guarded. |
| Meta Marketing | GET, POST and DELETE tests verify the production Graph origin and then substitute loopback without changing the path or query. All 28 selected read, write and delete tests passed with the live smoke skipped. Strict Clippy passed. Evidence is `target/p6-meta-pinned-origin.log` and `target/p6-meta-pinned-origin-clippy.log`. | The ad-account read smoke is opt-in. |
| TikTok Business | Advertiser metadata and campaign pagination use synthetic loopback. The reader verifies exact page and page size, accepts a valid last page, and rejects inconsistent totals after one dispatch. All four CLI-reader tests and strict Clippy passed. Evidence is `target/p6-tiktok-reader-pagination.log` and `target/p6-tiktok-reader-pagination-clippy.log`. | The advertiser metadata smoke is opt-in. |
| AWS S3 upstream | Six loopback tests passed. They cover signed bucket and object HEAD, listing and opaque pagination, conditional ranged GET, conditional PUT, DELETE, redirect refusal, response limits, and staging cleanup. Evidence is `target/p6-s3-loopback-current.log`. | A guarded HEAD smoke covers one synthetic object. Write operations use loopback fixtures. |
| S3 POSIX and SMB interface | POSIX runs against test-owned directories. The SMB crate delegates to an injected Share, and the only current implementation is FakeShare. | A wire-level SMB smoke depends on a concrete network Share implementation. |
| Anydoc | Native conversion is file-based. External conversion tests use an injected process runner or test executable with a controlled environment. | Applicable if a direct remote converter is added. |
| Hacker News collector | Firebase ranking and item reads, plus the Algolia historical search query, use synthetic loopback fixtures. Algolia tests verify the five filters, deduplication, and no downstream calls on 429 or redirect. | Independent credential-free Firebase and Algolia smokes implemented and guarded. |
| Webhooky | Loopback WebSocket tests verify header authentication, first ready marker, close before ready, and startup deadline. Inbound signature verification has its own local tests. | One bounded WebSocket subscription to an approved staging authority and dedicated synthetic source. |
| Web RSS and direct fetch | Synthetic loopback covers RSS and Atom feeds, malformed input, rejection, and selected article fanout. Direct-fetch wire cases cover relative and cross-origin redirects, header stripping, rate limits, and response and redirect bounds. | Separate credential-free Rust blog Atom and HTTPBingo status smokes are implemented and guarded. |
| Web hosted scrape | Firecrawl, ZenRows, and Kitesurf standalone acquisition use synthetic real-transport loopback for success, rate limits, and redirects. The workflow guard rejects before connecting. | Firecrawl credit-usage and ZenRows subscription metadata smokes implemented and guarded. Kitesurf account checks cannot establish its content path. Its live readiness remains open. |
| Web generic LLM adapters | Synthetic wire tests cover the JSON POST, exact body and content type, static failure on 429 or 307, and the 8 MiB cap. A public-entry guard prevents a loopback dispatch. Child-process and ACP fixtures also pass. | The configurable inference endpoint has no documented read-only production operation. Live readiness is pending. |
| Shared OAuth and Google authentication | The OAuth transport already has loopback token tests. Audit application-level Google code, refresh, and service-account grant paths, including redirect and error checks. | Pending a smoke policy for token exchange, which issues credentials. |
| AI-agent HTTP drivers and utilities | The 217-test agent and standalone CLI baseline passes within the macOS isolated runner. Audit model discovery, generation, transcription, and configured overrides separately for each vendor. | Model-listing smokes implemented and guarded for all five HTTP vendors: OpenRouter, OpenAI, Anthropic, Gemini, and Cursor API. Generation and transcription contracts still need separate coverage review. |
| Home Assistant | `noko-server` library `catalog_home_assistant_read_write_and_denial` exercises production catalog dispatch against synthetic loopback, including reads, service calls, authorization denial, and redirect refusal. | `live_home_assistant_read_only` requires `NOKO_TEST_LIVE_HOME_ASSISTANT=1` and dedicated URL, token, and entity inputs; it performs one bounded read only. |
| OpenAI TTS | `synthesis_wire::openai_actual_wire_and_redacted_failure` verifies the production HTTP request with a synthetic loopback fixture; `noko-server` library `catalog_dispatch_synthesizes_and_publishes_audio` covers catalog dispatch and publication. | `live_openai_tts` requires `NOKO_TEST_LIVE_OPENAI_TTS=1` and a dedicated key. One bounded synthesis of fixed synthetic text can incur cost. |
| ElevenLabs TTS | `synthesis_wire::elevenlabs_actual_wire` verifies the production HTTP request with a synthetic loopback fixture; shared failure, redirect and cancellation tests also run in `test:api`. | `live_elevenlabs_tts` requires `NOKO_TEST_LIVE_ELEVENLABS_TTS=1`, a dedicated key and voice. One bounded synthesis of fixed synthetic text can incur cost. |
| VoiceVox TTS | `synthesis_wire::voicevox_actual_two_step_wire` verifies synthetic loopback audio-query and synthesis requests; shared failure and cancellation tests also run in `test:api`. | `live_voicevox_tts` requires `NOKO_TEST_LIVE_VOICEVOX_TTS=1` and an operator-provided trusted test endpoint in `NOKO_TEST_VOICEVOX_TTS_ENDPOINT`. One synthesis operation posts invented text to `audio_query`, then posts the returned JSON to `synthesis`; it makes at most these two requests, without retries or redirects, under a shared 20-second deadline and production response caps. A failed first call prevents the second. The endpoint must satisfy production origin validation. The explicit two-step exception is modeled in `ExternalApiTestPolicy.lean`. |
| Service and core outbound clients | Inventory active destinations and distinguish test doubles from actual loopback dispatch. | Pending per-service scope and evidence. |
| Local-only plugin or inbound webhook surfaces | Verify whether each surface makes outbound calls before adding provider-specific tests. | Applicable only to outbound routes. |

The default runner removes the dedicated smoke flags and inputs. To select a live
smoke deliberately, run the following outside the offline runner with the
corresponding flag set to `1` and the dedicated inputs supplied by the operator:

- Home Assistant: `mise exec -- cargo test --locked -p noko-server --test builtin_host live_home_assistant_read_only -- --ignored --exact`; inputs are `NOKO_TEST_HOME_ASSISTANT_URL`, `NOKO_TEST_HOME_ASSISTANT_TOKEN`, and `NOKO_TEST_HOME_ASSISTANT_ENTITY`.
- OpenAI: `mise exec -- cargo test --locked -p noko-ai-agents --test synthesis_live live_openai_tts -- --ignored --exact`; input is `NOKO_TEST_OPENAI_TTS_API_KEY`.
- ElevenLabs: `mise exec -- cargo test --locked -p noko-ai-agents --test synthesis_live live_elevenlabs_tts -- --ignored --exact`; inputs are `NOKO_TEST_ELEVENLABS_TTS_API_KEY` and `NOKO_TEST_ELEVENLABS_TTS_VOICE`.
- VoiceVox: `mise exec -- cargo test --locked -p noko-ai-agents --test synthesis_live live_voicevox_tts -- --ignored --exact`; set `NOKO_TEST_LIVE_VOICEVOX_TTS=1` and provide `NOKO_TEST_VOICEVOX_TTS_ENDPOINT` as a trusted test endpoint. Speaker 0 must be available. The endpoint receives the synthetic text and audio-query JSON; select it only when authorized to use it.

The Meta Marketing manifest cleanup removed 82 unused entries across 13 packages and refreshed the lockfile offline. All 63 selected tests passed in the loopback-only runner and the opt-in live test was skipped. All 28 architecture tests passed. Strict scoped Clippy returned success, with remaining Cargo unused-dependency warnings recorded for the workspace cleanup. Evidence is `target/p6-meta-all-tier-verified-{nextest,arch,clippy}.log`.

YouTube caption upload now reads a bounded regular file before making provider requests. The follow-up loopback run passed all 16 selected tests, including rejection of directory and oversized inputs with zero requests. The built CLI also passed help and missing-credential checks with an empty environment and networking disabled. Evidence is `target/p6-youtube-caption-input.log` and `target/p6-youtube-binary-{build,help,no-credential}.log`.

The loopback runner now clears ambient Notion, Gmail, and YouTube credentials read by the CLI entry points. A subprocess probe verified that all 39 current live-smoke flags and eight CLI credential variables were removed before the test runner started. Notion, Gmail, and YouTube passed 9, 5, and 16 tests respectively with synthetic values present in the parent environment. Evidence is `target/p6-mock-api-environment-regression.log` and `target/p6-{gmail,youtube}-env-regression.log`.

## Progress

- Phase 6 Home Assistant and HTTP synthesis: the loopback runner selected the two server catalog fixtures and passed both; the `synthesis_wire` and `synthesis_live` targets passed six wire tests with two live smokes ignored. Scoped strict Clippy passed. Complete logs are in `target/d20-server-external-api-policy/`. The default runner clears all nine new smoke inputs, verified by an invented-value environment probe. No live requests were made. At that stage VoiceVox live synthesis was pending a policy for its two-request trace.
- Documented the workspace-wide policy and implemented its Lean model.
- Verified the X and Instagram default suites with only the two live smoke tests skipped.
- Notion passed 42 default tests and Resend passed 24. Each run skipped the live smoke.
- Google Calendar passed 10 default tests, skipped the live smoke, and passed both negative opt-in checks.
- AGY Gemini 4 Neon flagged unenforced egress, a silent pass with opt-in disabled, and retry, redirect, proxy, and diagnostic gaps. Existing smoke tests now fail when explicitly selected without the provider flag.
- The updated Lean model proves provider and credential matching, single-attempt and no-redirect/proxy admission, synthetic fixtures, and status/shape-only diagnostic categories for failures. The complete Lean build passed 134 jobs.
- The new offline runner passed 148 tests on macOS with all five live smokes skipped. A socket check separately verified loopback round-trip and denial of non-loopback connection. Linux runner verification and remaining provider coverage are pending.

- Gmail and YouTube added provider-shaped default loopback tests and dedicated read-only live opt-ins. Their focused default suites passed 25 and 16 tests respectively, each with one ignored live test. The combined macOS isolation gate now runs through `mise run test:api`.
- The frozen `mise run test:api` gate on macOS passed 198 tests with seven live smokes ignored. Independent architecture verification passed 28/28. Evidence is under `target/social-api-policy-review/rollout-gmail-youtube-frozen`.
- Wrike passed 21 default tests. The eight-provider isolated gate passed 219 tests and skipped all eight live smokes. Evidence is under `target/social-api-policy-review/rollout-wrike`. Google Analytics and Google Docs are in progress.

- Google Analytics passed 19 default tests with its live smoke ignored. Both negative opt-in checks passed locally.

- Google Docs passed 21 default tests with its live smoke ignored. Four negative opt-in/credential/document checks stopped before transport.
- The ten-provider macOS isolation gate passed 259 tests and ignored all ten live smokes. Source fingerprints matched. Evidence is in `target/social-api-policy-review/rollout-ga-gdocs`. Google Marketing is in progress.

- Google Marketing passed 28 default tests. The eleven-provider macOS isolation gate passed 287 tests and ignored all eleven live smokes. Evidence is under `target/social-api-policy-review/rollout-gmarketing`. Threads and Meta Marketing are in progress.

- Threads passed 26 scoped default tests. Meta Marketing passed the 10-case readiness gate. Both live smokes are separately selected and guarded.

- The macOS runner permits Unix sockets only inside its test-owned temporary directory. This covers Meta Marketing broker tests while keeping unrelated socket paths and non-loopback IP connections denied. An isolated socket check verified both allowed and denied paths.

- The thirteen-provider macOS isolation gate passed 373 tests and ignored all thirteen live smokes after adding test-owned Unix sockets. Google Service separately passed 27 default tests with its live smoke ignored. The combined task now includes Google Service and the X reader/writer executables.
- The fourteen-provider macOS isolation gate, including the X reader and writer executables, passed 406 tests with all fourteen live smokes ignored. Evidence is in `target/social-api-policy-review/rollout-gservice-x-cli`. TikTok Business is in progress.

- TikTok Business passed 30 default tests with the live smoke ignored. Five negative flag and input checks stopped before transport. Google Document OCR and S3 are in progress.

- The isolated macOS gate with TikTok Business and the X exact-ID reader
  passed 440 tests with 15 live smokes ignored. Source fingerprints
  matched in the rollout-tiktok-x-exact evidence directory.
- Integrated Google Document AI, AWS S3 upstream, and Hacker News into
  the isolated task and removed their smoke inputs from the runner
  environment. The macOS gate passed 484 tests with all 18 live smokes
  ignored. Source fingerprints for the new integrations matched in
  the rollout-gocr-s3-hn evidence directory. No live requests were made.
- Webhooky has an outbound WebSocket stream and a separate inbound
  verification path. Existing stream tests use a loopback server.
  A bounded staging readiness test for the outbound stream is in progress.

- Exercised the Linux runner in an existing aarch64 guest with a
  temporary Cargo probe. The runner stripped sampled live inputs, forwarded
  the locked and offline arguments, round-tripped on IPv4 loopback, and
  found both non-loopback IPv4 and IPv6 unreachable. The guest's default
  unprivileged namespace policy denied UID mapping before the probe ran.
  A guest-root invocation exercised the permitted path without changing
  host or guest policy. The full Linux Rust suite remains pending.
  Evidence is in the linux-namespace-probe directory.

- The shared OAuth and Google authentication packages passed all 132
  tests under the macOS runner, including token exchange loopback and
  redirect refusal. Added both packages to the combined task and
  stripped ambient Google application credentials and gcloud overrides
  from the runner. Live token exchange remains pending.

- Webhooky passed 23 tests across the plugin and standalone binary.
  The live readiness smoke was ignored by default. Nine explicit
  negative cases stopped before network I/O. The combined task now
  includes Webhooky and strips its live inputs and ambient credentials.

- The combined macOS gate with Webhooky, shared authentication, and the
  X spend-cap fix passed 642 tests with all 19 live smokes ignored.
  Source fingerprints matched in the rollout-webhooky-shared-auth-spend
  evidence directory. No provider request was made.

- Hacker News historical search now sends a single pinned request to
  Algolia. The collector scope passed 14 tests with both live smokes
  ignored. Explicit negative runs confirmed independent opt-in flags.
  Evidence is in target/hn-algolia-offline-readiness-verification.

- The AI agents library and CLI baseline passed all 217 tests under
  macOS isolation with the normal vendor credentials unset. The combined
  task now includes both packages. This establishes the baseline for
  integrating vendor-specific loopback and live readiness cases.
  Evidence is in ai-agents-offline-inventory.

- OpenRouter gained production-path loopback coverage for the model
  catalogue, provider rejection and redirect refusal. The 32-test
  focused utilities and transport gate passed with one live smoke
  ignored. Four explicit negative runs confirmed the opt-in and
  dedicated-key guard. Evidence is in
  target/openrouter-models-offline-readiness-verification.

- The frozen combined macOS gate passed all 871 tests, with the 21 live
  smokes ignored and matching source fingerprints. The first run
  overlapped with source/test verification and hit two existing AI-agent
  EOF test deadlines. Both passed in the individual frozen suite and the
  full frozen rerun. Evidence is in
  rollout-algolia-ai-x-observations-frozen. The Lean policy built all
  134 jobs. No live API request was made.

- Extended the Lean policy from individual requests to complete dispatch
  traces. It proves every request in a default suite is loopback with
  absent or synthetic credentials. A live smoke trace can contain at most
  one request, which must pass the existing provider and credential
  checks. A preflight rejection may dispatch zero requests. The
  134-job Lake build passed. Evidence is in dispatch-trace-lean.

- OpenAI model discovery uses its production client in synthetic success,
  429 and redirect cases. All 35 focused model, utilities and transport
  tests passed with two live smokes ignored. Four explicit negative runs
  established isolation from the other flag and ambient API key.
  The runner now unsets the dedicated OpenAI inputs. Evidence is in
  openai-models-offline-readiness-verification.

- The offline runner clears common uppercase and lowercase proxy
  variables so an ambient proxy configuration cannot redirect the
  test transports. macOS and Linux probes with invented environment
  values confirmed that the runner stripped them, forwarded the locked
  and offline Cargo arguments, permitted loopback, and denied non-loopback
  connections. Linux used the existing guest with permission to map
  the namespace. The full Linux Rust suite is still pending.
  Evidence is in dispatch-trace-lean.

- Anthropic model listing maps native max_input_tokens, keeps nullable
  values unset, and uses one page per request. Production loopback tests
  verified first-page behaviour, rate-limit and redirect handling. The
  combined focused models and transport suite passed 38 tests and
  ignored three live smokes. Four negative cases verified its dedicated
  flag and key. Evidence is in anthropic-models-offline-readiness-verification.

- Gemini model listing passed the native shape, one-page, rate-limit
  and redirect loopback tests. The joint model and HTTP utilities
  run passed 41 tests with all four live smokes ignored. Four negative
  checks verified the separate opt-in and dedicated key, including
  isolation from ordinary Gemini and Google API key variables.
  Evidence is in gemini-models-offline-readiness-verification.
- The completed Lean smoke-result proof rules out a pass with an empty
  dispatch trace. Failed preflight may still dispatch zero requests.
  The final 134-job Lake build passed.

- Cursor API model listing now accepts the upstream array of string
  IDs and preserves object metadata on compatible custom endpoints.
  Synthetic tests verified Basic auth, shape, rate limit and redirect
  refusal. The combined AI model, utilities and transport suite
  passed 45 tests with all five live smokes ignored. Five negated
  inputs failed before network. Evidence is in
  cursor-models-offline-readiness-verification.

- Gemini 4 Neon reviewed the trace design and identified the missing
  correspondence between Lean admission and real wire behaviour on
  failure paths. The Rust transport tests and socket probes provide
  executable evidence, and a separate isolated all-provider negative
  guard matrix is in progress. Packet capture of real smoke traffic
  and a code refinement proof remain outside the completed evidence.
  Review: dispatch-trace-lean/neon-compact-final.md.

- The combined macOS default run passed 893 tests with all 25 live
  smokes ignored. The frozen all-provider guard matrix then supplied
  invented opt-ins to the runner, let it strip them, and explicitly
  selected the ignored tests under the same network isolation. All
  893 ordinary tests passed and all 25 smoke invocations failed at
  their own static opt-in guard, as expected. Source fingerprints
  matched. The X smoke now requires NOKO_TEST_X_BEARER_TOKEN. Its
  separate check passed with an invented ordinary X_BEARER_TOKEN,
  establishing that the smoke cannot fall back to the CLI credential.
  Evidence is in all-provider-guard-matrix. No live provider calls
  were made.

- The adapter inventory gate passed 33 tests under isolation across
  Web scrape and LLM, S3 POSIX and SMB, and Anydoc. Source
  fingerprints matched. The combined task now selects Web scrape
  and Web LLM as the two packages with direct HTTP paths.
  Evidence is in adapter-boundary-baseline.

- Web RSS uses invented local feed and article bodies in its collector
  regressions. The isolated readiness smoke makes one bounded GET
  to the official Rust blog Atom feed and checks the parsed shape.
  The scoped collector and strategy run passed 23 tests and ignored
  the three live feed/search smokes. Invalid or missing RSS opt-in
  fails before network, independently of the Hacker News flags.
  Evidence is in web-rss-offline-readiness-verification.

- Firecrawl, ZenRows, and Kitesurf mock-wire tests verify each
  provider's request, synthetic response, and one dispatch for
  success, 429, and redirect. The Firecrawl and ZenRows live tests
  use documented read-only account metadata GETs. The 18-test
  scrape and transport gate passed with both smokes ignored.
  Eight explicit negative cases failed before network. Evidence
  is in web-hosted-offline-readiness-verification.

- The current isolated macOS test:api run passed all 913 tests
  with 28 live smokes ignored. Before and after fingerprints matched
  with the RSS and hosted-scrape tests, X author-memory correction,
  and expanded task package selection. A separate flag audit found
  that the runner clears all 28 opt-ins and the README documents
  every invocation. Evidence is in rollout-rss-hosted-x-memory.
  No live requests were made.

- Architecture verification passed all 28 tests on the same
  worktree. Taplo, shell syntax, and Git whitespace checks passed.

- Web LLM added four offline wire and boundary cases. The isolated
  Web LLM and Web Core scope passed all 20 tests on matching source
  fingerprints. The actual public transport continues to reject
  loopback input. Only the test fixture injects a loopback connector.
  Evidence is in web-llm-isolated.

- The Web direct-fetch production path keeps per-hop validation
  and the existing public sender. New synthetic loopback cases
  cover credential stripping across origins, Host recomputation,
  unsafe redirect refusal, 429 with no retry, and body and
  redirect caps. The fixed HTTPBingo readiness smoke reads only
  an empty 204 with one request. All 23 scoped tests passed with
  the three scrape smokes ignored. Both negative direct-fetch
  flag executions stopped before network.
  Evidence is in web-direct-fetch-verification.

- The frozen macOS run passed all 933 tests with 29 live smokes
  ignored after adding Web LLM and public direct-fetch coverage,
  structured SDK selections, and the durable X author cache.
  Source fingerprints matched. The Lean build passed 134 jobs.
  The runner clears all 29 opt-ins, and the README documents each
  invocation. Evidence is in rollout-durable-x-structured-direct.
  No live API request was made.

- The final frozen macOS run passed 936 tests with all 29 live smokes
  ignored, including the three new end-to-end cache deadline regressions.
  Source fingerprints matched and workspace formatting passed.
  The architecture suite passed all 28 tests on a serial rerun after a
  transient Nextest leak marker in the parallel run. Evidence is in
  rollout-x-cache-absolute-deadline and rollout-durable-x-structured-direct.

- The accountMe smoke requires its own opt-in and dedicated user
  bearer with tweet.read and users.read. Four explicit invalid-input
  runs stopped before I/O. The current frozen macOS suite passed
  942 tests with all 30 live smokes ignored. Runner and README
  coverage was checked for all 30 opt-ins. Architecture passed
  28 tests, Lean built 134 jobs, and workspace formatting passed.
  Evidence is in rollout-x-account-me and
  x-account-me-smoke-verification. No live requests were made.

- The frozen macOS run passed 951 tests with all 30 live smokes
  ignored after adding the standalone X SDK command. Source
  fingerprints matched. The new parser and executable guards
  keep SDK validation separate from provider dispatch. Evidence
  is in rollout-x-sdk-query. No live requests were made.

- The frozen macOS suite passed 960 tests with all 30 live smokes
  ignored after adding the X SDK usage cache. The before and after
  source fingerprints matched. Six store tests and nine focused SDK
  tests also passed independent verification, including synthetic
  provider failures, retention, and deadline handling. The Lean
  workspace built all 134 jobs. Evidence is in rollout-x-usage-cache
  and x-usage-cache-independent. No live requests were made.

- The frozen macOS suite passed 972 tests with all 30 live smokes
  ignored after the exact-ID X collector was wired into the reader.
  Source fingerprints matched. Cold and warm cache tests each measured
  exactly two requests at the loopback server. Independent focused
  verification passed seven collector and five CLI tests, and the Lean
  build passed all 136 jobs. Evidence is in rollout-x-lookup-collector
  and x-exact-collect-independent. No live requests were made.

- The frozen macOS suite passed 995 tests with 30 live smokes ignored
  after default author collection. Source fingerprints matched. The
  cold and warm loopback runs each made only the account request and
  the planned search. Additional fixtures covered cursor restart and
  malformed provider pages, canonical Swift receipt signatures, and
  the shared deadline. The Lean workspace built 138 jobs through
  `mise run formal:verify`. Scratch compiler probes rejected proof
  placeholders and accepted an ordinary function named `admit`.
  Evidence is in rollout-x-author-collector and
  x-author-collector-independent-signature. No live requests were made.

- The frozen macOS suite passed 1,013 tests with 30 live smokes ignored
  after adding the X digest commands. The first broad run stopped on an
  AI-driver child-startup assertion. The final run used four Nextest
  test threads and matched source fingerprints. Independent verification
  passed all 21 digest cases. Both complete reader command round trips
  ran with all networking denied, and the Lean build passed 140 jobs.
  Evidence is in rollout-x-digest/final and x-digest-independent-final-rerun.

- The frozen macOS suite passed 1,027 tests with 32 live smokes ignored.
  The new X following and user-post flags are documented and cleared by
  the offline runner. Four negative preflight checks ran with networking
  denied. The mock aggregate stops on a failed required read, preserves
  a bounded request trace, and feeds its SDK output into digest
  normalization. The Lean workspace built 142 jobs. Evidence is in
  rollout-x-following-timeline. No live requests were made.

- The frozen macOS suite passed 1,033 tests with 32 live smokes ignored
  after enabling the following-timeline author cache. Cold and warm
  mock runs made identical provider requests. Late cancellation and
  failed or malformed shards left local cache state untouched. The
  Lean workspace built 142 jobs. Evidence is in rollout-x-timeline-cache.
  No live requests were made.

### 2026-12-01 — Phase 6 integration verification

- [x] Integrated the loopback-only test runner, default mock and opt-in smoke fixtures, documentation, and Lean policy from `5d2290e`. Preserved the Phase 6 Resend CLI fixture and its existing exact opt-in and redaction cases.
- [x] All 234 tests passed in the integrated Instagram, Notion, Threads, Resend, Meta, TikTok, and S3 batch, with seven live smokes skipped. The integrated Lean project passed all 154 build jobs.
- [x] The integrated Google batch passed 173 tests with eight live smokes skipped. It covered Calendar, Gmail, YouTube, Analytics, Docs, Marketing, Service Usage, and Document AI.
- [x] The final Wrike, Web, Webhooky, OAuth, Google Auth and AI provider batch passed 450 tests with 13 live smokes skipped. The four successful loopback batches covered all 28 `test:api` package selectors, with 1,090 tests passed and 32 live tests skipped. See `target/IMPL-06/phase6-regression-audit/api-policy-phase6-batch-coverage.tsv` for the checked selectors and logs.
- [x] Ran the exact `mise run test:api` task on the integrated Phase 6 worktree after regenerating Hakari. It passed all 1,090 offline tests in one run and skipped 32 live smokes. Evidence is in `target/IMPL-06/phase6-regression-audit/api-policy-phase6-unified.log`.

### 2026-12-01 — Combined loopback gate and Phase 6 coverage review

- The exact `mise run test:api` command passed all 1,105 default tests and skipped 34 live tests under the loopback-only policy. No provider endpoints were used. Evidence: `target/IMPL-06/phase6-regression-audit/latest-combined-api-loopback.log`.
- The Phase 6 PublicWeb Exa integration was outside the aggregate selector and lacked an Exa-specific opt-in smoke. A scoped follow-up covers its fixed-origin wire contract with a synthetic loopback fixture, includes the package in the aggregate, and adds a separately gated live smoke. Evidence for the follow-up will be recorded in its isolated workflow.

### 2026-12-01 — PublicWeb Exa API test policy

- [x] Synthetic loopback wire tests cover the fixed-origin Exa request, authorization sensitivity, response redaction, provider failure and redirect refusal. The default API selector includes `noko-publicweb`; its runner strips the dedicated smoke inputs.
- [x] Added an ignored, exactly opted-in bounded discovery smoke and documented its dedicated credential and invocation. No provider request was made.
- [x] Locked offline package tests and isolated loopback runner each passed 43 tests with two ignored; strict scoped Clippy, formatting, LOC, and the affected Lean policy passed. Absent and invalid opt-ins failed at preflight as intended. Evidence: `target/IMPL-06/publicweb-exa-api-test-policy/evidence/P6-P5-PUBLICWEB-API-TESTS/`.
- [ ] Independent integrity, adversarial and integration review and the full aggregate gate remain downstream.

- Adding PublicWeb to the single Cargo invocation caused feature unification to relink the larger provider targets. The combined invocation stopped with a linker disk-space error. The default `test:api` task now runs the existing provider selection and PublicWeb as two sequential invocations of the same loopback-only runner. Both groups retain locked, offline Cargo builds. Evidence: `target/IMPL-06/phase6-regression-audit/expanded-api-loopback.log`.
- The split `mise run test:api` completed successfully with 1,105 provider tests and 44 PublicWeb tests passing. The two loopback invocations skipped 36 opt-in checks in total. Evidence: `target/IMPL-06/phase6-regression-audit/batched-expanded-api-loopback.log`.

### 2026-12-01 — Google OAuth wire coverage

- Added loopback HTTP tests for stored-token codec refresh, YouTube refresh, Document AI service-account grant and stored-token revocation. The tests check synthetic form fields, response failures and redirect refusal while retaining fixed production origins.
- Focused locked offline tests passed: Google Auth 2, YouTube 3 and Document AI 2. Complete logs are under `target/oauth-wire-verification/` (`google-auth-rerun.log`, `youtube-rerun.log`, `gocr.log`). No live requests were made.
- The stored-provider expiry decision and persistence and YouTube interactive login are outside these new wire tests. Token-exchange live smoke remains pending the existing credential-issuance policy.

### 2026-12-01 — PublicWeb Exa production wire coverage

- Replaced the test-only Exa dispatch copies with loopback TLS tests that exercise production `discovery_exa` and `exa_post`. The test-only destination seam rejects non-loopback addresses; production origins and the opt-in smoke remain unchanged.
- The production-path tests cover the request, parsed citation, bounded streaming response, provider error, redirect refusal, untrusted TLS, cancellation, and deadline. The locked offline loopback-sandboxed library run passed 67 tests. Scoped check, strict Clippy, and formatting passed; complete logs are under `target/exa-production-wire-verification/`.

### 2026-12-01 — Gmail and Instagram production wire coverage

- Added test-only, loopback-scoped destination seams after production origin validation. Gmail `bounded_get` and `mutation_once`, Instagram `manage_subscription`, and Instagram `WriterService::execute` use the production wire transport with synthetic authorization. The tests assert request methods, routes, bodies, single dispatch, redirect refusal, bounded Gmail responses, and redacted Instagram failure results.
- Gmail has no production mutation request builder or caller yet; the mutation test submits a representative modify request to the core transport. Gmail provider-status classification above the raw transport and broader Instagram operation coverage remain open. Existing live reads remain separately gated. No live requests were made.
- The focused locked offline library run passed Gmail 19 tests (one ignored live smoke), Instagram webhook six, and Instagram write 13; evidence: `target/riela-wire-implementation/tests-final.log`. Test modules were subsequently moved within `src` to avoid integration-test discovery; final verification is recorded separately.

### 2026-12-01 — VoiceVox smoke policy

- Added an explicitly opted-in VoiceVox smoke using one bounded production synthesis operation and retained the synthetic loopback test. The default offline runner clears both VoiceVox inputs. No live requests were made. Evidence is under `target/d20-voicevox-live-synthetic/`. The Lean policy now checks the ordered pair, exact configured origin, and absence of credentials, alongside the original single-request provider policy. The full build passed all 164 jobs (`target/p6-voicevox-formal.log`).

- Moved the Home Assistant live smoke to the integration-test executable so credentials are read at the test entry point. The smoke now binds the real server host with an explicit read-only grant. The offline runner rejected the ignored smoke at its missing-opt-in check (expected Nextest exit 100) without contacting the provider. See `target/p6-home-assistant-live-preflight.log`.

- The full offline API run emitted 251 distinct unused-dependency warnings across 64 manifests. The candidate inventory is in `target/p6-api-unused-dependency-triage.log`. A textual scan found no Rust reference by those declared names, but feature, target and packaging checks are still required before changing manifests or regenerating the lockfile.

- The full `mise run --quiet test:api` retry passed 1,320 tests across all five invocations after the Cursor ACP CLI fix. Provider smokes remained opt-in. The server invocation selected only its two HTTP provider fixtures. See `target/p6-test-api-full-cwd-retry.log` for each count and the exit status.
