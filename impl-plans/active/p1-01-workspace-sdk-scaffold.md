# IMPL-01 Wave 1: Phase 1 SDK Workspace Wiring and Crate Scaffold

**Plan ID**: `p1-01-workspace-sdk-scaffold`
**Status**: In Progress (implementation complete; review pending)
**Parent Umbrellas**: `impl-plans/active/p1-acp-protocol.md`, `impl-plans/active/p1-gatewaykit-graphql.md`, `impl-plans/active/p1-oauth-googleauth.md`
**Depends On**: None
**Design Reference**: `design-docs/specs/architecture.md` (§§1.1, 2, 3.2, 7.1–7.2); `design-docs/specs/dependencies.md` (§§1, 2.3); `design-docs/specs/design-aiagents-acp.md` (§§1.1, 8.1–8.2); `design-docs/specs/decisions.md` (`D1`–`D21`)

---

## 1. Intent, Context, and Ownership

Wire the four Phase 1 SDK crates (`crates/sdk/noko-acp`, `crates/sdk/noko-tool-kit`, `crates/sdk/noko-oauth`, `crates/sdk/noko-google-auth`) into the root Cargo workspace, promote only already-locked offline-cached crates into `[workspace.dependencies]`, pre-scaffold each crate's final `Cargo.toml` manifest and minimal compiling `src/lib.rs` stub, and update `Cargo.lock` strictly offline (`CARGO_NET_OFFLINE=true`). Pre-freezing all manifests and `Cargo.lock` in Wave 1 eliminates manifest/lockfile contention so Waves 2–4 implement each crate with 100% disjoint `writePaths` under `--locked`.

