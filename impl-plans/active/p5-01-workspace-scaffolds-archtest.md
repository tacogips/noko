# IMPL-05 Wave 1: Workspace Wiring, 5 Phase 5 Crate Scaffolds, Lockfile, and noko-archtest CoreIsolation

**Plan ID**: `p5-01-workspace-scaffolds-archtest`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p5-work-runtime.md`, `impl-plans/active/p5-dirtxn-retention.md`, `impl-plans/active/p5-pkg-registry.md`
**Depends On**: None
**Design Reference**: `design-docs/specs/architecture.md` (§§3.5, 7.1, 7.2); `design-docs/specs/dependencies.md` (`IMPL-05-DR-03`); `design-docs/specs/design-work-pkg-registry.md` (§§1.1–1.2, 10.1 `IMPL-05-DR-01`, `IMPL-05-DR-02`, `IMPL-05-DR-03`, `IMPL-05-DR-06`); `design-docs/specs/decisions.md` (`D12`, `D14`, `D15`, `D19`, `D20`, `D21`, `D22`)

---

## 1. Intent, Context, and Ownership

Prepare the Cargo workspace, offline lockfile, all 5 named Phase 5 Layer 4 Cargo packages, and automated `noko-archtest` isolation enforcement so Waves 2–5 can implement each crate independently under `--locked` with zero `Cargo.toml` or `Cargo.lock` contention:

1. Update root `Cargo.toml`:
   - Append all **5 named Layer 4 Cargo packages** (`crates/core/noko-work`, `crates/core/noko-dirtxn`, `crates/core/noko-retention`, `crates/core/noko-pkg`, `crates/core/noko-registry`) to `workspace.default-members` (already matched by `workspace.members = [..., "crates/core/*", ...]`), preserving the Option A narrowed set (do NOT add plugins) and preserving `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.lints]`, and root `[package]` verbatim.
   - Promote ONLY verified offline-cached crates into `[workspace.dependencies]`:
     - `icu_normalizer = { version = "=2.3.0" }` (already present in `Cargo.lock` with `compiled_data`)
     - `miniz_oxide = { version = "=0.8.9" }` (present in pre-populated `CARGO_HOME` with cached `adler2 = "=2.0.1"`, zero uncached transitive dependencies)
2. Pre-scaffold complete `Cargo.toml` manifests (`[lints] workspace = true` inheriting `unsafe_code = "forbid"` and `clippy::all = "deny"`) and minimal compiling 2-line `src/lib.rs` stubs for all 5 packages (`crates/core/{noko-work,noko-dirtxn,noko-retention,noko-registry,noko-pkg}`).
3. Regenerate `Cargo.lock` strictly offline (`--offline`) and verify `--locked` passes with zero uncached downloads.
4. Extend `crates/tooling/noko-archtest` `RuleId::CoreIsolation` (`IMPL-05-DR-06`) over `DependencyKind::Normal` transitive closures for all 5 new packages and all Phase 4 core crates.

### Write Ownership

- **writePaths**: `Cargo.toml`, `Cargo.lock`, `crates/core/noko-work/Cargo.toml`, `crates/core/noko-work/src/lib.rs`, `crates/core/noko-dirtxn/Cargo.toml`, `crates/core/noko-dirtxn/src/lib.rs`, `crates/core/noko-retention/Cargo.toml`, `crates/core/noko-retention/src/lib.rs`, `crates/core/noko-registry/Cargo.toml`, `crates/core/noko-registry/src/lib.rs`, `crates/core/noko-pkg/Cargo.toml`, `crates/core/noko-pkg/src/lib.rs`, `crates/tooling/noko-archtest/src`, `crates/tooling/noko-archtest/tests`, `impl-plans/active/p5-01-workspace-scaffolds-archtest.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or `design-docs/`.
- Do NOT alter `[profile.dev]`, `[profile.dev.package."*"]`, `[profile.release]`, `[workspace.lints]`, or root `[package]` in `Cargo.toml`, and do NOT re-add `crates/plugins/*` to `default-members`.
- Do NOT add any uncached crate (`zip`, `tar`, `flate2`, `unicode-normalization`, `unicode-segmentation`, `jsonschema`, `sha2`, `hmac`, `md-5`) to `Cargo.toml` or `Cargo.lock`.
- Do NOT add any SQLite or `noko-memory` dependency to `noko-dirtxn` or `noko-registry`, and do NOT add any Phase 5 crate (`noko-work`, `noko-dirtxn`, `noko-registry`, `noko-pkg`) to `noko-retention` or any Phase 4 crate.
- Do NOT implement domain logic in the 5 `src/lib.rs` stubs; keep each stub to a crate doc comment and `#![forbid(unsafe_code)]`.

