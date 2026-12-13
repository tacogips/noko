# `noko-graphql` Integration Test Consolidation Implementation Plan

**Plan ID**: `inttests-08-noko-graphql`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies; `inttests-01-noko` depends on this plan)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#8-noko-graphql-cratesservicesnoko-graphqltests)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `crates/services/noko-graphql/tests`, `impl-plans/active/inttests-08-noko-graphql.md`
**Shared Paths**: none

## Intent and Repository Context

Consolidate all 33 standalone top-level integration test files (`crates/services/noko-graphql/tests/*.rs`) in `noko-graphql` (`0.1.0`) into one `crates/services/noko-graphql/tests/integration/main.rs` binary (`noko-graphql::integration`), while:
- Preserving `crates/services/noko-graphql/tests/execution_recovery/` (`src/execution/recovery.rs:7`) and `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs` (`src/composition/serve/monitor_resume_tests.rs:37`) at their existing paths.
- Applying ONLY a visibility-only change (`pub(super)` -> `pub(crate)`) to the five declarations in `tests/execution_launch/resume_fixture_support.rs` and hosting it through a dedicated out-of-line module `tests/integration/resume_fixture_support.rs` so all three GraphQL caller groups compile cleanly without breaking root `noko --lib` (which `inttests-01-noko` subsequently verifies).
- Deduplicating `handover_disk.rs` so it compiles and runs once instead of four times, fixing `crate::host()` in `work_handover_composed.rs:477`, updating `inventory.rs:10` relative path depth, and prefixing `SCENARIO_TEST` in `handover_owner_loss/absent_reservation.rs:156-157`.

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, `crates/services/noko-graphql/src/`, `src/composition/serve/monitor_resume_tests.rs`, or `testdata/audit/traceability/*.toml`.
- NEVER move `crates/services/noko-graphql/tests/execution_recovery/` or `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs`.
- NEVER alter logic, `use super::*;`, `Projector`, `uuid::Uuid::new_v4()`, or assertions in `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs` (visibility-only `pub(super)` -> `pub(crate)` on the 5 declarations ONLY).
- NEVER run `-p noko`, `--workspace` tests, `--release` builds, broad `cargo fmt` without `-p noko-graphql`, or git commands (root `noko --lib` serve-resume verification belongs exclusively to `inttests-01-noko`).

## Existing Code Patterns to Imitate

- Multi-file integration binary root: `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs:1-15`.
- Existing parent imports & `Projector` definition for `resume_fixture_support.rs`: `crates/services/noko-graphql/tests/execution_continuation.rs:7-38`.

## Target Files, Exact Symbols, and Wiring Contract

### 1. Visibility-Only Edit on Retained `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs`

Keep the file at `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs`. Change ONLY `pub(super)` -> `pub(crate)` on these 5 declarations:
- Line 17: `pub(crate) struct Driver`
- Line 107: `pub(crate) struct FixtureFactory`
- Line 150: `pub(crate) fn provider(...)`
- Line 216: `pub(crate) async fn suspend(...)`
- Line 226: `pub(crate) async fn suspend_as(...)`

(Leave `pub signal`, `pub wait`, `pub driver`, `pub clock`, `pub local`, `use super::*;`, `Arc::new(Projector)`, and `uuid::Uuid::new_v4()` untouched.)

### 2. Create Out-of-Line Host Module `crates/services/noko-graphql/tests/integration/resume_fixture_support.rs`

Required parent imports and re-export contract (no extra unused imports like `SessionStore` that would trip `-D warnings`):

```rust
use noko_clock::Clock;
use noko_graphql::execution::{
    ExecutionFactory, ExecutionRejection, SqliteExecutionProvider, TrustedWorkflow,
};
use noko_runner::{
    dispatch::driver::{DispatchDriver, DispatchNode},
    runner::{dispatch::MonitoredOutput, execution::StagedStepOutput},
};
use noko_session::{
    Attachment, AttachmentProjector, ProjectedAttachment, ProjectionError, SessionId,
    SessionSnapshot, SessionStatus, StepExecution,
};
use noko_store_sqlite::SqliteStore;
use noko_workflow::{
    model::{NodeId, StepId, WorkflowDefinition},
    validate::{NodePayloads, PluginCatalog, ValidatedStep, ValidatedWorkflow},
};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};
use tokio::sync::oneshot;

struct Projector;
impl AttachmentProjector for Projector {
    fn project(&self, _: &Attachment) -> Result<ProjectedAttachment, ProjectionError> {
        unreachable!()
    }
}

#[path = "../execution_launch/resume_fixture_support.rs"]
mod inner;

pub(crate) use inner::{Driver, FixtureFactory, provider, suspend, suspend_as};
```

