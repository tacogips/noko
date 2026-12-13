# Implementation Plan: D41-09 Promote `noko-sqlitex` Facade, Remove SQLite Dependencies, and Externalize `noko-archtest` Bans

- **Plan ID**: `d41-09-promote-facade-and-remove-sqlite`
- **Status**: `Ready`
- **Wave**: `4`
- **Depends On**: `["d41-02-memory-turso", "d41-03-session-core-cluster", "d41-04-knowledge-search-stores", "d41-05-web-x-apple-plugins", "d41-06-tasks-store-and-snapshot", "d41-07-bot-orchestrator-mesh", "d41-08-webhooky-plugin-and-harness"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§1.4, §2, §5.1, §5.5, §6.2 Wave 5, §7)
  - `design-docs/specs/architecture.md` (§3.1, §3.8 `CoreIsolation`)
  - `design-docs/specs/dependencies.md` (§2.2)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-02`..`d41-08`
  - **Next (Wave 5 Parallel)**: `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
  - **Final Gate (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**:
  - `Cargo.toml`
  - `Cargo.lock`
  - `deny.toml`
  - `crates/foundation/noko-sqlitex`
  - `crates/foundation/noko-workspace-hack/Cargo.toml`
  - `crates/tooling/noko-archtest`
  - `testdata/archtest/storage-isolation-bans.toml`
  - `crates/core/noko-memory/Cargo.toml`
  - `crates/core/noko-retention/Cargo.toml`
  - `crates/core/noko-specialist/Cargo.toml`
  - `crates/core/noko-store-sqlite/Cargo.toml`
  - `crates/core/noko-work/Cargo.toml`
  - `crates/plugins/web/cli/Cargo.toml`
  - `crates/plugins/web/store/Cargo.toml`
  - `crates/plugins/webhooky/cli/Cargo.toml`
  - `crates/plugins/webhooky/verify/Cargo.toml`
  - `crates/services/noko-adapter/Cargo.toml`
  - `crates/services/noko-bot/Cargo.toml`
  - `crates/services/noko-knowledge/Cargo.toml`
  - `crates/services/noko-mesh/Cargo.toml`
  - `crates/services/noko-orchestrator/Cargo.toml`
  - `crates/services/noko-search/Cargo.toml`
  - `crates/services/noko-tasks/Cargo.toml`
  - `target/d41-09`
  - `impl-plans/active/d41-09-promote-facade-and-remove-sqlite.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-09"]`

## 1. Intent & Repository Context

After Waves 2–3 (`d41-02` through `d41-08`), zero production or test crates use `rusqlite` directly or the legacy top-level `noko_sqlitex::*` SQLite API — all stores run on `noko_sqlitex::turso::*`.

