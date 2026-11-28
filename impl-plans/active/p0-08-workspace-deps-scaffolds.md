# IMPL-00B Wave 1: Workspace Dependencies, Phase 0B Crate Scaffolds, Lockfile, and Archtest Alignment

**Plan ID**: `p0-08-workspace-deps-scaffolds`
**Status**: In Progress (implementation complete; review and commit pending)
**Parent Umbrellas**: `impl-plans/active/p0-foundation-sqlite-process.md`, `impl-plans/active/p0-foundation-cron-cliargs.md`, `impl-plans/active/p0-release-supply-chain.md`
**Depends On**: None
**Design Reference**: `design-docs/specs/architecture.md` (§§1.2, 2, 3.1, 3.8, 7.1–7.2); `design-docs/specs/dependencies.md` (§§1–2); `design-docs/specs/decisions.md` (`D12`, `D15`, `D19`, `D20`)

---

## 1. Intent, Context, and Ownership

Prepare the Cargo workspace for full parallel Phase 0B crate implementation under `--locked`:
1. Pin exact versions for the new Phase 0B third-party crates (`rusqlite`, `chrono-tz`, `boa_engine`, `fancy-regex`, `regex`) in root `Cargo.toml` `[workspace.dependencies]` while preserving `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, and the transitional root `noko` package verbatim.
2. Add all 9 new Phase 0B workspace crates to root `Cargo.toml` `default-members`.
3. Pre-scaffold complete `Cargo.toml` manifests (exact dependencies, dev-dependencies, and `[lints]` boundaries) and minimal compiling `src/lib.rs` stubs for all 9 Phase 0B crates so Waves 2 and 3 run strictly under `--locked` with zero `Cargo.toml` or `Cargo.lock` writes.
4. Expand `crates/tooling/noko-archtest/src/rules.rs` (`RuleId::FoundationDeps`) and `crates/tooling/noko-archtest/tests/boundaries.rs` from 3 to the 6 documented strictly acyclic intra-foundation edges (`noko-kinko -> noko-procrun`, `noko-kinko -> noko-redact`, and `noko-httpx` / `noko-retry` / `noko-procrun` / `noko-routine` -> `noko-clock`).
5. Generate and commit a verified `Cargo.lock` passing `cargo check --workspace --all-targets --locked` and `cargo nextest run -p noko-archtest --locked`.

**Scoped Owner Authorization (`IMPL-00B`)**: Per `design-docs/specs/architecture.md` §7.1, the owner's `IMPL-00B` authorization supersedes the Wave 1 Global D17/D21 gate wording for the enumerated `IMPL-00B` deliverables while `GATE-0` and `W8-REC-06` remain open and tracked separately.

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-sqlitex/Cargo.toml`, `crates/foundation/noko-sqlitex/src/lib.rs`, `crates/foundation/noko-procrun/Cargo.toml`, `crates/foundation/noko-procrun/src/lib.rs`, `crates/foundation/noko-kinko/Cargo.toml`, `crates/foundation/noko-kinko/src/lib.rs`, `crates/foundation/noko-cron/Cargo.toml`, `crates/foundation/noko-cron/src/lib.rs`, `crates/foundation/noko-routine/Cargo.toml`, `crates/foundation/noko-routine/src/lib.rs`, `crates/foundation/noko-cliargs/Cargo.toml`, `crates/foundation/noko-cliargs/src/lib.rs`, `crates/foundation/noko-jsengine/Cargo.toml`, `crates/foundation/noko-jsengine/src/lib.rs`, `crates/foundation/noko-regexpx/Cargo.toml`, `crates/foundation/noko-regexpx/src/lib.rs`, `crates/tooling/noko-release-units/Cargo.toml`, `crates/tooling/noko-release-units/src/lib.rs`, `crates/tooling/noko-archtest/src/rules.rs`, `crates/tooling/noko-archtest/tests/boundaries.rs`, `impl-plans/active/p0-08-workspace-deps-scaffolds.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or external repositories (`/Users/taco/gits/tacogips/vemna`, `/Users/taco/gits/tacogips/riela`).
- Do NOT remove or modify `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, or the transitional root `[package]` in `Cargo.toml`.
- Do NOT implement business logic for the 9 Phase 0B crates here; only their `Cargo.toml` manifests and minimal compiling `//! ...` `src/lib.rs` stubs belong in Wave 1.
- Do NOT create `packaging/homebrew/units.toml`, `deny.toml`, `scripts/*.sh`, `noko-formal-harness`, or `noko-testgate`.
- Do NOT relax `noko-archtest` Rules 2–7 or add `unsafe` / `std::env` calls.

---

## 2. Repository Patterns to Follow

