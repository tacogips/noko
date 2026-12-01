# P3 Official Plugin: Gmail Implementation Plan

**Plan ID**: `p3-plugin-gmail`
**Status**: Ready (Umbrella — IMPL-03A Owner-Authorized; Delegated to Child Plans `p3a-01a`, `p3a-01b`, `p3a-02`, `p3a-03`, `p3a-04-plugin-gmail`)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#1-cross-plugin-architectural-contract-d12-d14-d15-d19-d20-d21`, `#2-shared-google-auth-and-plugin-sdk-boundaries`, `#31-gmail-cratespluginsgmail`, `#5-upstream-defect-remediation-ledger-d21`, `#62-per-module-models-and-required-proved-theorems`
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

---

## 1. Intent, Context, and IMPL-03A Owner Authorization

This umbrella plan specifies the Rust-native **Gmail** official plugin under `crates/plugins/gmail/`, shipping **1 archive unit (`noko-gmail`)**, **1 declarative `noko-plugin.toml` manifest**, and **5 compile-time tier-isolated standalone/plugin CLI binaries** (`noko-gmail-reader`, `noko-gmail-draft`, `noko-gmail-sender`, `noko-gmail-threads`, `noko-gmail-message-box`), including higher-order read-only workflow actions `collect` (`noko/gmail-collect`) and `digest` (`noko/gmail-digest`) pinned strictly to `noko-gmail-reader`.

**Scoped Owner Authorization (`IMPL-03A`)**: Per `design-docs/specs/architecture.md` §7.1, the project owner's scoped `IMPL-03A` authorization supersedes the earlier pre-implementation D17/D21 gate note. Execution is delegated to focused child plan `impl-plans/active/p3a-04-plugin-gmail.md` (after `p3a-01a`, `p3a-01b`, `p3a-02`, and `p3a-03`). Per accepted `design-plugins-google-productivity.md` §2.1, shared Layer 1 auth uses live `noko-google-auth` (`FsafePrivateStorage`, `StoredTokenProvider`, `HttpxAuthTransport`, `AuthMiddleware`, `OAuthClient`) and `noko-oauth` (`LoopbackListener`, `BrowserOpener` / `PlatformBrowserOpener<TokioProcessSpawner>`), superseding earlier references to `FileCredentialStore`/`OAuthCredentialVault`.

### Scope and Architectural Boundaries (`D12`, `D14`, `D19`, `D20`, `D21`)

- **Included**:
  - `crates/plugins/gmail/noko-plugin.toml`
  - 8 internal library crates under `crates/plugins/gmail/{core,read,outbound,draft,send,mailbox,ingest,cli}` inheriting workspace `[lints.rust] unsafe_code = "forbid"`
  - 5 thin binary packages under `bins/noko-gmail-{reader,draft,sender,threads,message-box}/`
- **Excluded**:
  - Core/host plugin loader changes (`crates/services/noko-plugin`), Layer 1 `noko-google-auth` implementation (consumed as a dependency), and deprecated aliases.
  - Any user-facing `"gateway"` wording in CLI `--help`, error prose, SDL comments, or descriptions (`D12`). Legacy external env vars (`GMAIL_GATEWAY_*`), XDG state paths (`<HOME>/.local/state/gmail-gateway/auth-locks/`), and legacy `riela/*` workflow aliases remain supported strictly at the internal compatibility adapter boundary.

### Non-Goals and Pitfalls to Avoid

