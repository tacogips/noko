# IMPL-04A Wave 1: Workspace Wiring, Phase 4A Crate Scaffolds, Lockfile, and Minimal noko-sqlitex Probe-Skip Fix

**Plan ID**: `p4a-01-workspace-scaffolds-sqlitex`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p4-workflow-model-validate.md`, `impl-plans/active/p4-memory-history.md`, `impl-plans/active/p4-session-store.md`, `impl-plans/active/p4-loop-convergence.md`
**Depends On**: None
**Design Reference**: `design-docs/specs/architecture.md` (§§3.1, 3.5, 7.1–7.2); `design-docs/specs/dependencies.md` (§§1–2); `design-docs/specs/design-workflow-runner.md` (§2 Rule 5); `design-docs/specs/decisions.md` (`D12`, `D15`, `D18`, `D19`, `D20`, `D21`)

---

## 1. Intent, Context, and Ownership

Prepare the Cargo workspace for parallel `--locked` Phase 4A Core implementation (`IMPL-04A`) under approved owner rulings `IMPL-04A-DR-01` (5-crate split under `crates/core/`) and `IMPL-04A-DR-07` (EUID-owned `0700`/`0600` private root + advisory coordination lock + minimal `noko-sqlitex` probe-skip fix):

1. Update root `Cargo.toml`: add `"crates/core/*"` to `workspace.members`, add all 5 new Phase 4A crates to `workspace.default-members`, promote ONLY already-locked crates (`ring = { version = "=0.17.14" }` and `regex-syntax = { version = "=0.8.12" }`) into `[workspace.dependencies]`, and preserve `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.lints]`, and the root `[package]` verbatim.
2. Pre-scaffold complete `Cargo.toml` manifests (`[lints] workspace = true` inheriting `unsafe_code = "forbid"` and `clippy::all = "deny"`) and minimal compiling `src/lib.rs` stubs for all 5 crates (`crates/core/noko-workflow`, `crates/core/noko-memory`, `crates/core/noko-session`, `crates/core/noko-store-sqlite`, `crates/core/noko-loop`) so Waves 2–4 execute strictly under `--locked` with zero `Cargo.toml` or `Cargo.lock` contention.
3. Apply the owner-authorized minimal targeted fix in `crates/foundation/noko-sqlitex/src/probe.rs` skipping `CREATE TEMP TABLE _noko_gen_probe` when both `jsonb == false` and `fts5 == false`, and add a regression test in `crates/foundation/noko-sqlitex/tests/regressions.rs`.
4. Regenerate and verify `Cargo.lock` offline without pulling any uncached external crates or `aws-lc-rs`.

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/core/noko-workflow/Cargo.toml`, `crates/core/noko-workflow/src/lib.rs`, `crates/core/noko-memory/Cargo.toml`, `crates/core/noko-memory/src/lib.rs`, `crates/core/noko-session/Cargo.toml`, `crates/core/noko-session/src/lib.rs`, `crates/core/noko-store-sqlite/Cargo.toml`, `crates/core/noko-store-sqlite/src/lib.rs`, `crates/core/noko-loop/Cargo.toml`, `crates/core/noko-loop/src/lib.rs`, `crates/foundation/noko-sqlitex/src/probe.rs`, `crates/foundation/noko-sqlitex/tests/regressions.rs`, `impl-plans/active/p4a-01-workspace-scaffolds-sqlitex.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or `design-docs/`.
- Do NOT remove or alter `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.lints]`, or root `[package]` in `Cargo.toml`.
- Do NOT add uncached third-party crates (`unicode-segmentation`, `flate2`, `jsonschema`, `minijinja`, `async-trait`, `aws-lc-rs`) to `Cargo.toml` or `Cargo.lock`.
- Do NOT add `rusqlite`, `noko-sqlitex`, `noko-store-sqlite`, `noko-memory`, or any SQLite Cargo feature to `crates/core/noko-session/Cargo.toml`, `crates/core/noko-workflow/Cargo.toml`, or `crates/core/noko-loop/Cargo.toml`.
- Do NOT implement Phase 4A domain logic in `crates/core/*/src/lib.rs` here; keep each stub to a single crate-level doc comment.
- Do NOT touch any `crates/foundation/noko-sqlitex/src/` file other than `probe.rs`.

---

## 2. Repository Patterns to Follow

- Root workspace manifest & exact `=` pins: `Cargo.toml:1-104`.
- Pre-scaffold precedent: `impl-plans/active/p0-08-workspace-deps-scaffolds.md`.
- Inherited lints & workspace dependency inheritance: `crates/foundation/noko-routine/Cargo.toml`, `crates/foundation/noko-fsafe/Cargo.toml`, `crates/foundation/noko-sqlitex/Cargo.toml`.
- SQLite probe and regression tests: `crates/foundation/noko-sqlitex/src/probe.rs:1-44`, `crates/foundation/noko-sqlitex/tests/regressions.rs:79-109`.

---

## 3. Deliverables and Contracts

### 3.1 Root `Cargo.toml` and `Cargo.lock`

- Update `[workspace] members` to `["crates/foundation/*", "crates/core/*", "crates/tooling/*"]`.
- Append to `workspace.default-members`:
  - `"crates/core/noko-workflow"`
  - `"crates/core/noko-memory"`
  - `"crates/core/noko-session"`
  - `"crates/core/noko-store-sqlite"`
  - `"crates/core/noko-loop"`
- Add to `[workspace.dependencies]` (exact versions already present in `Cargo.lock`):
  - `regex-syntax = { version = "=0.8.12" }`
  - `ring = { version = "=0.17.14" }`
- Regenerate `Cargo.lock` via `CARGO_TERM_QUIET=true cargo check --workspace --all-targets` and verify `--locked` passes with zero new external crates downloaded.

### 3.2 Pre-Scaffolded `crates/core/*` Manifests and `src/lib.rs` Stubs

Every crate inherits `version`, `edition`, `rust-version`, `license`, `repository`, and `[lints] workspace = true` (`unsafe_code = "forbid"`, `clippy::all = "deny"`). Every `src/lib.rs` is a single `//! ...` doc line.

1. `crates/core/noko-workflow/Cargo.toml`:
   - `[dependencies]`: `noko-clock = { path = "../../foundation/noko-clock" }`, `noko-cron = { path = "../../foundation/noko-cron" }`, `noko-routine = { path = "../../foundation/noko-routine" }`, `noko-jsengine = { path = "../../foundation/noko-jsengine" }`, `chrono = { workspace = true, features = ["serde"] }`, `chrono-tz = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio-util = { workspace = true }`, `toml = { workspace = true }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`.
2. `crates/core/noko-memory/Cargo.toml`:
   - `[dependencies]`: `noko-clock = { path = "../../foundation/noko-clock" }`, `noko-flock = { path = "../../foundation/noko-flock" }`, `noko-fsafe = { path = "../../foundation/noko-fsafe" }`, `noko-redact = { path = "../../foundation/noko-redact" }`, `noko-routine = { path = "../../foundation/noko-routine" }`, `noko-sqlitex = { path = "../../foundation/noko-sqlitex" }`, `chrono = { workspace = true, features = ["serde"] }`, `ring = { workspace = true }`, `rusqlite = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio-util = { workspace = true }`, `uuid = { workspace = true, features = ["v4"] }`.
   - `[target.'cfg(unix)'.dependencies]`: `rustix = { workspace = true, features = ["fs", "process"] }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`, `tempfile = { workspace = true }`.
3. `crates/core/noko-session/Cargo.toml` (STRICTLY SQLite-free; zero Cargo features):
   - `[dependencies]`: `noko-workflow = { path = "../noko-workflow" }`, `noko-clock = { path = "../../foundation/noko-clock" }`, `noko-fsafe = { path = "../../foundation/noko-fsafe" }`, `noko-redact = { path = "../../foundation/noko-redact" }`, `chrono = { workspace = true, features = ["serde"] }`, `fancy-regex = { workspace = true }`, `regex = { workspace = true }`, `regex-syntax = { workspace = true }`, `ring = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio-util = { workspace = true }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`, `tempfile = { workspace = true }`, `tokio = { workspace = true, features = ["macros", "rt-multi-thread", "time"] }`.
4. `crates/core/noko-store-sqlite/Cargo.toml`:
   - `[dependencies]`: `noko-workflow = { path = "../noko-workflow" }`, `noko-memory = { path = "../noko-memory" }`, `noko-session = { path = "../noko-session" }`, `noko-clock = { path = "../../foundation/noko-clock" }`, `noko-flock = { path = "../../foundation/noko-flock" }`, `noko-fsafe = { path = "../../foundation/noko-fsafe" }`, `noko-sqlitex = { path = "../../foundation/noko-sqlitex" }`, `chrono = { workspace = true, features = ["serde"] }`, `ring = { workspace = true }`, `rusqlite = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio-util = { workspace = true }`.
   - `[target.'cfg(unix)'.dependencies]`: `rustix = { workspace = true, features = ["fs", "process"] }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`, `tempfile = { workspace = true }`.
5. `crates/core/noko-loop/Cargo.toml` (STRICTLY pure / SQLite-free / I/O-free):
   - `[dependencies]`: `noko-workflow = { path = "../noko-workflow" }`, `noko-session = { path = "../noko-session" }`, `noko-clock = { path = "../../foundation/noko-clock" }`, `chrono = { workspace = true, features = ["serde"] }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`.

### 3.3 Minimal Targeted Fix in `crates/foundation/noko-sqlitex/src/probe.rs`

- In `probe_features(conn: &Connection, jsonb: bool, fts5: bool) -> Result<(), SqlitexError>`:
  - If `!jsonb && !fts5`, return `Ok(())` immediately without executing `CREATE TEMP TABLE _noko_gen_probe`.
  - When `jsonb || fts5`, retain all existing probes (`jsonb` when `jsonb`, `fts5` trigram when `fts5`, and `CREATE TEMP TABLE _noko_gen_probe`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT alter `SqliteOptions::default()` or `SqliteOptions::read_only_default()` (`require_jsonb` and `require_fts5` remain `true` by default so existing callers still run generated-column probes).
  - Verify `cargo tree -p noko-session -e normal` and `cargo tree -p noko-loop -e normal` contain zero `rusqlite` or `noko-sqlitex` nodes.
  - Keep `crates/foundation/noko-sqlitex/tests/regressions.rs` strictly `< 1000` lines.
  - Ensure `noko-memory` has zero dependency on `noko-workflow` or `noko-session` so Wave 2 runs in parallel and `noko-store-sqlite` stays acyclic.
- **Test cases (`crates/foundation/noko-sqlitex/tests/regressions.rs`, input -> expected)**:
  - `Database::open` with `OpenMode::ReadWriteCreate`, `enable_wal: false`, `max_supported_version: None`, `incremental_auto_vacuum_for_new_file: false`, `require_jsonb: false`, `require_fts5: false`, `after_open: None` on an existing `DELETE`-mode DB with a synthetic hot `-journal` file present -> `Database::open` returns `Ok` without executing `_noko_gen_probe`, and BEFORE any query is issued, both `main_db` bytes and `-journal` presence/bytes remain untouched.
  - `probe_features(conn, false, false)` on a `StrictReadOnly` / `immutable=1` connection -> returns `Ok(())` without attempting TEMP DDL.
  - `probe_features(conn, true, false)`, `probe_features(conn, false, true)`, and `probe_features(conn, true, true)` -> all still run the generated-column probe and succeed on bundled SQLite.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked` -> root profiles, all 22 workspace crates, and `Cargo.lock` resolve cleanly.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-sqlitex -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-sqlitex -p noko-archtest --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-sqlitex -p noko-archtest --locked` -> all `noko-sqlitex` (including new probe-skip regressions) and `noko-archtest` live-workspace tests pass.
- `CARGO_TERM_QUIET=true cargo tree -p noko-session -e normal` and `CARGO_TERM_QUIET=true cargo tree -p noko-loop -e normal` -> confirm absence of `rusqlite`, `noko-sqlitex`, `noko-memory`, and `noko-store-sqlite`.

### Completion Criteria

- [x] Root `Cargo.toml` wires `crates/core/*`, adds 5 crates to `default-members`, promotes `ring = "=0.17.14"` and `regex-syntax = "=0.8.12"`, and preserves `[profile.dev]` / `[profile.dev.package."*"]` / `[profile.release]` verbatim
- [x] All 5 `crates/core/*` manifests and compiling `src/lib.rs` stubs exist with `[lints] workspace = true` and strict SQLite isolation on `noko-workflow`, `noko-session`, and `noko-loop`
- [x] `crates/foundation/noko-sqlitex/src/probe.rs` skips `_noko_gen_probe` iff `!jsonb && !fts5` with passing regression tests in `regressions.rs`
- [x] `Cargo.lock` passes `cargo check --workspace --all-targets --locked` and `noko-archtest` passes with zero violations
- [x] Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md`, `dependencies.md`, and `design-workflow-runner.md` under approved `IMPL-04A-DR-01` and `IMPL-04A-DR-07`.
- Pending Wave 1 execution.

### Session: 2026-11-29 (Step 6 Implementation)
- Added five isolated core crate scaffolds, workspace wiring, and existing locked dependency pins; regenerated the lockfile offline.
- Skipped neutral SQLite probes and added flag-combination, immutable connection, and validated hot-journal preservation regressions.
- Offline locked workspace check, scoped format and clippy, 31 nextest tests, and SQLite-free dependency trees passed. Logs are under `tmp/impl-04a-p4a-core-crates/p4a-01-workspace-scaffolds-sqlitex/`.
- Formal review and workflow finalization remain downstream.
