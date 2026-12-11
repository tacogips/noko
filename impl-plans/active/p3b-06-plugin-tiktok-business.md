# IMPL-03B Wave 4: TikTok Business Official Plugin (`crates/plugins/tiktok-business`, `bins/noko-tiktok-business-{reader,writer}`)

**Plan ID**: `p3b-06-plugin-tiktok-business`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p3-plugin-meta-tiktok.md`
**Depends On**: `p3b-02b-scaffold-web-storage-apple`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.2–§1.4, §2.4, §7.2(1), §8 W4-D21-05); `formal/NokoSpec/Plugins/SocialWebApple/SocialTierPolicy.lean`

---

## 1. Intent, Context, and Non-Goals

Implement the TikTok Business official plugin (`noko-plugin-tiktok-{core,read,write,cli-reader,cli-writer}`) and compile-time tier-isolated binaries (`bins/noko-tiktok-business-reader`, `bins/noko-tiktok-business-writer`) with deterministic 7-priority timeout-first retry classification, native redacted `(data, request_id)` propagation, verbatim + URL-escaped credential scrubbing, duplicate-key JSON scanning, `noko-fsafe` report-file reading, and strict writer check order.

**Non-Goals**:
- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any other plugin/foundation crate.
- Do NOT make live calls to `business-api.tiktok.com` unless `NOKO_TEST_LIVE_TIKTOK=1`.

### Write Ownership

- **writePaths**: `crates/plugins/tiktok-business/noko-plugin.toml`, `crates/plugins/tiktok-business/core/src`, `crates/plugins/tiktok-business/core/tests`, `crates/plugins/tiktok-business/read/src`, `crates/plugins/tiktok-business/read/tests`, `crates/plugins/tiktok-business/write/src`, `crates/plugins/tiktok-business/write/tests`, `crates/plugins/tiktok-business/cli-reader/src`, `crates/plugins/tiktok-business/cli-reader/tests`, `crates/plugins/tiktok-business/cli-writer/src`, `crates/plugins/tiktok-business/cli-writer/tests`, `bins/noko-tiktok-business-reader/src`, `bins/noko-tiktok-business-writer/src`, `impl-plans/active/p3b-06-plugin-tiktok-business.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/notion/{core,read,write,cli}/src` and `bins/noko-notion-reader/src/main.rs`.

1. **`crates/plugins/tiktok-business/core/src/`**:
   - `error.rs`: exit 2 (`InvalidArgument`, `InvalidConfiguration`, `UnauthorizedOperation`), exit 3 (`MissingCredential`), exit 4 (`TransportFailure`, `ResponseTooLarge`, `InvalidResponse`, `ProviderFailure`).
   - `redact.rs`: `Zeroizing<String>` credentials; scrub BOTH verbatim and URL-encoded (`form_urlencoded` / percent-encoded) invocation credentials across error messages, response bodies, AND success/error `request_id` (W4-D21-05).
   - `json.rs` + `profile.rs` + `fs.rs`: token-level `verify_no_duplicate_keys` and `require_object_keys`; schema v1 profile loader (`--config` > `TIKTOK_BUSINESS_GATEWAY_CONFIG` > `$HOME/.config/tiktok-business-gateway/profiles.json` via `EnvMap`, canonical conflict fail-closed); `noko-fsafe` secure file read (`O_NOFOLLOW`, owner == euid, `mode & 0o022 == 0`, 65,536-byte cap, before/after `fstat` TOCTOU verification).
   - `retry.rs`: exact 7-priority classification (`MaxAttempts = 3`, backoff `200ms * 2^(attempt-1)`):
     1. `(StageNone, CauseBadUrl)` -> `PreDispatchPermanent` (no retry)
     2. **`CauseTimeout` at ANY stage (including `StageDNS`, `StageConnect`)** -> `UnknownTransient` (**NO write retry**, read retry OK; maps to `SocialTierPolicy.tiktok_timeout_never_retries_write`)
     3. `CauseOffline` -> `PreDispatchTransient` (read + write retry)
     4. `StageDNS` (excluding timeout) -> `PreDispatchTransient` (read + write retry)
     5. `(StageConnect, CauseConnectionRefused)` -> `PreDispatchTransient` (read + write retry)
     6. `CauseReset` at `RequestWriting | ResponseReading` -> `UnknownTransient` (read only)
     7. All other (`StageTLS` included) -> `UnknownPermanent` (no retry)
     HTTP 408/429/5xx retry ONLY in `SafeRead`; `Write` NEVER retries after any HTTP response or any `Unknown`-phase failure; provider throttle codes never retry.
   - `http.rs`: origin pinned to `https://business-api.tiktok.com/open_api/v1.3/`, no env proxies/cookies, `RefuseRedirects`, 8 MiB streaming cap, 30s request / 45s total deadline (loopback HTTP test-only), `TikTokExecutor` returning `Result<(TikTokData, RequestId), TikTokError>` directly (W4-D21-05).
