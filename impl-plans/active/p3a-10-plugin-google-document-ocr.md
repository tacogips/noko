# IMPL-03A Wave 4C: Official Plugin — Google Document OCR (6 Libs, 4 Binaries, Manifest)

**Plan ID**: `p3a-10-plugin-google-document-ocr`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-ocr-youtube.md`
**Depends On**: None in `IMPL-03A-CONT` (prior prerequisites `p3a-02-workspace-plugin-scaffold` and `p3a-03-google-auth-extensions` completed at HEAD `13fa4ab`)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 2.1, 3.7, 5 `D21-02`/`D21-09`, 6.2, 8.7); `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Implement the Rust-native **Google Document OCR** official plugin under `crates/plugins/google-document-ocr/` (6 library crates + `noko-plugin.toml`) and its 4 CLI binaries (`bins/noko-google-document-ocr-{reader,writer,deleter}/` pinned by `noko-plugin.toml` per `W3-AMEND-01` + full standalone `bins/noko-google-document-ocr/`), with in-process `Rs256Signer` JWT auth and `outcomeUnknown: true` on `writer`/`deleter` transport or `5xx` error envelopes (`D21-09`).

### Write Ownership

- **writePaths**: `crates/plugins/google-document-ocr/noko-plugin.toml`, `crates/plugins/google-document-ocr/core/src`, `crates/plugins/google-document-ocr/core/tests`, `crates/plugins/google-document-ocr/auth/src`, `crates/plugins/google-document-ocr/auth/tests`, `crates/plugins/google-document-ocr/read/src`, `crates/plugins/google-document-ocr/read/tests`, `crates/plugins/google-document-ocr/write/src`, `crates/plugins/google-document-ocr/write/tests`, `crates/plugins/google-document-ocr/delete/src`, `crates/plugins/google-document-ocr/delete/tests`, `crates/plugins/google-document-ocr/cli/src`, `crates/plugins/google-document-ocr/cli/tests`, `bins/noko-google-document-ocr-reader/src`, `bins/noko-google-document-ocr-writer/src`, `bins/noko-google-document-ocr-deleter/src`, `bins/noko-google-document-ocr/src`, `impl-plans/active/p3a-10-plugin-google-document-ocr.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT pin full `noko-google-document-ocr` to any restricted action in `noko-plugin.toml` (`W3-AMEND-01`).
- Do NOT spawn `/usr/bin/openssl` or write temp key files — reuse `noko_google_auth::Rs256Signer` (`D21-09`).
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing output (`D12`). Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Shared RS256 signer & OAuth client: `crates/sdk/noko-google-auth/src/{rs256.rs:Rs256Signer, oauth_client.rs:OAuthClient, env.rs:ExternalSource, storage/unix.rs:{FsafePrivateStorage, RefreshLock}}`.
- Browser OAuth seam: `crates/sdk/noko-oauth/src/browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}`.
- Read-only upstream raw discovery payload sources (copy byte-for-byte with zero reformatting into `crates/plugins/google-document-ocr/core/src/discovery/`):
  - `/Users/taco/gits/tacogips/vemna/internal/gateways/googledocumentocr/core/discovery/documentai-v1.json` (SHA-256 `f2ce3698604c00f103ec83d5beb4d57bf0ddb22e8efba57acc394cd621ab63f2`)
  - `/Users/taco/gits/tacogips/vemna/internal/gateways/googledocumentocr/core/discovery/documentai-v1beta3.json` (SHA-256 `3ce0f8fa8d5b57e2cf9d84d4abde86db747b3deebda1662b9a2a204459bea66a`)
- Sister-plugin & thin-binary conventions: `crates/plugins/youtube/cli/src/lib.rs:{Command, parse_command, enforce_reader}`, `bins/noko-youtube-reader/src/main.rs:main`, `crates/foundation/noko-fsafe/src/root.rs:Root`, `crates/foundation/noko-buildinfo/src/lib.rs:format_version`.
- Existing manifest baseline: `crates/plugins/google-document-ocr/noko-plugin.toml` is already scaffolded and validated by `noko-release-units` `W3-AMEND-01` (`read`/`write`/`delete` pinned to `-reader`/`-writer`/`-deleter`, never full `noko-google-document-ocr`).
- Formal invariants: `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-gocr-core`** (`crates/plugins/google-document-ocr/core/src/`):
   - Embedded Document AI raw discovery JSON files (`crates/plugins/google-document-ocr/core/src/discovery/documentai-v1.json` pinned to SHA-256 `f2ce3698604c00f103ec83d5beb4d57bf0ddb22e8efba57acc394cd621ab63f2` with **42** recursive methods; `crates/plugins/google-document-ocr/core/src/discovery/documentai-v1beta3.json` pinned to SHA-256 `3ce0f8fa8d5b57e2cf9d84d4abde86db747b3deebda1662b9a2a204459bea66a` with **48** recursive methods; **90** methods total) embedded verbatim via `include_str!` (never compact-re-serialized; keeps every `.rs` source file strictly `< 1000` lines). Independent `ring::digest::SHA256` verification checks each raw byte stream separately against its pinned constant, and `discovery` CLI/API output preserves the exact pinned raw payload bytes.
   - `OcrCapability` classifier (`DELETE` or `*.batchDeleteDocuments` -> `Deleter`; `GET` or `*.listDocuments` -> `Reader`; else -> `Writer`).
   - Path-template expander & parameter validator (`locations/<x>` consistency with `--location`, host `documentai.googleapis.com` for `global` else `<location>-documentai.googleapis.com`).
   - Raw-JSON-preserving envelope, single-attempt `RefuseRedirects` transport, diagnostic sanitizer (`<= 1 MiB`, depth `<= 32`, 12 sensitive keys, live token/`Bearer`/PEM scrubbing), error/exit codes (`0..=6`), and `outcomeUnknown: true` marker on `writer`/`deleter` transport or `5xx` error envelopes (`D21-09`, zero retries). Zero write/delete execution helpers in `core`.
2. **`noko-plugin-gocr-auth`** (`core`):
   - 5-source external credential selector (`ACCESS_TOKEN`, `TOKEN_STORE_JSON`, `TOKEN_STORE_PATH`, `SERVICE_ACCOUNT_JSON`, `SERVICE_ACCOUNT_PATH` with per-credential prefix shadowing and conflict error), `noko-fsafe` `PinStrict` + `RequireSingleLink` storage, service-account JWT provider (`exp = iat + 3600`, 60s margin) over `noko_google_auth::Rs256Signer`, interactive `auth login|logout|status|revoke` via `noko-google-auth`.
3. **`noko-plugin-gocr-read`** (`core, auth`):
   - Read-only method execution (`GET` / `*.listDocuments`), `AllPages` reader-only pagination (query-token & body-token, `<= 10_000` pages, initial page token rejected, repeated token error), and `WaitForOperation` read-only poller (`sleep = min(interval, remaining)`, per-request timeout `min(120s, remaining)`, operation name stability check, stops at `now >= deadline`).
4. **`noko-plugin-gocr-write`** (`core, auth, read`):
   - Write method execution, `DocumentBody` textual `rawDocument` splice (refusing existing top-level `rawDocument`/`inlineDocument`/`gcsDocument`), `ProcessDocument`, and `CallAndWait` (submits once, polls via `read::WaitForOperation`).
5. **`noko-plugin-gocr-delete`** (`core, auth, read`):
   - `DELETE` and `*.batchDeleteDocuments` execution.
6. **`noko-plugin-gocr-cli` & 4 Thin Binaries**:
   - Tier-free CLI parser (`methods`, `discovery`, `auth ...`, `reader|writer|deleter METHOD`), envelopes, hosted `noko-google-auth` runner, `OcrTierDispatcher` trait.
   - 4 thin binaries: `noko-google-document-ocr-reader` (`core,auth,read,cli`), `noko-google-document-ocr-writer` (`core,auth,read,write,cli`), `noko-google-document-ocr-deleter` (`core,auth,read,delete,cli`), and full standalone `noko-google-document-ocr` (`core,auth,read,write,delete,cli`).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - `noko-plugin-gocr-core` MUST embed the verbatim raw discovery JSON files (`documentai-v1.json`, `documentai-v1beta3.json`) via `include_str!` (never compact-re-serialized and never a >1000-line `.rs` array!).
  - Live tests MUST gate strictly on `NOKO_TEST_LIVE_UNIT` (`1`, `all`, or `google-document-ocr`).
- **Test Cases (input -> expected)**:
  - Discovery catalog integrity & output:
    - Verbatim `documentai-v1.json` hashes to `f2ce3698604c00f103ec83d5beb4d57bf0ddb22e8efba57acc394cd621ab63f2` with 42 recursive methods; verbatim `documentai-v1beta3.json` hashes to `3ce0f8fa8d5b57e2cf9d84d4abde86db747b3deebda1662b9a2a204459bea66a` with 48 recursive methods (90 total).
    - Negative tamper test: modifying raw bytes (e.g., compact re-serialization or whitespace change that keeps method counts at 42/48) fails the independent SHA-256 integrity verifier.
    - CLI `discovery` command output for `v1` and `v1beta3` emits the exact pinned raw payload bytes matching the respective SHA-256 hashes.
  - `DELETE` or `*.batchDeleteDocuments` invoked via `reader` or `writer` -> denied before credential load / network I/O.
  - `DocumentBody` splice when body contains `rawDocument`, `inlineDocument`, or `gcsDocument` -> rejected locally.
  - `AllPages` with initial `pageToken`, repeated token, `> 10_000` pages, or non-reader method -> rejected deterministically.
  - `WaitForOperation` with `FakeClock` -> `sleep <= remaining`, per-request timeout `<= min(120s, remaining)`, stops at `now >= deadline`, rejects changed operation name.
  - Service-account JWT -> `exp == iat + 3600`, signed in-process via `Rs256Signer`, 0 `openssl` calls.
  - `writer`/`deleter` transport or `5xx` failure -> error envelope includes `outcomeUnknown: true`, 0 retries.
  - All 4 binaries `--help`/`--version` -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-gocr-core -p noko-plugin-gocr-auth -p noko-plugin-gocr-read -p noko-plugin-gocr-write -p noko-plugin-gocr-delete -p noko-plugin-gocr-cli -p noko-google-document-ocr-reader -p noko-google-document-ocr-writer -p noko-google-document-ocr-deleter -p noko-google-document-ocr -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-gocr-core -p noko-plugin-gocr-auth -p noko-plugin-gocr-read -p noko-plugin-gocr-write -p noko-plugin-gocr-delete -p noko-plugin-gocr-cli -p noko-google-document-ocr-reader -p noko-google-document-ocr-writer -p noko-google-document-ocr-deleter -p noko-google-document-ocr --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gocr-core -p noko-plugin-gocr-auth -p noko-plugin-gocr-read -p noko-plugin-gocr-write -p noko-plugin-gocr-delete -p noko-plugin-gocr-cli -p noko-google-document-ocr-reader -p noko-google-document-ocr-writer -p noko-google-document-ocr-deleter -p noko-google-document-ocr --locked`

