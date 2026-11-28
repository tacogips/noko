# IMPL-03A Wave 4A: Official Plugin — Gmail (8 Libs, 5 Tier Binaries, Manifest)

**Plan ID**: `p3a-04-plugin-gmail`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-gmail.md`
**Depends On**: None in `IMPL-03A-CONT` (prior prerequisites `p3a-02-workspace-plugin-scaffold` and `p3a-03-google-auth-extensions` completed at HEAD `13fa4ab`)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 2.1, 3.1, 5 `D21-01`/`D21-02`/`D21-04`, 6.2); `formal/NokoSpec/Plugins/Google/GmailTier.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Implement the complete Rust-native **Gmail** official plugin under `crates/plugins/gmail/` (8 library crates + `noko-plugin.toml`) and its 5 compile-time tier-isolated CLI binaries (`bins/noko-gmail-{reader,draft,sender,threads,message-box}/`), including higher-order read-only workflow engines `collect` (`noko/gmail-collect`) and `digest` (`noko/gmail-digest`) pinned strictly to `noko-gmail-reader`.

### Write Ownership

- **writePaths**: `crates/plugins/gmail/noko-plugin.toml`, `crates/plugins/gmail/core/src`, `crates/plugins/gmail/core/tests`, `crates/plugins/gmail/read/src`, `crates/plugins/gmail/read/tests`, `crates/plugins/gmail/outbound/src`, `crates/plugins/gmail/outbound/tests`, `crates/plugins/gmail/draft/src`, `crates/plugins/gmail/draft/tests`, `crates/plugins/gmail/send/src`, `crates/plugins/gmail/send/tests`, `crates/plugins/gmail/mailbox/src`, `crates/plugins/gmail/mailbox/tests`, `crates/plugins/gmail/ingest/src`, `crates/plugins/gmail/ingest/tests`, `crates/plugins/gmail/cli/src`, `crates/plugins/gmail/cli/tests`, `bins/noko-gmail-reader/src`, `bins/noko-gmail-draft/src`, `bins/noko-gmail-sender/src`, `bins/noko-gmail-threads/src`, `bins/noko-gmail-message-box/src`, `impl-plans/active/p3a-04-plugin-gmail.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT use `unsafe`, `std::env::var*` in any library crate (`src/main.rs` only snapshots `EnvMap`), or `"gateway"` in user-facing CLI help, SDL headers, errors, or manifest descriptions (`D12`). Keep legacy `GMAIL_GATEWAY_*` env fallback, `<HOME>/.local/state/gmail-gateway/auth-locks/` lock path, and `riela/gmail-*` workflow aliases strictly at the internal adapter boundary.
- Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Shared auth & pre-truncation `invalid_rapt`: `crates/sdk/noko-google-auth/src/{storage/provider.rs:StoredTokenProvider, oauth_client.rs:OAuthClient, product.rs:scopes_for, bootstrap.rs}`.
- Browser OAuth seam: `crates/sdk/noko-oauth/src/browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}` (constructed only in `bins/noko-gmail-*/src/main.rs`).
- Positive-evidence HTTP transport, confined fsafe & locking: `crates/foundation/noko-httpx/src/{client.rs:HttpxClient, dispatch.rs:DispatchFailure, stage.rs:Stage}`, `crates/foundation/noko-fsafe/src/{root.rs:Root, hooks.rs:{FaultHooks, FaultPoint}}`, `crates/foundation/noko-flock/src/lib.rs`.
- Sister-plugin & CLI conventions: `crates/plugins/google-calendar/write/src/lib.rs:CalendarWriter`, `crates/plugins/google-marketing/cli/src/lib.rs:TierHandler`, `crates/foundation/noko-cliargs/src/lib.rs:Scanner`, `crates/foundation/noko-buildinfo/src/lib.rs:format_version`.
- Existing manifest baseline: `crates/plugins/gmail/noko-plugin.toml` is already scaffolded matching design §1.4 (`host_scopes = ["kv:read", "kv:write"]` on `digest` only; `[]` on all other actions); preserve its action/executable/workflow_id bindings and zero `"gateway"` user-facing descriptions.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-gmail-core`** (`crates/plugins/gmail/core/src/`):
   - `error.rs`: `GmailErrorCode` (24 domain codes), `exit_code(&self) -> u8` (`0..=6`), request-local concurrency-safe exit reconciliation.
   - `mode.rs`: `GmailMode { Reader, Draft, Sender, Threads, MessageBox }`, `AccessMode { Read, ReadSend, ReadModify, Full }`.
   - `config.rs`: TOML subset config loader (`NokoSpec.Common.TomlSubset`), env alias folding (`NOKO_GMAIL_*` before `GMAIL_GATEWAY_*`), conflict rejection.
   - `token_store.rs`: Journaled `PinStrict` token-file store over `noko-fsafe` + `noko-flock` (`<HOME>/.local/state/gmail-gateway/auth-locks/<id>-<mode>.lock`, `0700` dir, `0600` owner-held lock, 6-crash-point `RenameExclusive` replace/revoke recovery with `expected_identity(dev, ino)`).
   - `transport.rs` & `retry.rs`: Single HTTP choke point (`GmailHttpClient`), origin-pinned `BoundedGet` (`https://gmail.googleapis.com`), dedicated ephemeral HTTP/1-only non-pooled mutation transport (`noko_httpx::HttpxClient` with `RefuseRedirects`, non-rewindable body, detached deadline `min(request_timeout, 30s)`), single-attempt `HttpxError` adapter mapping (requires `failure.not_dispatched() == true`, supplies `failure.last_stage` — NOT inferred HTTPS `failure.stage` — as the observed stage so proven HTTPS TCP `ConnectionRefused` reaches `(Stage::Connect, Cause::ConnectionRefused)`, classifies typed `source` errors into `Timeout`/`Canceled`/`Reset`/`ConnectionRefused`/`NetworkUnreachable`/DNS causes, maps `RedirectRefused` -> `PROVIDER_API_ERROR` exit 6 and `Cancelled` -> `CANCELLED` exit 5), and positive-evidence disjoint `mutation_retry_decision` matching `GmailTier.lean` (`D21-01`: `status = Some(s)` branches disjointly on `5xx -> OutcomeUnknown`, `429` or qualifying all-rate-limit `403` with `retry_after <= 60s -> Retry`, else `Stop`; `status = None` requires `not_dispatched() == true` and `cause ∉ {Canceled, Timeout, Reset}`, retrying only on allowlisted `(Dns, {NoSuchHost, DnsTemporary, NetworkUnreachable, Other})` or `(Connect, {ConnectionRefused, NetworkUnreachable})` using `last_stage`, returning `OutcomeUnknown` for `last_stage == Stage::None` or `last_stage >= Stage::Tls`).
   - `catalog.rs`, `preflight.rs`, `budget.rs`: Names-only `FullCatalog` (15 queries, 24 mutations, 27 objects, 17 inputs, 9 enums, `DateTime`), `preflight_graphql` enforcing exact precedence: parse/validate (exit 2) -> tier authorization (`CAPABILITY_DENIED` exit 5, winning over static budget) -> static hydration budget (`> 1000` -> `RESOURCE_LIMIT` exit 2) producing immutable `PreparedGraphQL`.