2. **`read` + `cli-reader` + `bins/noko-tiktok-business-reader`**:
   - 6 GET operations (`advertisers.list`, `advertisers.get`, `campaigns.list`, `adgroups.list`, `ads.list`, `reports.integrated`), pagination bounds, report date-range validator (end date <= today via injected `noko-clock::Clock`, inclusive range <= 31 days).
3. **`write` + `cli-writer` + `bins/noko-tiktok-business-writer`**:
   - 3 POST operations (`campaigns.status.update`, `adgroups.status.update`, `ads.status.update`); strict check order `capability -> operation allowlist -> advertiser allowlist -> resource family (MANUAL only) -> credential resolution -> transport`; single resource per call; `--confirm-status == --status` (`SocialTierPolicy.confirm_gates_fail_closed`); `allow_partial_success = false` on `adgroups.status.update`.

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Never evaluate `StageDNS` or `StageConnect` before `CauseTimeout` — timeout MUST precede DNS/connect so write mode executes strictly 1 attempt. Never skip `verify_no_duplicate_keys` on profile or report JSON.
- **Required Tests** (mapping 1:1 to `SocialTierPolicy.lean` + `proptest`):
  - `(StageDNS, CauseTimeout)` and `(StageConnect, CauseTimeout)` in `Write` mode -> `UnknownTransient`, strictly 1 attempt (`tiktok_timeout_never_retries_write`).
  - `(StageDNS, CauseOther)` and `(StageConnect, CauseConnectionRefused)` in `Write` mode -> `PreDispatchTransient`, retries up to 3.
  - Verbatim and URL-escaped credential inside provider error and `request_id` -> scrubbed in both success and error envelopes.
  - Missing/mismatched `--confirm-status` or non-`MANUAL` resource family -> rejected before credential resolution and transport (`confirm_gates_fail_closed`).
  - `adgroups.status.update` payload -> contains `allow_partial_success: false`.
  - Report date range > 31 days or end date > injected `Clock` today -> rejected before HTTP; file mode `0666` or > 65,536 bytes -> rejected.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-tiktok-core -p noko-plugin-tiktok-read -p noko-plugin-tiktok-write -p noko-plugin-tiktok-cli-reader -p noko-plugin-tiktok-cli-writer -p noko-tiktok-business-reader -p noko-tiktok-business-writer -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-tiktok-core -p noko-plugin-tiktok-read -p noko-plugin-tiktok-write -p noko-plugin-tiktok-cli-reader -p noko-plugin-tiktok-cli-writer -p noko-tiktok-business-reader -p noko-tiktok-business-writer --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-tiktok-core -p noko-plugin-tiktok-read -p noko-plugin-tiktok-write -p noko-plugin-tiktok-cli-reader -p noko-plugin-tiktok-cli-writer -p noko-tiktok-business-reader -p noko-tiktok-business-writer --locked` -> exit 0.

- [x] All 5 TikTok library crates and 2 isolated binaries implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [x] All offline/proptest tests and verification commands pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B` Wave 4.

### Session: 2026-11-29 — implementation
- Implemented the TikTok core, reader, writer, tier-specific CLIs and binaries, with offline retry, redaction, file, profile, authorization and transport coverage.
- Package-scoped offline formatting and locked clippy passed; locked nextest passed 16 tests. Complete logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-06-plugin-tiktok-business/independent-final-{fmt,clippy,nextest}.log`.
- Formal integrity, adversarial and integration reviews remain downstream.

### Session: 2026-11-29 — test-integrity revisions
- Corrected fail-closed transport and injected clock/executor wiring, HTTPS dispatch classification and timeout precedence; added offline CLI, transport, profile, retry and writer property regression coverage.
- Scoped offline formatting and locked clippy passed; locked nextest passed 29 tests. Complete logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-06-plugin-tiktok-business/review-revision-final-{fmt,clippy,nextest}.log`. Independent review of the revisions remains pending.

### Session: 2026-11-29 — adversarial review revision
- Addressed IMPL-03B-P3B06-ADV-01: response-body failures retry only safe reads; offline tests cover timeout, reset, network unreachable and host unreachable with distinct GET/POST hit counts.
- Focused core tests passed 21/21 and core clippy passed. Final scoped verification logs: `tmp/impl-03b-p3b-plugins-social-web-apple/p3b-06-plugin-tiktok-business/adv01-final-{fmt,clippy,nextest}.log`. Independent re-review remains pending.

### Session: 2026-12-03 — P11-REST-TIKTOK-PIN
- Confirmed D-P11-REST-TIKTOK-SCOPE: the reader catalog contains exactly the six planned GET operations, and the writer catalog contains exactly the three planned status-update POST operations. Integration tests also check that other writer operation names are rejected before credential resolution.
- Focused locked offline nextest passed 3 tests; strict clippy and package-scoped formatting checks passed. Complete logs with exit statuses: `target/IMPL-07/evidence/P11-REST-TIKTOK-PIN/{nextest,clippy,fmt}.log`.
