# IMPL-03A Wave 3F: Official Plugin — YouTube (4 Libs, 2 Binaries, Manifest)

**Plan ID**: `p3a-11-plugin-youtube`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p3-plugin-ocr-youtube.md`
**Depends On**: `p3a-02-workspace-plugin-scaffold`
**Design Reference**: `design-docs/specs/design-plugins-google-productivity.md` (§§1, 2, 4.3, 5 `D21-02`/`D21-12`, 6.2, 8.7); `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`

---

## 1. Intent, Context, and Ownership

Implement the cross-platform Rust-native **YouTube** official plugin under `crates/plugins/youtube/` (4 library crates + `noko-plugin.toml`) and its 2 CLI binaries (`bins/noko-youtube-reader/` pinned by `read` & `collect` per `W3-AMEND-01` + full standalone `bins/noko-youtube/` pinned only by `write`), delivering all `D21-12` fixes (64 MiB bounded response cap, `noko-fsafe` token-store hygiene, ISO-8601 writes with legacy Apple Reference Date decode compatibility, decimal-only `--timeout`, secret-only scrubbing, and expected-channel pre-mutation guard).

### Write Ownership

- **writePaths**: `crates/plugins/youtube/noko-plugin.toml`, `crates/plugins/youtube/core/src`, `crates/plugins/youtube/core/tests`, `crates/plugins/youtube/read/src`, `crates/plugins/youtube/read/tests`, `crates/plugins/youtube/write/src`, `crates/plugins/youtube/write/tests`, `crates/plugins/youtube/cli/src`, `crates/plugins/youtube/cli/tests`, `bins/noko-youtube-reader/src`, `bins/noko-youtube/src`, `impl-plans/active/p3a-11-plugin-youtube.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, any crate `Cargo.toml`, `crates/sdk/*`, `crates/foundation/*`, `crates/tooling/*`, or sibling `crates/plugins/*`.
- Do NOT bind `read` or `collect` to `noko-youtube` in `noko-plugin.toml` (`W3-AMEND-01`).
- Do NOT link `noko-plugin-youtube-write` into `bins/noko-youtube-reader`.
- Do NOT use `unsafe`, `std::env::var*` in library crates, or `"gateway"` in user-facing output (`D12`). Keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- PKCE S256 & loopback browser login: `crates/sdk/noko-oauth/src/{pkce.rs, listener.rs:LoopbackListener, browser.rs:{BrowserOpener, PlatformBrowserOpener, TokioProcessSpawner}, token.rs:HttpxOAuthTransport}`.
- Bounded HTTP response & redirect refusal: `crates/foundation/noko-httpx/src/{client.rs, body.rs:read_body, redirect.rs:RedirectPolicy::RefuseRedirects}`.
- Private storage & formal invariants: `crates/foundation/noko-fsafe/src/lib.rs`, `formal/NokoSpec/Plugins/Productivity/OcrYoutubePolicy.lean`.

---

## 3. Deliverables and Contracts

1. **`noko-plugin-youtube-core`** (`crates/plugins/youtube/core/src/`):
   - 7 error kinds (`configuration`, `authentication`, `permissionDenied`, `quotaExceeded`, `rateLimited`, `notFound`, `provider`), JSON-line stderr error rendering (exit 1 on failure).
   - `RefuseRedirects` transport with strict **64 MiB** (`64 * 1024 * 1024`) response cap (`D21-12`).
   - Data API v3 models (`Subscription`, `Video`, `Channel`, `PlaylistItem`, `Caption`, `PrivacyStatus`), `YouTubeScope { Readonly, ForceSsl }`.
   - `noko-fsafe` `PinStrict` + `RequireSingleLink` token storage (`NOKO_YOUTUBE_AUTH_DIR` -> `YOUTUBE_GATEWAY_AUTH_DIR` -> `~/.config/youtube-gateway/tokens.json`), writing RFC 3339 ISO-8601 UTC while decoding legacy Apple Reference Date (seconds since `2001-01-01T00:00:00Z`) timestamps (`D21-12`), single-flight 60s-margin refresh, PKCE S256 loopback login (`noko-oauth`), credential precedence (`YOUTUBE_GATEWAY_ACCESS_TOKEN > YOUTUBE_GATEWAY_TOKEN_STORE_JSON > tokens.json`).
   - Strict decimal-only finite `--timeout` parser (`1..=600`, rejecting `0x1p4`, `NaN`, `inf`, `<= 0`, `> 600`) and secret-only reason scrubbing (scrubbing tokens/`client_secret` while preserving public `client_id` in safe provider reasons per `D21-12`).
2. **`noko-plugin-youtube-read`** (`core` only):
   - Read operations (`subscriptions`, `videos` 1..=50 IDs, `channels`, `playlistItems`, `captions`) AND higher-order read-only workflow engine **`collect`** (`noko/youtube-collect`, legacy `riela/youtube-collect`: 8 MiB payload budget, strict 2-var env allowlist `YOUTUBE_GATEWAY_ACCESS_TOKEN` and `YOUTUBE_GATEWAY_TOKEN_STORE_JSON` only).
3. **`noko-plugin-youtube-write`** (`core, read`):
   - Expected-channel pre-mutation guard (`channel_id` must match authenticated channel before upload and own target video before privacy/caption updates), `InsertSubscription`, `DeleteSubscription`, `SetPrivacy`.
   - `UploadVideo`: `8 MiB` chunks, `256 GiB` cap, `Location` strictly HTTPS `www.googleapis.com` path `/upload/youtube/v3/videos`, title `1..=100` chars, description `<= 5000` bytes, zero retry on session creation or failed chunk; `InsertCaption` (`100 MiB` cap, name `<= 150` chars).
