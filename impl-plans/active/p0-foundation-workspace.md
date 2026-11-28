# P0 Foundation: Workspace Scaffold, buildinfo, clock, redact, and archtest Implementation Plan

**Plan ID**: `p0-foundation-workspace`
**Status**: Ready (Owner-Authorized for `IMPL-00A` Phase 0 Part A; split into executable child plans `p0-01-workspace-buildinfo-clock`, `p0-02-noko-redact`, `p0-07-noko-archtest`)
**Design Reference**: `design-docs/specs/architecture.md#2-repository-and-cargo-workspace-layout`, `#31-layer-0-foundation-crates`, `#38-layer-7-release-verification-and-conformance-tooling`, `#71-binding-global-d17--d21-production-start-gate`; `design-docs/specs/dependencies.md#1-dependency-selection-principles`; `design-docs/specs/decisions.md` (`D1`-`D21`)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Owner Authorization (`IMPL-00A`)

This umbrella plan specifies the Phase 0 Cargo workspace root conversion and the lowest-level zero-upward-dependency Foundation crates (`noko-buildinfo`, `noko-clock`, `noko-redact`) plus the workspace architectural boundary verifier (`noko-archtest`).

**Scoped Owner Authorization (`IMPL-00A`)**: All 8 planning and Lean 4 specification waves (858 theorems across `formal/NokoSpec/`) are merged on `main`, and the project owner has explicitly authorized executing Phase 0 Part A (`IMPL-00A`) immediately while `GATE-0` and `W8-REC-06` remain open and tracked separately (`design-docs/specs/architecture.md` §§7.1–7.2). To keep each worker focused on 1–2 crates with disjoint writes, execution is decomposed into child plans:
- Wave 1: `impl-plans/completed/p0-01-workspace-buildinfo-clock.md` (root workspace, `VERSION`, `Cargo.lock`, transitional root package, `noko-buildinfo`, `noko-clock`, and pre-scaffolded manifests for Wave 2/3 crates)
- Wave 2: `impl-plans/completed/p0-02-noko-redact.md` (`noko-redact`)
- Wave 3: `impl-plans/completed/p0-07-noko-archtest.md` (`noko-archtest`)

### Scope

- **Included**: Root Cargo workspace manifest (`Cargo.toml` with `resolver = "2"`, `edition = "2024"`, centralized `[workspace.dependencies]` and `[workspace.lints]`), root `VERSION`, `crates/foundation/noko-buildinfo`, `crates/foundation/noko-clock`, `crates/foundation/noko-redact`, and `crates/tooling/noko-archtest`.
- **Excluded**: Domain crates (`Layers 1-6`), other Phase 0 Foundation crates (`fsafe`, `flock`, `httpx`, `retry`, `sqlitex`, `procrun`, `kinko`, `cron`, `routine`, `cliargs`, `jsengine`, `regexpx`), Homebrew manifest tooling (`p0-release-supply-chain.md`), and `mise.toml` toolchain edits.

### Non-Goals and Forbidden Actions

