# Implementation Plan: D41-10A Clean Temporary `noko_sqlitex::turso::` Imports (Core Crates)

- **Plan ID**: `d41-10a-clean-imports-core`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**: `["d41-09-promote-facade-and-remove-sqlite"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§5.1, §6.2 Wave 5)
- **Related Plans**:
  - **Depends On**: `d41-09-promote-facade-and-remove-sqlite.md`
  - **Parallel Siblings (Wave 5)**: `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
  - **Next (Wave 6)**: `d41-11-final-integration-gate.md`
- **Write Paths**:
  - `crates/core/noko-memory/src`
  - `crates/core/noko-memory/tests`
  - `crates/core/noko-store-sqlite/src`
  - `crates/core/noko-store-sqlite/tests`
  - `crates/core/noko-work/src`
  - `crates/core/noko-work/tests`
  - `crates/core/noko-specialist/src`
  - `crates/core/noko-specialist/tests`
  - `crates/core/noko-retention/src`
  - `crates/core/noko-retention/tests`
  - `target/d41-10a`
  - `impl-plans/active/d41-10a-clean-imports-core.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-10a"]`

## 1. Intent & Repository Context

`d41-09` promoted `noko_sqlitex::turso::*` to top-level `noko_sqlitex::*` and left a temporary 1-line `pub use crate as turso;` alias so core and service/plugin import cleanups can run in parallel. This plan replaces every `noko_sqlitex::turso::` path with canonical top-level `noko_sqlitex::` across all five migrated core crates (`noko-memory`, `noko-store-sqlite`, `noko-work`, `noko-specialist`, `noko-retention`), automatically covering any submodules created during earlier file splits.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-sqlitex/`, or crates outside `Write Paths`.
- Do NOT alter runtime behavior, SQL queries, or test assertions beyond canonicalizing `noko_sqlitex::turso::` -> `noko_sqlitex::`.

## 3. Target Files, Exact Symbols & Signatures

- Across all `.rs` files in `crates/core/{noko-memory,noko-store-sqlite,noko-work,noko-specialist,noko-retention}/{src,tests}`:
  - Replace `noko_sqlitex::turso::` with `noko_sqlitex::` (including `noko_sqlitex::turso::core::` -> `noko_sqlitex::core::` in `noko-memory` `BoundIo` and `pub use noko_sqlitex::turso::Connection;` -> `pub use noko_sqlitex::Connection;` in `noko-store-sqlite/src/lib.rs`).

## 4. Key Pitfalls & What Not To Do

- Do NOT miss newly split submodules created during `d41-02` or `d41-03`; verify with `rg -n 'noko_sqlitex::turso' crates/core/noko-memory crates/core/noko-store-sqlite crates/core/noko-work crates/core/noko-specialist crates/core/noko-retention` exiting `1` (do not scan `crates/core/noko-runner`, which is owned by parallel sibling `d41-10c`).

## 5. Test Cases

- Verify zero remaining `noko_sqlitex::turso` imports across the five owned core crates and all five compile, pass clippy, and pass fmt with `--locked`.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

1. `rg -n 'noko_sqlitex::turso' crates/core/noko-memory crates/core/noko-store-sqlite crates/core/noko-work crates/core/noko-specialist crates/core/noko-retention` -> exit `1` (zero matches).
2. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10a cargo check --locked -p noko-memory -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention --all-targets` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10a cargo clippy --locked -p noko-memory -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-10a cargo fmt -p noko-memory -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `rg -n 'noko_sqlitex::turso' crates/core/noko-memory crates/core/noko-store-sqlite crates/core/noko-work crates/core/noko-specialist crates/core/noko-retention` exits `1`.
- [ ] All five core crates pass `cargo check --locked --all-targets`, `clippy`, and `fmt`; progress log updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-10a` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-10a"]`), and pass `CARGO_TARGET_DIR=target/d41-10a` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-10a`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Scoped `rg` gate strictly to the 5 owned core crates to stay disjoint from Wave 5 sibling `d41-10c` (`noko-runner`).
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-10a` and pass `CARGO_TARGET_DIR=target/d41-10a` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-10a`, superseding the generic Fast Verification `sccache` default.