- NEVER depend on `crates/core/*`, `crates/services/*`, `crates/app/*`, `crates/desktop/*`, or any sibling `crates/plugins/*` crate (shared `FsafePrivateStorage`/`StoredTokenProvider`/`OAuthClient` live in Layer 1 `noko-google-auth` and `LoopbackListener`/`BrowserOpener`/`PlatformBrowserOpener<TokioProcessSpawner>` live in `noko-oauth`).
- NEVER rely on Cargo feature flags inside a single shared library for tier isolation — enforce structural crate separation so `noko-gmail-reader` has zero transitive dependency on `outbound`, `draft`, `send`, `mailbox`, or `ingest`.
- NEVER run `noko-google-auth` bootstrap before credential-free commands or local GraphQL preflight (`D21-04`).
- NEVER share HTTP/2 or keep-alive pools on mutation requests — use a dedicated HTTP/1-only non-pooled (`pool_max_idle_per_host(0)`), `RefuseRedirects`, non-rewindable-body transport (`D21-01`).
- NEVER retry a no-response mutation transport failure when `Foundation.Httpx.Failure.notDispatched == false`, OR when `cause` is `CauseCanceled`, `CauseTimeout`, or `CauseReset` at ANY stage including `StageDNS` (`D21-01`).
- NEVER call `std::env::var`, wall clocks, or ambient filesystem APIs from library crates; inject `EnvMap`, `Clock`, `fsafe::Root`, `HttpDoer`, and `BrowserOpener` from each thin `bins/*/src/main.rs`.

---

## 2. Deliverables and Crate Specifications

### Task 1: `noko-plugin-gmail-core` (`crates/plugins/gmail/core/`)

- **Lean Contracts**: `NokoSpec.Plugins.Google.GmailTier`, `NokoSpec.Plugins.Google.GoogleOAuthScope`, `NokoSpec.Foundation.Httpx`, `NokoSpec.Common.TomlSubset`
- **Modules**: `error.rs`, `mode.rs`, `config.rs`, `token_store.rs`, `transport.rs`, `retry.rs`, `auth.rs`, `catalog.rs`, `preflight.rs`, `budget.rs`
- **Required Contracts & Signatures**:
  - `enum GmailErrorCode` (all 24 domain codes) with `exit_code(&self) -> u8` (`0..=6`) and concurrency-safe request-local exit reconciliation.
  - `enum GmailMode { Reader, Draft, Sender, Threads, MessageBox }` and `enum AccessMode { Read, ReadSend, ReadModify, Full }`.
  - TOML subset config loader implementing `NokoSpec.Common.TomlSubset` rules, env alias folding (`NOKO_GMAIL_*` before legacy `GMAIL_GATEWAY_*`), and conflict rejection.
  - Journaled `PinStrict` token-file store over `noko-fsafe` + `noko-flock` (`<HOME>/.local/state/gmail-gateway/auth-locks/<id>-<mode>.lock`, `0700` dir, same-fd `0600` regular owner-held lock, 6-crash-point `RenameExclusive` replace/revoke recovery with `expectedIdentity{dev, ino}`).
  - Single HTTP choke point (`GmailHttpClient`), origin-pinned `BoundedGet` (`https://gmail.googleapis.com`), and dedicated HTTP/1-only non-pooled mutation transport (`pool_max_idle_per_host(0)`, `RefuseRedirects`, non-rewindable body, detached response deadline `min(request_timeout, 30s)`).
  - Positive-evidence disjoint `mutation_retry_decision(failure: &DispatchFailure, cause: TransportCause, is_rate_limit_403: bool, retry_after_sec: Option<u64>, attempt: u32, max_retries: u32) -> MutationDecision` matching `GmailTier.mutationRetryDecision`:
    1. `failure.status == Some(s)`: `5xx` -> `OutcomeUnknown` (exit 5); `429` or qualifying all-rate-limit `403` (`<= 64 KiB` body, `1..=16` reasons all in `{rateLimitExceeded, userRateLimitExceeded}`) -> retry iff `retry_after <= 60s` and `attempt < max_retries` (delay `max(min(initial * 2^i, 60s), retry_after)`); else `Stop` (`PROVIDER_API_ERROR` exit 6).
    2. `failure.status == None`: require `failure.not_dispatched() == true` and `cause ∉ {Canceled, Timeout, Reset}`; allow retry strictly on `(Stage::Dns, {NoSuchHost, DnsTemporary, NetworkUnreachable, Other})` or `(Stage::Connect, {ConnectionRefused, NetworkUnreachable})` up to `max_retries`; all other cases -> `OutcomeUnknown` (exit 5, zero retries).
  - Static names-only `FullCatalog` (15 queries, 24 mutations, 27 objects, 17 inputs, 9 enums, `DateTime` scalar) with zero write implementation code.
  - `preflight_graphql(source: &str, mode: GmailMode, vars: &Value) -> Result<PreparedGraphQL, GmailError>`: parse/validate (exit 2) -> tier authorization (`CAPABILITY_DENIED` exit 5, taking precedence over static budget) -> static hydration budget (`> 1000` -> `RESOURCE_LIMIT` exit 2).

