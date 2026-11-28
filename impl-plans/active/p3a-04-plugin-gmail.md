# IMPL-03A Wave 4A: Official Plugin — Gmail (8 Libs, 5 Tier Binaries, Manifest)

**Plan ID**: `p3a-04-plugin-gmail`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p3-plugin-gmail.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`, `p3a-03-google-auth-extensions`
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
- Positive-evidence HTTP transport & locking: `crates/foundation/noko-httpx/src/{client.rs:HttpxClient, dispatch.rs:DispatchFailure, stage.rs:Stage}`, `crates/foundation/noko-fsafe/src/lib.rs`, `crates/foundation/noko-flock/src/lib.rs`.
- CLI arg scanning & build version: `crates/foundation/noko-cliargs/src/lib.rs:Scanner`, `crates/foundation/noko-buildinfo/src/lib.rs:format_version`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-gmail-core`** (`crates/plugins/gmail/core/src/`):
   - `error.rs`: `GmailErrorCode` (24 domain codes), `exit_code(&self) -> u8` (`0..=6`), request-local concurrency-safe exit reconciliation.
   - `mode.rs`: `GmailMode { Reader, Draft, Sender, Threads, MessageBox }`, `AccessMode { Read, ReadSend, ReadModify, Full }`.
   - `config.rs`: TOML subset config loader (`NokoSpec.Common.TomlSubset`), env alias folding (`NOKO_GMAIL_*` before `GMAIL_GATEWAY_*`), conflict rejection.
   - `token_store.rs`: Journaled `PinStrict` token-file store over `noko-fsafe` + `noko-flock` (`<HOME>/.local/state/gmail-gateway/auth-locks/<id>-<mode>.lock`, `0700` dir, `0600` owner-held lock, 6-crash-point `RenameExclusive` replace/revoke recovery with `expected_identity(dev, ino)`).
   - `transport.rs` & `retry.rs`: Single HTTP choke point (`GmailHttpClient`), origin-pinned `BoundedGet` (`https://gmail.googleapis.com`), dedicated HTTP/1-only non-pooled mutation transport (`RefuseRedirects`, non-rewindable body, detached deadline `min(request_timeout, 30s)`), and positive-evidence disjoint `mutation_retry_decision` matching `GmailTier.lean` (`D21-01`: `status = Some(s)` branches disjointly on `5xx -> OutcomeUnknown`, `429` or qualifying all-rate-limit `403` with `retry_after <= 60s -> Retry`, else `Stop`; `status = None` requires `not_dispatched == true` and `cause ∉ {Canceled, Timeout, Reset}`, retrying only on allowlisted `(Dns, {NoSuchHost, DnsTemporary, NetworkUnreachable, Other})` or `(Connect, {ConnectionRefused, NetworkUnreachable})`).
   - `catalog.rs`, `preflight.rs`, `budget.rs`: Names-only `FullCatalog` (15 queries, 24 mutations, 27 objects, 17 inputs, 9 enums, `DateTime`), `preflight_graphql` enforcing exact precedence: parse/validate (exit 2) -> tier authorization (`CAPABILITY_DENIED` exit 5, winning over static budget) -> static hydration budget (`> 1000` -> `RESOURCE_LIMIT` exit 2) producing immutable `PreparedGraphQL`.
2. **`noko-plugin-gmail-read`** (`crates/plugins/gmail/read/src/`):
   - Read provider (`search_threads`, `get_thread`, `get_message`, `get_message_body_files`, `get_attachment`, `get_attachment_payload`, `list_labels`, `get_profile`), `mgf_...` UTF-8-safe `<= 200B` atomic `0600` file materializer via `noko-fsafe`, 13 read GraphQL resolvers, `ReadService`, plus higher-order read-only workflow engines `collect` (8 MiB payload budget + deterministic retry backlog) and `digest` (`read-state`, `normalize-new-mail`, `inspect-attachments`, `validate-summary-output`, `persist-state`, `no-mail-output`).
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
  - `mutation_retry_decision` with `status = None`, `not_dispatched = false` (unobserved DNS fallback) -> `OutcomeUnknown` (exit 5), 0 retries; `(Stage::Dns, Reset | Timeout | Canceled)` with `not_dispatched = true` -> `OutcomeUnknown`, 0 retries; `(Stage::Dns, NoSuchHost)` with `not_dispatched = true` -> `Retry` up to `max_retries`; `Some(429)` + `Retry-After: 30` -> `Retry`; `Retry-After: 61` -> `Stop`; `Some(500)` -> `OutcomeUnknown`; `307`/`308` redirect -> refused.
  - 6 crash points for token-file replace/revoke -> idempotent recovery to `{old, new}` or `{old, absent}`; symlink/world-readable lock rejected.
  - `collect` > 8 MiB payload -> bounded output + deterministic retry backlog; `digest` empty window -> `no-mail-output`.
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

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 4 execution after `p3a-02` and `p3a-03`.