- Do NOT place business logic in `bins/*/src/main.rs`.
- Do NOT relax `[workspace.lints.rust] unsafe_code = "forbid"` globally; audited bridge crates override to `"deny"` at their own crate manifests.
- Do NOT add `unsafe` blocks in `noko-buildinfo`, `noko-clock`, `noko-redact`, or `noko-archtest`.
- Do NOT modify `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or read-only reference repos (`/Users/taco/gits/tacogips/vemna`, `/Users/taco/gits/tacogips/riela`).

---

## 2. Deliverables and Module Specifications

### Task 1: Root Cargo Workspace Manifest and `VERSION`

- **Files**: `Cargo.toml`, `VERSION`
- **Contract**:
  - `VERSION`: Single-line semantic version (initial `0.1.0`) consumed by `noko-buildinfo` build script and release scripts.
  - `Cargo.toml`: Workspace `members = ["crates/foundation/*", "crates/tooling/*"]`, `default-members` listing `"."` plus all active Phase 0 crates, `resolver = "2"`, `[workspace.package]` (`version = "0.1.0"`, `edition = "2024"`, `rust-version = "1.100"`, `license = "MIT"`), `[workspace.lints.rust]` (`unsafe_code = "forbid"`), `[workspace.lints.clippy]` (`all = "deny"`), preserved fast build profiles (`[profile.dev]` with `debug = "line-tables-only"`, `split-debuginfo = "unpacked"`; `[profile.dev.package."*"]` with `debug = 0`; `[profile.release]`), transitional root `[package]` (`name = "noko"`, `src/lib.rs`, `src/main.rs`, inheriting `[workspace.package]` and `[lints] workspace = true` until `bins/noko` lands in Phase 7), and centralized `[workspace.dependencies]` pinning exact Rust 1.100.0-compatible versions for Phase 0 Part A crates.
- **Pitfalls**:
  - Never use `#[allow(unsafe_code)]` inside a crate that inherits `unsafe_code = "forbid"` (`rustc` fails with `E0453`).
  - Keep root `Cargo.lock` committed and reproducible under `--locked`.

### Task 2: `crates/foundation/noko-buildinfo`

- **Files**: `crates/foundation/noko-buildinfo/Cargo.toml`, `crates/foundation/noko-buildinfo/build.rs`, `crates/foundation/noko-buildinfo/src/lib.rs`
- **Lint Boundary**: Inherits `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Public API**:
  - Struct `BuildInfo` (`pub version: &'static str`, `pub git_commit: Option<&'static str>`, `pub target: &'static str`, `pub runtime: &'static str`) where `runtime` is `"rust"`.
  - Function `pub const fn build_info() -> BuildInfo`
  - Function `pub fn format_version(binary_name: &str) -> String` (for `--version` / `version` output; never includes `"gateway"` per `D12`).
- **Pitfalls**: `build.rs` must emit `cargo:rerun-if-changed=../../../VERSION` and handle missing `.git` metadata cleanly (source tarball builds set `git_commit = None`).

### Task 3: `crates/foundation/noko-clock`

- **Files**: `crates/foundation/noko-clock/Cargo.toml`, `crates/foundation/noko-clock/src/lib.rs`, `crates/foundation/noko-clock/src/system.rs`, `crates/foundation/noko-clock/src/fake.rs`
- **Lint Boundary**: Inherits `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Public API**:
  - Type alias `pub type InstantUtc = chrono::DateTime<chrono::Utc>`
  - Trait `pub trait Clock: Send + Sync` with methods:
    - `fn now(&self) -> InstantUtc`
    - `fn sleep(&self, duration: std::time::Duration) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>`
    - `fn sleep_until(&self, deadline: InstantUtc) -> Pin<Box<dyn Future<Output = ()> + Send + '_>>`
  - Struct `SystemClock` implementing `Clock` over `chrono::Utc::now()` and `tokio::time::sleep`.
  - Struct `FakeClock` implementing `Clock` with deterministic interior-synchronized virtual time (`new(start)`, `advance(delta)`, `set(instant)`, `pending_waiters() -> usize`) waking all waiters whose deadline `<= now` in deterministic order.
- **Pitfalls**:
  - `sleep(Duration::ZERO)` and `sleep_until(past)` must resolve immediately without blocking.
  - Dropping a waiter future must deregister it cleanly without leaking memory or panicking on subsequent `advance`.

### Task 4: `crates/foundation/noko-redact`

