# IMPL-00A Wave 1: Workspace Scaffold, noko-buildinfo, and noko-clock

**Plan ID**: `p0-01-workspace-buildinfo-clock`
**Status**: Completed (Wave 1 — Accepted in IMPL-00A)
**Parent Umbrella**: `impl-plans/active/p0-foundation-workspace.md`
**Depends On**: None
**Design Reference**: `design-docs/specs/architecture.md` (§§1.2, 2, 3.1, 3.8, 7.1–7.2); `design-docs/specs/dependencies.md` (§§1–2); `design-docs/specs/decisions.md` (`D12`, `D14`, `D15`, `D19`)

---

## 1. Intent, Context, and Ownership

Convert root `Cargo.toml` into the Phase 0 Rust edition 2024 Cargo workspace (preserving fast dev/release profiles and the transitional root `noko` package), add root `VERSION` (`0.1.0`), implement `noko-buildinfo` and `noko-clock` (the shared `Clock` contract consumed by Wave 2 `noko-httpx` and `noko-retry`), pre-scaffold the final `Cargo.toml` manifests plus minimal compiling `src/lib.rs` stubs for the 6 Wave 2/3 crates, and generate/commit `Cargo.lock` so all parallel Wave 2/3 workers run strictly with `--locked` and zero lockfile/manifest contention.

The project owner explicitly authorized starting `IMPL-00A` Phase 0 Part A now while `GATE-0` and `W8-REC-06` remain open and tracked separately.

### Write Ownership

- **writePaths**: `Cargo.toml`, `VERSION`, `Cargo.lock`, `src/lib.rs`, `src/main.rs`, `crates/foundation/noko-buildinfo`, `crates/foundation/noko-clock`, `crates/foundation/noko-redact/Cargo.toml`, `crates/foundation/noko-redact/src/lib.rs`, `crates/foundation/noko-fsafe/Cargo.toml`, `crates/foundation/noko-fsafe/src/lib.rs`, `crates/foundation/noko-flock/Cargo.toml`, `crates/foundation/noko-flock/src/lib.rs`, `crates/foundation/noko-httpx/Cargo.toml`, `crates/foundation/noko-httpx/src/lib.rs`, `crates/foundation/noko-retry/Cargo.toml`, `crates/foundation/noko-retry/src/lib.rs`, `crates/tooling/noko-archtest/Cargo.toml`, `crates/tooling/noko-archtest/src/lib.rs`, `impl-plans/active/p0-01-workspace-buildinfo-clock.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache` (gitignored Cargo/rustc/mise build and cache outputs; recorded as bounded digest manifests rather than full-content snapshots)

### Non-Goals and Forbidden Actions

