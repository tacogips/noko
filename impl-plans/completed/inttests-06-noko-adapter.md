# `noko-adapter` Integration Test Consolidation Implementation Plan

**Plan ID**: `inttests-06-noko-adapter`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#6-noko-adapter-cratesservicesnoko-adaptertests)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `crates/services/noko-adapter/tests`, `impl-plans/active/inttests-06-noko-adapter.md`
**Shared Paths**: none

## Intent and Repository Context

Consolidate all 37 standalone top-level integration test files (`crates/services/noko-adapter/tests/*.rs`) in `noko-adapter` (`0.1.0`) into one `crates/services/noko-adapter/tests/integration/main.rs` binary (`noko-adapter::integration`), preserving platform `#[cfg(...)]` attributes (including `x_reader_launch_smoke` gated on `all(target_os = "macos", target_arch = "aarch64")` for Wave 3 audit evidence) and updating two self-spawning `current_exe()` child-test `--exact` filters.

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, `crates/services/noko-adapter/src/`, `crates/services/noko-sandbox/`, or `testdata/audit/traceability/*.toml`.
- NEVER weaken or remove any `#[cfg(...)]` platform attribute (especially `all(target_os = "macos", target_arch = "aarch64")` on `x_reader_launch_smoke` and `target_os = "linux"` on `d22_engine_acceptance`).
- NEVER run `--workspace` tests, `--release` builds, broad `cargo fmt` without `-p noko-adapter`, or git commands.

## Existing Code Patterns to Imitate

- Multi-file integration binary root with per-module `#[cfg(...)]`: `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs:1-15`.
- Self-spawning child test with `"1 passed"` guard: `crates/services/noko-adapter/tests/native_fail_stop.rs:179-194`.

## Target Files, Exact Symbols, and Wiring Contract

### 1. Create `crates/services/noko-adapter/tests/integration/main.rs`

- Place `#![forbid(unsafe_code)]` at line 1.
- Declare all 37 moved modules (`mod <stem>;`) alphabetically.
- Hoist all 15 file-level `#![cfg(...)]` attributes onto `mod <stem>;` in `main.rs`:
  - `#[cfg(unix)]` (9 modules): `antigravity_route`, `array_gather_runner`, `builtin_composition`, `builtin_routine`, `command_result_dispatch`, `persona_router`, `session_reuse`, `vendor_resume`, `worker_exec`.
  - `#[cfg(target_os = "linux")]`: `d22_engine_acceptance`.
  - `#[cfg(target_os = "macos")]`: `instagram_authored`, `native_fail_stop`, `web_authored_launch`, `workflow_plugin`.
  - `#[cfg(all(target_os = "macos", target_arch = "aarch64"))]`: `x_reader_launch_smoke`.

### 2. Move All 37 Top-Level `.rs` Files and 4 Companion Directories

- Move all 37 `crates/services/noko-adapter/tests/*.rs` files into `crates/services/noko-adapter/tests/integration/<stem>.rs`.
- Move companion directories `builtin_memory/`, `builtin_write_intent/`, `d22_engine_acceptance/`, and `workflow_plugin/` into `crates/services/noko-adapter/tests/integration/`.
- Remove duplicate `#![forbid(unsafe_code)]` (2 files) and hoisted `#![cfg(...)]` (15 files) from moved child files.

### 3. Relative Path and Self-Spawn Updates

- `tests/integration/native_apple_container.rs` (line 44): update `include_bytes!("../../noko-sandbox/tests/fixtures/apple/image-inspect.json")` -> `include_bytes!("../../../noko-sandbox/tests/fixtures/apple/image-inspect.json")`.
- `tests/integration/native_lifecycle.rs` (line 106): update `"native_suspended_crash_fixture"` after `"--exact"` -> `"native_lifecycle::native_suspended_crash_fixture"`.
- `tests/integration/native_fail_stop.rs` (line 180): update `"fail_stop_drop_child"` after `"--exact"` -> `"native_fail_stop::fail_stop_drop_child"`.

