# `noko-runner` Integration Test Consolidation Implementation Plan

**Plan ID**: `inttests-03-noko-runner`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#3-noko-runner-cratescorenoko-runnertests)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `crates/core/noko-runner/tests`, `impl-plans/active/inttests-03-noko-runner.md`
**Shared Paths**: none

## Intent and Repository Context

Consolidate all 30 standalone top-level integration test files (`crates/core/noko-runner/tests/*.rs`) in `noko-runner` (`0.1.0`) into one `crates/core/noko-runner/tests/integration/main.rs` binary (`noko-runner::integration`) while keeping the pre-existing multi-file binary `crates/core/noko-runner/tests/riela_loop/main.rs` untouched and keeping `crates/core/noko-runner/tests/fanout_external/support.rs` in place for cross-crate inclusion by `crates/services/noko-server/src/workflow_ops/nested_tests.rs:9`.

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, `crates/core/noko-runner/src/`, or `testdata/audit/traceability/*.toml`.
- NEVER move or edit `crates/core/noko-runner/tests/riela_loop/` (pre-existing multi-file test binary).
- NEVER move `crates/core/noko-runner/tests/fanout_external/support.rs` (`crates/services/noko-server/src/workflow_ops/nested_tests.rs:9` includes it via `CARGO_MANIFEST_DIR`).
- NEVER run `--workspace` tests, `--release` builds, broad `cargo fmt` without `-p noko-runner`, or git commands.

## Existing Code Patterns to Imitate

- Pre-existing multi-file integration binary in this crate: `crates/core/noko-runner/tests/riela_loop/main.rs:1-10`.

## Target Files, Exact Symbols, and Wiring Contract

### 1. Create `crates/core/noko-runner/tests/integration/main.rs`

```rust
#![forbid(unsafe_code)]

#[cfg(unix)]
#[path = "../fanout_external/support.rs"]
pub(crate) mod fanout_external_support;
```

- Declare all 30 moved modules (`mod <stem>;`) alphabetically (with `pub(crate) mod local_fanout_execution;` so `fanout_policies` can import `reopen_scenario`).
- Hoist `#![cfg(unix)]` onto `#[cfg(unix)] mod <stem>;` in `main.rs` for all 21 unix-gated modules:
  `attempt_proof_runner`, `attempt_proof_synthetic`, `entry_step`, `fanout_change_tracking`, `fanout_deps_reopen`, `fanout_external`, `fanout_external_nested`, `fanout_fail_fast_reopen`, `fanout_policy_reopen`, `fanout_resumable_reopen`, `fanout_write_ownership`, `git_identity_runner`, `initial_state`, `local_fanout_child_claim`, `local_fanout_execution`, `local_routes`, `rerun_capture`, `rerun_prepare_preserved`, `route_publication`, `scenario_interaction`, `stall_sqlite_reopen`.

### 2. Move All 30 Top-Level `.rs` Files and 1 Companion Directory

- Move all 30 `crates/core/noko-runner/tests/*.rs` files into `crates/core/noko-runner/tests/integration/<stem>.rs`.
- Move companion directory `crates/core/noko-runner/tests/fanout_change_tracking/` into `crates/core/noko-runner/tests/integration/fanout_change_tracking/`.
- Leave `crates/core/noko-runner/tests/fanout_external/support.rs` and `crates/core/noko-runner/tests/riela_loop/` in place.
- Remove `#![cfg(unix)]` from the 21 moved child files after hoisting to `main.rs`.

### 3. Shared Helper Import and Test-File Deduplication

- In `tests/integration/fanout_external.rs` and `tests/integration/fanout_external_nested.rs`: replace `#[path = "fanout_external/support.rs"] mod support;` with `use crate::fanout_external_support as support;` (exposes `Harness`, `Resolver`, `definition`, `worker`).
- In `tests/integration/local_fanout_execution.rs`: mark `reopen_scenario` as `pub(crate) async fn reopen_scenario(...)`.
- In `tests/integration/fanout_policies.rs`: replace `#[cfg(unix)] #[path = "local_fanout_execution.rs"] mod reopen_harness;` (lines 590-592) with `#[cfg(unix)] use crate::local_fanout_execution as reopen_harness;`, avoiding duplicate compilation and duplicate test execution of `local_fanout_execution.rs`.