4. **`noko-plugin-youtube-cli` & 2 Thin Binaries**:
   - Tier-free CLI parser & command frame (`list`, `videos`, `channels`, `playlist-items`, `captions`, `collect`, `video-upload`, `video-privacy`, `caption-upload`, `insert`, `delete`, `auth login|status|refresh|logout`) parameterized by `YouTubeTierDispatcher`.
   - `bins/noko-youtube-reader/src/main.rs` (`core, read, cli`; denies write commands before credential load) + `bins/noko-youtube/src/main.rs` (`core, read, write, cli`).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Do NOT use `f64::from_str` alone for `--timeout` if it accepts `"inf"`/`"NaN"` — explicitly require ASCII decimal digits/point only (`1..=600`) so hex floats like `"0x1p4"` fail!
  - Scrub ONLY secrets (`access_token`, `refresh_token`, `client_secret`) from provider error reasons — NEVER register public `client_id` as a secret (`D21-12`).
- **Test Cases (input -> expected)**:
  - `noko-youtube-reader` invoked with `video-upload`, `video-privacy`, `caption-upload`, `insert`, or `delete` -> fails closed before credential load.
  - `noko-youtube` with `youtube.readonly` token attempting write -> rejected locally; expected-channel mismatch -> rejected before upload/mutation.
  - Upload `Location` off-host (`https://evil.example/upload/youtube/v3/videos`), wrong path, or `http://` -> rejected; failed chunk -> 0 automatic retries.
  - Response body `> 64 MiB` -> bounded-body error; `--timeout 0x1p4` -> rejected; legacy Apple Reference Date `tokens.json` -> decoded cleanly and rewritten in ISO-8601; public `client_id` preserved in provider reason while `client_secret`/tokens scrubbed.
  - `collect` -> enforces 8 MiB payload cap and strict 2-var env allowlist.
  - Both binaries `--help`/`--version` -> zero `"gateway"` substrings.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-youtube-core -p noko-plugin-youtube-read -p noko-plugin-youtube-write -p noko-plugin-youtube-cli -p noko-youtube-reader -p noko-youtube -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-youtube-core -p noko-plugin-youtube-read -p noko-plugin-youtube-write -p noko-plugin-youtube-cli -p noko-youtube-reader -p noko-youtube --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-youtube-core -p noko-plugin-youtube-read -p noko-plugin-youtube-write -p noko-plugin-youtube-cli -p noko-youtube-reader -p noko-youtube --locked`

### Completion Criteria

- [ ] All 4 YouTube library crates, 2 binaries, and `noko-plugin.toml` implemented and tested offline `--locked`.
- [ ] D21-12, W3-AMEND-01, OcrYoutubePolicy, D12, EnvMap isolation, and `< 1000`-line limits verified; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Planning)
- **Status**: Ready for Wave 3 execution after `p3a-02`.

### Session: 2026-11-29 (Step 6, partial implementation)
- Added a bounded, redirect-refusing transport, fixed-authority Data API read request, private token-file byte storage, decimal timeout, credential source and timestamp conversion, secret-value scrubbing, read-side payload and ID guards, upload policy guards, and tier-independent command recognition with focused unit tests.
- Both binaries provide help/version and direct access-token read requests; the reader rejects write commands before credential access. Subscription insert/delete library requests check write scope and authenticated channel and make a single mutation attempt. Added resource/error models and a privacy mutation that also checks video ownership.
- Added a guarded resumable video upload with one session attempt, bounded chunks, trusted session URL checks and acknowledged-range validation; positive upload and no-retry integration evidence remains outstanding.
- Added an injected PKCE loopback login and one-attempt token refresh, and a guarded one-attempt multipart caption insertion.
- Remaining: OAuth credential persistence and CLI integration, token parsing, migration and single-flight refresh, complete Data API operations, collect execution, write/auth/collect CLI dispatch, positive mutation integration tests, and full plan verification. Completion criteria remain open.

### Session: 2026-12-01 — Phase 6 YouTube writer wire audit
- Added default synthetic loopback coverage through the production upload, caption, privacy, and subscription request builders and transport. Tests cover ownership checks, request data, success fields, bounded responses, redacted transport errors, and one dispatch for failed mutations, sessions, and chunks; production origins and read-only smoke remain unchanged.
- Locked offline Rust 1.100 writer tests passed 11/11; strict all-targets Clippy, scoped formatting, and touched-file line limits passed. Complete logs and exit statuses: `target/youtube-write-verification/`.
- Provider error-body redaction remains open: subscription, privacy, and caption APIs currently return raw provider status and body. Existing semantics were preserved. Broader plan completion criteria remain open.

### Session: 2026-12-03 — P11-CAP-YOUTUBE capability closeout
- Wired the existing refresh module into core and added private-store auth login, status, refresh, and logout with injected browser and transport dependencies; both bins resolve credentials and dispatch auth.
- Added the bounded read-only YouTube collect workflow and reader dispatch, and connected validated video files to the resumable upload implementation. Added synthetic mock and isolated bin coverage; the manifest binding remains unchanged under W3-AMEND-01.
- Final verification and any remaining limitations are recorded in `target/IMPL-07/evidence/P11-CAP-YOUTUBE/`; broader plan completion criteria remain open pending review.

### Session: 2026-12-03 — P11-CAP-YOUTUBE review repair
- Restricted collect credential resolution to its two allowlisted environment inputs, without reading saved credentials or refreshing tokens. Added reader regression coverage for ignored saved credentials and both supplied credential forms.
- Verification evidence and remaining review observations are recorded in `target/IMPL-07/evidence/P11-CAP-YOUTUBE/`.
