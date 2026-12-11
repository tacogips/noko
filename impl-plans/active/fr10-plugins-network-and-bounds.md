# Final Review 1.0: Plugins Network Guards, Timeouts, Bounded Reads, and macOS `/tmp`/`/var` Defaults Implementation Plan

**Status**: Completed
**Plan ID**: `fr10-plugins-network-and-bounds`
**Wave**: 2
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§3.2 `FR-13`; §3.3 `FR-21`; §3.4 `FR-23(c)`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Consume Wave 1 primitives (`IpGuard::validate_endpoint_ip` from `noko-httpx` and `PrivateDirOptions::platform_defaults()` from `noko-fsafe`) to fix plugin network security, timeout, bounded-read, and macOS private-dir defects:
1. **`FR-13` (`resend/core`, `webhooky/stream`)**:
   - Configure `OriginScopedPublicIpGuard` + bounded timeouts + body-read deadline/cancel in `resend/core/src/transport.rs` (limiting loopback exception strictly to the exact approved initial origin while enforcing `PublicIpGuard` on every redirected hop outside that origin and preserving `redirect_policy(&Method::GET)` credential stripping and `noko-formal-harness` `resendFollowsRedirect`).
   - Fix `webhooky/stream/src/lib.rs` IPv6 bracket handling (`[::1]`), pre-dial `PublicIpGuard` check for non-loopback origins, and timeout on WebSocket upgrade write + header read loop.
2. **`FR-21(a)(b)(c)` & `FR-23(c)` (`resend`, `web`, `anydoc`, `s3`, `wrike`, `youtube`, `google-service`, `meta-marketing`)**:
   - Bound stdin/file reads before allocation (`resend/cli-writer`, `web/cli`, `bins/noko-anydoc`), stream SHA-256 hashing in `PosixBackend::head_object` and enforce `max_object_bytes` in `PosixBackend::read`.
   - Add bounded connect/header/total timeouts in `web/core/src/transport.rs`.
   - Adopt `PrivateDirOptions::platform_defaults()` in the 5 plugin store call sites (`s3/backend-upstream`, `wrike/core/auth/file_store`, `youtube/core/store`, `google-service/admin`, `meta-marketing/core/secure_file`).
   - Add `-V` flag parity in `crates/plugins/resend/cli/src/runner.rs:62`.

### Non-Goals & Guardrails
- Do NOT edit `crates/plugins/wrike/core/src/executor.rs` (owned by Wave 1 `fr10-parity-x-wrike-plugin-lifecycle`) or `crates/plugins/apple/**` (owned by Wave 1 `fr10-plugins-apple`).
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- External network is forbidden; use synthetic loopback fixtures only.
- Keep every touched `.rs` file strictly `< 1000` lines (`crates/plugins/web/cli/src/lib.rs` is 916 lines — place bounded-read helper in `crates/plugins/web/cli/src/bounded_io.rs` if needed). Zero `std::env` in library crates.

## 2. Ownership and Dependencies