## Pitfalls and Invariants

- **Do not move `fanout_external/support.rs`**: Moving it breaks `noko-server` unit tests (`nested_tests.rs:9`).
- **Do not include `local_fanout_execution.rs` via `#[path]`**: Using `use crate::local_fanout_execution as reopen_harness;` prevents running its 3 tests twice inside `noko-runner::integration`.
- **Keep `riela_loop` binary intact**: `cargo nextest run -p noko-runner --tests` must still run both `noko-runner::integration` and `noko-runner::riela_loop`.
- **File size limit**: Every touched `.rs` file MUST remain `< 1,000` lines.

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Move 30 `tests/*.rs` files and `fanout_change_tracking/` into `tests/integration/` while keeping `fanout_external/support.rs` and `riela_loop/` in place | DONE |
| T2 | Create `tests/integration/main.rs` with `#![forbid(unsafe_code)]`, `fanout_external_support`, and all 30 `mod` declarations (21 with `#[cfg(unix)]`) | DONE |
| T3 | Wire `use crate::fanout_external_support as support;` in `fanout_external.rs` & `fanout_external_nested.rs`, and deduplicate `local_fanout_execution::reopen_scenario` in `fanout_policies.rs` | DONE |
| T4 | Run scoped clippy, nextest, fmt, layout, and line-count verification; update Progress Log | DONE |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Layout & retained paths**:
   - `find crates/core/noko-runner/tests -maxdepth 1 -name '*.rs'` -> empty output.
   - `test -f crates/core/noko-runner/tests/fanout_external/support.rs && test -f crates/core/noko-runner/tests/riela_loop/main.rs` -> exit 0.
   - `wc -l crates/core/noko-runner/tests/integration/main.rs crates/core/noko-runner/tests/integration/*.rs` -> every file `< 1000` lines.
2. **Lint**:
   - `mise exec -- cargo clippy -p noko-runner --tests -- -D warnings` -> exit 0, zero warnings.
3. **Tests**:
   - `mise exec -- cargo nextest run -p noko-runner --tests` -> exit 0; runs `noko-runner::integration` and `noko-runner::riela_loop`, including `fanout_policies::reopen_after_p3_replays_identical_decision`.
4. **Formatting**:
   - `mise exec -- cargo fmt -p noko-runner -- --check` -> exit 0.

## Completion Criteria

- [x] Zero top-level `.rs` files remain in `crates/core/noko-runner/tests/`
- [x] `fanout_external/support.rs` and `riela_loop/` remain intact at `crates/core/noko-runner/tests/`
- [x] `local_fanout_execution.rs` is compiled once and imported via `use crate::local_fanout_execution as reopen_harness;`
- [x] `#![forbid(unsafe_code)]` is at `tests/integration/main.rs` and every touched `.rs` file is `< 1,000` lines
- [x] Scoped clippy, nextest, and fmt checks pass with exit 0
- [x] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: None
**Notes**: Independent Wave 1 plan.

### Session: 2026-12-13 — implementation
**Tasks Completed**: T1–T4. Consolidated 30 modules and moved the companion directory, retaining the shared helper and `riela_loop`.
**Verification**: Layout and retained paths passed; maximum touched Rust file length 799 lines. Scoped clippy passed; nextest passed 312 tests; fmt passed after removing leading blank lines in eight moved files. Clippy and nextest preceded those whitespace-only corrections. Logs are in `tmp/inttests-consolidation/inttests-03-noko-runner/`. Checks ran on the shared working tree; final integration review remains downstream.
**Blockers**: None.