The project owner explicitly authorized `IMPL-01` Rust production implementation while `GATE-0`, `W8-REC-06`, and Phase 0 Part B (`noko-procrun`) remain tracked separately.

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/sdk/noko-acp/Cargo.toml`, `crates/sdk/noko-acp/src/lib.rs`, `crates/sdk/noko-tool-kit/Cargo.toml`, `crates/sdk/noko-tool-kit/src/lib.rs`, `crates/sdk/noko-oauth/Cargo.toml`, `crates/sdk/noko-oauth/src/lib.rs`, `crates/sdk/noko-google-auth/Cargo.toml`, `crates/sdk/noko-google-auth/src/lib.rs`, `impl-plans/active/p1-01-workspace-sdk-scaffold.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT implement production business logic for any of the four SDK crates here; create only their `Cargo.toml` manifests and minimal compiling `src/lib.rs` stubs (`//! Phase 1 SDK crate stub.`).
- Do NOT alter or remove `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.package]`, `[workspace.lints]`, or the transitional root `[package]` (`noko`) in root `Cargo.toml`.
- Do NOT introduce uncached crates (`async-trait`, `secrecy`, `sha2`, `zeroize_derive`, `async-graphql`) or access the network when updating `Cargo.lock`.
- Do NOT edit `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, `crates/foundation/*`, `crates/tooling/*`, or read-only repos (`/Users/taco/gits/tacogips/vemna`, `/Users/taco/gits/tacogips/riela`).
- Do NOT use `"gateway"` in package descriptions or user-facing strings (`D12`).

---

## 2. Repository Patterns to Follow

- Workspace layout, profiles, lints, and pinned dependency syntax: `Cargo.toml:1-90`.
- Regular workspace crate manifest inheriting lints and package metadata: `crates/foundation/noko-clock/Cargo.toml:1-17`, `crates/foundation/noko-httpx/Cargo.toml:1-35`.
- Unix-gated `rustix` dependency syntax: `crates/foundation/noko-fsafe/Cargo.toml:19-21`.
- Workspace boundary rules verified against live metadata: `crates/tooling/noko-archtest/src/rules.rs:24-153` and `crates/tooling/noko-archtest/tests/boundaries.rs:24-32`.

---

## 3. Deliverables and Contracts

### 3.1 Root `Cargo.toml` and Offline `Cargo.lock`

Update `Cargo.toml`:
- `[workspace] members`: `["crates/foundation/*", "crates/sdk/*", "crates/tooling/*"]`.
- `[workspace] default-members`: retain `"."`, all 7 Phase 0 foundation crates, and `crates/tooling/noko-archtest`, and add:
  - `"crates/sdk/noko-acp"`
  - `"crates/sdk/noko-tool-kit"`
  - `"crates/sdk/noko-oauth"`
  - `"crates/sdk/noko-google-auth"`
- `[workspace.dependencies]` additions (alphabetical order, exact versions already present in `Cargo.lock` and offline `CARGO_HOME`):
  - `base64 = { version = "=0.22.1" }`
  - `rand = { version = "=0.9.5" }`
  - `rand_core = { version = "=0.9.5", features = ["os_rng"] }`
  - `regex = { version = "=1.13.2" }`
  - `ring = { version = "=0.17.14" }`
  - `zeroize = { version = "=1.9.2" }`
- Keep `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.package]`, `[workspace.lints]`, and `[package]` verbatim.
- Regenerate `Cargo.lock` strictly offline (`CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check --workspace --all-targets`) so only the 4 workspace member entries (and existing locked crate edges) are added with zero network fetches.

### 3.2 Pre-Scaffolded Member Manifests and Stubs

Every member manifest inherits `version.workspace = true`, `edition.workspace = true`, `rust-version.workspace = true`, `license.workspace = true`, `repository.workspace = true`, and `[lints] workspace = true` (giving `unsafe_code = "forbid"` and `clippy::all = "deny"`).

1. `crates/sdk/noko-acp/Cargo.toml` + `src/lib.rs`:
   - `[dependencies]`: `base64`, `serde` (`features = ["derive"]`), `serde_json`, `thiserror`, `tokio` (`features = ["io-util", "macros", "rt", "sync", "time"]`), `tokio-util`.
   - `[dev-dependencies]`: `proptest`, `tokio` (`features = ["macros", "rt-multi-thread"]`).
2. `crates/sdk/noko-tool-kit/Cargo.toml` + `src/lib.rs`:
   - `[dependencies]`: `regex`, `serde` (`features = ["derive"]`), `serde_json`, `thiserror`, `tokio` (`features = ["io-util", "macros", "rt", "sync"]`), `tokio-util`.
   - `[dev-dependencies]`: `proptest`, `tokio` (`features = ["macros", "rt-multi-thread"]`).
3. `crates/sdk/noko-oauth/Cargo.toml` + `src/lib.rs`:
   - `[dependencies]`: `noko-clock = { path = "../../foundation/noko-clock" }`, `noko-httpx = { path = "../../foundation/noko-httpx" }`, `noko-redact = { path = "../../foundation/noko-redact" }`, `noko-tool-kit = { path = "../noko-tool-kit" }`, `base64`, `bytes`, `http`, `rand_core`, `ring`, `serde` (`features = ["derive"]`), `serde_json`, `thiserror`, `tokio` (`features = ["io-util", "macros", "net", "process", "rt", "sync", "time"]`), `tokio-util`, `url`, `zeroize`.
   - `[dev-dependencies]`: `chrono`, `proptest`, `rand`, `tokio` (`features = ["macros", "rt-multi-thread"]`), `wiremock`.
4. `crates/sdk/noko-google-auth/Cargo.toml` + `src/lib.rs`:
   - `[dependencies]`: `noko-clock = { path = "../../foundation/noko-clock" }`, `noko-flock = { path = "../../foundation/noko-flock" }`, `noko-fsafe = { path = "../../foundation/noko-fsafe" }`, `noko-httpx = { path = "../../foundation/noko-httpx" }`, `noko-oauth = { path = "../noko-oauth" }`, `noko-redact = { path = "../../foundation/noko-redact" }`, `noko-tool-kit = { path = "../noko-tool-kit" }`, `bytes`, `chrono`, `http`, `serde` (`features = ["derive"]`), `serde_json`, `thiserror`, `tokio` (`features = ["io-util", "macros", "net", "process", "rt", "sync", "time"]`), `tokio-util`, `url`, `uuid` (`features = ["v4"]`).
   - `[target.'cfg(unix)'.dependencies]`: `rustix = { workspace = true, features = ["fs", "process"] }`.
   - `[dev-dependencies]`: `proptest`, `tempfile`, `tokio` (`features = ["macros", "rt-multi-thread"]`), `wiremock`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Do NOT enable `zeroize`'s `derive` feature (`zeroize_derive` is not in `Cargo.lock` or offline cache); default `zeroize` already provides `zeroize::Zeroizing<String>`.
  - `rand_core` MUST enable `features = ["os_rng"]` so `rand_core::OsRng` compiles offline against already-locked `getrandom 0.3.4`.
  - None of the 4 SDK crates are in `noko-archtest`'s 5-crate bridge allowlist; all 4 MUST inherit `[lints] workspace = true` (`unsafe_code = "forbid"`).
  - Verify `CARGO_NET_OFFLINE=true` succeeds before and after locking `Cargo.lock` so no uncached crate was pulled.
  - Because `noko-acp`, `noko-tool-kit`, `noko-oauth`, and `noko-google-auth` are stubs in Wave 1, Rust 1.100 may emit non-fatal `cargo::unused_dependencies` warnings on stub manifests; confirm `clippy -- -D warnings` still exits `0`.
- **Verification cases (situation -> expected)**:
  - `CARGO_NET_OFFLINE=true cargo check --workspace --all-targets --locked` -> exits `0` with all 4 new SDK crates compiled cleanly from offline cache.
  - `cargo nextest run -p noko-archtest --locked` -> `live_workspace` passes with 0 violations across all 7 rules including the 4 new `crates/sdk/*` members.
  - `git diff Cargo.toml` -> `[profile.dev]`, `[profile.dev.package."*"]`, and `[profile.release]` are completely untouched.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked` -> proves offline lockfile integrity and all 4 SDK manifests compile.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-acp -p noko-tool-kit -p noko-oauth -p noko-google-auth -- --check` -> proves stub formatting is clean.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-acp -p noko-tool-kit -p noko-oauth -p noko-google-auth --all-targets --locked -- -D warnings` -> proves zero clippy warnings on new SDK stubs.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked` -> proves live workspace boundaries pass with all 4 SDK crates registered.

### Completion Criteria

- [x] Root `Cargo.toml` wires `"crates/sdk/*"`, adds all 4 crates to `default-members`, promotes the 6 already-locked crates to `[workspace.dependencies]`, and preserves build profiles verbatim.
- [x] All 4 `crates/sdk/*/Cargo.toml` manifests and compiling `src/lib.rs` stubs exist and inherit `[lints] workspace = true`.
- [x] `Cargo.lock` updated strictly offline and verified with `--locked`.
- [x] All 4 verification commands above exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-28
- **Status**: Planned (Wave 1 child plan authored for `IMPL-01`).
- **Notes**: Ready for execution.

### Session: 2026-11-28 — Implementation
- **Status**: Scaffold implemented; formal review pending.
- **Notes**: Added the four SDK workspace manifests and stubs, preserved existing profiles and package metadata, and resolved the lockfile offline. The four required checks passed; the architecture suite ran 12 tests with no failures. Stub dependency warnings are expected until downstream implementation.