- **Depends On**: `fr10-foundation-fsafe-httpx`, `fr10-parity-x-wrike-plugin-lifecycle`
- **Dependents**: `fr10-final-review-evidence`
- **Write Paths**:
  - `impl-plans/active/fr10-plugins-network-and-bounds.md`
  - `crates/plugins/resend/core/src/transport.rs`
  - `crates/plugins/resend/core/tests/transport.rs`
  - `crates/plugins/resend/cli-writer/src/lib.rs`
  - `crates/plugins/resend/cli/src/runner.rs`
  - `crates/plugins/webhooky/stream/src/lib.rs`
  - `crates/plugins/webhooky/stream/tests/stream.rs`
  - `crates/plugins/web/core/src/transport.rs`
  - `crates/plugins/web/cli/src/rest_cli.rs`
  - `crates/plugins/web/cli/src/lib.rs`
  - `crates/plugins/web/cli/src/bounded_io.rs`
  - `bins/noko-anydoc/src/main.rs`
  - `crates/plugins/s3/backend-posix/src/backend.rs`
  - `crates/plugins/s3/backend-posix/tests/backend.rs`
  - `crates/plugins/s3/backend-upstream/src/lib.rs`
  - `crates/plugins/wrike/core/src/auth/file_store.rs`
  - `crates/plugins/youtube/core/src/store.rs`
  - `crates/plugins/google-service/admin/src/lib.rs`
  - `crates/plugins/meta-marketing/core/src/secure_file.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `FR-13` (Resend) | `resend/core/src/transport.rs`, `resend/core/tests/transport.rs` | COMPLETED |
| T2 | `FR-13` (Webhooky) | `webhooky/stream/src/lib.rs`, `webhooky/stream/tests/stream.rs` | COMPLETED |
| T3 | `FR-21(a)(b)`, `FR-23(c)` | `resend/cli-writer`, `resend/cli/runner`, `web/core/transport`, `web/cli/{rest_cli,lib,bounded_io}`, `bins/noko-anydoc`, `s3/backend-posix` | COMPLETED |
| T4 | `FR-21(c)` | `s3/backend-upstream`, `wrike/core/auth/file_store`, `youtube/core/store`, `google-service/admin`, `meta-marketing/core/secure_file` | COMPLETED |

### T1: Resend `OriginScopedPublicIpGuard` & Bounded Timeouts (`FR-13`)
- **Target**: `crates/plugins/resend/core/src/transport.rs:81-135`, `tests/transport.rs`
- **Key points & pitfalls**:
  - Implement `OriginScopedPublicIpGuard` implementing `noko_httpx::IpGuard`:
    - `validate_ip(ip)` always delegates to `PublicIpGuard.validate_ip(ip)`.
    - `validate_endpoint_ip(url, ip, port)` permits loopback ONLY if an approved loopback initial origin `(scheme == "http", approved_ip, approved_port)` was recorded from the initial URL (`http://127.0.0.1:<port>` or `http://[::1]:<port>`) AND `url.scheme() == "http"` AND the URL's literal host parses to `approved_ip` AND `ip == approved_ip` AND `port == approved_port`. Every other hop (any redirect to another loopback port, `https://127.0.0.1`, `https://169.254.169.254`, private RFC1918 IP, or DNS name resolving to non-public IP) MUST run `PublicIpGuard.validate_ip(ip)` before dialing (`HttpxError::SsrfBlocked`).
    - When initial URL is non-loopback, enforce `PublicIpGuard` on all hops.
  - Set bounded `timeout` and `header_timeout` (e.g., 30s default, overridable for fast timeout tests) in `ClientOptions` and select `read_body` against `cancel` and the remaining deadline.
  - Preserve `redirect_policy(&Method::GET)` (cross-origin HTTPS credential stripping + `noko-formal-harness` `resendFollowsRedirect`) and one-shot `execute_read_once` redirect refusal.
- **Tests (`tests/transport.rs`)**:
  - Approved loopback fixture succeeds and existing `redirect_guard_rejects_downgrade_userinfo_and_strips_origin_change` passes.
  - Synthetic GET redirect from approved loopback origin to another loopback port or `https://169.254.169.254/...` -> rejected with SSRF error BEFORE dialing second listener (assert 0 accepted connections on second listener).
  - Stalled headers/body -> aborts promptly within configured timeout.

### T2: Webhooky SSRF Guard, IPv6 Brackets, and Handshake Timeout (`FR-13`)
- **Target**: `crates/plugins/webhooky/stream/src/lib.rs:159-238`, `tests/stream.rs`
- **Key points & pitfalls**:
  - Trim surrounding `[` and `]` from IPv6 host literals before `lookup_host` and `ServerName::try_from`, and format HTTP `Host:` as `[{trimmed}]:{port}` for IPv6 (never `[[::1]]:port`).
  - For non-loopback origins, validate every resolved IP with `PublicIpGuard` before dialing the validated `SocketAddr` directly (no DNS rebinding).
  - Wrap WebSocket upgrade write + byte-by-byte header read loop (`lib.rs:228-238`) in `tokio::time::timeout(config.timeout, ...)`.
