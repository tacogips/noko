# P3 Official Plugins: Google Document OCR and YouTube Implementation Plan

**Plan ID**: `p3-plugin-ocr-youtube`
**Status**: Ready (Umbrella — IMPL-03A Owner-Authorized & W3-AMEND-01 Reconciled; Delegated to Child Plans `p3a-10-plugin-google-document-ocr`, `p3a-11-plugin-youtube`)
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md#37-google-document-ocr-cratespluginsgoogle-document-ocr`, `#43-youtube-cratespluginsyoutube`, `#5-upstream-defect-remediation-ledger-d21`, `#62-per-module-models-and-required-proved-theorems`, `#8-inline-clarifications-and-resolved-dispositions`
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

---

## 1. Intent, Context, and IMPL-03A Owner Authorization

This umbrella plan specifies two compile-time tier-isolated official plugins governed by `OcrYoutubePolicy.lean` and `GoogleOAuthScope.lean`:

1. **Google Document OCR** (`crates/plugins/google-document-ocr/`, unit `noko-google-document-ocr`, **4 binaries**: compile-time-isolated `noko-google-document-ocr-{reader,writer,deleter}` pinned by plugin actions + full standalone CLI `noko-google-document-ocr`)
2. **YouTube** (`crates/plugins/youtube/`, unit `noko-youtube`, **2 binaries**: compile-time-isolated `noko-youtube-reader` pinned by `read` & `collect` actions + full standalone CLI `noko-youtube` pinned only by `write`)

**Total**: 2 workspace plugin packages, 2 `noko-plugin.toml` manifests, 2 archive units, and **6 standalone/plugin binaries** (with `W3-AMEND-01` owner-authorized and reconciled in `architecture.md`, `command.md`, and `design-plugins-google-productivity.md`).

**Scoped Owner Authorization (`IMPL-03A`)**: Per `design-docs/specs/architecture.md` §7.1, the project owner's scoped `IMPL-03A` authorization supersedes the earlier pre-implementation D17/D21 gate and `W3-AMEND-01` blocker notes. Execution is delegated to focused 1-plugin child plans `p3a-10-plugin-google-document-ocr.md` and `p3a-11-plugin-youtube.md` (with `p3a-01a` reconciling `units.toml`/`noko-release-units` and `p3a-03` delivering Layer 1 `Rs256Signer`/`OAuthClient`).

### Non-Goals and Pitfalls to Avoid

- NEVER rely on runtime `--read-only` or single-binary gating for restricted plugin actions: `noko-google-document-ocr-reader` MUST NOT link `write` or `delete`; `noko-google-document-ocr-writer` MUST NOT link `delete`; `noko-google-document-ocr-deleter` MUST NOT link `write`; `noko-youtube-reader` MUST NOT link `write` (`D19`, `D20`, `W3-AMEND-01`).
- NEVER spawn `/usr/bin/openssl` or create temp key files in OCR — use Layer 1 `noko-google-auth::Rs256Signer` (`D21-09`).
- NEVER omit `outcomeUnknown: true` on OCR `writer`/`deleter` transport or `5xx` error envelopes (`D21-09`).
- NEVER read unbounded HTTP responses in YouTube (enforce 64 MiB cap), accept hex-float `--timeout` (decimal finite `1..=600` only), write Apple Reference Date timestamps (write RFC 3339 ISO-8601 while reading legacy Reference Date for backwards compatibility), or scrub public `client_id` substrings from safe provider reason strings (`D21-12`).
- NEVER allow YouTube mutations (`video-upload`, `video-privacy`, `caption-upload`, `insert`, `delete`) when authenticated channel != target/expected channel, and NEVER auto-retry a failed upload session or chunk.
- NEVER emit `"gateway"` in user-facing CLI output, descriptions, or errors (`D12`).

---

## 2. Deliverables and Crate Specifications

