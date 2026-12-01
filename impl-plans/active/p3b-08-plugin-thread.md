# IMPL-03B Wave 4: Thread Official Plugin (`crates/plugins/thread`, `bins/noko-thread-{reader,writer}`)

**Plan ID**: `p3b-08-plugin-thread`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-resend-thread.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §3.2, §7.2(1), §8 W4-D21-07); `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the Meta Threads official plugin (`noko-plugin-thread-{core,read,write,cli,cli-reader,cli-writer}`) and compile-time tier-isolated binaries (`bins/noko-thread-reader`, `bins/noko-thread-writer`), with `RefuseRedirects` on all authenticated calls (W4-D21-07), empty retry-safe set, `access_token`/`client_secret`/`input_token` redaction, lenient Threads response deserializers, spoiler/text-styling range parsers, and disjoint reader/writer command tables sharing only `scopes`.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any other plugin/foundation crate.
- Do NOT emit tokens on stdout outside the 4 explicit token-exchange commands (`oauth-exchange`, `token-long-lived`, `token-refresh`, `app-token`).
- Do NOT make live calls to `graph.threads.com` unless `NOKO_TEST_LIVE_THREAD=1`.

### Write Ownership

- **writePaths**: `crates/plugins/thread/noko-plugin.toml`, `crates/plugins/thread/core/src`, `crates/plugins/thread/core/tests`, `crates/plugins/thread/read/src`, `crates/plugins/thread/read/tests`, `crates/plugins/thread/write/src`, `crates/plugins/thread/write/tests`, `crates/plugins/thread/cli/src`, `crates/plugins/thread/cli/tests`, `crates/plugins/thread/cli-reader/src`, `crates/plugins/thread/cli-reader/tests`, `crates/plugins/thread/cli-writer/src`, `crates/plugins/thread/cli-writer/tests`, `bins/noko-thread-reader/src`, `bins/noko-thread-writer/src`, `impl-plans/active/p3b-08-plugin-thread.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/{core,read,write,cli}/src` and `bins/noko-notion-reader/src/main.rs`.

1. **`crates/plugins/thread/core/src/`**:
   - Threads API `v1.0` (`https://graph.threads.com`) client over `noko-httpx` with `RefuseRedirects` (W4-D21-07) and empty retry-safe set (max 1 attempt).
   - `PageQuery` (rejects `before` + `after` simultaneously; `limit` `0..=100`), `ParseFields` (subset of allowed field enums preserving input order), `Scopes`, lenient models (`biography`/`threads_biography`, `profile_picture_url`/`threads_profile_picture_url`, `Location.id` string or int, `MediaReference` string or object), `CreatePostRequest` form encoder, spoiler & text-styling range parser (`offset:length[:style+style]`), webhook challenge/parser, web intent URL builders (`intent-post`, `intent-follow`).
   - Internal `env.rs` binding `THREADS_ACCESS_TOKEN`, `THREADS_APP_ACCESS_TOKEN`, `THREADS_APP_ID`, `THREADS_APP_SECRET`, `THREADS_REDIRECT_URI`, `THREADS_AUTH_CODE`, `THREADS_INPUT_TOKEN`, `THREADS_WEBHOOK_VERIFY_TOKEN` with canonical `NOKO_*` conflict detection; full-text redactor scrubbing `access_token`, `client_secret`, `input_token`, and active secrets (raw + URL-encoded) before formatting clean Rust stderr errors (exit 1).
2. **`read` + `cli-reader` + `bins/noko-thread-reader`**:
   - All 19 reader GET endpoints, `token-debug`, and local commands (`scopes`, `auth-url`, `intent-post`, `intent-follow`, `webhook-verify`, `webhook-parse`).
3. **`write` + `cli-writer` + `bins/noko-thread-writer`**:
   - `create`, `publish`, `repost`, `delete`, `hide-reply`, `unhide-reply`, `approve-reply`, `ignore-reply`, `oauth-exchange`, `token-long-lived`, `token-refresh`, `app-token`, and shared `scopes` (from `thread-cli`).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never follow redirects on `graph.threads.com` calls (`access_token` query parameter leak). Never dump raw Rust `Debug` of error/URL structs containing query params to stderr.
- **Required Tests**:
  - Authenticated request receiving `302`/`307` -> refused, strictly 1 request, zero `access_token` leakage in stderr.
  - `PageQuery` with both `before` and `after` or `limit = 101` -> `InvalidInput`, zero HTTP.
  - `ParseFields` valid subset preserves order; unknown field -> rejected.
  - Lenient model aliases (`threads_biography`, int `Location.id`, string vs object `MediaReference`) and `offset:length[:style+style]` ranges -> parsed deterministically.
  - Error body echoing `access_token`, `client_secret`, or `input_token` (verbatim or URL-encoded) -> scrubbed before stderr formatting.
  - Reader rejects write commands; writer rejects reader endpoints; both support `scopes`, `--version`, `--help` with zero `"gateway"` wording.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-thread-core -p noko-plugin-thread-read -p noko-plugin-thread-write -p noko-plugin-thread-cli -p noko-plugin-thread-cli-reader -p noko-plugin-thread-cli-writer -p noko-thread-reader -p noko-thread-writer -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-thread-core -p noko-plugin-thread-read -p noko-plugin-thread-write -p noko-plugin-thread-cli -p noko-plugin-thread-cli-reader -p noko-plugin-thread-cli-writer -p noko-thread-reader -p noko-thread-writer --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-thread-core -p noko-plugin-thread-read -p noko-plugin-thread-write -p noko-plugin-thread-cli -p noko-plugin-thread-cli-reader -p noko-plugin-thread-cli-writer -p noko-thread-reader -p noko-thread-writer --locked` -> exit 0.

- [x] All 6 Thread library crates and 2 isolated binaries implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [x] All offline tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 (implementation)
- Implemented Thread core, isolated reader and writer crates, CLI dispatch, and binaries.
- Independent offline scoped fmt and clippy passed; nextest passed 20 tests, 0 failed. Logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-08-plugin-thread/{fmt,clippy,nextest}-selfcheck-final.log`.
- Formal reviews and serial integration remain downstream.

### Session: 2026-11-29 (review revision)
- Addressed IMPL-03B-THREAD-01: parse attached and separated CLI options, reject malformed tokens, and test privacy flags, reader validation, and secret handling.
- Scoped offline fmt and clippy passed; nextest passed 24 tests with no failures. Fresh logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-08-plugin-thread/thread-01-final2-{fmt,clippy,nextest}.log`. Independent review remains pending.

### Session: 2026-12-01 (writer wire coverage)
- Exercised production writer request construction and HTTP execution through a private loopback mapping: create and publish across two CLI invocations, four token grants, encoded requests, redirect refusal, single dispatch, response limit, and CLI error redaction. Production origins remain fixed. There is no automatic create-and-publish orchestrator to exercise.
- Independent Rust 1.100 locked offline writer tests (6 passed), strict all-targets Clippy, touched-file formatting, and line limits passed (exit 0). Complete logs and exit codes: `target/phase6-threads-wire-independent/{tests,clippy,rustfmt,lines}.{log,exit}`. Live token exchange is not covered by the read-only live smoke policy.