2. **`noko-plugin-gmail-read`** (`crates/plugins/gmail/read/src/`):
   - Read provider (`search_threads`, `get_thread`, `get_message`, `get_message_body_files`, `get_attachment`, `get_attachment_payload`, `list_labels`, `get_profile`), `mgf_...` UTF-8-safe `<= 200B` atomic `0600` file materializer via `noko-fsafe`, 13 read GraphQL resolvers, `ReadService`, plus higher-order read-only workflow engines `collect` (8 MiB payload budget + deterministic retry backlog) and `digest` (`read-state`, `normalize-new-mail`, `inspect-attachments`, `validate-summary-output`, `persist-state`, `no-mail-output`).
   - `digest` `inspect-attachments`: uses ONLY shipped `noko-fsafe::Root` APIs (`Root::open`, `Root::open_dir`, `Root::read_file`, `Root::write_atomic`; zero pathname reopens, zero companion sidecars, and zero foundation edits). Materializes `downloadKey` entries in-process via `ReadService`/materializer into `attachmentDownloadRoot` (writing `<leaf>` mode `0600` via `parent.write_atomic` and retaining the `<= 256_000`-byte in-memory analysis prefix directly for zero disk re-read). Confines all attachment reads/writes via `noko_fsafe::Root::open(&auth_root, true, None)` + `root.open_dir(&parent_rel)` strictly to authorized private runtime file roots (`attachmentDownloadRoot` / `messageFileRoot` inside authorized workflow/state/cache roots, rejecting out-of-root paths and symlink escapes before any read or OCR call). For already-materialized on-disk text attachments (including `localPath`-only inputs), issues **one** descriptor-relative bounded read `parent.read_file(&leaf, 15_000_000)` (`MAX_ATTACHMENT_READ_BYTES = 15_000_000`, accounting for `Root::read_file`'s `+ 1` byte overflow check -> at most `15_000_001` physical bytes read even under concurrent growth): rejects `Symlink`/`NotRegular`/`SpecialFile`/`InvalidPath`/`NotFound`/`IdentityChanged` fail-closed; maps `Err(FsafeError::TooLarge)` to bounded `status: "skipped_too_large"`, `contentCategory: "text_attachment"`; and on `Ok(bytes)` derives `status: "text_preview"` (`<= 2_000`-char normalized UTF-8 summary, `contentCategory` classification) strictly from `&bytes[..bytes.len().min(256_000)]` (trimming any incomplete trailing UTF-8 sequence at the `256_000`-byte boundary). Handles PDFs (confined probe via `parent.read_file(&leaf, 0)` before config check; unconfigured key/client -> `skipped_missing_gemini_key` with 0 OCR calls; `parent.read_file(&leaf, 15_000_000)` returning `TooLarge` -> `skipped_too_large` with 0 OCR calls; eligible PDF -> explicitly injected `PdfOcrClient` trait defaulting to fail-closed `DisabledPdfOcrClient`, with production Gemini `generateContent` HTTPS client over `noko-httpx` + `EnvMap` composed in `bins/noko-gmail-reader/src/main.rs` returning `ocr_complete` `<= 4_000` chars or `ocr_empty`), and returns `metadata_only` for other binaries.
3. **`outbound`, `draft`, `send`, `mailbox`, `ingest`**:
   - `outbound`: `OutboundMail`, RFC 5322 / MIME builder (RFC 2047 45-byte chunks, 76-col base64, 25 MiB cap), reply/forward header planner.
   - `draft`: 2 draft queries + 5 draft mutations (`create`/`update`/`delete`/`reply-draft`/`forward-draft`).
   - `send`: 4 send mutations (`sendMessage`, `replyMessage`, `forwardMessage`, `sendDraft`).
   - `mailbox`: 13 threads-tier mailbox/label mutations over 11 REST endpoints.
   - `ingest`: 2 message-box ingest mutations (`importMessage`, `insertMessage`).
4. **`noko-plugin-gmail-cli` & 5 Thin Binaries**:
   - Tier-free CLI parser (`--help`, `--version`, `doctor`, `config validate`, `auth`, `cache prune`, `file download`, `graphql schema|search|query`, `collect`, `digest`), `TierResolverFactory` trait, hosted preflight (`D21-04`: reads query/vars files once into `PreparedGraphQL` and runs full preflight before `noko-google-auth` bootstrap).
   - 5 thin `bins/noko-gmail-{reader,draft,sender,threads,message-box}/src/main.rs` entrypoints constructing `EnvMap`, `SystemClock`, `PlatformBrowserOpener<TokioProcessSpawner>`, and wiring strictly their permitted tier resolvers.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - NEVER run `gcloud` / `noko-google-auth` bootstrap before credential-free commands (`--help`, `--version`, `graphql schema|search`) or local GraphQL preflight (`D21-04`).
  - NEVER retry a no-response mutation transport failure when `not_dispatched == false` OR `cause ∈ {Canceled, Timeout, Reset}` at ANY stage including `Stage::Dns` (`D21-01`).
  - Live integration tests MUST skip unless `NOKO_TEST_LIVE_UNIT` matches `1`, `all`, or `gmail`.
- **Test Cases (input -> expected)**:
  - Unauthorized mutation with estimated requests `> 1000` in `Reader` mode -> `CAPABILITY_DENIED` (exit 5), 0 `gcloud`/network calls, request file read once.
  - Authorized read query with estimated requests `> 1000` -> `RESOURCE_LIMIT` (exit 2), 0 network calls.
  - Adapter-level transport-to-retry regression feeding `HttpxError::Transport` / `DispatchTracker::classify` outputs through the Gmail transport adapter:
    - Proven HTTPS TCP `ConnectionRefused` (`not_dispatched() == true`, `stage == Stage::Tls`, `last_stage == Stage::Connect`, `io::ErrorKind::ConnectionRefused`) -> `Retry` within budget (`attempt < max_retries`), `Stop` at budget exhaustion.
    - Terminal causes (`Canceled`, `Timeout`, `Reset`) at `Stage::Dns` and `Stage::Connect` with `not_dispatched() == true` -> `OutcomeUnknown` (exit 5), 0 retries.
    - Unobserved DNS fallback (`observer_attached == false`, `not_dispatched() == false`) -> `OutcomeUnknown` (exit 5), 0 retries.
    - Genuine TLS handshake failure (`last_stage == Stage::Tls`, `not_dispatched() == true`) -> `OutcomeUnknown` (exit 5), 0 retries.
    - `Some(429)` + `Retry-After: 30` -> `Retry`; `Retry-After: 61` -> `Stop`; `Some(500)` -> `OutcomeUnknown`; `307`/`308` redirect -> refused (`PROVIDER_API_ERROR` exit 6, 0 retries).
  - 6 crash points for token-file replace/revoke -> idempotent recovery to `{old, new}` or `{old, absent}`; symlink/world-readable lock rejected.
  - `collect` > 8 MiB payload -> bounded output + deterministic retry backlog; `digest` empty window -> `no-mail-output`.
  - `digest` `inspect-attachments` fixtures:
    - Downloaded `<= 256_000`-byte text attachment inside authorized file roots -> `status: "text_preview"`, bounded read, `<= 2_000`-char preview, expected `contentCategory`.
    - Un-sidecared already-materialized authorized regular **256,001-byte** UTF-8 `localPath`-only text attachment (with recognizable text at the start and optional multi-byte UTF-8 boundary) -> `status: "text_preview"`, expected prefix preview (`<= 2_000` chars) and `contentCategory` derived strictly from the `<= 256_000`-byte analysis prefix via one `parent.read_file(&leaf, 15_000_000)` call; also newly materialized (`downloadKey`) `256,001`-byte text attachment -> writes `<leaf>` and emits `status: "text_preview"` from the in-memory `<= 256_000`-byte prefix without disk re-read.
    - Replaced leaf fixture: overwrite an existing text attachment `<leaf>` with different content via `parent.write_atomic` and inspect -> emits `status: "text_preview"` derived strictly from the **current** leaf bytes (zero stale sidecar content).
    - Oversized on-disk text attachment (`> 15_000_000` bytes) -> `parent.read_file(&leaf, 15_000_000)` fails at `fstat` with `TooLarge` (0 bytes read) and emits `status: "skipped_too_large"`, `contentCategory: "text_attachment"`.
    - Deterministic parent-directory replacement fixture (replacing the directory pathname with a benign replacement directory via `FaultHooks` at `FaultPoint::BeforeLeafOpen` after `Root::open` / `open_dir`) -> shipped `Root::read_file` opens strictly relative to the pinned parent fd with **zero bytes read from the replacement directory**.
    - Deterministic concurrent file-growth fixture (starting with a `<= 15_000_000`-byte regular file and appending bytes past `15_000_000` via `FaultHooks` at `FaultPoint::BeforeLeafOpen` before reading) -> `Root::read_file(&leaf, 15_000_000)` caps physical bytes read at strictly `<= 15_000_001` bytes (`max_bytes + 1`) and returns `status: "skipped_too_large"` (never unbounded).
    - Eligible PDF (`<= 15_000_000` bytes) with mock injected `PdfOcrClient` -> `status: "ocr_complete"`, `<= 4_000`-char summary, OCR invoked once.
    - PDF with missing OCR configuration (`DisabledPdfOcrClient` / absent API key in `EnvMap`) -> `status: "skipped_missing_gemini_key"`, 0 OCR calls.
    - Oversized PDF (`> 15_000_000` bytes) -> `status: "skipped_too_large"`, 0 full-file reads and 0 OCR calls.
    - Non-text/non-PDF binary attachment -> `status: "metadata_only"`.
    - Adjacent out-of-root `localPath` or `attachmentDownloadRoot` (and symlink leaf inside an authorized directory pointing to an external 256,001-byte file) -> fail-closed denial BEFORE any file read or OCR call (0 bytes read, 0 OCR calls).
  - All 5 binaries `--help`, `--version`, SDL output -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-gmail-core -p noko-plugin-gmail-read -p noko-plugin-gmail-outbound -p noko-plugin-gmail-draft -p noko-plugin-gmail-send -p noko-plugin-gmail-mailbox -p noko-plugin-gmail-ingest -p noko-plugin-gmail-cli -p noko-gmail-reader -p noko-gmail-draft -p noko-gmail-sender -p noko-gmail-threads -p noko-gmail-message-box -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-gmail-core -p noko-plugin-gmail-read -p noko-plugin-gmail-outbound -p noko-plugin-gmail-draft -p noko-plugin-gmail-send -p noko-plugin-gmail-mailbox -p noko-plugin-gmail-ingest -p noko-plugin-gmail-cli -p noko-gmail-reader -p noko-gmail-draft -p noko-gmail-sender -p noko-gmail-threads -p noko-gmail-message-box --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gmail-core -p noko-plugin-gmail-read -p noko-plugin-gmail-outbound -p noko-plugin-gmail-draft -p noko-plugin-gmail-send -p noko-plugin-gmail-mailbox -p noko-plugin-gmail-ingest -p noko-plugin-gmail-cli -p noko-gmail-reader -p noko-gmail-draft -p noko-gmail-sender -p noko-gmail-threads -p noko-gmail-message-box --locked`

### Completion Criteria

- [ ] All 8 Gmail library crates, 5 tier binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] D21-01, D21-02, D21-04, D12, EnvMap isolation, and `< 1000`-line file limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 IMPL-03A-CONT Planning)
- **Status**: Ready for parallel Wave 1 execution in `IMPL-03A-CONT` on top of HEAD `13fa4ab` (`DES-GMAIL-01` and `DES-GMAIL-02` accepted by Step 3 design review).

### Session: 2026-11-29 (Step 6 IMPL-03A-CONT Implementation)
- **Status**: In Progress. Implemented tier authorization, preflight decision precedence, and the D21-01 retry decision primitive with unit tests in `core/src/lib.rs`.
- **Remaining**: Transport adapter, token storage, GraphQL parsing and catalog, providers, workflows, CLI wiring, binaries, and full acceptance verification.
- **Verification**: Scoped offline fmt and clippy passed; scoped nextest passed 3 policy tests. These checks ran on the moving shared tree and do not establish plugin completeness.

### Session: 2026-11-29 (Step 6 continuation 1)
- Added transport failure classification, injected configuration aliases, outbound MIME primitives, confined attachment inspection, credential-free CLI entry points, and focused tests.
- The Gmail HTTP client, token journal, GraphQL catalog and parsing, providers, mutations, collect/digest workflow integration, production OCR, and complete CLI remain unimplemented. Both completion criteria remain open.
- Scoped offline fmt and clippy passed; scoped nextest passed 20 tests. Complete logs are in the plan-local evidence directory. These tests ran on the moving shared tree and do not establish final integration.

### Session: 2026-11-29 (Step 6 continuation 2)
- Added unexported, unverified client and preflight drafts. The client references a dependency unavailable directly and requires correction before integration.
- **Blocked**: The required token journal needs caller-supplied expected-identity rename and deletion, but the public `noko-fsafe::Root` and `noko-google-auth` storage APIs do not expose these operations. The plan forbids foundation/SDK and dependency-manifest changes.
- **Resume**: Amend the checkpoint and scope to supply an identity-bound transaction seam or a direct safe low-level filesystem dependency, then implement and verify the journal and six crash-point recoveries. No final-source scoped verification was run after discovering this blocker.
