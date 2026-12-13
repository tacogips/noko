# `noko-publicweb` Debug-Mode Deadline Widening Implementation Plan

**Plan ID**: `inttests-09-noko-publicweb`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#3-noko-publicweb-debug-mode-deadline-widening)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `crates/services/noko-publicweb/src/parser/page.rs`, `impl-plans/active/inttests-09-noko-publicweb.md`
**Shared Paths**: none

## Intent and Repository Context

Relax one tight 5-second debug-mode post-assertion wall-clock check in `crates/services/noko-publicweb/src/parser/page.rs:385` (`tests::overlapping_regions_charge_one_shared_work_budget`) from `Duration::from_secs(5)` to `Duration::from_secs(15)` so debug-mode CPU contention never trips `assert!(Instant::now() < deadline, ...)` after `Err(ParseError::TooLarge)` has already been verified.

## Non-Goals and Forbidden Changes

- NEVER modify parser production logic, work-budget thresholds, error variants, or any other test in `crates/services/noko-publicweb/src/parser/page.rs` (including line 410 in `deadline_and_cancellation_bound_work_before_document_parsing`).
- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, or `testdata/audit/traceability/*.toml`.
- NEVER run `--workspace` tests, `--release` builds, broad `cargo fmt` without `-p noko-publicweb`, or git commands.

## Existing Code Patterns to Imitate

- Exact target line: `crates/services/noko-publicweb/src/parser/page.rs:381-404` (`overlapping_regions_charge_one_shared_work_budget`).

## Target Files, Exact Symbols, and Wiring Contract

- File: `crates/services/noko-publicweb/src/parser/page.rs` (currently 425 lines, strictly `< 1,000`).
- Symbol: `tests::overlapping_regions_charge_one_shared_work_budget` (line 385).
- Change: replace `let deadline = Instant::now() + Duration::from_secs(5);` with `let deadline = Instant::now() + Duration::from_secs(15);`.
- Leave all assertions unchanged (`is_ok()` on `nested_regions(62, 120)`, `Err(ParseError::TooLarge)` on `nested_regions(62, 520)`, and `Instant::now() < deadline`).

## Pitfalls and Invariants

- Do NOT modify line 410 (`deadline_and_cancellation_bound_work_before_document_parsing`); only line 385 is in scope.
- Verify the file stays `< 1,000` lines and passes `cargo clippy -p noko-publicweb --tests -- -D warnings`.

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Read `crates/services/noko-publicweb/src/parser/page.rs:380-405` and change line 385 from `Duration::from_secs(5)` to `Duration::from_secs(15)` | DONE |
| T2 | Run scoped `noko-publicweb` targeted test, clippy, and fmt checks; update Progress Log | DONE |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Targeted unit test**:
   - `mise exec -- cargo nextest run -p noko-publicweb -E 'test(overlapping_regions_charge_one_shared_work_budget)'` -> exit 0, 1 test run and passed.
2. **Lint**:
   - `mise exec -- cargo clippy -p noko-publicweb --tests -- -D warnings` -> exit 0, zero warnings.
3. **Formatting**:
   - `mise exec -- cargo fmt -p noko-publicweb -- --check` -> exit 0.

## Completion Criteria

- [x] `crates/services/noko-publicweb/src/parser/page.rs:385` uses `Duration::from_secs(15)` while preserving all assertions and leaving all other lines untouched
- [x] `overlapping_regions_charge_one_shared_work_budget`, clippy, and fmt pass with exit 0
- [x] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: None
**Notes**: Independent Wave 1 plan.

### Session: 2026-12-13 — implementation
**Tasks Completed**: T1 and T2. Widened the test deadline to 15 seconds without changing assertions or other Rust lines.
**Verification**: Targeted nextest: 1 passed; scoped clippy and fmt: exit 0. Logs: `tmp/inttests-consolidation/inttests-09-noko-publicweb/`. Checks ran on the shared working tree.
**Blockers**: None. Formal review and final integration remain downstream.
