# Final Review 1.0: Foundation (`noko-fsafe`, `noko-httpx`, `noko-pkg`) Implementation Plan

**Status**: In Progress
**Plan ID**: `fr10-foundation-fsafe-httpx`
**Wave**: 1
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§3.2 `FR-12`, `FR-13`; §3.3 `FR-19`, `FR-21`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Provide the shared foundation and package-catalog primitives required by Wave 2 plugin and CLI plans:
1. **`FR-19(a)` & `FR-21(c)` (`noko-fsafe`)**: Fix concurrent `EEXIST` races in `ensure_private_dir` and expose a shared `PrivateDirOptions::platform_defaults()` helper allowing root-owned `/tmp` and `/var` symlinks on macOS (`#[cfg(target_os = "macos")]`) while remaining empty on non-macOS.
2. **`FR-12` (`noko-httpx` & `noko-pkg`)**: Enforce overall timeout and `CancellationToken` cancellation during body reads in `HttpxClient::post_json` and `PluginCatalog::index`.
3. **`FR-13` foundation hook (`noko-httpx`)**: Extend `IpGuard` with a backwards-compatible per-hop endpoint validator `validate_endpoint_ip` called on every hop in `HttpxClient::send_one` before dialing.

### Non-Goals & Guardrails
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- Do NOT read `std::env` in any library crate (`noko-archtest`).
- Do NOT break Linux compilation (`#[cfg(target_os = "macos")]` must compile cleanly on Linux).
- Do NOT touch plugin crates here (Wave 2 `fr10-plugins-network-and-bounds` consumes `platform_defaults()` and `validate_endpoint_ip`).
- Keep every touched `.rs` file strictly `< 1000` lines.

## 2. Ownership and Dependencies

- **Depends On**: None (Wave 1)
- **Dependents**: `fr10-plugins-network-and-bounds`, `fr10-cli-serve-and-auth`, `fr10-cli-commands-specialist-tui`
- **Write Paths**:
  - `impl-plans/active/fr10-foundation-fsafe-httpx.md`
  - `crates/foundation/noko-fsafe/src/private.rs`
  - `crates/foundation/noko-fsafe/tests/fsafe_security.rs`
  - `crates/foundation/noko-httpx/src/ssrf.rs`
  - `crates/foundation/noko-httpx/src/client.rs`
  - `crates/foundation/noko-httpx/src/json_post.rs`
  - `crates/foundation/noko-httpx/tests/json_post.rs`
  - `crates/core/noko-pkg/src/plugin_catalog.rs`
  - `crates/core/noko-pkg/tests/registry_index.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `FR-19(a)`, `FR-21(c)` | `crates/foundation/noko-fsafe/src/private.rs`, `tests/fsafe_security.rs` | IN_PROGRESS |
| T2 | `FR-13` hook | `crates/foundation/noko-httpx/src/ssrf.rs`, `crates/foundation/noko-httpx/src/client.rs` | IN_PROGRESS |
| T3 | `FR-12` | `crates/foundation/noko-httpx/src/json_post.rs`, `tests/json_post.rs` | IN_PROGRESS |
| T4 | `FR-12` | `crates/core/noko-pkg/src/plugin_catalog.rs`, `tests/registry_index.rs` | IN_PROGRESS |

### T1: `noko-fsafe` Concurrent `EEXIST` Recovery and `platform_defaults()`
- **Target**: `crates/foundation/noko-fsafe/src/private.rs:1-80`
- **Contract**:
```rust
impl PrivateDirOptions {
    #[must_use]
    pub fn platform_defaults() -> Self;
}
```
- **Imitate**: Existing `PrivateDirOptions` builder and `walk_private` (`crates/foundation/noko-fsafe/src/private.rs:33-55`).
- **Key points & pitfalls**:
  - In `walk_private`, handle `Errno::EXIST` from `mkdirat` by falling through to `statat(SYMLINK_NOFOLLOW)` + `open_dir` + `check_owner_policy` — never bypass `SYMLINK_NOFOLLOW` or ownership/mode checks on `EXIST` (a racing symlink or regular file MUST still fail closed).
  - `PrivateDirOptions::platform_defaults()` reuses/delegates to the existing private `system_links()` helper in `private.rs:144-155` (populating `allow_root_owned_symlinks` with `["/var", "/tmp"]` under `#[cfg(target_os = "macos")]` and `Self::default()` under `#[cfg(not(target_os = "macos"))]`).
- **Tests (`tests/fsafe_security.rs`)**:
  - Multi-threaded barrier test calling `ensure_private_dir` concurrently on the same nested path -> all threads return `Ok`; racing symlink/file at the same leaf -> returns `Err`.
  - macOS test creating a private dir under `/tmp/...` with `PrivateDirOptions::platform_defaults()` -> succeeds.

### T2: `noko-httpx` Per-Hop `IpGuard::validate_endpoint_ip`
- **Target**: `crates/foundation/noko-httpx/src/ssrf.rs:4-6`, `crates/foundation/noko-httpx/src/client.rs:200-210`
- **Contract**:
```rust
pub trait IpGuard: Send + Sync {
    fn validate_ip(&self, ip: IpAddr) -> Result<(), HttpxError>;
    fn validate_endpoint_ip(&self, _url: &url::Url, ip: IpAddr, _port: u16) -> Result<(), HttpxError> {
        self.validate_ip(ip)
    }
}
```
- **Key points & pitfalls**:
  - Keep the default method backwards-compatible so all existing `IpGuard` implementations (`PublicIpGuard`, test guards) continue compiling untouched.
  - In `HttpxClient::send_one` (`client.rs:202-206`), invoke `guard.validate_endpoint_ip(&url, addr.ip(), addr.port())?` on **every** resolved candidate address on **every** hop (initial request and every redirect hop) BEFORE dialing.