### Task 1: Google Document OCR (`crates/plugins/google-document-ocr/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-gocr-core`: Embedded Google Document AI discovery JSON (`v1`: 42 methods, `v1beta3`: 48 methods; 90 total methods verified by SHA-256), `OcrCapability` classifier (`DELETE` or `*.batchDeleteDocuments` -> `Deleter`; `GET` or `*.listDocuments` -> `Reader`; else -> `Writer`), path-template expander & parameter validator (`locations/<x>` consistency with `--location`, host `documentai.googleapis.com` for `global` else `<location>-documentai.googleapis.com`), raw-JSON-preserving envelope, single-attempt `RefuseRedirects` transport, diagnostic sanitizer (`<= 1 MiB`, depth `<= 32`, 12 sensitive keys, live token/`Bearer`/PEM scrubbing), error/exit codes (`0..=6`), and `outcomeUnknown: true` marker on `writer`/`deleter` transport or `5xx` errors (`D21-09`). Zero write/delete execution helpers.
  - `noko-plugin-gocr-auth` (`core`): 5-source external credential selector (`ACCESS_TOKEN`, `TOKEN_STORE_JSON`, `TOKEN_STORE_PATH`, `SERVICE_ACCOUNT_JSON`, `SERVICE_ACCOUNT_PATH` with per-credential prefix shadowing and conflict error), `noko-fsafe` `PinStrict` + `RequireSingleLink` storage, service-account JWT provider (`exp = iat + 3600`, 60s margin) over Layer 1 `noko-google-auth::Rs256Signer`, interactive `auth login|logout|status|revoke` via `noko-google-auth`.
  - `noko-plugin-gocr-read` (`core, auth`): Read-only method execution (`GET` / `*.listDocuments`), `AllPages` reader-only pagination (query-token & body-token, `<= 10_000` pages, initial page token rejected, repeated token error), and `WaitForOperation` read-only poller (`sleep = min(interval, remaining)`, per-request timeout `min(120s, remaining)`, operation name stability check).
  - `noko-plugin-gocr-write` (`core, auth, read`; forbids `delete`): Write method execution, `DocumentBody` textual `rawDocument` splice (rejecting existing top-level `rawDocument`/`inlineDocument`/`gcsDocument`), `ProcessDocument`, and `CallAndWait` (submits once, then polls via `read::WaitForOperation`).
  - `noko-plugin-gocr-delete` (`core, auth, read`; forbids `write`): `DELETE` and `*.batchDeleteDocuments` execution.
  - `noko-plugin-gocr-cli` (`core, auth`; imports NONE of `read`, `write`, `delete`): CLI parser (`methods`, `discovery`, `auth ...`, `reader|writer|deleter METHOD`), envelopes, hosted `noko-google-auth` runner, `OcrTierDispatcher` trait.
- **Manifest & Binaries**:
  - `crates/plugins/google-document-ocr/noko-plugin.toml`: `read` -> `noko-google-document-ocr-reader`, `write` -> `noko-google-document-ocr-writer`, `delete` -> `noko-google-document-ocr-deleter` (`host_scopes = []`, canonical `noko/google-document-ocr-{read,write,delete}`).
  - `bins/noko-google-document-ocr-{reader,writer,deleter}/` (tier-isolated) + `bins/noko-google-document-ocr/` (full standalone CLI preserving `command.md` ergonomics; never pinned by restricted lower-tier plugin actions).

### Task 2: YouTube (`crates/plugins/youtube/`)

- **Crates** (`unsafe_code = "forbid"`):
  - `noko-plugin-youtube-core`: 7 error kinds (`configuration`, `authentication`, `permissionDenied`, `quotaExceeded`, `rateLimited`, `notFound`, `provider`), JSON-line stderr error rendering (exit 1 on failure), `RefuseRedirects` transport with **64 MiB** response cap (`D21-12`), Data API v3 models (`Subscription`, `Video`, `Channel`, `PlaylistItem`, `Caption`, `PrivacyStatus`), `YouTubeScope` (`youtube.readonly`, `youtube.force-ssl`), `noko-fsafe` `PinStrict` + `RequireSingleLink` token storage (`NOKO_YOUTUBE_AUTH_DIR` -> `YOUTUBE_GATEWAY_AUTH_DIR` -> `~/.config/youtube-gateway/tokens.json`; writes RFC 3339 ISO-8601 while decoding legacy Apple Reference Date timestamps per `D21-12`), single-flight 60s-margin refresh, PKCE S256 loopback login (`noko-oauth`), credential precedence (`ACCESS_TOKEN > TOKEN_STORE_JSON > tokens.json`), decimal-only finite `--timeout` (`1..=600`), and secret-only reason scrubbing (`D21-12`).
  - `noko-plugin-youtube-read` (`core` only): Read operations (`subscriptions`, `videos` 1..=50 IDs, `channels`, `playlistItems`, `captions`) AND higher-order read-only workflow engine **`collect`** (`noko/youtube-collect`, legacy `riela/youtube-collect`: 8 MiB payload budget, strict env allowlist `YOUTUBE_GATEWAY_ACCESS_TOKEN` and `YOUTUBE_GATEWAY_TOKEN_STORE_JSON` only).
  - `noko-plugin-youtube-write` (`core, read`): Expected-channel pre-mutation guard (`channel_id` must match authenticated channel before upload and own target video before privacy/caption updates), `InsertSubscription`, `DeleteSubscription`, `SetPrivacy`, `UploadVideo` (`8 MiB` chunks, `256 GiB` cap, `Location` strictly HTTPS `www.googleapis.com` `/upload/youtube/v3/videos`, title 1..=100 chars, description `<= 5000` bytes, zero retry on session creation or failed chunk), `InsertCaption` (`100 MiB` cap, name `<= 150` chars).
  - `noko-plugin-youtube-cli` (`core` only; imports neither `read` nor `write`): Tier-free CLI parser & command frame parameterized by `YouTubeTierDispatcher`.
