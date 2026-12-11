# IMPL-03A Wave 3C: Official Plugin — Google Documents: Docs, Sheets, Drive (4 Libs, 6 Disjoint Binaries, Manifest)

**Plan ID**: `p3a-06-plugin-google-documents`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p3-plugin-ganalytics-gdocs-gcal.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 2, 3.3, 5 `D21-05`/`D21-07`, 6.2); `formal/NokoSpec/Plugins/Google/DocsCalendarMutate.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Implement the Rust-native **Google Documents (Docs, Sheets, Drive)** official plugin under `crates/plugins/google-documents/` (4 library crates + `noko-plugin.toml`) and its 6 strictly disjoint compile-time tier-isolated CLI binaries (`bins/noko-google-{docs,sheet,drive}-{reader,writer}/`), including `D21-05` Drive resumable upload next-offset state-machine safety and empty non-GET write retry semantics.

### Write Ownership

- **writePaths**: `crates/plugins/google-documents/noko-plugin.toml`, `crates/plugins/google-documents/core/src`, `crates/plugins/google-documents/core/tests`, `crates/plugins/google-documents/read/src`, `crates/plugins/google-documents/read/tests`, `crates/plugins/google-documents/write/src`, `crates/plugins/google-documents/write/tests`, `crates/plugins/google-documents/cli/src`, `crates/plugins/google-documents/cli/tests`, `bins/noko-google-docs-reader/src`, `bins/noko-google-docs-writer/src`, `bins/noko-google-sheet-reader/src`, `bins/noko-google-sheet-writer/src`, `bins/noko-google-drive-reader/src`, `bins/noko-google-drive-writer/src`, `impl-plans/active/p3a-06-plugin-google-documents.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT link `noko-plugin-gdocs-read` into any writer binary or `noko-plugin-gdocs-write` into any reader binary (strictly disjoint).
- Do NOT build deprecated `google-documents` alias binary (`D14`, `D15`, `D21-07`).
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing surfaces (`D12`). Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Storage, least-privilege scopes, and bootstrap: `crates/sdk/noko-google-auth/src/{storage/provider.rs, product.rs:scopes_for, bootstrap.rs}`.
- Browser OAuth seam: `crates/sdk/noko-oauth/src/browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}`.
- Symlink-safe staged output & transport dispatch: `crates/foundation/noko-fsafe/src/lib.rs`, `crates/foundation/noko-httpx/src/{client.rs, dispatch.rs, redirect.rs}`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-gdocs-core`** (`crates/plugins/google-documents/core/src/`):
   - `DocProduct { Docs, Sheets, Drive }`, `DocRole { Reader, Writer }`, single least-privilege OAuth scope per `(product, role)` (`documents.readonly`/`documents`, `spreadsheets.readonly`/`spreadsheets`, `drive.readonly`/`drive.file`), 14 error codes & exits (`0, 2, 3, 4, 5`).
   - Names-only command/flag catalog (`FORBIDDEN_COMMAND` exit 2 for wrong role/product commands with 0 API calls), 40 Docs & 69 Sheets `batchUpdate` discriminators, bounded JSON validator (nesting `<= 128`, nodes `<= 16384`).
   - `RefuseRedirects` transport with `DispatchTracker` (empty write retry-safe set; post-dispatch write failures -> `OUTCOME_UNKNOWN` exit 5), `noko-fsafe` `PinStrict` + `RequireSingleLink` token store with one-time legacy migration, inline-only SDK policy (timeout 30s clamped `0.01..=600s`, concurrency `1..=64`, queue `<= 256`, response cap 8 MiB clamped `1..=64 MiB`, deny-all default `FileAccessPolicy`, staged UUID v4 output cleanup).
2. **`noko-plugin-gdocs-read`** (`core` only):
   - Docs read (1), Sheets read (7, including read-side `POST` data-filter/metadata queries), Drive read (18, `--page-all` 1..=100 default 10, bounded downloads & exports with `--max-bytes`/`--overwrite`).
3. **`noko-plugin-gdocs-write`** (`core` only; forbids `read`):
   - Docs write (2), Sheets write (10), Drive write (19, exact-id confirmation, `STALE_REMOTE_STATE` precondition, `--acknowledge-broad-access`).
   - **`ResumableUploader`** implementing `DocsCalendarMutate.lean:uploadChunkStep` (`D21-05`):
     - `256 KiB` chunks, `64 MiB` total cap, approved HTTPS upload hosts (`www.googleapis.com` or `upload.googleapis.com`, no port/userinfo/fragment), `RefuseRedirects`.
     - Final `2xx` accepted ONLY when `end == total` (early `2xx` with `end < total` -> terminal `OUTCOME_UNKNOWN` exit 5, 0 resends).
     - HTTP `308`: validate any updated `Location` against approved HTTPS upload-host validator (invalid -> `PROVIDER_ERROR` exit 5, 0 resends). Derive `next_offset`: absent `Range` valid ONLY when `offset == 0` (`next_offset = 0`; absent `Range` at `offset > 0` -> `PROVIDER_ERROR`); present `Range` MUST strictly match `bytes=0-<last>` with `0 <= last < total - 1` yielding `next_offset = last + 1`.
     - Compare `next_offset` vs `[offset, end]`: regression (`< offset`) or overshoot (`> end` / `>= total`) -> `PROVIDER_ERROR` (0 resends); forward progress (`offset < next_offset <= end`, `next_offset < total`) -> `offset = next_offset`, `stalled_count = 0`; valid zero progress (`next_offset == offset`) -> if `stalled_count < 3` increment `stalled_count` and resend uncommitted bytes else `PROVIDER_ERROR` (0 resends).
     - HTTP `5xx`, non-`308` `3xx`, and post-dispatch transport/timeout/cancel -> terminal `OUTCOME_UNKNOWN` (exit 5, 0 resends); HTTP `4xx` -> terminal `PROVIDER_ERROR` (exit 5, 0 resends).
4. **`noko-plugin-gdocs-cli` & 6 Thin Binaries**:
   - Tier-free CLI parser, dry-run, `auth`, `config validate`, `doctor`, `noko-google-auth` runner; 6 thin binaries under `bins/noko-google-{docs,sheet,drive}-{reader,writer}/src/main.rs` binding their exact `(DocProduct, DocRole)` and permitted tier crate only.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Writers MUST NOT import `noko-plugin-gdocs-read`! Every writer binary rejects read commands locally with `FORBIDDEN_COMMAND` (exit 2) before auth/network I/O.
  - Do NOT treat `stalled_count == 3` as retryable (allow `stalled_count < 3`, i.e., at most 3 stalled retries; 4th stall fails `PROVIDER_ERROR`).
- **Test Cases (input -> expected)**:
  - `noko-google-docs-writer` invoked with a read command -> `FORBIDDEN_COMMAND` (exit 2), 0 API calls; `noko-google-drive-reader` invoked with write command -> `FORBIDDEN_COMMAND` (exit 2).
  - Drive `308` absent `Range` at `offset = 0` -> retries up to 3 times (`stalled_count` 1..=3), 4th stall -> `PROVIDER_ERROR`; absent `Range` at `offset > 0` -> immediate `PROVIDER_ERROR`, 0 resends.
  - Drive `308` `Range: bytes=0-(offset-1)` -> valid zero-progress (`stalled_count += 1 <= 3`); forward progress resets `stalled_count = 0`; regression (`next < offset`), overshoot (`next > end` / `>= total`), or off-host/port/userinfo `Location` -> `PROVIDER_ERROR`, 0 resends.
  - Drive early `2xx` (`end < total`), `5xx`, `302`, or post-dispatch transport error -> `OUTCOME_UNKNOWN` (exit 5), 0 resends.
  - JSON validator with nesting `129` or `> 16384` nodes -> rejected locally.
  - All 6 binaries `--help` / `--version` -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-gdocs-core -p noko-plugin-gdocs-read -p noko-plugin-gdocs-write -p noko-plugin-gdocs-cli -p noko-google-docs-reader -p noko-google-docs-writer -p noko-google-sheet-reader -p noko-google-sheet-writer -p noko-google-drive-reader -p noko-google-drive-writer -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-gdocs-core -p noko-plugin-gdocs-read -p noko-plugin-gdocs-write -p noko-plugin-gdocs-cli -p noko-google-docs-reader -p noko-google-docs-writer -p noko-google-sheet-reader -p noko-google-sheet-writer -p noko-google-drive-reader -p noko-google-drive-writer --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gdocs-core -p noko-plugin-gdocs-read -p noko-plugin-gdocs-write -p noko-plugin-gdocs-cli -p noko-google-docs-reader -p noko-google-docs-writer -p noko-google-sheet-reader -p noko-google-sheet-writer -p noko-google-drive-reader -p noko-google-drive-writer --locked`