This serial cutover plan: (1) promotes all `noko_sqlitex::turso::*` items to top-level `noko_sqlitex::*`, deletes all legacy `rusqlite` modules/tests in `crates/foundation/noko-sqlitex`, and leaves ONLY a temporary 1-line `pub use crate as turso;` alias in `crates/foundation/noko-sqlitex/src/lib.rs` (deleted immediately after Wave 5's parallel import cleanup in `d41-11`); (2) removes `rusqlite`, `libsqlite3-sys`, `sqlite-plugin`, direct workspace `bindgen = "=0.72.1"`, and `[profile.dev.package.libsqlite3-sys]` from root `Cargo.toml`, all 17 member `Cargo.toml` files, `noko-workspace-hack/Cargo.toml`, and `Cargo.lock`; and (3) externalizes `noko-archtest`'s storage-isolation ban list and synthetic fixture crate names into `testdata/archtest/storage-isolation-bans.toml` so `rg -ni 'rusqlite' crates/ src/` exits `1` with zero matches while preserving 100% of legacy SQLite and Turso isolation bans and tests (`D41-REMOVAL-GATE`).

## 2. Non-Goals & Forbidden Changes

- Do NOT weaken `noko-archtest` `CoreIsolation` bans or remove legacy SQLite ban coverage; load the full ban list from `testdata/archtest/storage-isolation-bans.toml`.
- Do NOT claim upstream `turso_sdk_kit 0.8.4` / `turso_sync_sdk_kit 0.8.4`'s transitive `bindgen` entry disappears from `Cargo.lock`; only `noko`'s direct workspace `bindgen = "=0.72.1"` entry is removed (upstream transitive `bindgen` is BSD-3-Clause, 0 RustSec advisories).
- Do NOT rewrite `noko_sqlitex::turso::` imports in consumer crates here (handled cleanly in parallel Wave 5 `d41-10a`, `d41-10b`, and `d41-10c`).
- Keep every touched Rust file strictly `< 1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/tooling/noko-archtest/src/rules.rs:load_tier_forbids` (loading policy TOML from workspace root) and `crates/tooling/noko-archtest/tests/core_isolation.rs`.

### 3.1 `crates/foundation/noko-sqlitex` Promotion & Legacy Removal
- Move all modules from `src/turso/` to top-level `src/` (`conn.rs`, `io.rs`, `stmt.rs`, `value.rs`, `cancel.rs`, `options.rs`, `probe.rs`, `migrate.rs`, `error.rs`), deleting all legacy `rusqlite`-backed implementation files and legacy `rusqlite`-only tests.
- In `crates/foundation/noko-sqlitex/src/lib.rs`: export all promoted Turso facade symbols at top level AND include a single temporary compatibility line `pub use crate as turso;` (removed in `d41-11` after Wave 5 cleans consumer imports).
- Remove `rusqlite` from `crates/foundation/noko-sqlitex/Cargo.toml`.

### 3.2 Workspace & Member Manifest Cleanup (`Cargo.toml`, `Cargo.lock`, `noko-workspace-hack`)
- Root `Cargo.toml`: remove `rusqlite`, `sqlite-plugin`, and `bindgen` from `[workspace.dependencies]`; remove `[profile.dev.package.libsqlite3-sys]`.
- Remove `rusqlite` from all 16 remaining member `Cargo.toml` files (`noko-memory`, `noko-retention`, `noko-specialist`, `noko-store-sqlite`, `noko-work`, `web/{cli,store}`, `webhooky/{cli,verify}`, `noko-adapter`, `noko-bot`, `noko-knowledge`, `noko-mesh`, `noko-orchestrator`, `noko-search`, `noko-tasks`), and remove `sqlite-plugin` and `bindgen` from `crates/core/noko-memory/Cargo.toml`.
- Update `crates/foundation/noko-workspace-hack/Cargo.toml` and regenerate `Cargo.lock` so zero `rusqlite`, `libsqlite3-sys`, or `sqlite-plugin` entries remain anywhere in `Cargo.toml` or `Cargo.lock`.

### 3.3 `testdata/archtest/storage-isolation-bans.toml` & `crates/tooling/noko-archtest` (`D41-REMOVAL-GATE`)
- Create `testdata/archtest/storage-isolation-bans.toml`:
```toml
storage = [
  "noko-memory",
  "noko-sqlitex",
  "noko-store-sqlite",
  "turso",
  "turso_core",
  "rusqlite",
  "libsqlite3-sys",
  "sqlite-plugin",
]
```
- `crates/tooling/noko-archtest/src/rules.rs`: replace the hardcoded `let storage = [...]` array with a loader reading `testdata/archtest/storage-isolation-bans.toml` relative to workspace root (with `include_str!` forbidden if it would embed the literal in `crates/`, wait — `include_str!("../../../testdata/archtest/storage-isolation-bans.toml")` does NOT put the literal inside `crates/`! Either runtime `fs::read_to_string(root.join("testdata/archtest/storage-isolation-bans.toml"))` OR `include_str!` relative to `CARGO_MANIFEST_DIR` works cleanly with zero `rusqlite` literal in `crates/`!). Prefer runtime loader (with helper `load_storage_isolation_bans(root: &Path)`) matching `load_tier_forbids` so synthetic tests load the exact policy file from `testdata/archtest/storage-isolation-bans.toml`.
- `crates/tooling/noko-archtest/tests/core_isolation.rs`:
  - Update `loaded_metadata_follows_normal_edges_and_excludes_dev_edges` (lines `111–113`): assert `specialist.contains("turso")` and `specialist.contains("turso_core")` on the live `noko-specialist` normal closure instead of legacy `rusqlite` / `libsqlite3-sys`.
  - Update `live_phase_five_normal_closures_respect_topology` (lines `228–235`) and synthetic isolation tests: load the banned storage crate list from `testdata/archtest/storage-isolation-bans.toml` (zero hardcoded `rusqlite` literals inside `crates/`), and assert that direct/transitive normal edges from `noko-runner`/`noko-observe`/`noko-dirtxn`/`noko-registry` to EVERY listed storage crate (both Turso and legacy SQLite entries) fail `RuleId::CoreIsolation`, while `[dev-dependencies]` edges from `noko-runner` to `noko-store-sqlite`/`noko-memory` pass.

## 4. Key Pitfalls & What Not To Do

- Do NOT leave any comment, test literal, or doc string containing `rusqlite` anywhere inside `crates/`, `src/`, or `tests/` — `rg -ni 'rusqlite' crates/ src/ tests/` MUST exit `1` (zero matches, zero scanner error).
- Do NOT remove `pub use crate as turso;` yet — Wave 5 (`d41-10a`, `d41-10b`, `d41-10c`) needs it to compile cleanly while updating consumer imports; `d41-11` removes it.
- Verify `Cargo.lock` contains ZERO `rusqlite`, `libsqlite3-sys`, or `sqlite-plugin` entries after regeneration.

## 5. Test Cases

- `noko-archtest` `core_isolation`: `loaded_metadata_follows_normal_edges_and_excludes_dev_edges` verifies `turso`/`turso_core` on live `noko-specialist`; `live_phase_five_normal_closures_respect_topology` and synthetic tests verify direct and transitive normal edges to every entry in `testdata/archtest/storage-isolation-bans.toml` (`turso`, `turso_core`, legacy SQLite entries, `noko-sqlitex`, `noko-store-sqlite`) fail `RuleId::CoreIsolation`; `noko-runner` dev-dependency on `noko-store-sqlite`/`noko-memory` passes.
- `noko-sqlitex`: entire promoted Turso test suite passes without `rusqlite`.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP`:

1. `rg -ni 'rusqlite' crates/ src/ tests/` -> MUST exit `1` (zero matches).
2. `rg -n 'rusqlite|libsqlite3-sys|sqlite-plugin' Cargo.toml Cargo.lock` -> MUST exit `1` (zero matches).
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-09 cargo nextest run -p noko-sqlitex -p noko-archtest` -> exit `0`.
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-09 cargo check --workspace` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-09 cargo clippy -p noko-sqlitex -p noko-archtest --all-targets -- -D warnings` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-09 cargo fmt -p noko-sqlitex -p noko-archtest -- --check` -> exit `0`.
7. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-09 cargo audit` -> exit `0`.
8. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-09 cargo deny check advisories bans licenses sources` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-sqlitex` promoted to top-level Turso API (with temporary `pub use crate as turso;`) and all legacy SQLite code deleted.
- [ ] `rusqlite`, `libsqlite3-sys`, `sqlite-plugin`, direct workspace `bindgen`, and `[profile.dev.package.libsqlite3-sys]` removed from all manifests and `Cargo.lock`.
- [ ] `testdata/archtest/storage-isolation-bans.toml` created and loaded by `noko-archtest`; `core_isolation.rs:111-113` checks `turso`/`turso_core` and lines `228-235` load from TOML; `core_isolation` tests pass.
- [ ] Both `rg` scans (including `tests/`) exit `1`, workspace `cargo check`, `cargo audit`, and `cargo deny check` exit `0`, and progress log is updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-09` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-09"]`), and pass `CARGO_TARGET_DIR=target/d41-09` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-09`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Revised per `D41-PLAN-01`, `D41-PLAN-03`, and `D41-PLAN-04` to direct exact `core_isolation.rs:111-113` and `228-235` updates, include `migrate.rs` in promotion, extend `rg` to `tests/`, and reference Wave 5 sibling `d41-10c`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-09` and pass `CARGO_TARGET_DIR=target/d41-09` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-09`, superseding the generic Fast Verification `sccache` default.
