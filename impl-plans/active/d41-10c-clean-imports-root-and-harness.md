# Implementation Plan: D41-10C Clean Temporary `noko_sqlitex::turso::` Imports (Root `src/`, `tests/`, Formal Harness, `noko-runner` Tests)

- **Plan ID**: `d41-10c-clean-imports-root-and-harness`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**: `["d41-09-promote-facade-and-remove-sqlite"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§5.1, §6.2 Wave 5)
- **Related Plans**:
  - **Depends On**: `d41-09-promote-facade-and-remove-sqlite.md`
  - **Parallel Siblings (Wave 5)**: `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`
  - **Next (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**: See manifest `plans[d41-10c-clean-imports-root-and-harness].writePaths` (exact validated set covering 100% of Wave 2–3 files in root `src/` and `tests/`, `crates/tooling/noko-formal-harness` including `src/storediff/specialist`, `crates/core/noko-runner/{src/runner/execution/tests/riela_resume.rs,tests/{fanout_external,rerun_review_findings,route_publication}.rs}`, split-safe companion submodules `src/composition/execution/resolve/helpers.rs`, `src/composition/execution/tests/build/helpers.rs`, `src/composition/mesh/helpers.rs`, artifact root `target/d41-10c`, plus `impl-plans/active/d41-10c-clean-imports-root-and-harness.md`).
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-10c"]`

## 1. Intent & Repository Context

Parallel sibling to `d41-10a` (core crates) and `d41-10b` (services, plugins, binaries): replaces every temporary `noko_sqlitex::turso::` import path with canonical top-level `noko_sqlitex::` across 100% of Wave 2–3 touched files in root `src/`, root `tests/`, `crates/tooling/noko-formal-harness`, and `crates/core/noko-runner` tests, keeping every Wave 5 plan comfortably under the 512-entry snapshot cap so `d41-11` can remove `pub use crate as turso;` cleanly.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-sqlitex/`, `crates/core/{noko-memory,noko-store-sqlite,noko-work,noko-specialist,noko-retention}/` (owned by `d41-10a`), or `crates/services/`, `crates/plugins/`, `bins/` (owned by `d41-10b`).
- Do NOT alter runtime behavior, SQL queries, or test assertions beyond canonicalizing `noko_sqlitex::turso::` -> `noko_sqlitex::`.

## 3. Target Files, Exact Symbols & Signatures

- Across all `.rs` files in `Write Paths` (`src/`, `tests/`, `crates/tooling/noko-formal-harness/`, `crates/core/noko-runner/`):
  - Replace every `noko_sqlitex::turso::` occurrence with `noko_sqlitex::` (including `src/composition/instances/tui_snapshot.rs`, `tests/serve_autonomy_e2e.rs`, `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs`, and any split submodules created in `d41-03` or `d41-07`).

## 4. Key Pitfalls & What Not To Do

- Do NOT miss newly split submodules (`src/composition/execution/resolve/helpers.rs`, `src/composition/execution/tests/build/helpers.rs`, `src/composition/mesh/helpers.rs`, `crates/tooling/noko-formal-harness/src/storediff/specialist/*`); verify with `rg -n 'noko_sqlitex::turso' src/ tests/ crates/tooling/ crates/core/noko-runner/` exiting `1`.

## 5. Test Cases

- Verify zero remaining `noko_sqlitex::turso` imports across `src/`, `tests/`, `crates/tooling/`, and `crates/core/noko-runner/`, and verify `noko`, `noko-formal-harness`, and `noko-runner` pass `cargo check --locked --all-targets`, `clippy`, and `fmt`.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

1. `rg -n 'noko_sqlitex::turso' src/ tests/ crates/tooling/ crates/core/noko-runner/` -> exit `1` (zero matches).
2. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10c cargo check --locked -p noko -p noko-formal-harness -p noko-runner --all-targets` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10c cargo clippy --locked -p noko -p noko-formal-harness -p noko-runner --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10c cargo fmt -p noko -p noko-formal-harness -p noko-runner -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `rg -n 'noko_sqlitex::turso' src/ tests/ crates/tooling/ crates/core/noko-runner/` exits `1`.
- [ ] `noko`, `noko-formal-harness`, and `noko-runner` pass `cargo check --locked --all-targets`, `clippy`, and `fmt`; progress log updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-10c` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-10c"]`), and pass `CARGO_TARGET_DIR=target/d41-10c` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-10c`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored per `D41-PLAN-01` and `D41-PLAN-03` to split Wave 5 cleanly under the 512-entry cap with 100% coverage of Wave 2–3 `src/`, `tests/`, `noko-formal-harness`, and `noko-runner` files.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-10c` and pass `CARGO_TARGET_DIR=target/d41-10c` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-10c`, superseding the generic Fast Verification `sccache` default.