### Task 2: `noko-plugin-gmail-read` (`crates/plugins/gmail/read/`)

- **Depends On**: `noko-plugin-gmail-core` only.
- **Modules**: `provider.rs`, `files.rs`, `service.rs`, `resolvers.rs`, `collect.rs`, `digest.rs`
- **Public API**:
  - Read provider: `search_threads`, `get_thread`, `get_message`, `get_message_body_files`, `get_attachment`, `get_attachment_payload`, `list_labels`, `get_profile`.
  - Message file materializer: `mgf_...` download keys, UTF-8-safe `<= 200`-byte filenames, atomic `0600` writes confined to cache root via `noko-fsafe`.
  - 13 read GraphQL resolvers + `ReadService` facade.
  - Higher-order read-only workflow engines:
    - `collect` (`noko/gmail-collect`, legacy `riela/gmail-collect`): mailbox + `message-bodies` collector enforcing 8 MiB payload budget and retry backlog.
    - `digest` (`noko/gmail-digest`, legacy `riela/gmail-digest`): `read-state`, `normalize-new-mail`, `inspect-attachments`, `validate-summary-output`, `persist-state`, `no-mail-output` (host KV access via scoped `kv:read`/`kv:write` only on the `digest` manifest action).

### Task 3: `noko-plugin-gmail-outbound`, `draft`, `send`, `mailbox`, and `ingest`

- **`noko-plugin-gmail-outbound`** (depends on `core`, `read`): `OutboundMail`, RFC 5322 / MIME encoder (RFC 2047 45-byte chunks, 76-col base64, 25 MiB cap), reply/forward header planner. Shared ONLY by `draft` and `send`.
- **`noko-plugin-gmail-draft`** (depends on `core`, `read`, `outbound`): 2 draft queries + 5 draft mutations (`GET/POST/PUT/DELETE /drafts`, create/update/delete/reply-draft/forward-draft).
- **`noko-plugin-gmail-send`** (depends on `core`, `read`, `outbound`, `draft`): 4 send mutations (`sendMessage`, `replyMessage`, `forwardMessage`, `sendDraft`).
- **`noko-plugin-gmail-mailbox`** (depends on `core`, `read`; forbids `outbound`/`draft`/`send`/`ingest`): 13 threads-tier mailbox/label mutations over 11 REST endpoints.
- **`noko-plugin-gmail-ingest`** (depends on `core`, `read`; forbids `outbound`/`draft`/`send`/`mailbox`): 2 message-box ingest mutations (`importMessage`, `insertMessage`).

### Task 4: `noko-plugin-gmail-cli`, `noko-plugin.toml`, and 5 Tier Binaries

- **`noko-plugin-gmail-cli`** (depends on `core` only; imports no write tier crate):
  - Tier-free CLI parser, `doctor`, `config validate`, `auth`, `cache prune`, `file download`, `graphql schema|search|query`, `collect`, `digest`, `TierResolverFactory` trait.
  - Hosted preflight seam (`D21-04`): reads query/variables files once into `PreparedGraphQL` and runs full preflight before invoking `noko-google-auth` bootstrap.
- **`crates/plugins/gmail/noko-plugin.toml`**:
  - Actions & pinned executables: `read` -> `noko-gmail-reader`, `draft` -> `noko-gmail-draft`, `send` -> `noko-gmail-sender`, `threads` -> `noko-gmail-threads`, `message-box` -> `noko-gmail-message-box`, `collect` -> `noko-gmail-reader`, `digest` -> `noko-gmail-reader` (with `host_scopes = ["kv:read", "kv:write"]` on `digest` only; `[]` on all other actions).
  - Canonical `noko/gmail-*` and legacy `riela/gmail-*` workflow IDs per design §1.4.