- **Tests (`tests/stream.rs`)**:
  - `http://[::1]:<port>` connects cleanly with `Host: [::1]:<port>`.
  - Non-loopback origin resolving to loopback/private IP -> refused before connecting.
  - Peer accepting TCP and withholding upgrade headers -> times out within `config.timeout`.

### T3: Bounded Plugin File/Stdin Reads, S3 Streaming Hash, `web` Core Timeouts, and Resend `-V` (`FR-21(a)(b)`, `FR-23(c)`)
- **Target**:
  - `crates/plugins/resend/cli-writer/src/lib.rs:26`, `crates/plugins/resend/cli/src/runner.rs:62`
  - `crates/plugins/web/core/src/transport.rs:73-154`, `crates/plugins/web/cli/src/{rest_cli.rs,lib.rs,bounded_io.rs}`
  - `bins/noko-anydoc/src/main.rs:12`
  - `crates/plugins/s3/backend-posix/src/backend.rs:120-122, 221`, `tests/backend.rs`
- **Key points & pitfalls**:
  - Use `std::io::Read::take(limit + 1)` (rejecting `bytes.len() > limit`) before allocation in `resend/cli-writer`, `web/cli` (put shared helper in `bounded_io.rs` so `web/cli/src/lib.rs` stays `< 1000` lines), and `bins/noko-anydoc`.
  - In `PosixBackend::head_object` (`backend.rs:120-122`), stream the file in 64 KiB chunks into `ring::digest::Context::new(&SHA256)` instead of loading the entire object into memory; enforce `max_object_bytes` on `PosixBackend::read` (`:221`) before allocating.
  - In `crates/plugins/web/core/src/transport.rs:73-154`, add bounded connect, header, and total request timeouts (30s default, configurable for tests).
  - Accept `"-V"` alongside `"--version"` in `crates/plugins/resend/cli/src/runner.rs:62`.
- **Tests**:
  - Oversized stdin/file rejection tests; streaming `PosixBackend::head_object` ETag parity + oversized `read` rejection; slow-peer timeout test for `web/core/src/transport.rs`; `-V` parity test for `resend/cli`.

### T4: Adopt `PrivateDirOptions::platform_defaults()` in Five Plugin Stores (`FR-21(c)`)
- **Target**:
  - `crates/plugins/s3/backend-upstream/src/lib.rs:60-64`
  - `crates/plugins/wrike/core/src/auth/file_store.rs:57`
  - `crates/plugins/youtube/core/src/store.rs:49`
  - `crates/plugins/google-service/admin/src/lib.rs:166`
  - `crates/plugins/meta-marketing/core/src/secure_file.rs:37`