- Do NOT edit `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or external repositories (`/Users/taco/gits/tacogips/vemna`, `/Users/taco/gits/tacogips/riela`).
- Do NOT remove or alter the fast build profiles in root `Cargo.toml` (`[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`).
- Do NOT implement the business logic of `noko-redact`, `noko-fsafe`, `noko-flock`, `noko-httpx`, `noko-retry`, or `noko-archtest` here; only their `Cargo.toml` manifests and empty compiling `src/lib.rs` stubs belong in Wave 1.
- Do NOT add `unsafe` blocks or `std::env` reads in `src/lib.rs`, `noko-buildinfo/src/lib.rs`, or `noko-clock/src/`.
- Do NOT use `"gateway"` in any user-facing string or package description (`D12`).

---

## 2. Repository Patterns to Follow

- Existing build profiles and root package targets: `Cargo.toml:17-38`, `src/lib.rs:1-25`, `src/main.rs:1-9`.
- Rust toolchain pin: `mise.toml:38` (`rust = "1.100.0"`), quiet cargo env `mise.toml:19` (`CARGO_TERM_QUIET = "true"`).
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (no file >= 1000 lines, `#[must_use]`, no `.unwrap()` in production paths).

---

## 3. Deliverables and Contracts

### 3.1 Root `VERSION`, `Cargo.toml`, `src/lib.rs`, `src/main.rs`, and `Cargo.lock`

- `VERSION`: single line `0.1.0\n`.
- `Cargo.toml`:
  - `[workspace]`: `resolver = "2"`, `members = ["crates/foundation/*", "crates/tooling/*"]`, `default-members = [".", "crates/foundation/noko-buildinfo", "crates/foundation/noko-clock", "crates/foundation/noko-redact", "crates/foundation/noko-fsafe", "crates/foundation/noko-flock", "crates/foundation/noko-httpx", "crates/foundation/noko-retry", "crates/tooling/noko-archtest"]`.
  - `[workspace.package]`: `version = "0.1.0"`, `edition = "2024"`, `rust-version = "1.100"`, `license = "MIT"`, `repository = "https://github.com/tacogips/noko"`.
  - `[workspace.lints.rust]`: `unsafe_code = "forbid"`.
  - `[workspace.lints.clippy]`: `all = "deny"`.
  - `[workspace.dependencies]`: pin exact Rust 1.100.0-compatible versions for `anyhow`, `bytes`, `cargo_metadata`, `chrono`, `http`, `http-body-util`, `hyper`, `hyper-util`, `libc`, `proptest`, `rcgen` (using `ring`, avoiding `aws-lc-rs`, e.g. `default-features = false, features = ["crypto", "ring"]` on `>= 0.14` or `0.13` with `ring`), `rustix`, `rustls` (`default-features = false, features = ["ring", "std", "tls12"]`), `rustls-pki-types`, `serde`, `serde_json`, `tempfile`, `thiserror`, `tokio`, `tokio-rustls` (`default-features = false, features = ["ring", "tls12"]`), `tokio-util`, `toml`, `tower`, `url`, `uuid`, `webpki-roots`, `wiremock`. Record resolved versions inline in Section 6 Progress Log (resolves `IMPL00A-OQ-01`).
  - Transitional root `[package]`: `name = "noko"`, `version.workspace = true`, `edition.workspace = true`, `rust-version.workspace = true`, `license.workspace = true`, `[lints] workspace = true`, keeping `[[bin]] name = "noko" path = "src/main.rs"` and `[lib] name = "noko" path = "src/lib.rs"`.
  - Preserve `[profile.dev]` (`debug = "line-tables-only"`, `split-debuginfo = "unpacked"`), `[profile.dev.package."*"]` (`debug = 0`), and `[profile.release]` (`lto = true`, `codegen-units = 1`, `panic = "abort"`, `strip = true`) verbatim.
- `Cargo.lock`: generated via `cargo check --workspace --all-targets` and committed cleanly.

### 3.2 `crates/foundation/noko-buildinfo`

- Files: `Cargo.toml` (`[lints] workspace = true`, zero dependencies), `build.rs`, `src/lib.rs`.
- `build.rs`: emit `cargo:rerun-if-changed=../../../VERSION`, read trimmed version into `NOKO_BUILD_VERSION`; read Cargo `TARGET` into `NOKO_BUILD_TARGET`; optionally read `git rev-parse --short=12 HEAD` (emit `cargo:rerun-if-changed=../../../.git/HEAD` when present) into `NOKO_BUILD_GIT_COMMIT` and gracefully leave empty when `.git` is absent (tarball build).
- Public API in `src/lib.rs`:
  - `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct BuildInfo { pub version: &'static str, pub git_commit: Option<&'static str>, pub target: &'static str, pub runtime: &'static str }`
  - `#[must_use] pub const fn build_info() -> BuildInfo` (`runtime == "rust"`)
  - `#[must_use] pub fn format_version(binary_name: &str) -> String` (includes `binary_name`, `version`, `target`, `runtime`, and optional commit; never contains `"gateway"`).

### 3.3 `crates/foundation/noko-clock` (Shared First-Wave Contract)

- Files: `Cargo.toml` (`[lints] workspace = true`; deps: `chrono`, `tokio` with `time`/`sync`; dev-deps: `tokio` with `macros`/`rt`/`rt-multi-thread`), `src/lib.rs`, `src/system.rs`, `src/fake.rs`.
- Pinned public API consumed by Wave 2 `noko-httpx` and `noko-retry`:
  - `pub type InstantUtc = chrono::DateTime<chrono::Utc>;`
  - `pub trait Clock: Send + Sync { fn now(&self) -> InstantUtc; fn sleep(&self, duration: std::time::Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>; fn sleep_until(&self, deadline: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>; }`
  - `#[derive(Debug, Default, Clone, Copy)] pub struct SystemClock;` implementing `Clock` over `chrono::Utc::now()` and `tokio::time::sleep`.
  - `#[derive(Debug)] pub struct FakeClock` implementing `Clock` with interior `std::sync::Mutex` state: `pub fn new(start: InstantUtc) -> Self`, `pub fn advance(&self, delta: std::time::Duration)`, `pub fn set(&self, instant: InstantUtc)`, `#[must_use] pub fn pending_waiters(&self) -> usize`.

### 3.4 Pre-Scaffolded Member Manifests and Compiling Stubs (Wave 2/3 Crates)

Create each member's complete `Cargo.toml` (inheriting `[workspace.package]` and `[workspace.dependencies]`) plus a minimal `#![doc = "..."]` compiling `src/lib.rs` stub:
- `noko-redact`: `[lints] workspace = true`; deps: `serde_json`; dev-deps: `proptest`.
- `noko-fsafe`: explicit `[lints.rust] unsafe_code = "deny"` and `[lints.clippy] all = "deny"` (Cargo disallows mixing `workspace = true` with overrides in `[lints]`); deps: `thiserror`, `uuid` (`features = ["v4"]`); `[target.'cfg(unix)'.dependencies]`: `rustix` (`features = ["fs", "process", "io", "param"]`), `libc`; dev-deps: `tempfile`, `proptest`.
- `noko-flock`: explicit `[lints.rust] unsafe_code = "deny"` and `[lints.clippy] all = "deny"`; deps: `thiserror`, `tokio` (`features = ["macros", "sync", "time"]`), `tokio-util`; `[target.'cfg(unix)'.dependencies]`: `rustix` (`features = ["fs", "io"]`); dev-deps: `tempfile`, `proptest`, `tokio` (`features = ["macros", "rt", "rt-multi-thread", "process"]`).
- `noko-httpx`: `[lints] workspace = true`; deps: `noko-clock = { path = "../noko-clock" }`, `bytes`, `chrono`, `http`, `http-body-util`, `hyper` (`features = ["client", "http1", "http2"]`), `hyper-util` (`features = ["client", "client-legacy", "http1", "http2", "tokio"]`), `rustls`, `rustls-pki-types`, `thiserror`, `tokio` (`features = ["macros", "net", "time", "io-util", "sync", "rt"]`), `tokio-rustls`, `tokio-util`, `tower` (`features = ["util"]`), `url`, `webpki-roots`; dev-deps: `hyper` (`features = ["server", "http1", "http2"]`), `proptest`, `rcgen`, `tokio` (`features = ["macros", "rt-multi-thread"]`), `wiremock`.
- `noko-retry`: `[lints] workspace = true`; deps: `noko-clock = { path = "../noko-clock" }`, `tokio` (`features = ["macros", "sync", "time"]`), `tokio-util`; dev-deps: `chrono`, `proptest`, `tokio` (`features = ["macros", "rt", "rt-multi-thread"]`).
- `noko-archtest`: `[lints] workspace = true`; deps: `anyhow`, `cargo_metadata`, `serde` (`features = ["derive"]`), `toml`; dev-deps: `tempfile`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT use `aws-lc-rs` in `rustls`/`tokio-rustls` (avoids CMake/NASM build drift); pin `ring` via `default-features = false, features = ["ring", ...]`.
  - In `FakeClock`: `sleep(Duration::ZERO)` and `sleep_until(past_or_now)` must resolve immediately without inserting a waiter; dropping an awaited future must deregister via a `Drop` guard so `pending_waiters()` decrements immediately and `advance`/`set` never panics; waking multiple due waiters must preserve deterministic `(deadline, monotonic_id)` order.
  - In `noko-buildinfo/build.rs`: never panic when `.git` is missing.
- **Test cases (input -> expected)**:
  - `noko-buildinfo`: `build_info().version` -> equals `include_str!("../../../VERSION").trim()` (`"0.1.0"`); `build_info().runtime` -> `"rust"`; `format_version("noko").to_ascii_lowercase().contains("gateway")` -> `false`.
  - `noko-clock`: `FakeClock::sleep_until(start - 1s)` -> resolves immediately, `pending_waiters() == 0`; `sleep(Duration::ZERO)` -> resolves immediately; three waiters at `t+5s`, `t+10s`, `t+15s` with `advance(5s)` repeated -> woken strictly in `[5s, 10s, 15s]` order; dropped waiter future -> `pending_waiters()` decrements immediately and subsequent `advance` does not panic; `SystemClock::sleep_until(past)` -> returns immediately.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked` -> confirms workspace, profiles, all 8 member manifests, and frozen `Cargo.lock` resolve cleanly.
- `CARGO_TERM_QUIET=true cargo check -p noko -p noko-buildinfo -p noko-clock --lib --locked` -> confirms library targets compile cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko -p noko-buildinfo -p noko-clock -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko -p noko-buildinfo -p noko-clock --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko -p noko-buildinfo -p noko-clock --locked` -> all unit tests pass.

### Completion Criteria

- [x] Root `VERSION` (`0.1.0`), workspace `Cargo.toml` (with preserved dev/release profiles and transitional root package), and `Cargo.lock` created, verified, and ready for Step 9 commit
- [x] All 6 Wave 2/3 member manifests and compiling stubs exist with exact `[lints]` boundaries
- [x] `noko-buildinfo` and `noko-clock` implemented and passing clippy, fmt, and nextest under `--locked`
- [x] Every Rust source file strictly `< 1000` lines; zero `unsafe` in owned crates
- [x] Resolved `[workspace.dependencies]` versions recorded inline in Progress Log below

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md`, `dependencies.md`, and `p0-foundation-workspace.md`.
- Pending Wave 1 implementation and inline recording of resolved `[workspace.dependencies]` versions (`IMPL00A-OQ-01`).

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented the workspace scaffold, six downstream member stubs, build metadata and deterministic clock. Formal review, commit, and downstream crate implementations remain owned by later workflow steps.
- Exact workspace dependency pins: anyhow 1.0.105, bytes 1.12.2, cargo_metadata 0.19.2, chrono 0.4.45, http 1.5.0, http-body-util 0.1.5, hyper 1.13.0, hyper-util 0.1.21, libc 0.2.191, proptest 1.9.0, rcgen 0.13.2, rustix 1.1.6, rustls 0.23.46, rustls-pki-types 1.16.0, serde 1.0.229, serde_json 1.0.154, tempfile 3.27.0, thiserror 2.0.21, tokio 1.54.1, tokio-rustls 0.26.6, tokio-util 0.7.20, toml 0.8.2, tower 0.5.3, url 2.5.9, uuid 1.29.3, webpki-roots 1.0.12, wiremock 0.6.5. Lockfile contains ring and no aws-lc package.
- The planned rustix `io` feature does not exist in rustix 1.1.6; its I/O module is available without that feature. The manifests retain the required supported features. Verification is running; results are recorded in the plan-local evidence directory.

- Verification: all five Section 5 commands passed; nextest ran 4 tests with 0 failures. A separate tarball build-script test passed without `.git`. Complete logs are in `tmp/impl-00a-p0-foundation-part-a/p0-01-workspace-buildinfo-clock/`. The commit criterion remains for workflow finalization.

### Session: 2026-11-28 (Test Integrity Revision)
- Addressed TEST-INTEGRITY-CLOCK-001 with incremental five-second deadline, ready/pending, waiter count, ordering, clock progression, selective set, and explicit past SystemClock tests in `crates/foundation/noko-clock/src/fake.rs`.
- All five Section 5 locked commands passed on the revised source; nextest ran 6 tests with 0 failures. Complete revision-02 logs are in `tmp/impl-00a-p0-foundation-part-a/p0-01-workspace-buildinfo-clock/`. Independent review remains pending.
