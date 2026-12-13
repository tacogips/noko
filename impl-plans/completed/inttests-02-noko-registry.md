# `noko-registry` Integration Test Consolidation Implementation Plan

**Plan ID**: `inttests-02-noko-registry`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#2-noko-registry-cratescorenoko-registrytests)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `crates/core/noko-registry/tests`, `impl-plans/active/inttests-02-noko-registry.md`
**Shared Paths**: none

## Intent and Repository Context

Consolidate all 47 standalone top-level integration test files (`crates/core/noko-registry/tests/*.rs`) in `noko-registry` (`0.1.0`) into a single `crates/core/noko-registry/tests/integration/main.rs` binary (`noko-registry::integration`) to eliminate 46 separate linked test binaries while preserving per-test process isolation under `cargo nextest`.

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, `crates/core/noko-registry/src/`, or `testdata/audit/traceability/*.toml`.
- NEVER run `--workspace` tests, `--release` builds, broad `cargo fmt` without `-p noko-registry`, or git commands.

## Existing Code Patterns to Imitate

- Multi-file integration binary root: `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs:1-15`.

## Target Files, Exact Symbols, and Wiring Contract

### 1. Create `crates/core/noko-registry/tests/integration/main.rs`

- Place `#![forbid(unsafe_code)]` at line 1.
- Declare all 47 moved modules (`mod <stem>;`) alphabetically.
- Hoist `#![cfg(unix)]` from child files onto `#[cfg(unix)] mod <stem>;` in `main.rs` for all 18 unix-gated modules:
  `bundle_node_file`, `callee_order`, `catalog_resolved`, `compact_origin_tie`, `consolidation_delete`, `consolidation_package`, `consolidation_runtime`, `deactivation_shadow`, `gqlprovider_operations`, `gqlprovider_public`, `mutable_delete`, `mutable_execution`, `mutable_registration`, `mutable_replace`, `mutable_retirement`, `pinned_registry_update`, `registry_service`, `shared_materialization`.

### 2. Move All 47 Top-Level `.rs` Files and 2 Companion Directories

- Move all 47 `crates/core/noko-registry/tests/*.rs` files into `crates/core/noko-registry/tests/integration/<stem>.rs`.
- Move companion directories `crates/core/noko-registry/tests/consolidation_delete/` and `crates/core/noko-registry/tests/definition_lifecycle/` into `crates/core/noko-registry/tests/integration/`.
- Inside `tests/integration/consolidation_delete.rs` and `tests/integration/definition_lifecycle.rs`, `#[path = "consolidation_delete/predecessor_case.rs"]` / `#[path = "definition_lifecycle/integrity.rs"]` resolve relative to `tests/integration/` (or simplify to plain `mod predecessor_case;` / `mod integrity;`).
- Remove `#![cfg(unix)]` from the 18 moved child files after hoisting to `main.rs`.

### 3. Relative Path Adjustment

- `crates/core/noko-registry/tests/integration/mutable_registration.rs` (line 93): update `include_bytes!("../../../../testdata/golden/interop/c-registry/prepared/interrupted/.registry-state/transactions/capture-registry.json")` to add one leading `../` (`"../../../../../testdata/golden/interop/c-registry/prepared/interrupted/.registry-state/transactions/capture-registry.json"`).

## Pitfalls and Invariants

- **Near-1000-line files**: Watch `compact_configured.rs` (972 lines), `consolidation_delete.rs` (946 lines), and `consolidation_runtime.rs` (945 lines). Every touched `.rs` file MUST stay strictly `< 1,000` lines.
- **No remaining top-level `.rs` files**: After moves, zero `.rs` files may remain directly under `crates/core/noko-registry/tests/`.
- **Fresh reads**: Read modified files immediately before editing.

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Move 47 `tests/*.rs` files and 2 companion directories (`consolidation_delete/`, `definition_lifecycle/`) into `tests/integration/` | DONE |
| T2 | Create `tests/integration/main.rs` with `#![forbid(unsafe_code)]` and all 47 `mod` declarations (18 with `#[cfg(unix)]`), removing `#![cfg(unix)]` from child files | DONE |
| T3 | Update `include_bytes!` depth in `tests/integration/mutable_registration.rs` | DONE |
| T4 | Run scoped clippy, nextest, fmt, layout, and line-count verification; update Progress Log | DONE |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Layout & line counts**:
   - `find crates/core/noko-registry/tests -maxdepth 1 -name '*.rs'` -> empty output (0 top-level `.rs` files).
   - `wc -l crates/core/noko-registry/tests/integration/main.rs crates/core/noko-registry/tests/integration/*.rs` -> every file `< 1000` lines.
2. **Lint**:
   - `mise exec -- cargo clippy -p noko-registry --tests -- -D warnings` -> exit 0, zero warnings.
3. **Tests**:
   - `mise exec -- cargo nextest run -p noko-registry --tests` -> exit 0, all tests pass under `noko-registry::integration`.
4. **Formatting**:
   - `mise exec -- cargo fmt -p noko-registry -- --check` -> exit 0.

## Completion Criteria

- [x] Zero top-level `.rs` files remain in `crates/core/noko-registry/tests/`
- [x] All 47 modules and 2 companion directories live under `crates/core/noko-registry/tests/integration/`
- [x] `#![forbid(unsafe_code)]` is at `tests/integration/main.rs` and every touched `.rs` file is `< 1,000` lines
- [x] Scoped clippy, nextest, and fmt checks pass with exit 0
- [x] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: None
**Notes**: Independent Wave 1 plan.

### Session: 2026-12-13 — implementation
**Tasks Completed**: T1–T4. Moved 47 modules and both companion directories, hoisted 18 Unix gates, and corrected the fixture path.
**Verification**: Scoped clippy and fmt passed; nextest passed 293 tests (1 skipped). Layout and file-size checks passed. Logs: `tmp/inttests-consolidation/inttests-02-noko-registry/`. Checks ran on the shared working tree.
**Notes**: Formal review and workflow finalization remain downstream.