- Workspace manifest and exact `=` version pins: `Cargo.toml:1-90`.
- Regular `[lints] workspace = true` crate manifest: `crates/foundation/noko-httpx/Cargo.toml:1-35`, `crates/foundation/noko-clock/Cargo.toml:1-18`.
- Audited OS bridge crate manifest (`unsafe_code = "deny"` + `clippy::all = "deny"`): `crates/foundation/noko-fsafe/Cargo.toml:1-25`, `crates/foundation/noko-flock/Cargo.toml:1-25`.
- `FoundationDeps` rule & tests: `crates/tooling/noko-archtest/src/rules.rs:31-45`, `crates/tooling/noko-archtest/tests/boundaries.rs`.
- Prior Wave 1 scaffold plan precedent: `impl-plans/completed/p0-01-workspace-buildinfo-clock.md`.

---

## 3. Deliverables and Contracts

### 3.1 Root `Cargo.toml` and `Cargo.lock`

- Preserve all 27 existing `[workspace.dependencies]` pins, `[workspace.package]`, `[workspace.lints]`, `[package]`, and `[profile.*]` verbatim.
- Add exact `=` pins in `[workspace.dependencies]` compatible with `rust-version = "1.100"` (Rust edition 2024):
  - `boa_engine = { version = "=..." }` (pure-Rust JS engine; record exact version and verified interruption API in Progress Log)
  - `chrono-tz = { version = "=..." }`
  - `fancy-regex = { version = "=..." }`
  - `regex = { version = "=1.13.2" }` (already cached in `CARGO_HOME`; verify exact lock compatibility)
  - `rusqlite = { version = "=...", features = ["bundled", "modern_sqlite", "backup", "functions", "vtab"] }` (verify `bundled` compiles with JSONB, FTS5, and generated columns)
- Add all 9 new member paths to `workspace.default-members`:
  - `"crates/foundation/noko-sqlitex"`, `"crates/foundation/noko-procrun"`, `"crates/foundation/noko-kinko"`, `"crates/foundation/noko-cron"`, `"crates/foundation/noko-routine"`, `"crates/foundation/noko-cliargs"`, `"crates/foundation/noko-jsengine"`, `"crates/foundation/noko-regexpx"`, `"crates/tooling/noko-release-units"`.
