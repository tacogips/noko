# Web and Webhooky Implementation Plan

**Status**: Ready (Owner-Authorized `IMPL-03B` — Delegated to Executable Child Plans `p3b-01`, `p3b-02b`, `p3b-09`, `p3b-10`)
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` sections 1, 1.4 (`IMPL-03B-DR-01..DR-05`), 4.1-4.2, 7.2(2)-(3), 8 (W4-D21-08/09), 9.2; `design-docs/specs/architecture.md` §3.8, §7.1; `design-docs/specs/dependencies.md`
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

**`IMPL-03B` Owner Authorization & Reconciliation (`IMPL-03B-DR-01..DR-05`):** Scoped owner authorization in `architecture.md` §7.1 supersedes the prior global D17/D21 pre-implementation gate. Offline `--locked` crate selection (`IMPL-03B-DR-01`) implements Webhooky RFC 6455 WebSocket directly over `tokio` + `tokio-rustls` + `ring` + `base64` (`tokio-tungstenite` deferred) and Web DTD-rejecting RSS/Atom and HTML/CSS extraction in safe pure Rust (`quick-xml`/`feed-rs`/`scraper` deferred), with `ring`+`subtle`+`zeroize` secrets/HMAC and `noko-cliargs` CLI parsing. Both `noko-plugin.toml` manifests declare `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]` (`IMPL-03B-DR-03`). `noko-formal-harness` remains deferred (`IMPL-03B-DR-05`). Execution is partitioned into `impl-plans/active/p3b-01-release-units-validation.md`, `impl-plans/active/p3b-02b-scaffold-web-storage-apple.md`, `impl-plans/active/p3b-09-plugin-web.md`, and `impl-plans/active/p3b-10-plugin-webhooky.md`.

## Design Document Reference

Implement complete Web and Webhooky official plugins and standalone CLIs for macOS and Linux. Include upstream functionality, safety fixes, manifests and offline tests. Live service tests require explicit `NOKO_TEST_LIVE_<AREA>=1`. Host service implementation and other plugins are outside this plan.

## Modules

### 1. Web core, scraping, strategy and storage

Paths: `crates/plugins/web/{core,scrape,strategy,store}`. Core provides exit codes 0..6 (invalid input 2), `FetchOutput`, idempotent URL normalization, `serde_json::Number` precision, JSON Schema subset validation, config precedence (`--config`, compatibility environment, default file), and secure config init (0700 directory, 0600 file, no overwrite without `--force`, using `noko-fsafe`). Scrape provides `http`, `firecrawl`, `zenrows`, `kitesurf`, `playwright`, `agent-browser` backends via `noko-procrun`, subject to the guard below. Strategy supports RSS/Atom (reject DTD/entities), CSS, dotted/indexed JSONPath and LLM extraction; normalize HTML text, dates to RFC 3339, relative URLs, deduplicate and sort newest-first deterministically with bounded execution. Store uses `noko-sqlitex` WAL and foreign keys, persistent strategy revisions and success/failure counters.

```rust
pub trait ScrapeBackend: Send + Sync {
    fn fetch(&self, request: FetchRequest) -> Result<FetchOutput, WebError>;
}
pub struct FetchRequest;
pub struct FetchOutput;
pub enum WebError { InvalidInput, Transport, HttpStatus, Policy }
pub enum SsrfPolicyError { UnguardableBackend, UnguardableDelegatedBackend, NonPublic }
```

### 2. Public-Web guard

Enforce default-on at every actual connector. IPv4 blocks exactly `0.0.0.0/8`, `10.0.0.0/8`, `100.64.0.0/10`, `127.0.0.0/8`, `169.254.0.0/16`, `172.16.0.0/12`, `192.0.0.0/24` except `192.0.0.9` and `192.0.0.10`, `192.0.2.0/24`, `192.88.99.0/24`, `192.168.0.0/16`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `224.0.0.0/4`, `240.0.0.0/4`. IPv6 blocks outside `2000::/3` and `2001::/23`, `2001:db8::/32`, `2002::/16`, `3fff::/20`; unwrap `::ffff:0:0/96` and apply IPv4 rules.

Resolve with bounded wait; require 1..=128 addresses, every address public; pin first validated address for dialing while preserving hostname for TLS SNI and certificate validation, then recheck peer IP. Revalidate scheme, no userinfo, blocked host and DNS/pinning for every hop: max three for strict collection and ten for fetch. Workflow local browsers must route initial navigation, redirects and all subresources through an ephemeral guarded proxy, with direct egress disabled and sandboxed; otherwise reject before launch with `SsrfPolicyError::UnguardableBackend`. Workflow hosted scrapers `firecrawl`, `zenrows`, `kitesurf` always fail before dispatch with `SsrfPolicyError::UnguardableDelegatedBackend`, regardless of attestation. Workflow rejects `--allow-private-network`. Standalone permits explicit private-network opt-in and hosted providers, validating HTTP(S), no userinfo, provider endpoint redirect refusal and credential redaction.

### 3. Web rest, LLM, learning, collection and CLI

Paths: `crates/plugins/web/{rest,llm,learn,collect,cli}`, `bins/noko-web`. Rest supports arbitrary methods, none/bearer/basic/api-key authentication, repeatable query/header parameters and literal/file bodies; never overwrite a user auth header case-insensitively. It dispatches once with zero retries, `RefuseRedirects`, HTTP/1.1, no keep-alive, non-replayable bodies, 16 MiB response cap and scrubbed errors. Received HTTP statuses produce structured output and exit 0 by default; `--fail-on-http-error` makes HTTP error status exit 5; transport, validation and redirect errors fail. Fetch retries are bounded by max attempts and one relearn; cross-origin strips Referer, Authorization, Proxy-Authorization, X-API-Key, custom auth headers and Cookie, and Referer is stripped when the previous URL contains query or credentials. API-keyed standalone backends refuse cross-origin redirects and any Location echoing the credential sentinel.

LLM modes are ACP over `noko-procrun` + `noko-acp` stdio subprocess (no compile-time `noko-ai-agents` edge), command argv subprocess and HTTP; implement total JSON payload extraction. Learning supports multiple rounds and RSS/Atom alternate-link discovery. CLI includes config init/show, fetch URL with count/learn/relearn/max-attempts/pretty, rest, strategy list/show/learn/update/delete, and collect.

Collector accepts version `"1"` or omitted, only `options`, `context`, `action` config keys, options object, encoded config <= 8,000,000 bytes; action defaults to collect. `compact-state` requires index kind, makes no network call, returns `web-collection-state`, initial state, nullable context and `when: { always: true }`, within 8,000,000 bytes. Collect validates initial-state + metadata reserve + minimum record budget against `8_000_000 - context_bytes - 64`; deadline is `min(step_deadline - 2s, now + 120s)`. Every request uses the guard, HTTPS only, at most 20 blocked hosts, three redirects and 2 MiB default/8 MiB maximum response. Output is `web-collection` with records, state, scan, acquisition_complete, has_progress, completed or partial_failed status, nullable context and always signal, capped at 8,000,000 bytes. Reject unknown action and oversized data.

### 4. Webhooky core and stream

Paths: `crates/plugins/webhooky/{core,stream,cli}`, `bins/noko-webhooky`. Pure safe Rust RFC 6455 WebSocket over `tokio` + `tokio-rustls` + `ring` + `base64` (`tokio-tungstenite` deferred per `IMPL-03B-DR-01`), no Go, Swift or C shim. Config has base URL, secret key and secret, 30s timeout, extra headers and `noko-webhooky/<version>` user agent. Stream defaults to 500ms initial and 30s max backoff, supports reconnect, query credentials and max records. Connect `/_ws/{fetchUuid}`, cap frames at 8 MiB, use `Authorization: Bearer <key>:<secret>` by default without allowing extra headers to override it; optional query credentials are scrubbed. Preserve payload as `serde_json::RawValue`, process ready callback, ignore unknown frames, and shut down cleanly on cancellation. Close 1008 is terminal exit 4 even with reconnect; 1000/1001 return cleanly without reconnect or reconnect with bounded `min(initial * 2^min(attempt - 1, 20), max)` backoff. CLI supports stream, verify, dedupe-key, version and help; stream emits JSONL `{t,fetched,payload}`; exit 0 clean, 2 usage/config, 4 authentication/revocation, 5 transport.

### 5. Webhooky inbound verification

Path: `crates/plugins/webhooky/verify`. Fix one trusted `SignatureProfile` per source: SvixV1 requires nonempty ASCII `[A-Za-z0-9_-]+` delivery ID and canonical decimal timestamp, signs `id.timestamp.raw_body`; TimestampBodyV1 requires no ID and signs `timestamp.raw_body`. Validate framing first (`invalidMessageFraming`), then absolute timestamp skew <= 300 seconds default (`timestampOutOfSkew`), then constant-time candidate v1 HMAC-SHA256 (`invalidSignature`). Failure changes no replay state; no MAC-injectivity assumption. Derive replay ID inside verifier from authenticated message: `id:` plus ID or `hash:` plus SHA-256 of canonical signing bytes, keyed by source ID.

```rust
pub enum SignatureProfile { SvixV1, TimestampBodyV1 }
pub enum VerifyError { InvalidMessageFraming, TimestampOutOfSkew, InvalidSignature, ReplayDetected, ReplayStoreUnavailable, ReplayCacheSaturated }
pub trait ReplayStore { fn verify_and_record(&self, request: VerifiedRequest) -> Result<(), VerifyError>; }
pub struct VerifiedRequest;
```

Workflow verification requires shared durable atomic cross-process check and insert in `NOKO_PLUGIN_STATE_DIR/replay.sqlite3`, using `noko-sqlitex` WAL and `BEGIN IMMEDIATE` or exclusive `noko-flock` plus atomic state. Retention >= twice maximum skew, default 600 seconds; prune only `expires_at < now`. Missing/corrupt store or capacity reached returns `ReplayStoreUnavailable`/`ReplayCacheSaturated`, exit 5, without evicting live entries. Reject `--no-replay-check` whenever `NOKO_PLUGIN_ID` is present. Standalone defaults to persistent store and may use explicit `--replay-store` or signature-only `--no-replay-check`.

### 6. Manifests and execution boundaries

Web manifest `crates/plugins/web/noko-plugin.toml` pins `noko-web` actions: collect -> `["noko/web-collect", "riela/web-collect"]`, fetch -> `["noko/web-fetch"]`, rest -> `["noko/web-rest"]`, strategy -> `["noko/web-strategy"]`; all `host_scopes = []`. Webhooky manifest pins `noko-webhooky` stream -> `["noko/webhooky-stream"]`, verify -> `["noko/webhooky-verify"]`, empty host scopes. Include id, name, version, minimum version, description, and `platforms = ["darwin-arm64", "darwin-x64", "linux-arm64", "linux-x64"]` (`IMPL-03B-DR-03`). Explicit one-shot event emission alone may request `events:emit:*`.

External workspace dependencies are Layer 0/1 only; permitted same-plugin edges form an acyclic DAG. No sibling plugin or Layer 2/4/5/6 dependency; hosts have no compile-time plugin edge. `noko-events` supervises stream as a subprocess via `noko-procrun`, stops on exit 4, restarts on runtime generation changes, filters fetched records unless configured, and handles relay dedupe, read-only receipts and dispatch. This relay deduplication is distinct from inbound authenticated verification. Binaries snapshot immutable `EnvMap`; libraries do not read process environment. Inject fail-closed defaults; secrets use protected types and complete-text redaction before truncation. All crates inherit `unsafe_code = "forbid"`; `noko-archtest` checks closure and D12/D14 names and descriptions.

## Module Status

| Group | Paths | Status | Tests |
|---|---|---|---|
| Web core/strategy/store | `crates/plugins/web/{core,scrape,strategy,store}` | NOT_STARTED | Pending |
| Public guard | `crates/plugins/web/core` | NOT_STARTED | Pending |
| Web actions | `crates/plugins/web/{rest,llm,learn,collect,cli}` | NOT_STARTED | Pending |
| Webhooky stream | `crates/plugins/webhooky/{core,stream,cli}` | NOT_STARTED | Pending |
| Webhooky verify | `crates/plugins/webhooky/verify` | NOT_STARTED | Pending |
| Manifests/bins | `crates/plugins/{web,webhooky}/noko-plugin.toml`, `bins/` | NOT_STARTED | Pending |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| All tasks | Global D17/D21 gate, foundation and SDK | Pending |
| Web actions | Guard and core | Pending |
| Integration/architecture | Actions, stream, verify and manifests | Pending |

## Tasks

1. **Web guard and core**: implement policies and connector tests; complete only when all destinations are enforced.
2. **Web actions** (after task 1): implement all extraction, storage, learning, REST, fetch and collector contracts and tests.
3. **Webhooky** (parallel to tasks 1-2): implement stream, verification, replay persistence and tests.
4. **Manifests and architecture** (after tasks 2-3): dual execution, subprocess boundary and transitive dependency checks.
5. **Verification** (after tasks 1-4): run offline suite, formal differential checks and platform build/lint; record separately any opted-in live tests.

## Test Matrix and Formal Traceability

Map `formal/NokoSpec/Plugins/SocialWebApple/WebPublicIpGuard.lean` theorems for IPv4/IPv6 blocking, mapped IPv4, all-address soundness, redirect revalidation, guarded workflow backend and subresources, sensitive header stripping and keyed redirect refusal to the cases below. Map `formal/NokoSpec/Plugins/SocialWebApple/WebhookySecurity.lean` framing injectivity, MAC check order, unchanged failure state, retention, atomic replay, saturation, fetched filtering, terminal close and bounded backoff to the cases below. Verify all Lean theorems directly via crate-local offline unit and `proptest` suites (`noko-formal-harness` remains deferred outside `IMPL-03B` per `IMPL-03B-DR-05`).

| Input | Expected outcome |
|---|---|
| IPv4 private, loopback, CGNAT, documentation; IPv6 ULA, loopback, documentation | Reject; 192.0.0.9 and .10 accepted by IPv4 exception |
| Mapped IPv6 private IPv4 or mixed public/private DNS answers | Reject; zero or >128 addresses reject; peer mismatch rejects |
| Guarded browser private redirect or image subresource | Reject before connection; no direct egress |
| Workflow hosted scraper or private-network override | Reject before dispatch; named delegated-backend error |
| compact-state with feed kind | Invalid input; no network |
| rest HTTP 422 with and without `--fail-on-http-error` | Structured response, exit 5 with flag and 0 without; one dispatch |
| Cross-origin fetch and keyed Location echo | Strip sensitive headers; keyed redirect refused |
| XML with DTD/entity; large JSON integer | Reject XML; preserve integer precision |
| Webhooky close 1008 with reconnect enabled | Exit 4; supervisor stops retrying |
| Invalid framing plus stale and bad MAC | Framing error first; valid framing/stale gives skew; valid skew/bad MAC gives signature error; no state mutation |
| Same authenticated delivery in separate processes | First inserts atomically, second rejects replay within window |
| Full live replay store, unavailable store, or workflow `--no-replay-check` | Fail closed, exit 5; preserve live entries |
| Expiry equal to now and retention below twice skew | Equal expiry remains live; invalid retention rejected |

## Completion Criteria

- [ ] Complete design sections 4.1-4.2, W4-D21-08/09, manifests and test matrix.
- [ ] Guard, framing, replay persistence, D20 isolation and crate-local Lean-invariant tests pass.
- [ ] macOS and Linux build, clippy and offline nextest pass; live tests remain opt-in.

## Verification Commands

```sh
CARGO_TERM_QUIET=true cargo fmt -- --check
CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked
CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest -p noko-release-units --locked
```

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; implementation not started.
**Blockers**: Global Phase 3 prerequisite remains pending.

## Related Plans

- `impl-plans/active/wave4-plans-messaging-web.md` (parent); `impl-plans/active/wave4-lean-web-guard.md` and `impl-plans/active/wave4-lean-webhooky.md` (formal specifications).
