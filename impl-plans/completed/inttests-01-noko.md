# Root `noko` Integration Test Consolidation Implementation Plan

**Plan ID**: `inttests-01-noko`
**Status**: Completed
**Wave**: 2 (depends on `inttests-08-noko-graphql`)
**Design Reference**: [design-integration-test-consolidation.md](../../design-docs/specs/design-integration-test-consolidation.md#1-root-noko-tests)
**Pending Gate Reference**: [pending-integration-test-lima-selection.md](../../design-docs/user-qa/pending-integration-test-lima-selection.md) (Resolved — Option A Approved)
**Created**: 2026-12-13
**Last Updated**: 2026-12-13
**Write Paths**: `tests`, `scripts/lima/linux-verify.sh`, `impl-plans/active/inttests-01-noko.md`
**Shared Paths**: none

## Intent and Repository Context

Consolidate 111 of the 115 top-level integration test files (`tests/*.rs`) in the root `noko` (`0.1.0`) crate into a single `tests/integration/main.rs` binary (`noko::integration`) while keeping ONLY the 4 explicit cutover gate binaries standalone at `tests/<name>.rs`. Because `inttests-08-noko-graphql` widens five helper items in `crates/services/noko-graphql/tests/execution_launch/resume_fixture_support.rs` from `pub(super)` to `pub(crate)`, this plan depends on `inttests-08-noko-graphql` and verifies the root `--lib` serve-resume unit tests (`src/composition/serve/monitor_resume_tests.rs`) against that updated file.

### Pre-Execution Scope Gate (Lima Privileged Selector)

Moving `tests/cli_bundle_container_command.rs` into `tests/integration/main.rs` prefixes its five ignored `real_engine_runs_*` tests (`tests/cli_bundle_container_command.rs:493-519`) with `cli_bundle_container_command::`, which deterministically causes `scripts/lima/linux-verify.sh:24` (`test(/container/)`) to select 5 tests instead of 0 while `scripts/lima/linux-verify.sh:27` omits `NOKO_E2E_CONTAINER_RUNTIME` and `NOKO_E2E_CONTAINER_IMAGE` (causing `Engine::real()` in `tests/bundle_command_support/mod.rs:71-77` to panic).

- **Gate rule (Resolved — Option A Approved)**: Option A in `design-docs/user-qa/pending-integration-test-lima-selection.md` is approved and `scripts/lima/linux-verify.sh` is authorized in `writePaths`. Exclude `test(/^cli_bundle_container_command::real_engine_runs_/)` in `scripts/lima/linux-verify.sh:24` and execute the verification commands below.

## Non-Goals and Forbidden Changes

- NEVER modify `.gitleaks.toml`, `testdata/audit/signoff.toml`, `testdata/audit/matrix.toml`, `Cargo.toml`, `Cargo.lock`, `src/`, or `testdata/audit/traceability/*.toml`.
- NEVER move or edit the 4 standalone root cutover gate files: `tests/contract_surface.rs` (and `tests/contract_surface/`), `tests/cli_excluded_legacy.rs`, `tests/examples_conformance.rs`, `tests/perf_budgets.rs`.
- NEVER move or duplicate `tests/common/`, `tests/support/`, `tests/support_git/`, `tests/fixtures/`, `tests/bundle_command_support/`, `tests/cli_gc_support/`, or `tests/work_task_support/` (`src/` files include `tests/support/short_socket.rs`, `tests/support_git/mod.rs`, and `tests/fixtures/...`; `tests/examples_conformance.rs` declares `mod common;`).
- NEVER run `--workspace` tests, `--release` builds, `cargo fmt` without `-p noko`, or git commands.

## Existing Code Patterns to Imitate

- Multi-file integration binary root with per-module `#[cfg(...)]`: `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs:1-15`.
- Shared helper re-use from `tests/common/mod.rs`: `tests/examples_conformance.rs:1-4`.
- Self-spawning child stdout `"1 passed"` guard: `crates/services/noko-adapter/tests/native_fail_stop.rs:179-194`.

## Target Files, Exact Symbols, and Wiring Contract

### 1. Create `tests/integration/main.rs`

Crate root layout (no full test bodies):

```rust
#![forbid(unsafe_code)]

#[path = "../common/mod.rs"]
mod common;
#[path = "../support/short_socket.rs"]
mod short_socket;
#[path = "../support_git/mod.rs"]
mod support_git;
#[path = "../bundle_command_support/mod.rs"]
mod bundle_command_support;
#[path = "../cli_gc_support/mod.rs"]
mod cli_gc_support;
#[path = "../work_task_support/mod.rs"]
mod work_task_support;
```

- Declare all 111 moved modules (`mod <stem>;`) in alphabetical order.
- Hoist all 22 file-level `#![cfg(...)]` attributes out of child files onto their `mod <stem>;` lines in `tests/integration/main.rs`:
  - `#[cfg(unix)]` (17 modules): `cli_exec_overrides`, `cli_gc_ownership`, `cli_plugin_acquire`, `cli_plugin_bindir`, `cli_plugin_exec_stream`, `cli_run_admission_diagnostics`, `cli_run_fanout_change_tracking`, `cli_sandbox_container`, `cli_sandbox_run`, `cli_session_prune`, `cli_specialist_tracker`, `cli_standalone_installed`, `cli_task_takeover`, `cli_vendor_resume`, `cli_work_task_remote`, `run_git_grant`, `run_hidden_worker`.
  - `#[cfg(any(target_os = "linux", target_os = "macos"))]`: `cli_bundle_container_command`.
  - `#[cfg(target_os = "linux")]`: `cli_media_attachment`.
  - `#[cfg(target_os = "macos")]`: `cli_plugin_trust`, `run_greeting_container`.
  - `#[cfg(any(target_os = "macos", target_os = "linux"))]`: `serve_autonomy_e2e`.
- Add `#[allow(dead_code)]` on retained helper `mod` declarations in `main.rs` only if clippy flags items used only on non-host platforms (e.g., Linux-only helpers).

### 2. Move 111 Top-Level `tests/*.rs` Files and 2 Companion Directories

- Move all 111 top-level `tests/*.rs` files (all except `contract_surface.rs`, `cli_excluded_legacy.rs`, `examples_conformance.rs`, `perf_budgets.rs`) into `tests/integration/<stem>.rs`.
- Move companion submodule directories `tests/cli_workflow_paths/` and `tests/run_apple_container/` into `tests/integration/cli_workflow_paths/` and `tests/integration/run_apple_container/`.
- Remove duplicate `#![forbid(unsafe_code)]` (76 files) and hoisted `#![cfg(...)]` (22 files) from moved child files.
- Replace child helper module declarations with crate-root imports:
  - `mod common;` (52 files) -> `use crate::common;`
  - `#[path = "common/config_db.rs"] mod config_db;` (23 files) -> `use crate::common::config_db;`
  - `#[path = "support/short_socket.rs"] mod short_socket;` (3 files: `cli_exec_overrides.rs`, `cli_standalone_installed.rs`, `cli_template_run.rs`) -> `use crate::short_socket;`
  - `mod support_git;` (`run_git_grant.rs`) -> `use crate::support_git;`
  - `mod bundle_command_support;` / `#[path = "bundle_command_support/mod.rs"] mod bundle_command_support;` (`cli_bundle_container_command.rs`, `cli_d39_db_workflows_and_packages.rs`) -> `use crate::bundle_command_support;`
  - `mod cli_gc_support;` (`cli_gc_envelope.rs`, `cli_gc_ownership.rs`, `cli_session_prune.rs`) -> `use crate::cli_gc_support;`
  - `mod work_task_support;` (`cli_success_task.rs`, `cli_task_takeover.rs`, `cli_work_task.rs`, `cli_work_task_cross_workflow.rs`, `cli_work_task_remote.rs`) -> `use crate::work_task_support;`

### 3. Relative Path and Self-Spawn Updates in Moved Child Files

- `tests/integration/autonomy_outbox_constructor.rs`: `#[path = "../src/composition/serve/autonomy_outbox.rs"]` -> `#[path = "../../src/composition/serve/autonomy_outbox.rs"]`.
- `tests/integration/serve_autonomy_e2e.rs`: `#[path = "../src/composition/serve/autonomy_synthetic.rs"]` -> `#[path = "../../src/composition/serve/autonomy_synthetic.rs"]`.
- `tests/integration/drone_launcher.rs`: `#[path = "fixtures/drones/{live,seatbelt,boundary}.rs"]` -> `#[path = "../fixtures/drones/{live,seatbelt,boundary}.rs"]`.
- `tests/integration/chat_end_to_end.rs`: update all 3 `include_str!("fixtures/chat/...")` calls to `include_str!("../fixtures/chat/...")`.
- `tests/integration/cli_exec_overrides.rs`: `include_str!("fixtures/plugin-action/noko-plugin.toml")` -> `include_str!("../fixtures/plugin-action/noko-plugin.toml")`.
- `tests/integration/cli_instance.rs`: `include_str!("fixtures/plugin-action/noko-plugin.toml")` -> `include_str!("../fixtures/plugin-action/noko-plugin.toml")`.
- `tests/integration/cli_stores_composition.rs`: in `fn isolated(name: &str, ...)`, pass `format!("cli_stores_composition::{name}")` after `--exact` AND assert `String::from_utf8_lossy(&output.stdout).contains("1 passed")`.

## Pitfalls and Invariants

- **File size limit**: Every touched `.rs` file MUST remain `< 1,000` lines. Watch `cli_workflow_paths.rs` (958 lines), `cli_work_specialist.rs` (914 lines), and `cli_gc_envelope.rs` (901 lines).
- **Zero-test silent pass in `cli_stores_composition.rs`**: Without prefixing `cli_stores_composition::` and asserting `"1 passed"`, `cargo test --exact` exits 0 with 0 tests run.
- **`tests/work_task_support/mod.rs:3` and `tests/integration/cli_workflow_paths/self_improve.rs:3`**: Both use `use crate::common::config_db::IsolatedNokoEnv;`, which resolves cleanly because `common` is declared at `tests/integration/main.rs`.
- **Fresh reads**: Read every target file immediately before editing; verify line counts after edits.

## Task Breakdown and Status

| Task | Description | Status |
| --- | --- | --- |
| T1 | Verify Lima gate Option A approval (`pending-integration-test-lima-selection.md` Status: Resolved) | DONE |
| T2 | Move 111 `tests/*.rs` files and 2 companion directories into `tests/integration/`, create `tests/integration/main.rs` with `#![forbid(unsafe_code)]`, shared helper `#[path]` declarations, and hoisted `#[cfg(...)]` | DONE |
| T3 | Update child helper imports, 6 relative `#[path]`/`include_str!` files, and `cli_stores_composition.rs` self-spawn prefix + `"1 passed"` assertion | DONE |
| T4 | Apply approved Option A Lima filter amendment in `scripts/lima/linux-verify.sh:24` and run all root `noko` verification commands | DONE |
| T5 | Update Progress Log and verify every touched `.rs` file is `< 1,000` lines | DONE |

## Verification Commands and Expected Evidence

Run in foreground with:
```bash
export TMPDIR="$HOME/.noko-tmp" CARGO_TERM_QUIET=true CARGO_BUILD_JOBS=4 NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1
```

1. **Top-level layout check**:
   - `ls tests/*.rs` -> outputs ONLY `tests/cli_excluded_legacy.rs`, `tests/contract_surface.rs`, `tests/examples_conformance.rs`, `tests/perf_budgets.rs`.
2. **Line-count check**:
   - `wc -l tests/integration/main.rs tests/integration/*.rs` -> every file strictly `< 1000` lines.
3. **Lint**:
   - `mise exec -- cargo clippy -p noko --tests -- -D warnings` -> exit 0, zero warnings.
4. **Integration + standalone tests**:
   - `mise exec -- cargo nextest run -p noko --tests` -> exit 0; discovers and runs `noko::integration` plus the 4 standalone binaries (`contract_surface`, `cli_excluded_legacy`, `examples_conformance`, `perf_budgets` listed).
5. **Self-spawn regression check**:
   - `mise exec -- cargo nextest run -p noko --test integration -E 'test(/^cli_stores_composition::/)'` -> exit 0, all 4 tests pass with child `"1 passed"` confirmed.
6. **Root serve-resume `--lib` regression check (post-`inttests-08-noko-graphql`)**:
   - `mise exec -- cargo nextest run -p noko --lib -E 'test(admitted_system_resume_notifies_monitor_and_remote_resume_is_denied) | test(local_serve_rerun_creates_admitted_successor)'` -> exit 0, both tests pass.
7. **Formatting**:
   - `mise exec -- cargo fmt -p noko -- --check` -> exit 0.
8. **Post-approval Lima selector verification (Option A Approved)**:
   - `bash -n scripts/lima/linux-verify.sh` -> exit 0.
   - `mise exec -- cargo nextest list -p noko --test integration --run-ignored only -E 'test(/^cli_bundle_container_command::real_engine_runs_/)'` -> lists all 5 tests.
   - `lima_filter=$(sed -n "s/^filter='\(.*\)'$/\1/p" scripts/lima/linux-verify.sh) && test -n "$lima_filter" && mise exec -- cargo nextest list -p noko --test integration --run-ignored only -E "($lima_filter) & test(/^cli_bundle_container_command::real_engine_runs_/)"` -> lists 0 tests.

## Completion Criteria

- [x] Approved Option A from `design-docs/user-qa/pending-integration-test-lima-selection.md` applied to `scripts/lima/linux-verify.sh:24` and verified
- [x] Exactly 4 standalone `.rs` files remain at `tests/*.rs`; 111 modules live under `tests/integration/`
- [x] All retained helper and fixture directories remain at `tests/` without duplication
- [x] Every touched `.rs` file is strictly `< 1,000` lines with `#![forbid(unsafe_code)]` at `tests/integration/main.rs`
- [x] All verification commands above pass with exit 0
- [x] Progress Log updated

## Progress Log

### Session: 2026-12-13
**Tasks Completed**: Plan created; Option A in `design-docs/user-qa/pending-integration-test-lima-selection.md` approved (`scripts/lima/linux-verify.sh` authorized)
**Blockers**: None
**Notes**: Depends on `inttests-08-noko-graphql` for post-edit root `--lib` serve-resume verification.

### Session: 2026-12-13 (implementation)
**Tasks Completed**: Moved 111 root test modules and two companion directories, wired retained helpers, adjusted paths and self-spawn, and applied approved Lima Option A.
**Verification**: Layout reports four standalone files and 111 modules; maximum integration Rust file length is 957 lines. Scoped verification is in progress; evidence is under `tmp/inttests-consolidation/inttests-01-noko/`.
**Notes**: Formal review and downstream traceability remain separate workflow steps.

**Final verification**: Scoped clippy and fmt passed; nextest passed 1,308 tests (13 skipped), self-spawn 4/4 and serve-resume 2/2. Lima syntax passed, direct selector listed five tests and privileged intersection listed zero. Evidence: `tmp/inttests-consolidation/inttests-01-noko/`. Results were obtained on the shared working tree; formal review remains pending.