### Completion Criteria

- [ ] All 6 OCR library crates, 4 binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] D21-09, W3-AMEND-01, OcrYoutubePolicy, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 IMPL-03A-CONT Planning)
- **Status**: Ready for parallel Wave 1 execution in `IMPL-03A-CONT` on top of HEAD `13fa4ab` (`DES-GOCR-01` accepted by Step 3 design review).

### Session: 2026-11-29 (Step 6 implementation started)
- **Status**: In Progress. Verified the two upstream discovery payload SHA-256 values against the plan and copied the raw payloads into the authorized core source directory.
- **Remaining**: Implement the six libraries and four binaries, including discovery verification, authentication, tiered execution and offline verification. Completion criteria remain open.
- **Discovery seam**: Embedded both raw payloads with independent pinned SHA-256 verification and a method-count/tamper test. CLI discovery output and the rest of the plugin remain unimplemented.
- **Partial verification**: Scoped offline fmt and clippy passed; scoped offline nextest passed 1 test. These checks cover the discovery seam and scaffolds only and do not satisfy the full implementation criteria.

### Session: 2026-11-29 (Step 6 continuation 1)
- **Completed in this continuation**: Added discovery catalog, capability classification, path validation, transport and diagnostic helpers; credential selection and service-account signing; tier execution, pagination, polling and document-splice helpers; tier-isolated binaries and CLI preflight. Added focused auth, tier and mutation-failure tests.
- **Partial verification**: Scoped offline fmt and clippy passed and nextest passed 22 tests before the final document-file integration; v1 and v1beta3 reader discovery output matched the pinned payloads byte-for-byte. Final scoped checks must be rerun after subsequent source edits.
- **Remaining**: Wire CLI `--all-pages` and `--wait` to the asynchronous request path; implement native OAuth revocation and complete provider error/exit mapping; verify end-to-end behavior and all acceptance criteria. The completion criteria remain unchecked.
- **Current-source checks**: Scoped offline fmt and clippy passed; scoped offline nextest passed 22 tests after document-file integration. These checks do not cover the remaining CLI workflows.

### Session: 2026-11-29 (Step 6 continuation 2)
- **Implemented**: Added discovery-driven parameter validation and versioned method listings, asynchronous CLI pagination and polling, guarded native revocation, and structured command responses. Corrected profile selection before hosted authentication and rejected non-pageable methods before authentication.
- **Verification**: Scoped offline fmt and clippy passed; scoped offline nextest passed 38 tests. Scoped source and manifest audit found no line-limit, library environment-access, or executable-binding violations.
- **Remaining**: Exercise the integrated asynchronous pagination and polling paths with mocked transport, and verify complete provider error/exit mapping and CLI compatibility, including request-body file semantics. Completion criteria remain unchecked pending this work.
- **Additional work**: Added bounded request-body file/stdin handling and separate input tests; corrected the macOS temporary-fixture path without relaxing symlink rejection. Latest scoped offline fmt and clippy passed, and nextest passed 50 tests. Integrated asynchronous workflow and error-mapping verification remains open.