### Completion Criteria

- [ ] All 4 Google Documents library crates, 6 disjoint binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] D21-05, D21-07, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 3 execution after `p3a-02`.

### Session: 2026-11-29 (Step 6 partial implementation)
- **Status**: Blocked; completion criteria remain open.
- Added partial core, read and write implementations, upload state-machine tests, and preliminary CLI and binary bindings. Provider operations, authentication and CLI integration remain incomplete.
- Secure staged download/export cleanup requires a pinned removal primitive that `noko-fsafe::Root` does not expose. The foundation crate is outside this plan's write paths; resume after an approved primitive is provided or the authorized scope is amended.
- Focused tests and final scoped verification are recorded under `tmp/impl-03a-p3a-plugins-google-productivity/p3a-06-plugin-google-documents/`; formal reviews remain downstream.

### Session: 2026-12-05 (P11-CAP-GDOCS-CLI partial implementation)
- **Status**: In progress; completion criteria remain open.
- Added a tier-neutral command handler and credential selection, plus reader adapters for the catalog operations. Dry-run and tier authorization remain local.
- The write provider does not currently expose `execute_write`, and the read provider fixes production endpoints internally; writer routing and mock-backed command coverage require those upstream provider changes.
- Added scoped PKCE login with an injected browser, refresh, status and logout. Profile selection, legacy migration, grant verification for directly supplied tokens, and successful mock token-exchange coverage remain outstanding. See `target/IMPL-07/evidence/P11-CAP-GDOCS-CLI/` for verification results.

