# Implementation Plan: D41-10C Clean Temporary `noko_sqlitex::turso::` Imports (Root `src/`, `tests/`, Formal Harness, `noko-runner` Tests)

- **Plan ID**: `d41-10c-clean-imports-root-and-harness`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**: `["d41-09-promote-facade-and-remove-sqlite"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§5.1, §6.2 Wave 5)
- **Related Plans**:
  - **Depends On**: `d41-09-promote-facade-and-remove-sqlite.md`
  - **Parallel Siblings (Wave 5)**: `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`
  - **Next (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**: See manifest `plans[d41-10c-clean-imports-root-and-harness].writePaths` (exact validated set covering 100% of Wave 2–3 files in root `src/` and `tests/`, `crates/tooling/noko-formal-harness` including `src/adapters/core/session_store.rs`, `src/storediff/specialist`, and `tests/storediff_session.rs`, `crates/core/noko-runner/{src/runner/execution/tests/riela_resume.rs,tests/{fanout_external,rerun_review_findings,route_publication}.rs}`, split-safe companion submodules `src/composition/execution/resolve/helpers.rs`, `src/composition/execution/tests/build/helpers.rs`, `src/composition/mesh/helpers.rs`, artifact root `target/d41-10c`, plus `impl-plans/active/d41-10c-clean-imports-root-and-harness.md`).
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

- Verify zero remaining `noko_sqlitex::turso` imports across `src/`, `tests/`, `crates/tooling/`, and `crates/core/noko-runner/`, and verify `noko`, `noko-formal-harness`, and `noko-runner` pass `cargo check --offline --locked --all-targets`, `clippy`, and `fmt`.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled), and `CARGO_TARGET_DIR=target/d41-10c`.

1. `sh -c 'rg -n "noko_sqlitex::turso" src/ tests/ crates/tooling/ crates/core/noko-runner/; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10c cargo check --offline --locked -p noko -p noko-formal-harness -p noko-runner --all-targets` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10c cargo clippy --offline --locked -p noko -p noko-formal-harness -p noko-runner --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10c cargo fmt -p noko -p noko-formal-harness -p noko-runner -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `rg -n 'noko_sqlitex::turso' src/ tests/ crates/tooling/ crates/core/noko-runner/` exits `1`.
- [ ] `noko`, `noko-formal-harness`, and `noko-runner` pass `cargo check --offline --locked --all-targets`, `clippy`, and `fmt`; progress log updated.

## Progress Log

- 2026-12-13: Plan authored and amended (round 1 `target/d41-10c`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): mirrored `d41-03` formal-harness paths (`session_store.rs`, `storediff_session.rs`) and added `--offline` flags to all `--locked` Cargo verification commands.