---

## 2. Repository Patterns to Follow

- Root manifest & Option A `default-members`: `Cargo.toml:1-132`.
- Phase 4B scaffold precedent: `impl-plans/active/p4b-01-workspace-scaffolds-archtest.md`, `crates/core/noko-runner/Cargo.toml`, `crates/core/noko-specialist/Cargo.toml`.
- Architecture rules & tests: `crates/tooling/noko-archtest/src/rules.rs:check_graph_with_forbids`, `crates/tooling/noko-archtest/tests/core_isolation.rs`.

---

## 3. Deliverables and Contracts

### 3.1 Root `Cargo.toml` and `Cargo.lock`

- Append to `workspace.default-members`:
  - `"crates/core/noko-work"`
  - `"crates/core/noko-dirtxn"`
  - `"crates/core/noko-retention"`
  - `"crates/core/noko-registry"`
  - `"crates/core/noko-pkg"`
- Add to `[workspace.dependencies]`:
  - `icu_normalizer = { version = "=2.3.0" }`
  - `miniz_oxide = { version = "=0.8.9" }`
- Regenerate `Cargo.lock` strictly offline via `CARGO_TERM_QUIET=true cargo check --offline --all-targets` and confirm `cargo metadata --locked --offline --no-deps --format-version 1` lists all 5 packages in members and `workspace_default_members`.

### 3.2 Pre-Scaffolded `crates/core/*` Manifests and `src/lib.rs` Stubs

Every manifest inherits `version`, `edition`, `rust-version`, `license`, `repository`, and `[lints] workspace = true` (omit `noko-workspace-hack` to avoid unused-dependency warnings). Every `src/lib.rs` contains only `//! <crate summary>` and `#![forbid(unsafe_code)]`.

1. `crates/core/noko-work/Cargo.toml`:
   - `[dependencies]`: `noko-clock`, `noko-fsafe`, `noko-redact`, `noko-sqlitex` (path `../../foundation/*`), `noko-workflow`, `noko-session`, `noko-store-sqlite` (path `../*`), `chrono = { workspace = true, features = ["serde"] }`, `ring = { workspace = true }`, `rusqlite = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio = { workspace = true, features = ["macros", "rt-multi-thread", "sync", "time"] }`, `tokio-util = { workspace = true }`, `uuid = { workspace = true, features = ["v4"] }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`, `tempfile = { workspace = true }`.
2. `crates/core/noko-retention/Cargo.toml` (Phase 4 independent; zero Phase 5 deps):
   - `[dependencies]`: `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-procrun`, `noko-sqlitex` (path `../../foundation/*`), `noko-session` (path `../noko-session`), `chrono = { workspace = true, features = ["serde"] }`, `rusqlite = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio = { workspace = true, features = ["macros", "rt-multi-thread", "sync", "time"] }`, `tokio-util = { workspace = true }`.
   - `[dev-dependencies]`: `noko-store-sqlite = { path = "../noko-store-sqlite" }`, `noko-workflow = { path = "../noko-workflow" }`, `proptest = { workspace = true }`, `tempfile = { workspace = true }`.
3. `crates/core/noko-dirtxn/Cargo.toml` (zero SQL; zero `noko-work`/`noko-retention`/`noko-registry`/`noko-pkg`):
   - `[dependencies]`: `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-procrun` (path `../../foundation/*`), `noko-workflow` (path `../noko-workflow`), `chrono = { workspace = true, features = ["serde"] }`, `ring = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio-util = { workspace = true }`, `uuid = { workspace = true, features = ["v4"] }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`, `tempfile = { workspace = true }`.
