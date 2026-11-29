# IMPL-04B Wave 1: Workspace Wiring, Phase 4B Crate Scaffolds, Lockfile, and noko-archtest CoreIsolation

**Plan ID**: `p4b-01-workspace-scaffolds-archtest`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p4-runner-core.md`, `impl-plans/active/p4-node-stall-recovery.md`, `impl-plans/active/p4-runner-nested-fanout.md`, `impl-plans/active/p4-distributed-controller-worker.md`, `impl-plans/active/p4-specialist-surface-observe.md`
**Depends On**: None
**Design Reference**: `design-docs/specs/architecture.md` (§§3.5, 3.8, 7.1); `design-docs/specs/design-workflow-runner.md` (§1, §2 Rule 6); `design-docs/specs/decisions.md` (`D12`, `D15`, `D18`, `D19`, `D20`, `D21`)

---

## 1. Intent, Context, and Ownership

Prepare the Cargo workspace and automated architecture gate for parallel `--locked` Phase 4B Core implementation (`IMPL-04B`):

1. Update root `Cargo.toml`: append the 5 new Phase 4B crates (`crates/core/noko-runner`, `crates/core/noko-distributed`, `crates/core/noko-specialist`, `crates/core/noko-observe`, `crates/core/noko-surface`) to `workspace.default-members` (already matched by `workspace.members = ["crates/core/*", ...]`), preserving `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.lints]`, `[workspace.dependencies]`, and root `[package]` verbatim.
2. Pre-scaffold complete `Cargo.toml` manifests (`[lints] workspace = true` inheriting `unsafe_code = "forbid"` and `clippy::all = "deny"`) and minimal compiling 1-line `src/lib.rs` stubs for all 5 crates under `crates/core/` using ONLY already-locked `[workspace.dependencies]`, so Waves 2–5 execute strictly under `--locked` with zero manifest or lockfile contention.
3. Regenerate and verify `Cargo.lock` offline without pulling any uncached external crates.
4. Extend `crates/tooling/noko-archtest` with `RuleId::CoreIsolation` over full `DependencyKind::Normal` transitive closures (workspace + external crates, separating `[dev-dependencies]`), matching `architecture.md` §3.8 and `design-workflow-runner.md` §2 Rule 6 (`IMPL-04B-DR-03`).

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/core/noko-surface/Cargo.toml`, `crates/core/noko-surface/src/lib.rs`, `crates/core/noko-observe/Cargo.toml`, `crates/core/noko-observe/src/lib.rs`, `crates/core/noko-specialist/Cargo.toml`, `crates/core/noko-specialist/src/lib.rs`, `crates/core/noko-distributed/Cargo.toml`, `crates/core/noko-distributed/src/lib.rs`, `crates/core/noko-runner/Cargo.toml`, `crates/core/noko-runner/src/lib.rs`, `crates/tooling/noko-archtest/src`, `crates/tooling/noko-archtest/tests`, `impl-plans/active/p4b-01-workspace-scaffolds-archtest.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or `design-docs/`.
- Do NOT alter `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.lints]`, or root `[package]` in `Cargo.toml`.
- Do NOT add any uncached third-party crate to `Cargo.toml` or `Cargo.lock`.
- Do NOT add ANY normal dependency (workspace or external) to `crates/core/noko-surface/Cargo.toml`.
- Do NOT add `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-memory`, or `noko-bot` to `crates/core/noko-runner/Cargo.toml` normal `[dependencies]` (keep `noko-store-sqlite` and `noko-memory` strictly under `[dev-dependencies]`), and do NOT add any SQLite crate to `crates/core/noko-observe/Cargo.toml`.
- Do NOT implement domain logic in the 5 new `crates/core/*/src/lib.rs` stubs; keep each stub to a crate doc comment and `#![forbid(unsafe_code)]`.

---

## 2. Repository Patterns to Follow

- Root manifest & `default-members` layout: `Cargo.toml:1-207`.
- Phase 4A scaffold precedent: `impl-plans/active/p4a-01-workspace-scaffolds-sqlitex.md`, `crates/core/noko-session/Cargo.toml`, `crates/core/noko-store-sqlite/Cargo.toml`, `crates/core/noko-loop/Cargo.toml`.
- Architecture checker structure: `crates/tooling/noko-archtest/src/lib.rs:RuleId`, `crates/tooling/noko-archtest/src/metadata.rs:WorkspaceGraph`, `crates/tooling/noko-archtest/src/rules.rs:check_graph_with_forbids`, `crates/tooling/noko-archtest/tests/boundaries.rs`.

---

## 3. Deliverables and Contracts

### 3.1 Root `Cargo.toml` and `Cargo.lock`

- Append to `workspace.default-members`:
  - `"crates/core/noko-surface"`
  - `"crates/core/noko-observe"`
  - `"crates/core/noko-specialist"`
  - `"crates/core/noko-distributed"`
  - `"crates/core/noko-runner"`
- Regenerate `Cargo.lock` offline via `CARGO_TERM_QUIET=true cargo check --workspace --all-targets` and verify zero new uncached packages are introduced.

### 3.2 Pre-Scaffolded `crates/core/*` Manifests and `src/lib.rs` Stubs

Every manifest inherits `version`, `edition`, `rust-version`, `license`, `repository`, and `[lints] workspace = true`. Every `src/lib.rs` contains only a crate doc comment and `#![forbid(unsafe_code)]`.

1. `crates/core/noko-surface/Cargo.toml`:
   - `[dependencies]`: empty (zero workspace and zero external dependencies).
   - `[dev-dependencies]`: empty.
2. `crates/core/noko-observe/Cargo.toml` (SQLite-free):
   - `[dependencies]`: `noko-clock`, `noko-workflow`, `noko-session`, `noko-loop`, `chrono = { workspace = true, features = ["serde"] }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`.
3. `crates/core/noko-specialist/Cargo.toml`:
   - `[dependencies]`: `noko-clock`, `noko-workflow`, `noko-session`, `noko-store-sqlite`, `chrono = { workspace = true, features = ["serde"] }`, `ring = { workspace = true }`, `rusqlite = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`.
   - `[dev-dependencies]`: `noko-sqlitex = { path = "../../foundation/noko-sqlitex" }`, `proptest = { workspace = true }`, `tempfile = { workspace = true }`.
4. `crates/core/noko-distributed/Cargo.toml` (SQLite-free):
   - `[dependencies]`: `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-workflow`, `noko-session`, `chrono = { workspace = true, features = ["serde"] }`, `ring = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio = { workspace = true, features = ["macros", "rt-multi-thread", "sync", "time"] }`, `tokio-util = { workspace = true }`, `uuid = { workspace = true, features = ["v4"] }`.
   - `[target.'cfg(unix)'.dependencies]`: `rustix = { workspace = true, features = ["fs", "process"] }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`, `tempfile = { workspace = true }`.
5. `crates/core/noko-runner/Cargo.toml` (feature-unification-proof SQLite/memory/bot isolation):
   - `[dependencies]`: `noko-clock`, `noko-fsafe`, `noko-redact`, `noko-workflow`, `noko-session`, `noko-loop`, `noko-distributed`, `chrono = { workspace = true, features = ["serde"] }`, `ring = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio = { workspace = true, features = ["macros", "rt-multi-thread", "sync", "time"] }`, `tokio-util = { workspace = true }`, `uuid = { workspace = true, features = ["v4"] }`.
   - `[dev-dependencies]`: `noko-memory = { path = "../noko-memory" }`, `noko-store-sqlite = { path = "../noko-store-sqlite" }`, `proptest = { workspace = true }`, `tempfile = { workspace = true }`.

### 3.3 `crates/tooling/noko-archtest` `RuleId::CoreIsolation` (`IMPL-04B-DR-03`)

- `src/lib.rs`: add `RuleId::CoreIsolation` variant.
- `src/metadata.rs`:
  - Preserve `Package { name, path, dependencies }` unchanged so existing tests keep working.
  - Add `pub normal_closures: BTreeMap<String, BTreeSet<String>>` to `WorkspaceGraph` (with `WorkspaceGraph::with_normal_closures` constructor; `WorkspaceGraph::new` initializes `normal_closures` to `BTreeMap::new()`).
  - In `WorkspaceGraph::load`, walk `metadata.resolve` starting at each workspace member ONLY along edges where `dep.dep_kinds.iter().any(|k| k.kind == cargo_metadata::DependencyKind::Normal)` across ALL resolved packages (both workspace AND external packages), recording the transitive set of resolved package names in `normal_closures[member.name]`.
- `src/rules.rs`:
  - In `check_graph_with_forbids`, inspect `graph.normal_closures` (falling back to transitive closure of `Package.dependencies` only when `normal_closures` does not contain a synthetic package name, so existing unit tests without explicit `normal_closures` still work):
    1. For `noko-runner`: reject any name in `normal_closure` matching `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-memory`, or `noko-bot` (`RuleId::CoreIsolation`).
    2. For `noko-observe`: reject any name in `normal_closure` matching `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, or `libsqlite3-sys` (`RuleId::CoreIsolation`).
    3. For `noko-surface`: reject ANY entry in `normal_closure` (must be completely empty — zero workspace `noko-*` and zero external crates) (`RuleId::CoreIsolation`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - `cargo_metadata` `Node.deps` mixes `Normal`, `Development`, and `Build` dependency kinds. Always filter `dep.dep_kinds.iter().any(|k| k.kind == cargo_metadata::DependencyKind::Normal)` when building `normal_closures`, AND traverse into non-workspace external nodes so `rusqlite -> libsqlite3-sys` and direct `libsqlite3-sys` or `serde_json` are both captured.
  - Do NOT treat `noko-runner`'s `[dev-dependencies]` (`noko-store-sqlite`, `noko-memory`) as `CoreIsolation` violations.
  - Keep every Rust file in `crates/tooling/noko-archtest` strictly `< 1000` lines (`tests/boundaries.rs` is already 727 lines — add new `CoreIsolation` tests in a new `crates/tooling/noko-archtest/tests/core_isolation.rs` integration test file!).
- **Test cases (`crates/tooling/noko-archtest/tests/core_isolation.rs`, input -> expected)**:
  - `noko-surface` with `serde_json` (external) in normal closure -> `RuleId::CoreIsolation` violation.
  - `noko-surface` with `noko-workflow` (workspace) in normal closure -> `RuleId::CoreIsolation` violation.
  - `noko-surface` with empty normal closure -> zero `CoreIsolation` violations.
  - `noko-runner` with direct or transitive `libsqlite3-sys`, `rusqlite`, `noko-sqlitex`, `noko-store-sqlite`, `noko-memory`, or `noko-bot` in normal closure -> `RuleId::CoreIsolation` violation for each.
  - `noko-observe` with direct or transitive `libsqlite3-sys`, `rusqlite`, `noko-sqlitex`, or `noko-store-sqlite` in normal closure -> `RuleId::CoreIsolation` violation for each.
  - `noko-runner` with `noko-store-sqlite` and `noko-memory` ONLY in `Package.dependencies` (dev-dependency) and absent from `normal_closures["noko-runner"]` -> zero `CoreIsolation` violations.
  - Live workspace `check_workspace(root)` with all 5 pre-scaffolded Phase 4B crates -> zero violations.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check --workspace --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-archtest -p noko-surface -p noko-observe -p noko-specialist -p noko-distributed -p noko-runner -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-archtest -p noko-surface -p noko-observe -p noko-specialist -p noko-distributed -p noko-runner --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked`
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-runner -e normal` -> confirms zero `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-memory`, `noko-bot`.
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-observe -e normal` -> confirms zero `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`.
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-surface -e normal` -> confirms single root node with zero dependencies.

### Completion Criteria

- [x] Root `Cargo.toml` wires all 5 Phase 4B crates into `default-members` and preserves `[profile.dev]` / `[profile.dev.package."*"]` / `[profile.release]` verbatim
- [x] All 5 `crates/core/noko-*/{Cargo.toml,src/lib.rs}` scaffolds exist with `[lints] workspace = true` and offline `Cargo.lock` resolves under `--locked`
- [x] `noko-archtest` implements `RuleId::CoreIsolation` over `DependencyKind::Normal` full transitive closures with all required negative and dev-only fixtures in `tests/core_isolation.rs`
- [x] All verification commands exit `0` and every touched `.rs` file is `< 1000` lines; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/architecture.md` (§§3.8, 7.1) and `design-docs/specs/design-workflow-runner.md` (§1, §2 Rule 6, `IMPL-04B-DR-03`).
- Pending Wave 1 execution.

### Session: 2026-11-29 (Step 6 Implementation)
- Added five Phase 4B scaffolds, workspace default members, and offline-resolved lockfile entries.
- Implemented normal-dependency transitive isolation including external packages; added synthetic, dev-only, and live metadata regression fixtures.
- All seven assigned gates passed; architecture nextest ran 23 tests with zero failures. Complete logs are under `tmp/impl-04b-p4b-core-crates/p4b-01-workspace-scaffolds-archtest/`.
- Formal review and workflow finalization remain downstream.