- `uuid::Uuid::new_v4()` resolves directly to `uuid.workspace = true` in `crates/services/noko-graphql/Cargo.toml:24`.
- In `tests/integration/execution_launch.rs`, `tests/integration/execution_continuation.rs`, and `tests/integration/execution_launch_controls.rs`: replace `#[path = "execution_launch/resume_fixture_support.rs"] mod resume_fixture_support;` with `use crate::resume_fixture_support;`. Submodules under `execution_launch/` (`resume_fixtures.rs`, `serve_resume.rs`, `git_resume.rs`) continue resolving `super::resume_fixture_support` cleanly.

### 3. Create `crates/services/noko-graphql/tests/integration/main.rs`

- Place `#![forbid(unsafe_code)]` at line 1.
- Declare `#[cfg(unix)] mod resume_fixture_support;` and all 33 moved modules alphabetically (with `#[cfg(unix)] pub(crate) mod handover_disk;`).
- Hoist all 23 file-level `#![cfg(...)]` attributes onto `mod <stem>;` in `main.rs`:
  - `#[cfg(unix)]` (22 modules): `builtin_factory`, `execution_branch_projection_resume`, `execution_continuation`, `execution_external_fanout`, `execution_launch`, `execution_launch_controls`, `execution_launch_linked`, `execution_launch_overrides`, `execution_overrides`, `execution_projection`, `execution_rerun`, `handover_disk`, `handover_owner_loss`, `handover_producer`, `handover_runtime_cancellation`, `handover_takeover_options`, `host_plugin_provider`, `host_registry_provider`, `host_routine_provider`, `native_execution`, `sdl_contract`, `work_handover_composed`.
  - `#[cfg(target_os = "macos")]`: `plugin_trust`.
- Preserve `#[allow(unused_imports)]` on `mod execution_launch_linked;` (or keep `#![allow(unused_imports)]` inside `execution_launch_linked.rs`).

### 4. Move 33 Top-Level `.rs` Files and 7 Companion Directories (Except `resume_fixture_support.rs`)

- Move all 33 `crates/services/noko-graphql/tests/*.rs` files into `crates/services/noko-graphql/tests/integration/<stem>.rs`.
- Move `builtin_factory/`, `execution_rerun/`, `handover_owner_loss/`, `handover_runtime_cancellation/`, `host_plugin_provider/`, `native_execution/` into `crates/services/noko-graphql/tests/integration/`.
- Move the 7 test submodule files from `execution_launch/` (`callfree_resume.rs`, `claimed_suspension.rs`, `git_resume.rs`, `recovery_fence.rs`, `resume_fixtures.rs`, `route_history.rs`, `serve_resume.rs`) into `crates/services/noko-graphql/tests/integration/execution_launch/`, leaving ONLY `resume_fixture_support.rs` at `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs`.
- Leave `crates/services/noko-graphql/tests/execution_recovery/` untouched in place.
- Remove duplicate `#![forbid(unsafe_code)]` (1 file) and hoisted `#![cfg(...)]` (23 files) from moved child files.

### 5. Deduplication, Crate Path, Relative Path, and Self-Spawn Updates

- `tests/integration/handover_disk.rs` (980 lines): mark the 5 shared helpers `pub(crate)` (`actor`, `fixture`, `mount_runtime_authority`, `now`, `test_root`; adds 0 lines, stays 980 `< 1,000`).
- `tests/integration/handover_owner_loss.rs`, `tests/integration/handover_takeover_options.rs`, `tests/integration/handover_runtime_cancellation.rs`: replace `#[path = "handover_disk.rs"] mod fixture;` with `use crate::handover_disk as fixture;`.
- `tests/integration/work_handover_composed.rs` (line 477): replace `Arc::new(crate::host())` with `Arc::new(self::host())`.
- `tests/integration/inventory.rs` (line 10): update `include_str!("../../../../formal/NokoSpec/Services/ServerAuthSandbox.lean")` -> `include_str!("../../../../../formal/NokoSpec/Services/ServerAuthSandbox.lean")`.
- `tests/integration/handover_owner_loss/absent_reservation.rs` (lines 156-157): update `SCENARIO_TEST` from `"absent_reservation::unrelated_real_report_does_not_deadlock_absent_reconciliation"` to `"handover_owner_loss::absent_reservation::unrelated_real_report_does_not_deadlock_absent_reconciliation"`.

## Pitfalls and Invariants