4. `crates/core/noko-registry/Cargo.toml` (zero SQL; consumes `noko-dirtxn`; zero `noko-pkg`/`noko-work`/`noko-retention`):
   - `[dependencies]`: `noko-clock`, `noko-cron`, `noko-flock`, `noko-fsafe`, `noko-redact`, `noko-routine` (path `../../foundation/*`), `noko-workflow`, `noko-dirtxn` (path `../*`), `chrono = { workspace = true, features = ["serde"] }`, `regex = { workspace = true }`, `ring = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `subtle = { workspace = true }`, `thiserror = { workspace = true }`, `toml = { workspace = true }`, `uuid = { workspace = true, features = ["v4"] }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`, `tempfile = { workspace = true }`.
5. `crates/core/noko-pkg/Cargo.toml` (strictly one-way `noko-pkg -> noko-registry -> noko-dirtxn` + `noko-pkg -> noko-dirtxn`; zero `noko-work`/`noko-retention`):
   - `[dependencies]`: `noko-clock`, `noko-flock`, `noko-fsafe`, `noko-httpx`, `noko-procrun`, `noko-redact` (path `../../foundation/*`), `noko-workflow`, `noko-dirtxn`, `noko-registry` (path `../*`), `bytes = { workspace = true }`, `chrono = { workspace = true, features = ["serde"] }`, `form_urlencoded = { workspace = true }`, `http = { workspace = true }`, `icu_normalizer = { workspace = true }`, `miniz_oxide = { workspace = true }`, `regex = { workspace = true }`, `ring = { workspace = true }`, `serde = { workspace = true, features = ["derive"] }`, `serde_json = { workspace = true }`, `thiserror = { workspace = true }`, `tokio = { workspace = true, features = ["macros", "rt-multi-thread", "sync", "time"] }`, `tokio-util = { workspace = true }`, `toml = { workspace = true }`, `url = { workspace = true }`, `uuid = { workspace = true, features = ["v4"] }`.
   - `[dev-dependencies]`: `proptest = { workspace = true }`, `tempfile = { workspace = true }`, `wiremock = { workspace = true }`.

### 3.3 `crates/tooling/noko-archtest` Phase 4/5 `CoreIsolation` Rules (`IMPL-05-DR-06`)

Extend `crates/tooling/noko-archtest/src/rules.rs::check_graph_with_forbids` over `normal_closures` (with existing `synthetic_closure` fallback) to enforce:
- `noko-retention`: forbids `noko-work`, `noko-dirtxn`, `noko-registry`, `noko-pkg`, `noko-plugin`, and any package under `crates/plugins`.
- `noko-dirtxn`: forbids `noko-work`, `noko-retention`, `noko-registry`, `noko-pkg`, `noko-memory`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-store-sqlite`, `noko-plugin`, and any package under `crates/plugins`.
- `noko-registry`: forbids `noko-pkg`, `noko-work`, `noko-retention`, `noko-memory`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-store-sqlite`, `noko-plugin`, and any package under `crates/plugins`.
- `noko-work`: forbids `noko-dirtxn`, `noko-registry`, `noko-pkg`, `noko-retention`, `noko-plugin`, and any package under `crates/plugins`.
- `noko-pkg`: forbids `noko-work`, `noko-retention`, `noko-plugin`, and any package under `crates/plugins`.
- All Phase 4 core crates (`noko-workflow`, `noko-memory`, `noko-session`, `noko-store-sqlite`, `noko-loop`, `noko-runner`, `noko-distributed`, `noko-specialist`, `noko-observe`, `noko-surface`): forbid `noko-work`, `noko-dirtxn`, `noko-registry`, `noko-pkg` (preserving existing `noko-runner`, `noko-observe`, and `noko-surface` rules).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT touch `crates/foundation/noko-workspace-hack/Cargo.toml` or run network Cargo fetches; regenerate `Cargo.lock` strictly with `--offline`.
  - Check both explicit forbidden crate names AND `crates/plugins/*` paths in `normal_closures` (by looking up closure member names in `graph.packages` or matching `noko-plugin-*` / `under(dep, "crates/plugins")`).
  - Keep every `.rs` file in `crates/tooling/noko-archtest` strictly `< 1000` lines.
- **Test cases (`crates/tooling/noko-archtest/tests/core_isolation.rs`, input -> expected)**:
  - `noko-retention` normal closure containing `noko-dirtxn`, `noko-registry`, `noko-pkg`, `noko-work`, or a `crates/plugins/*` crate -> `RuleId::CoreIsolation` violation for each.
  - `noko-dirtxn` and `noko-registry` normal closures containing `noko-memory`, `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-pkg`, or `noko-work` -> `RuleId::CoreIsolation` violation for each.
  - `noko-work` normal closure containing `noko-dirtxn`, `noko-registry`, `noko-pkg`, or `noko-retention` -> `RuleId::CoreIsolation` violation for each.
  - `noko-pkg` normal closure containing `noko-work` or `noko-retention` -> `RuleId::CoreIsolation` violation; containing `noko-registry` and `noko-dirtxn` -> zero violations.
  - Any Phase 4 core crate (`noko-workflow`, `noko-session`, `noko-store-sqlite`, `noko-runner`, etc.) with a Phase 5 crate in normal closure -> `RuleId::CoreIsolation` violation.
  - Live workspace `check_workspace(root)` with all 5 pre-scaffolded packages -> zero violations; `noko-dirtxn` and `noko-registry` normal closures exclude `rusqlite`/`libsqlite3-sys`/`noko-memory`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo metadata --locked --offline --no-deps --format-version 1` -> lists `noko-work`, `noko-dirtxn`, `noko-retention`, `noko-pkg`, `noko-registry` in workspace members and `workspace_default_members` with zero plugins added to `workspace_default_members`.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-archtest -p noko-work -p noko-dirtxn -p noko-retention -p noko-registry -p noko-pkg -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-archtest -p noko-work -p noko-dirtxn -p noko-retention -p noko-registry -p noko-pkg --all-targets --locked --offline -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked --offline`
- `CARGO_TERM_QUIET=true cargo tree --locked --offline -p noko-dirtxn -e normal` and `CARGO_TERM_QUIET=true cargo tree --locked --offline -p noko-registry -e normal` -> confirm zero `rusqlite`, `libsqlite3-sys`, `noko-sqlitex`, `noko-memory`, `noko-store-sqlite`.
- `CARGO_TERM_QUIET=true cargo tree --locked --offline -p noko-retention -e normal` -> confirms zero `noko-work`, `noko-dirtxn`, `noko-registry`, `noko-pkg`.

### Completion Criteria
- [x] Root `Cargo.toml` Option A `default-members`, `[workspace.dependencies]`, and offline `Cargo.lock` updated cleanly preserving dev/release profiles
- [x] All 5 package manifests and compiling `#![forbid(unsafe_code)]` stubs created under `crates/core/`
- [x] `noko-archtest` Phase 4/5 `CoreIsolation` rules and tests implemented and passing with 0 violations
- [x] All verification commands exit `0` and Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 1 workspace scaffold, offline lockfile, and `noko-archtest` `CoreIsolation` plan.
**Notes**: Ready for implementation dispatch.

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Revision — IMPL-05-PLAN-01)
**Tasks Completed**: Added `bytes = { workspace = true }` to `crates/core/noko-pkg/Cargo.toml` `[dependencies]` (§3.2 item 5) so Wave 5 `p5-07-noko-pkg` can construct `http::Request<bytes::Bytes>` for `noko_httpx::HttpDoer::execute` without modifying manifests.

### Session: 2026-11-29 (IMPL-05 Step 6 Implementation)
**Tasks Completed**: Added the five workspace scaffolds, offline lockfile, and Phase 4/5 normal-closure isolation rules and tests.
**Verification**: Offline all-target check, scoped metadata, format, clippy, nextest (28 passed), and three dependency-tree checks passed. Complete logs are in `tmp/impl-05-p5-work-dirtxn-retention-pkg-registry/p5-01-workspace-scaffolds-archtest/`.
**Notes**: Formal review and downstream implementation remain pending.