- Generate `Cargo.lock` via `CARGO_TERM_QUIET=true cargo check --workspace --all-targets` and verify `--locked` passes. Record every newly pinned version (and `boa_engine`'s available interruption hook/limit types) inline in Section 6 Progress Log.

### 3.2 Pre-Scaffolded Member Manifests and Minimal `src/lib.rs` Stubs

Every member inherits `version/edition/rust-version/license/repository` from workspace and uses `workspace = true` for all third-party crates:

1. `crates/foundation/noko-sqlitex`: `[lints] workspace = true`; deps: `rusqlite`, `thiserror`, `tokio-util`; dev-deps: `serde_json`, `tempfile`, `tokio` (`features = ["macros", "rt-multi-thread", "time"]`).
2. `crates/foundation/noko-procrun`: explicit `[lints.rust] unsafe_code = "deny"` and `[lints.clippy] all = "deny"`; deps: `noko-clock = { path = "../noko-clock" }`, `chrono`, `thiserror`, `tokio` (`features = ["macros", "process", "io-util", "sync", "time", "rt"]`), `tokio-util`; `[target.'cfg(unix)'.dependencies]`: `libc`, `rustix` (`features = ["process", "fs"]`); dev-deps: `tempfile`, `tokio` (`features = ["macros", "rt-multi-thread"]`).
3. `crates/foundation/noko-kinko`: `[lints] workspace = true`; deps: `noko-procrun = { path = "../noko-procrun" }`, `noko-redact = { path = "../noko-redact" }`, `chrono`, `thiserror`, `tokio-util`; dev-deps: `tokio` (`features = ["macros", "rt-multi-thread"]`).
4. `crates/foundation/noko-cron`: `[lints] workspace = true`; deps: `chrono`, `chrono-tz`, `thiserror`; dev-deps: `proptest`.
5. `crates/foundation/noko-routine`: `[lints] workspace = true`; deps: `noko-clock = { path = "../noko-clock" }`, `chrono` (`features = ["serde"]`), `serde` (`features = ["derive"]`), `thiserror`; dev-deps: `proptest`, `serde_json`.
6. `crates/foundation/noko-cliargs`: `[lints] workspace = true`; deps: `serde` (`features = ["derive"]`), `thiserror`; dev-deps: `proptest`, `serde_json`.
7. `crates/foundation/noko-jsengine`: `[lints] workspace = true`; deps: `boa_engine`, `serde_json`, `thiserror`, `tokio-util`; dev-deps: `proptest`.
8. `crates/foundation/noko-regexpx`: `[lints] workspace = true`; deps: `fancy-regex`, `regex`, `thiserror`; dev-deps: `proptest`.
9. `crates/tooling/noko-release-units`: `[lints] workspace = true`; deps: `chrono`, `regex`, `serde` (`features = ["derive"]`), `serde_json`, `thiserror`, `toml`; dev-deps: `tempfile`.

Each `src/lib.rs` stub is a single crate-level doc comment line (zero `unsafe`, zero `std::env`, zero `"gateway"`).

### 3.3 `crates/tooling/noko-archtest` Six-Edge `FoundationDeps` Update

- Update `crates/tooling/noko-archtest/src/rules.rs` (`check_graph`) to permit exactly the 6 acyclic intra-foundation edges:
  - `("noko-kinko", "noko-procrun")`
  - `("noko-kinko", "noko-redact")`
  - `("noko-httpx", "noko-clock")`
  - `("noko-retry", "noko-clock")`
  - `("noko-procrun", "noko-clock")`
  - `("noko-routine", "noko-clock")`
- Keep all other foundation edges and all upward edges from `crates/foundation/*` strictly rejected.
- Update `crates/tooling/noko-archtest/tests/boundaries.rs` to test all 6 permitted edges and reject unauthorized intra-foundation edges (e.g., `noko-routine -> noko-sqlitex`, `noko-cron -> noko-procrun`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT mix `workspace = true` with `[lints.rust]` in `noko-procrun/Cargo.toml` (Cargo rejects mixed lint inheritance; mirror `noko-fsafe/Cargo.toml`).
  - Enabling `chrono = { workspace = true, features = ["serde"] }` in `crates/foundation/noko-routine/Cargo.toml` wires `chrono`'s optional `serde` feature to the already-pinned `serde = "=1.0.229"` in `Cargo.lock` (keeping root `Cargo.toml`'s `chrono = { version = "=0.4.45" }` pin unchanged) so Wave 2 `p0-12-noko-routine` compiles `#[derive(Serialize, Deserialize)]` on `RoutineRecord` (`InstantUtc`) under `--locked`.
  - Do NOT accidentally pull `aws-lc-rs` into `Cargo.lock` when adding new crates.
  - Ensure `rusqlite`'s selected version supports `bundled`, `modern_sqlite`, `backup`, `functions`, `vtab` (if a feature name changed in the selected `rusqlite` release, verify exact supported features and record in Progress Log).
  - Ensure `noko-archtest` `tests/boundaries.rs` keeps every file strictly `< 1000` lines.
- **Test cases (input -> expected)**:
  - Live workspace (`check_workspace(repo_root)`) with all 17 crates -> `Ok(vec![])` (zero violations).
  - Synthetic `FoundationDeps`: each of the 6 allowed edges (`noko-kinko -> noko-procrun`, `noko-kinko -> noko-redact`, `noko-httpx -> noko-clock`, `noko-retry -> noko-clock`, `noko-procrun -> noko-clock`, `noko-routine -> noko-clock`) -> allowed.
  - Synthetic `FoundationDeps`: `noko-routine -> noko-sqlitex` and `noko-cron -> noko-procrun` -> `RuleId::FoundationDeps` violation.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked` -> confirms root profiles, all 17 member manifests, and committed `Cargo.lock` resolve cleanly.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-archtest -- --check` -> formatting clean on edited archtest files.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-archtest --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked` -> live workspace and synthetic boundary tests pass.

### Completion Criteria

- [x] Root `Cargo.toml` pins `rusqlite`, `chrono-tz`, `boa_engine`, `fancy-regex`, and `regex` with `=`, preserves `[profile.dev]`/`[profile.dev.package."*"]`/`[profile.release]`, and includes all 9 new crates in `default-members`
- [x] All 9 Phase 0B member `Cargo.toml` manifests and compiling `src/lib.rs` stubs exist with exact `[lints]` boundaries
- [x] `Cargo.lock` generated and passes `cargo check --workspace --all-targets --locked`
- [ ] Commit `Cargo.lock` after downstream review and finalization
- [x] `noko-archtest` enforces the 6 acyclic `FoundationDeps` edges and passes `cargo nextest run -p noko-archtest --locked`
- [x] Resolved third-party crate versions (and `boa_engine` interruption API notes) recorded inline in Section 6 Progress Log

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md`, `dependencies.md`, and `design-lean-verification.md` under scoped `IMPL-00B` authorization.
- Pending Wave 1 execution.

### Session: 2026-11-28 (Step 6 Implementation)
- Added nine workspace member manifests and compiling stubs, six allowed foundation dependency edges and synthetic positive/negative boundary tests.
- Pinned `boa_engine = 0.22.0`, `chrono-tz = 0.10.4`, `fancy-regex = 0.20.2`, `regex = 1.13.2`, and `rusqlite = 0.43.0`; lockfile contains no `aws-lc-rs`. Bundled SQLite successfully executed JSONB, FTS5, and generated-column probes.
- Boa 0.22.0 exposes `Context::runtime_limits_mut().set_loop_iteration_limit(u64)` and recursion/stack limits; no cancellation callback was identified in its source. Downstream JS implementation owns cancellation behavior.
- Locked workspace check, scoped fmt and clippy passed; `noko-archtest` nextest passed 13 tests. Formal review and commit remain downstream workflow steps.