- **Rust visibility rule (`E0364`/`E0603`)**: `pub(crate) use inner::...;` requires the 5 items inside `tests/execution_launch/resume_fixture_support.rs` to be `pub(crate)`, NOT `pub(super)`.
- **Near-1000-line files**: Watch `handover_disk.rs` (980 lines), `execution_launch_overrides.rs` (947 lines), and `execution_overrides.rs` (939 lines). Every touched `.rs` file MUST stay strictly `< 1,000` lines.
- **No unused imports or dead helpers under `-D warnings`**: Do NOT import `SessionStore` in `tests/integration/resume_fixture_support.rs` (`record_execution_route` is an inherent method on `SqliteStore`). In `tests/integration/execution_continuation.rs` (and any sibling caller), after replacing `#[path = "execution_launch/resume_fixture_support.rs"] mod resume_fixture_support;` with `use crate::resume_fixture_support;`, remove now-unused local `struct Projector` / fixture-only imports surfaced by `cargo clippy -p noko-graphql --tests -- -D warnings`. Also leave `retained_scope_policy.rs`'s sibling `include!` paths (`workflow_registry_schema.rs`, `providers_graphql.rs`) untouched—they remain valid inside `tests/integration/`.
- **Strict per-crate verification**: Run ONLY `-p noko-graphql` commands in this plan; root `-p noko --lib` verification runs in Wave 2 (`inttests-01-noko`).

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Move 33 `tests/*.rs` files and 7 companion directories into `tests/integration/`, keeping `tests/execution_recovery/` and `tests/execution_launch/resume_fixture_support.rs` in place | COMPLETED |
| T2 | Apply visibility-only `pub(super)` -> `pub(crate)` edit to the 5 declarations in `tests/execution_launch/resume_fixture_support.rs` and create out-of-line host `tests/integration/resume_fixture_support.rs` | COMPLETED |
| T3 | Create `tests/integration/main.rs` with `#![forbid(unsafe_code)]`, `resume_fixture_support`, and all 33 `mod` declarations with hoisted `#[cfg(...)]`; update 3 `resume_fixture_support` callers | COMPLETED |
| T4 | Deduplicate `handover_disk` (`pub(crate)` + `use crate::handover_disk as fixture;`), fix `work_handover_composed.rs:477`, update `inventory.rs:10`, and prefix `SCENARIO_TEST` in `absent_reservation.rs:156-157` | COMPLETED |
| T5 | Run scoped `-p noko-graphql` clippy, nextest, targeted fixture group checks, fmt, layout, and line-count verification; update Progress Log | COMPLETED |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Layout & retained paths**:
   - `find crates/services/noko-graphql/tests -maxdepth 1 -name '*.rs'` -> empty output.
   - `test -f crates/services/noko-graphql/tests/execution_recovery/fanout.rs && test -f crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs` -> exit 0.
   - `wc -l crates/services/noko-graphql/tests/integration/main.rs crates/services/noko-graphql/tests/integration/*.rs` -> every file `< 1000` lines.
2. **Lint**:
   - `mise exec -- cargo clippy -p noko-graphql --tests -- -D warnings` -> exit 0, zero warnings.
3. **Shared fixture targeted check**:
   - `mise exec -- cargo nextest run -p noko-graphql --test integration -E 'test(/^execution_launch::|^execution_continuation::|^execution_launch_controls::/)'` -> exit 0, all three test groups discovered and passing.
4. **Full crate integration suite**:
   - `mise exec -- cargo nextest run -p noko-graphql --tests` -> exit 0, all tests pass under `noko-graphql::integration` (including `handover_owner_loss::absent_reservation::*` and `work_handover_composed::*`).
5. **Formatting**:
   - `mise exec -- cargo fmt -p noko-graphql -- --check` -> exit 0.

## Completion Criteria

- [x] Zero top-level `.rs` files remain in `crates/services/noko-graphql/tests/`
- [x] `execution_recovery/` and `execution_launch/resume_fixture_support.rs` remain at `crates/services/noko-graphql/tests/` (only visibility-only `pub(crate)` edit on the 5 declarations in `resume_fixture_support.rs`)
- [x] Out-of-line `tests/integration/resume_fixture_support.rs` compiles cleanly under `-D warnings` and serves all 3 caller modules + `execution_launch` submodules
- [x] `handover_disk.rs` is compiled once, `work_handover_composed.rs:477` uses `self::host()`, `inventory.rs:10` and `absent_reservation.rs:156-157` are updated
- [x] `#![forbid(unsafe_code)]` is at `tests/integration/main.rs` and every touched `.rs` file is `< 1,000` lines
- [x] Scoped `-p noko-graphql` clippy, nextest, and fmt checks pass with exit 0
- [x] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created
**Blockers**: None
**Notes**: Independent Wave 1 plan; `inttests-01-noko` depends on this plan to verify root `--lib` serve-resume compatibility against the `pub(crate)` visibility update.

### Session: 2026-12-13 — Implementation
**Tasks Completed**: T1–T5 completed.
**Notes**: Consolidated the integration binary and retained shared fixture paths. Final-source clippy and fmt passed; targeted nextest passed 45 tests and full crate nextest passed 239 tests. Root `noko` compatibility remains assigned to `inttests-01-noko`. Formal review and workflow finalization follow this implementation step.