### Session: 2026-12-05 (P11-CAP-GDOCS-CLI review repair)
- **Status**: In progress; provider dispatch completion criteria remain open.
- Added CLI parsing, missing-credential, token-store path, profile precedence and expiry tests; added isolated missing-credential bin tests and writer catalog dry-run and tier-denial tests.
- Bounded reader response size and preserved supported provider error classifications. The newly available write interface supports 15 writer mappings; 16 operations remain unavailable pending safe resumable upload or remote-state handling. Mock-backed command coverage remains dependent on provider transport seams. Verification evidence is under `target/IMPL-07/evidence/P11-CAP-GDOCS-CLI/`.

### Session: 2026-12-05 (P11 writer review repair)
- **Status**: In progress; provider mock integration remains open.
- Mapped the newly available writer operations, including resumable upload through a bounded fsafe read. Exact target confirmations and broad-access and permanent-delete acknowledgments are enforced locally.
- Replace-content remains unavailable because the writer has no read dependency to verify modified time before replacing content. Other mutations reject supplied expected modified-time or role preconditions until a read lookup exists; without those optional preconditions they dispatch.
- Mock-backed bin coverage for all commands remains open because production provider transports have no injection seam. Handler pre-transport validation and fail-closed tests are catalogued in the command coverage evidence.

### Session: 2026-12-05 (P11 request-planning review repair)
- **Status**: In progress; provider mock integration and completion criteria remain open.
- Factored reader and writer request planning and added catalog-wide synthetic request assertions, upload coverage, input exclusivity, text and values bodies, pagination and data-filter coverage. Changes list requires a page token and zero response limits are rejected.
- Replace-content and requested stale-state preconditions remain fail-closed pending lookup support. Per-command mock-server integration requires provider transport injection; successful OAuth exchange and refresh mocks, profile selection, legacy migration and direct-token scope checks remain open. See `target/IMPL-07/evidence/P11-CAP-GDOCS-CLI/` for verification.