## Pitfalls and Invariants

- **Self-spawned child tests must match new module prefix**: Without `"native_lifecycle::..."` and `"native_fail_stop::..."`, `native_fail_stop` fails its `"1 passed"` check and `native_lifecycle` silently runs 0 child tests.
- **Linux-only `d22_engine_acceptance`**: Hoisting `#[cfg(target_os = "linux")]` onto `mod d22_engine_acceptance;` in `main.rs` keeps macOS builds clean while preserving Linux compilation of `tests/integration/d22_engine_acceptance.rs` and `tests/integration/d22_engine_acceptance/node_output.rs`.
- **Wave 3 sentinel test**: On Apple Silicon macOS (`aarch64-apple-darwin`), `x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter` MUST be listed inside `noko-adapter::integration`.
- **File size limit**: Every touched `.rs` file MUST remain `< 1,000` lines.

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Move 37 `tests/*.rs` files and 4 companion directories (`builtin_memory/`, `builtin_write_intent/`, `d22_engine_acceptance/`, `workflow_plugin/`) into `tests/integration/` | COMPLETED |
| T2 | Create `tests/integration/main.rs` with `#![forbid(unsafe_code)]` and all 37 `mod` declarations with hoisted `#[cfg(...)]`, removing inner `#![cfg(...)]` and duplicate `#![forbid(unsafe_code)]` from child files | COMPLETED |
| T3 | Update `include_bytes!` path in `native_apple_container.rs:44` and self-spawn `--exact` prefixes in `native_lifecycle.rs:106` and `native_fail_stop.rs:180` | COMPLETED |
| T4 | Run scoped clippy, nextest, sentinel list check, fmt, layout, and line-count verification; update Progress Log | COMPLETED |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Layout & line counts**:
   - `find crates/services/noko-adapter/tests -maxdepth 1 -name '*.rs'` -> empty output.
   - `wc -l crates/services/noko-adapter/tests/integration/main.rs crates/services/noko-adapter/tests/integration/*.rs` -> every file `< 1000` lines.
2. **Lint**:
   - `mise exec -- cargo clippy -p noko-adapter --tests -- -D warnings` -> exit 0, zero warnings.
3. **Tests & self-spawn verification**:
   - `mise exec -- cargo nextest run -p noko-adapter --tests` -> exit 0, all tests pass under `noko-adapter::integration` (including `native_lifecycle::*` and `native_fail_stop::*`).
4. **Apple Silicon sentinel check**:
   - `mise exec -- cargo nextest list -p noko-adapter --test integration -E 'test(=x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter)'` -> lists `x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter` on `aarch64-apple-darwin`.
5. **Formatting**:
   - `mise exec -- cargo fmt -p noko-adapter -- --check` -> exit 0.

## Completion Criteria

- [x] Zero top-level `.rs` files remain in `crates/services/noko-adapter/tests/`
- [x] All 37 modules and 4 companion directories live under `crates/services/noko-adapter/tests/integration/`
- [x] Both `current_exe()` self-spawning filters include their new module prefixes and pass
- [x] `x_reader_launch_smoke::real_x_digest_reader_through_workflow_adapter` is listed under `noko-adapter::integration` on `aarch64-apple-darwin`
- [x] `#![forbid(unsafe_code)]` is at `tests/integration/main.rs` and every touched `.rs` file is `< 1,000` lines
- [x] Scoped clippy, nextest, and fmt checks pass with exit 0
- [x] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: None
**Notes**: Independent Wave 1 plan.

### Implementation session: 2026-12-13
**Tasks Completed**: T1–T3. Moved the 37 modules and four companion directories, hoisted platform gates, and updated fixture and child-test paths. Structural review found no files at or above 1,000 lines.
**Verification**: Scoped clippy and fmt passed; nextest passed 276 tests with one skipped. Native Apple Silicon sentinel listing passed. Logs are under tmp/inttests-consolidation/inttests-06-noko-adapter/. Verification ran on the moving shared tree; serial integration remains downstream. Formal review and final integration are downstream.