- **5 Thin Binaries (`bins/noko-gmail-{reader,draft,sender,threads,message-box}/`)**:
  - Each binary links strictly its permitted crates (`reader`: `core,read,cli`; `draft`: `core,read,outbound,draft,cli`; `sender`: `core,read,outbound,draft,send,cli`; `threads`: `core,read,mailbox,cli`; `message-box`: `core,read,ingest,cli`).

---

## 3. Invariants and Required Test Cases

- **Compile-time tier isolation (`noko-archtest`)**:
  - `cargo metadata` graph check -> `noko-gmail-reader` has 0 transitive edges to `outbound`/`draft`/`send`/`mailbox`/`ingest`; `draft` excludes `send`/`mailbox`/`ingest`; `threads` excludes `outbound`/`draft`/`send`/`ingest`; `message-box` excludes `outbound`/`draft`/`send`/`mailbox`.
- **Preflight precedence & `D21-04` bootstrap order**:
  - Unauthorized mutation with estimated requests `> 1000` in `reader` mode -> `CAPABILITY_DENIED` (exit 5), zero `gcloud` or network calls, request file opened once.
  - Authorized read query with estimated requests `> 1000` -> `RESOURCE_LIMIT` (exit 2), zero network calls.
  - `help`, `version`, `graphql schema`, `graphql search` without credentials -> exit 0, zero `gcloud` calls.
- **Mutation write-retry & positive-evidence matrix (`D21-01`)**:
  - `status = None` + `not_dispatched = false` (including DNS fallback label with `observer_attached = false` or `ever_handed_over = true`) -> `MUTATION_OUTCOME_UNKNOWN` (exit 5), 0 retries.
  - `status = None` + `not_dispatched = true` + `(Stage::Dns, Cause::Reset | Timeout | Canceled)` -> `MUTATION_OUTCOME_UNKNOWN` (exit 5), 0 retries.
  - `status = None` + `not_dispatched = true` + `(Stage::Dns, Cause::NoSuchHost)` -> retries up to `max_retries`.
  - `status = Some(429)` or qualifying all-rate-limit `403` with `Retry-After: 30` -> retries up to `max_retries`; with `Retry-After: 61` -> stops immediately (`0` retries).
  - `status = Some(500)` -> `MUTATION_OUTCOME_UNKNOWN` (exit 5), 0 retries.
  - `307`/`308` redirect on mutation -> refused via `RefuseRedirects`, 0 target requests.
- **Token-file journal recovery & lock hygiene**:
  - Simulated crashes at all 6 journal points for replace/revoke -> idempotent recovery to `{old, new}` or `{old, absent}`; symlink/hardlink/world-readable lock file rejected by `noko-fsafe`.
- **Higher-order `collect` & `digest` parity**:
  - `collect` over messages exceeding 8 MiB payload budget -> bounds payload and records retry backlog deterministically.
  - `digest` with empty new-mail window -> emits `no-mail-output` cleanly without corrupting KV state.
- **User-facing surface & live-test gate (`D12`, `D14`)**:
  - All 5 binaries `--help`, SDL output, and error diagnostics contain zero `"gateway"` substrings.
  - Live tests skip unless `NOKO_TEST_LIVE_UNIT` matches `1`, `all`, or `gmail` (invoked via `kinko exec`).

---

## 4. Verification Commands and Completion Criteria