- **Tests**: Unit test in `ssrf.rs` or `client.rs` verifying a custom `IpGuard` overriding `validate_endpoint_ip` receives the redirect hop's `(url, ip, port)` and blocks before dialing.

### T3: `HttpxClient::post_json` Bounded Body Timeout & Cancellation
- **Target**: `crates/foundation/noko-httpx/src/json_post.rs:47-69`, `tests/json_post.rs`
- **Imitate**: Deadline computation and `tokio::select!` in `crates/foundation/noko-httpx/src/client.rs`.
- **Key points & pitfalls**:
  - Compute `deadline = self.options.timeout.map(|d| tokio::time::Instant::now() + d)` at entry of `post_json` (before header + body), so total request time (headers + body) is bounded by `self.options.timeout`.
  - Select `read_body(...)` against `cancel.cancelled()` (returning `HttpxError::Cancelled`) and `timeout_at(deadline, ...)` when `deadline.is_some()` (returning `HttpxError::Transport`, matching `crates/foundation/noko-httpx/src/client.rs:344-355` using `DispatchTracker`/`Elapsed` or `io::ErrorKind::TimedOut`; do NOT add new variants to `pub enum HttpxError`).
- **Tests (`tests/json_post.rs`)**:
  - Loopback server sends `200 OK` + `Content-Length: 100` then stalls body -> `post_json` with short timeout returns `HttpxError::Transport` promptly; with `cancel.cancel()` returns `HttpxError::Cancelled` promptly.

### T4: `PluginCatalog::index` Bounded Body Timeout & Cancellation
- **Target**: `crates/core/noko-pkg/src/plugin_catalog.rs:44-61`, `tests/registry_index.rs`
- **Key points & pitfalls**:
  - Compute `deadline` at entry from the catalog client's timeout option and select `read_body(...)` against `cancel.cancelled()` and `timeout_at(deadline, ...)`, mapping cancellation and timeout to explicit `PluginCatalog` error variants/strings without hanging.
- **Tests (`tests/registry_index.rs`)**:
  - Loopback server sends `200 OK` + `Content-Length: 100` then stalls body -> `PluginCatalog::index` aborts promptly on (a) timeout expiry and (b) `cancel.cancel()`.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-foundation-fsafe-httpx.log`:
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-fsafe -p noko-httpx -p noko-pkg --test fsafe_security --test json_post --test httpx_conformance --test registry_index` -> must exit `0` with all new integration regressions passing.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-httpx --lib` -> must exit `0` with T2's `validate_endpoint_ip` unit test executing and passing.
- `mise exec -- rustfmt --edition 2024 --check crates/foundation/noko-fsafe/src/private.rs crates/foundation/noko-fsafe/tests/fsafe_security.rs crates/foundation/noko-httpx/src/ssrf.rs crates/foundation/noko-httpx/src/client.rs crates/foundation/noko-httpx/src/json_post.rs crates/foundation/noko-httpx/tests/json_post.rs crates/core/noko-pkg/src/plugin_catalog.rs crates/core/noko-pkg/tests/registry_index.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**: Amended the scoped standalone `rustfmt` verification command to include `--edition 2024` matching workspace `Cargo.toml` (`edition = "2024"`). Do NOT create or modify `rustfmt.toml`, `Cargo.toml`, or the dispatch manifest.
- **Resume**: Rerun the amended `--edition 2024` `rustfmt` gate and focused `nextest` checks on current source, preserving existing T1–T4 edits.

## 5. Completion Criteria

- [ ] `T1`..`T4` implemented with red-before/green-after regression tests.
- [ ] All touched `.rs` files remain `< 1000` lines; zero `std::env` in library crates.
- [ ] Focused `nextest` and `rustfmt --check` exit `0` and logs recorded under `target/IMPL-07/evidence/FINAL-REVIEW/`.
- [x] Progress log updated below (edit this plan file only).

## 6. Progress Log

- 2026-12-10: Implemented T1–T4 and added focused regressions. JSON body regression red evidence: `tmp/fr10-noko-1-0-final-review/fr10-foundation-fsafe-httpx/red-json.log` (exit 100); controlled post-implementation negative mutations reproduced the T1, T2 and T4 regressions (logs `red-fsafe-mutation.log`, `red-endpoint-mutation.log`, and `red-catalog-mutation.log` in the same evidence directory); pre-fix runs for these remain outstanding. The exact rustfmt command defaults to edition 2015 and fails on async syntax; the same check with `--edition 2024` passes. Final focused integration and HTTPX library suites passed 51/51 and 3/3, respectively; exact rustfmt remains failed (exit 1), and the edition-2024 equivalent passed. Complete combined log: `target/IMPL-07/evidence/FINAL-REVIEW/fr10-foundation-fsafe-httpx.log`. Formal review remains pending.

- 2026-12-10 continuation: The exact standalone rustfmt gate requires an edition configuration absent from the repository; `Cargo.toml` specifies edition 2024. Resume after the dispatch command is amended with `--edition 2024` or an edition-configuring `rustfmt.toml` is authorized. Mutation logs reproduce failures but omit exact commands and mutated-source hashes, so original pre-fix evidence remains unproven.