- **Files**: `crates/foundation/noko-redact/Cargo.toml`, `crates/foundation/noko-redact/src/lib.rs`, `crates/foundation/noko-redact/src/json.rs`
- **Lint Boundary**: Inherits `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Public API**:
  - Constant `pub const REDACTED_MARKER: &str = "[REDACTED]"`
  - Struct `Redactor` (`new()`, `register_secret(secret: impl Into<String>)`, `register_env_values(values: impl IntoIterator<Item = String>)`, `redact_str(&self, input: &str) -> String`, `redact_bytes(&self, input: &[u8]) -> Vec<u8>`, `redact_json(&self, value: &serde_json::Value) -> serde_json::Value`)
  - Sensitive key matcher (case-insensitive matching for `authorization`, `proxy-authorization`, `cookie`, `token`, `secret`, `password`, `api_key`, `apikey`, `private_key`, `client_secret`, `pairing_code`) applied recursively in `redact_json` alongside exact secret value replacement.
- **Pitfalls**:
  - Sort registered literal secrets by descending byte length before replacement so shorter substrings cannot leave fragments of longer secrets unredacted.
  - Ignore empty or whitespace-only secrets (`min_secret_len >= 4` configurable, defaulting to non-empty non-trivial secrets) so common single characters do not corrupt output, while always redacting explicit sensitive JSON keys regardless of value length.
  - `Debug` implementation on `Redactor` must NEVER print registered secret values.

### Task 5: `crates/tooling/noko-archtest`

- **Files**: `crates/tooling/noko-archtest/Cargo.toml`, `crates/tooling/noko-archtest/src/lib.rs`, `crates/tooling/noko-archtest/tests/boundaries.rs`
- **Lint Boundary**: Inherits `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Enforced Architectural Invariants** (via `cargo_metadata` + source scan):
  1. **Foundation acyclicity & zero upward deps**: Crates under `crates/foundation/*` depend on NO crate outside `crates/foundation/*`, and intra-foundation edges are strictly limited to `noko-kinko -> noko-procrun`, `noko-httpx -> noko-clock`, and `noko-retry -> noko-clock`.
  2. **Compile-time tier isolation**: For every tiered binary under `bins/noko-*`, assert via `cargo metadata` that lower-tier binaries have zero transitive dependency on higher-tier crates (extensible table populated as Phase 3 binaries land).
  3. **D20 plugin loose coupling**: Assert via `cargo metadata` that crates under `crates/plugins/*` NEVER depend on `crates/core/*`, `crates/services/*`, `crates/app/*`, or `crates/desktop/*` (only Layer 0 Foundation and Layer 1 SDK/kit crates), and `crates/services/*` (including `noko-plugin` and `noko-events`) NEVER depend at compile time on `crates/plugins/*`.
  4. **Canonical `unsafe_code` lint boundary**: Every regular workspace crate (including the transitional root package) inherits `unsafe_code = "forbid"`; ONLY the five canonical audited OS/FFI bridge crates (`noko-fsafe`, `noko-flock`, `noko-procrun`, `noko-plugin-apple` macOS-gated, `noko-desktop` macOS-gated) may set `[lints.rust] unsafe_code = "deny"` (or remain on `"forbid"` when safe wrappers suffice); zero crates may set `unsafe_code = "allow"` or `"warn"` or contain `#![allow(unsafe_code)]`.
  5. **Environment isolation**: Zero `std::env::var`, `std::env::var_os`, `std::env::vars`, or `std::env::set_var` calls in runtime library source trees under `crates/**/src/**/*.rs` AND the retained transitional root runtime library (`src/lib.rs` and any root library modules under `src/`, excluding binary entrypoint `src/main.rs`), while excluding compile-time `build.rs` scripts (such as `noko-buildinfo/build.rs`), integration `tests/`, and explicitly designated composition-root/env-adapter modules.
  6. **D12 user-facing `"gateway"` ban**: Zero occurrences of `"gateway"` (case-insensitive) in user-facing CLI help strings, `noko-buildinfo` version strings, or Homebrew manifest descriptions (`packaging/homebrew/units.toml`, when present).
  7. **File length limit**: Every Rust source file under `crates/`, `bins/`, and the retained transitional root package (`src/lib.rs`, `src/main.rs`, and any modules under `src/`) stays strictly under 1000 lines.

---