- **Manifest & Binaries**:
  - `crates/plugins/youtube/noko-plugin.toml`: `read` (`noko/youtube-read`, `riela/youtube-gateway-read`) -> `noko-youtube-reader`; `collect` (`noko/youtube-collect`, `riela/youtube-collect`) -> `noko-youtube-reader`; `write` (`noko/youtube-write`) -> `noko-youtube` (`host_scopes = []`).
  - `bins/noko-youtube-reader/` (links `core, read, cli`; forbids `write`) + `bins/noko-youtube/` (full standalone CLI linking `core, read, write, cli`).

---

## 3. Invariants and Required Test Cases

- **Compile-time tier isolation (`noko-archtest`, `OcrYoutubePolicy.lean`)**:
  - `noko-google-document-ocr-reader` has 0 dependency edges to `write`/`delete`; `writer` excludes `delete`; `deleter` excludes `write`; `noko-youtube-reader` has 0 dependency edges to `write`.
- **OCR (`D21-09`)**:
  - `DELETE` or `*.batchDeleteDocuments` invoked via `reader` or `writer` -> denied before credential loading / network I/O.
  - `DocumentBody` splice when body already contains `rawDocument`, `inlineDocument`, or `gcsDocument` -> rejected locally.
  - `AllPages` with initial `pageToken`, repeated token, `> 10_000` pages, or non-reader method -> rejected deterministically.
  - `WaitForOperation` with `FakeClock` -> `sleep <= remaining`, per-request timeout `<= min(120s, remaining)`, stops at `now >= deadline`, rejects changed operation name.
  - Service-account JWT -> `exp == iat + 3600`, signed in-process via `Rs256Signer` with zero `openssl` calls.
  - `writer`/`deleter` transport or `5xx` failure -> error envelope includes `outcomeUnknown: true`, 0 retries.
  - Live tests gated strictly on `NOKO_TEST_LIVE_UNIT=google-document-ocr` (or `1`/`all`).
- **YouTube (`D21-12`)**:
  - `noko-youtube-reader` invoked with `video-upload`, `video-privacy`, `caption-upload`, `insert`, or `delete` -> fails closed before credential load.
  - `noko-youtube` with `youtube.readonly` token attempting write -> rejected locally.
  - Expected-channel mismatch on `video-upload` or `video-privacy` -> rejected before upload/mutation.
  - Upload `Location` off-host (`https://evil.example/upload/youtube/v3/videos`), wrong path, or `http://` -> rejected; failed chunk -> 0 automatic retries.
  - Response body `> 64 MiB` -> fails with bounded-body error; hex-float `--timeout 0x1p4` -> rejected; legacy Apple Reference Date `tokens.json` -> decoded cleanly and rewritten in ISO-8601; public `client_id` preserved in non-secret provider reasons while secrets are scrubbed.
  - `collect` engine -> enforces 8 MiB payload cap and strict 2-var env allowlist.

---

## 4. Verification Commands and Completion Criteria

Executed only after the global D17 & D21 gate AND `W3-AMEND-01` approval are satisfied:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-gocr-core -p noko-plugin-gocr-auth -p noko-plugin-gocr-read -p noko-plugin-gocr-write -p noko-plugin-gocr-delete -p noko-plugin-gocr-cli -p noko-plugin-youtube-core -p noko-plugin-youtube-read -p noko-plugin-youtube-write -p noko-plugin-youtube-cli` -> exits `0`.
2. `CARGO_TERM_QUIET=true cargo clippy --all-targets -- -D warnings` (scoped to OCR and YouTube packages) -> exits `0`.
3. `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest -p noko-release-units` -> confirms compile-time tier isolation for all 6 binaries and `noko-plugin.toml` resolution against updated `packaging/homebrew/units.toml`.

### Completion Criteria

- [ ] Global D17 & D21 prerequisites satisfied (including `OcrYoutubePolicy.lean` and `GoogleOAuthScope.lean`)
- [ ] Protected-baseline reconciliation `W3-AMEND-01` approved and applied to `architecture.md`, `command.md`, and `packaging/homebrew/units.toml`
- [ ] All 2 plugin packages, 6 binaries, and 2 `noko-plugin.toml` manifests implemented at 100% capability parity (including YouTube `collect`) on macOS and Linux
- [ ] All D21-02, D21-09, D21-12 remediations verified; zero `"gateway"` wording in user-facing output

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 3 Planning)
**Tasks Completed**: Plan authored against accepted `design-docs/specs/design-plugins-google-productivity.md` (including `W3-AMEND-01` compile-time tier isolation).
**Blockers**: Rust implementation gated by Global D17 & D21 Prerequisite and owner approval of `W3-AMEND-01`.

## Related Plans

- **Governed By**: `w3-lean-productivity-ocr-yt-hubs.md` (`OcrYoutubePolicy.lean`), `w3-lean-google-gmail-oauth.md` (`GoogleOAuthScope.lean`)
- **Siblings**: `p3-plugin-gmail.md`, `p3-plugin-ganalytics-gdocs-gcal.md`, `p3-plugin-gmarketing-gservice.md`, `p3-plugin-notion-wrike.md`