- **Key points & pitfalls**:
  - Replace `&PrivateDirOptions::default()` with `&PrivateDirOptions::platform_defaults()` at each of the five call sites so macOS `/tmp` and `/var` root symlinks are admitted cleanly without relaxing ownership or mode enforcement.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-plugins-network-and-bounds.log`:
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-plugin-resend-core --test transport -p noko-plugin-webhooky-stream --test stream -p noko-plugin-s3-backend-posix --test backend -p noko-plugin-s3-backend-upstream --test upstream` -> must exit `0` (offline integration tests without live targets `webhooky_live`/`s3_live`).
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline --lib -p noko-plugin-resend-cli-writer -p noko-plugin-web-core -p noko-plugin-web-cli -p noko-plugin-wrike-core -p noko-plugin-youtube-core -p noko-plugin-gservice-admin -p noko-plugin-meta-core` -> must exit `0` (unit tests for library crates, excluding `wrike_live`).
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-plugin-resend-cli -p noko-anydoc` -> must exit `0` (executes `noko-plugin-resend-cli` `--lib`/`--test runner` and binary-only `noko-anydoc` bin/`cli`/`usage_exit` tests).
- `wc -l crates/plugins/web/cli/src/lib.rs crates/plugins/web/cli/src/bounded_io.rs` -> every file `< 1000` lines.
- `mise exec -- rustfmt --edition 2024 --check crates/plugins/resend/core/src/transport.rs crates/plugins/resend/core/tests/transport.rs crates/plugins/resend/cli-writer/src/lib.rs crates/plugins/resend/cli/src/runner.rs crates/plugins/webhooky/stream/src/lib.rs crates/plugins/webhooky/stream/tests/stream.rs crates/plugins/web/core/src/transport.rs crates/plugins/web/cli/src/rest_cli.rs crates/plugins/web/cli/src/lib.rs crates/plugins/web/cli/src/bounded_io.rs bins/noko-anydoc/src/main.rs crates/plugins/s3/backend-posix/src/backend.rs crates/plugins/s3/backend-posix/tests/backend.rs crates/plugins/s3/backend-upstream/src/lib.rs crates/plugins/wrike/core/src/auth/file_store.rs crates/plugins/youtube/core/src/store.rs crates/plugins/google-service/admin/src/lib.rs crates/plugins/meta-marketing/core/src/secure_file.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**: Added `--edition 2024` to standalone `rustfmt --check` matching workspace `Cargo.toml` (`edition = "2024"`), and confirmed that standard Cargo compiler outputs in gitignored `target/` (with `CARGO_TARGET_DIR` and `CARGO_BUILD_BUILD_DIR` unset and `artifactRoots: []`) are authorized runtime outputs outside tracked plan paths.

## 5. Completion Criteria

- [x] `T1`..`T4` implemented with green-after regression tests (red-before optional per D-FINAL-REVIEW-REDBEFORE-2).
- [x] All touched `.rs` files `< 1000` lines; no new library environment reads; no external network access.
- [x] Focused nextest, package formatting checks, and strict clippy exit `0`; logs recorded under `target/IMPL-07/evidence/FR10-NETB/`.
- [x] Progress log updated below.

## 6. Progress Log

- 2026-12-11: Implemented T1–T4 with origin-scoped network guards, bounded deadlines and input, streaming S3 hashing, platform private-directory defaults, and version flag parity. Focused integration, library and CLI suites, strict clippy, package formatting and line-count checks passed. The CLI run skipped two tests under the configured nextest profile. The S3 binary received a mechanical out-of-set change to pass its configured limit.
- Red-before was omitted under D-FINAL-REVIEW-REDBEFORE-2. `redirects_cannot_dial_other_loopback_origins`, `other_loopback_literals_are_not_approved`, and `guard_only_permits_the_exact_approved_origin` pin unauthorized loopback redirects and exceptions. `stalled_headers_and_body_obey_deadline` pins unbounded Resend response waits. `stalled_upgrade_is_bounded_for_stream` pins unbounded WebSocket upgrades; `non_literal_loopback_is_rejected_before_dial` pins DNS-based SSRF; `ipv6_literal_uses_single_host_brackets` pins malformed IPv6 hosts. `oversized_csv_is_rejected_before_upload`, `rejects_file_over_limit`, and `rejects_oversized_workflow_stdin` pin unbounded input allocation. `head_streams_large_objects_and_read_respects_limit` pins S3 unbounded reads and hashing parity. `stalled_response_headers_time_out` pins unbounded web requests. `short_version_matches_long_version` pins Resend version flag parity.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.

- Verification: `integration-retest.log` (41 passed), `unit-retest.log` (114 passed), `cli-test.log` (40 passed, 2 skipped), `clippy-retry2.log`, `fmt-recheck.log`, and `line-count.log` all end in `EXIT_STATUS=0` under `target/IMPL-07/evidence/FR10-NETB/`. Two initial clippy findings were corrected and the affected suites rerun.