## 3. Invariants and Required Test Cases

- `noko-buildinfo`: `build_info().version == include_str!("../../../VERSION").trim()`, `runtime == "rust"`, `format_version("noko")` contains no `"gateway"`.
- `noko-clock`: `FakeClock::sleep_until` past deadline -> immediate completion; multiple waiters at `t+5s`, `t+10s`, `t+15s` -> woken strictly in chronological order as `advance` crosses each deadline; dropped waiter -> `pending_waiters()` decrements and subsequent `advance` does not panic.
- `noko-redact`: overlapping secrets (`"secret"` and `"secret-long-token"`) -> entire longer token replaced with single `[REDACTED]`; `Debug` output of `Redactor` -> contains zero registered secret bytes; nested JSON with `"authorization": "Bearer xyz"` and `"pairingCode": "abc"` -> values replaced while non-secret fields remain intact; invalid UTF-8 bytes in `redact_bytes` -> secret byte sequences redacted without panicking.
- `noko-archtest`: synthetic test fixtures exercising each of the 7 rules (forbidden upward dep, forbidden tier dep, forbidden `crates/plugins/* <-> crates/core|services/*` coupling per `D20`, `#![allow(unsafe_code)]`, ambient `std::env::var`, `"gateway"` in description, 1000-line file) -> each rejected with a clear diagnostic naming the violating crate/file.

---

## 4. Module Status and Dependencies

| Task / Module | Target Path | Depends On | Status |
|---------------|-------------|------------|--------|
| Workspace manifest & `VERSION` | `Cargo.toml`, `VERSION` | Global D17 gate | NOT_STARTED |
| `noko-buildinfo` | `crates/foundation/noko-buildinfo/` | Task 1 | NOT_STARTED |
| `noko-clock` | `crates/foundation/noko-clock/` | Task 1 | NOT_STARTED |
| `noko-redact` | `crates/foundation/noko-redact/` | Task 1 | NOT_STARTED |
| `noko-archtest` | `crates/tooling/noko-archtest/` | Tasks 1-4 | NOT_STARTED |

---

## 5. Verification Commands and Completion Criteria

Executed only after the global D17 gate is satisfied:

- `CARGO_TERM_QUIET=true cargo check --workspace --all-targets` -> exits `0` with zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-buildinfo -p noko-clock -p noko-redact -p noko-archtest` -> all unit and boundary tests pass.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-buildinfo -p noko-clock -p noko-redact -p noko-archtest --all-targets -- -D warnings` -> exits `0`.

### Completion Criteria

- [ ] Global D17 cross-domain planning & Lean 4 specification gate satisfied before execution
- [ ] Root workspace `Cargo.toml` and `VERSION` configured with centralized dependencies and `unsafe_code = "forbid"` default
- [ ] `noko-buildinfo`, `noko-clock`, `noko-redact`, and `noko-archtest` implemented with zero files >= 1000 lines
- [ ] All unit and architectural boundary tests pass on macOS and Linux
- [ ] `cargo clippy -- -D warnings` and `cargo fmt -- --check` pass

---

## 6. Progress Log

### Session: 2026-11-28 (Wave 1 Planning - D20/D21 Sync)
**Tasks Completed**: Plan synchronized with accepted `architecture.md`, `dependencies.md`, and `decisions.md` (`D1`-`D21`): updated `noko-plugin-apple` in the 5-crate `unsafe_code = "deny"` list, added `D20` plugin loose-coupling verification to `noko-archtest`, and aligned workspace layout and global D17/D21 production start gate.
**Blockers**: Execution gated by Global D17 & D21 Prerequisite (planning + Lean 4 specification phase only in Wave 1).

## Related Plans

- **Next**: `p0-foundation-fs-flock.md`, `p0-foundation-http-retry.md`, `p0-foundation-sqlite-process.md`, `p0-foundation-cron-cliargs.md`, `p0-release-supply-chain.md`
- **Depends On**: Global D17 gate