Executed only after the global D17 & D21 gate is satisfied:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gmail-core -p noko-plugin-gmail-read -p noko-plugin-gmail-outbound -p noko-plugin-gmail-draft -p noko-plugin-gmail-send -p noko-plugin-gmail-mailbox -p noko-plugin-gmail-ingest -p noko-plugin-gmail-cli` -> exits `0`.
2. `CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings` (scoped to Gmail packages) -> exits `0`.
3. `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest -p noko-release-units` -> confirms D20 zero-core-coupling, D19 Gmail tier DAG isolation, `unsafe_code = "forbid"`, and `noko-plugin.toml` executable resolution.

### Completion Criteria

- [ ] Global D17 & D21 prerequisites satisfied (including `GmailTier.lean` and `GoogleOAuthScope.lean`)
- [ ] All 8 Gmail library crates, 5 tier binaries, and `noko-plugin.toml` implemented with 100% capability parity (including `collect` and `digest`)
- [ ] D21-01, D21-02, D21-04 remediations verified by automated tests
- [ ] Zero `"gateway"` wording in user-facing output; all tests, clippy, `noko-archtest`, and `noko-release-units` pass on macOS and Linux

---

## 5. Progress Log

### Session: 2026-12-01 (Reader fixture environment isolation)
**Tasks Completed**: Moved the core-hosted reader fixture's environment access into test support and exposed its loopback client through a test-only import. The production endpoint remains unchanged.
**Tasks In Progress**: Linux execution and verification of the shipped reader executable against the synthetic local API remain open; the authored wrapper and core-hosted entrypoint are separate test paths.
**Verification**: Locked offline macOS ARM64 architecture and focused Gmail tests passed, as did targeted formatting and line limits. Complete logs and exit statuses are under `target/IMPL-06/phase6-regression-audit/gmail-env-fix-*`. No live Gmail requests were made.

### Session: 2026-12-01 (Reader entrypoint wire)
**Tasks Completed**: Added a core-hosted child process test that compiles the reader entrypoint with a test-only loopback transport destination. It exercises credential selection and the production HTTP client with synthetic data, including success, authentication failure, rate limiting, and response-size rejection. Updated the separate authored fixture for Linux and macOS and made its child require fixture inputs.
**Tasks In Progress**: The authored adapter fixture and entrypoint wire test are separate paths; a combined adapter-to-entrypoint test and Linux execution remain unverified. Broader Gmail parity remains open.
**Verification**: Locked offline macOS tests and scoped Clippy are recorded under `target/gmail-entry-verification/`; no live Gmail requests were made.

### Session: 2026-12-01 (Authored reader process)
**Tasks Completed**: Exercised the registered Gmail read manifest and authored adapter dispatch through a confined test-built process sharing the production reader command, with a synthetic credential and loopback-only Gmail fixture. The test checks the exact request path and bearer header, filtered output, and its byte bound. The existing opt-in live smoke remains separate.
**Tasks In Progress**: Full Gmail capability parity and the broader plan criteria remain open.
**Verification**: The reader and adapter compilation checks passed. After the snapshot rotation implementation reached the shared adapter, an independent locked offline `cargo test -p noko-adapter --test gmail_authored` rerun passed both tests. The complete result is in `target/gmail-process-verification/independent-current-test.log`. Touched Rust files were below 1,000 lines. No lockfile changes were needed for this increment.

### Session: 2026-12-01 (Authored message read)
**Tasks Completed**: Added bounded message metadata retrieval, authenticated reader execution, and Gmail-specific routing for the registered read action. Added synthetic loopback coverage for the shared reader path and authored projection, including field filtering and authentication errors.
**Tasks In Progress**: Other Gmail operations and full capability parity remain outside this focused message-read increment.
**Verification**: Scoped locked offline tests and checks are recorded under `target/gmail-message-verification/`; live smoke tests remain opt-in.

### Session: 2026-12-01 (Bounded profile read)
**Tasks Completed**: Added a fixed, bounded profile message-count read using the existing Gmail transport and caller-supplied headers; the offline wire contract shares its URL and response limit.
**Tasks In Progress**: Authored Gmail read dispatch and synthetic message fixture remain unimplemented. The reader binary currently exposes only credential-free commands; its GraphQL and collector commands return unavailable, and the read crate lacks a message provider and authenticated composition. No manifest route was wired to an unavailable command.
**Verification**: Focused offline Gmail core tests passed with the live test skipped; see the session verification logs under `target/gmail-authored-verification/`.

### Session: 2026-11-28 (Wave 3 Planning)
**Tasks Completed**: Plan authored against accepted `design-docs/specs/design-plugins-google-productivity.md`.
**Blockers**: Rust implementation gated by Global D17 & D21 Prerequisite.

## Related Plans

- **Governed By**: `w3-lean-google-gmail-oauth.md` (`GmailTier.lean`, `GoogleOAuthScope.lean`)
- **Siblings**: `p3-plugin-ganalytics-gdocs-gcal.md`, `p3-plugin-gmarketing-gservice.md`, `p3-plugin-ocr-youtube.md`, `p3-plugin-notion-wrike.md`
