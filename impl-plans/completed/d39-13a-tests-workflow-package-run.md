# Implementation Plan: D39-13A Integration Test Migration — Workflow, Package, and Run Suites

- **Plan ID**: `d39-13a-tests-workflow-package-run`
- **Status**: `Completed`
- **Wave**: `5`
- **Depends On**:
  - `d39-12-cutover-archtest-and-test-helper`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§5.1, §5.2, §5.3, §5.4, §8)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `tests/cli_bundle_container_command.rs`
  - `tests/cli_canonical_plugin.rs`
  - `tests/cli_canonical_symlink.rs`
  - `tests/cli_exec.rs`
  - `tests/cli_exec_overrides.rs`
  - `tests/cli_installed_parent_commands.rs`
  - `tests/cli_nested_cycle.rs`
  - `tests/cli_package_derived.rs`
  - `tests/cli_package_typed_paths.rs`
  - `tests/cli_run_admission_diagnostics.rs`
  - `tests/cli_run_fanout_change_tracking.rs`
  - `tests/cli_run_instance.rs`
  - `tests/cli_run_overrides.rs`
  - `tests/cli_run_remote.rs`
  - `tests/cli_work_package.rs`
  - `tests/cli_work_package_callees.rs`
  - `tests/cli_workflow_derived.rs`
  - `tests/cli_workflow_paths.rs`
  - `tests/cli_workflow_paths/definition.rs`
  - `tests/cli_workflow_paths/self_improve.rs`
  - `target/d39-build/d39-13a-tests-workflow-package-run`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-13a-tests-workflow-package-run`

## 1. Intent & Repository Context

Migrate the 20 workflow, package, and run CLI integration test files (including `tests/cli_workflow_paths/{definition.rs,self_improve.rs}`) to the D39 isolation contract (`tests/common/config_db.rs`: `IsolatedNokoEnv` with per-test `XDG_CONFIG_HOME/noko/config.toml` and SQLite workflow registration/import), replacing all removed CLI path flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--runtime-environment-file`, `--from-registry`, `--mutable`), loose `.noko/workflows` / `temporary-workflows` fixtures, and removed `NOKO_*` env vars while preserving every underlying behavioral assertion.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `tests/common/*`, `src/`, `crates/`, or any test file outside `Write Paths`.
- Do NOT delete behavioral test assertions when migrating tests: convert setup to `IsolatedNokoEnv` + `noko workflow register`/`import` or `noko package install`/`temp-run`, and convert tests that specifically tested removed flags (like `--from-registry` or `--workflow-definition-dir`) to assert exit code `2` (usage error) or D39's DB-backed equivalent.
- Keep every touched `.rs` file strictly under `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `tests/common/config_db.rs:IsolatedNokoEnv`.

- In each of the 20 files listed in `Write Paths`:
  - Add `mod common;` and use `common::config_db::IsolatedNokoEnv`.
  - Replace `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--runtime-environment-file`, `--from-registry`, `--mutable`, `NOKO_GIT_EXECUTABLE`, `NOKO_DEFAULT_CONTAINER_*`, and loose `.noko/workflows` / `temporary-workflows` directories with `[paths]`, `[tools].git_executable`, `[sandbox.default_container]` in the isolated `config.toml` and explicit `noko workflow register` / `noko workflow import` / `noko package install` / `noko package temp-run`.
  - In `cli_package_derived.rs`, verify user-scope packages remain independent of working directory while resolving through SQLite + guarded reader fence.
  - In `cli_workflow_paths.rs`, `cli_workflow_paths/definition.rs`, and `cli_workflow_paths/self_improve.rs`, verify DB-only workflow lookup and `workflow definition` / `self-improve` publications through the shared claim-aware gate.

## 4. Key Pitfalls & What Not To Do

- Do NOT weaken test assertions or skip tests with `#[ignore]`.
- **Near-1000-line file cap (`F-D39-PLAN-07`)**: `tests/cli_workflow_paths.rs` is already `984` lines. Keep edits strictly line-neutral or shorter (or move helper functions into `tests/cli_workflow_paths/definition.rs`) so it remains strictly `< 1000` lines!
- Ensure test fixtures with `nodeFile` or bundle-local scripts are registered as bundle directories via `noko workflow register <dir>` so `workflow_assets` are captured cleanly before running `noko run <id>`.

## 5. Test Cases

- All 18 integration test binaries (covering all 20 files including `cli_workflow_paths/{definition.rs,self_improve.rs}`) compile and pass with zero references to removed CLI path flags or removed `NOKO_*` env vars.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-13a-tests-workflow-package-run" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-13a-tests-workflow-package-run/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test cli_bundle_container_command --test cli_canonical_plugin --test cli_canonical_symlink --test cli_exec --test cli_exec_overrides --test cli_installed_parent_commands --test cli_nested_cycle --test cli_package_derived --test cli_package_typed_paths --test cli_run_admission_diagnostics --test cli_run_fanout_change_tracking --test cli_run_instance --test cli_run_overrides --test cli_run_remote --test cli_work_package --test cli_work_package_callees --test cli_workflow_derived --test cli_workflow_paths` — all pass, exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [x] All 20 files migrated to `IsolatedNokoEnv` + DB workflow registration/import.
- [x] All 18 integration test targets pass under scoped nextest.
- [x] Every touched `.rs` file `< 1000` lines (specifically `tests/cli_workflow_paths.rs < 1000`).

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-13a-tests-workflow-package-run` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- 2026-12-12: Partially migrated 11 test files to isolated configuration and DB registration. A moving-tree focused `cli_nested_cycle` run passed (1 test); a nine-target focused run failed (7 passed, 5 failed, 34 not run). Linked custom-plugin workflows cannot be registered because `src/commands/workflow/db_helpers.rs::trusted_plugin_catalog` admits only built-ins; production admission repair is outside this plan's write paths. Several plugin tests also encountered overlong Unix socket paths. Complete logs and edit intentions are under `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/`. Remaining migrations, failure repairs, formatting, and the required 18-target verification are pending.
- 2026-12-12 (continued): Migrated `cli_work_package.rs` and `cli_exec.rs` toward isolated config and DB-backed workflow setup. Corrected `cli_exec_overrides` registration to execute in the plugin's project directory. Moving-tree focused verification reported 20/20 `cli_work_package` tests passing and 1/1 repaired plugin test passing; logs are under `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/`. Remaining test files and the full 18-target gate are incomplete. `cli_exec` still needs verification and a DB-compatible assertion proving the selected prompt variant reaches execution; its mock result alone is insufficient.
- 2026-12-12 (verification update): The prompt-variant test now observes the agent input, but `cli_exec` failed 1 of 13 tests because the adapter rejects `promptVariants`. The 18-target moving-tree diagnostic ran 10 tests: 8 passed and 2 failed. Task execution reads the legacy database filename instead of the configured database (`src/commands/work/task/run.rs`, `crates/core/noko-work/src/workstore/mod.rs`); repair is outside this plan's write paths. The package lock digest mismatch remains unclassified. Remaining migrations, focused repairs, final aggregate verification, and formatting are pending. See `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/` for complete logs.

- 2026-12-12 (current checkpoint): The 18-target moving-tree diagnostic ran 15 tests (13 passed, 2 failed). A focused package-run diagnostic established that the installed lock digest and database state match after removing the `sha256:` prefix, but `src/composition/execution/resolve.rs` compares the prefixed and unprefixed forms directly. Repair is outside this plan’s write paths. The prompt-variant failure remains unclassified. Remaining migration and final verification are pending. Evidence is in `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/`.

- 2026-12-12 (redispatch): The 18-target moving-tree check ran 24 tests: 22 passed and 2 failed (package bundle execution and prompt-variant output assertion). The prompt assertion was corrected to parse the agent response while retaining prompt selection checks; package failure diagnostics were expanded. Focused checks and remaining test migrations are pending. Evidence is under `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/`.
- 2026-12-12 (focused results): Prompt selection still fails: the codex-agent receives the base prompt instead of the requested variant; the execution implementation is outside this plan. The package bundle diagnostic also fails with `adapter: native node is not bound`. Both focused runs exited 100 (one failure each). Migration, full aggregate, and formatting remain incomplete; see plan-local logs.
- 2026-12-12 (checkpoint recheck): At `f310d30`, the required 18-target nextest command exited 100 after 14 tests (13 passed, 1 failed; 131 not run). `package_run_delivers_the_installed_bundle` still reports `adapter: native node is not bound`; the diagnostic originates in `src/composition/execution/host.rs`, outside this plan's write paths. Repair and a fresh aggregate run are required. Remaining migrations and formatting verification are incomplete. Complete output: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-current-aggregate.log`.
- 2026-12-12 (checkpoint 49cf349): The focused package bundle test passed (1/1). The required 18-target nextest gate exited 100 after 38 tests (37 passed, 1 failed; 107 not run): `call_step_prompt_variant_selects_variant` received the base prompt instead of the selected variant. Execution variant handling in `src/composition/execution/provider.rs` and `src/composition/execution/variant.rs` is outside this plan's write paths and requires repair before the gate can pass. Remaining test migration and formatting verification are incomplete. Logs: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-recheck-49cf349.log` and `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-aggregate-49cf349.log`.
- 2026-12-12 (checkpoint f1b5d2d): The focused prompt-variant test passed (1/1). The required 18-target aggregate exited 100 after two failures in `cli_bundle_container_command` (0 passed, 2 failed, 143 not run); ownership and cause remain unclassified. Remaining migrations and formatting verification are incomplete. Logs: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-f1b5d2d-prompt.log` and `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-f1b5d2d-aggregate.log`.
- 2026-12-12 (checkpoint 7ecc8d8): Updated bundle fixtures to capture the scripts directory; focused caller/callee passed 1/1 and package/tamper passed 2/2. The 18-target moving-tree aggregate then ran 39 tests (38 passed, 1 failed) on the removed `--mutable` setup. Migrated that consolidate scenario to an isolated DB and restored the derived-child assertion; the current focused regression fails 0/1 because materializing the child seeks the inherited `nodes/worker.json` in the child directory instead of the installed parent snapshot. Production inheritance/materialization repair is outside this plan's write paths. Remaining test migration, aggregate, and formatting are incomplete. Logs and edit intentions are in `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/`.
- 2026-12-13 (checkpoint e2bd624 investigation): The inherited-parent consolidate regression passed (1/1). The 18-target aggregate exited 100 after 40 tests (39 passed, 1 failed; 105 not run): `history_commands_load_a_derived_workflow_through_its_installed_parent` uses legacy loose workflow setup and reports `unknown workflow 'user-derived'`. Migration of remaining tests and the final nextest and format gates remain incomplete. Logs: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-e2bd-focused.log` and `step6-e2bd-aggregate.log`.
- 2026-12-13 (checkpoint c509b1a): Migrated the derived history test to isolated configuration and DB registration, checking history before and after parent removal. The focused test passed (1/1). The 18-target aggregate exited 100 (40 passed, 1 failed, 104 not run) on the remaining legacy `--mutable` fixture in `cli_installed_parent_commands`. Remaining migration and final verification are incomplete. Logs and edit intentions are under `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/`.

- 2026-12-13 (gate-policy migration): Migrated `session_gates_read_the_pinned_policy_beside_an_installed_parent` to isolated config and database registration, retaining gate assertions before and after package removal. The formatted focused test passed 1/1. The 18-target aggregate exited 100 (40 passed, 1 failed, 104 not run) on the remaining `--mutable` lifecycle fixture; further assigned migrations remain incomplete. Logs: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/session-gates-formatted-20261213.log` and `session-gates-aggregate-20261213.log`.

- 2026-12-13 (installed-parent migration): Migrated lifecycle, list, description, self-improve and specialist coverage to isolated DB workflows. Focused checks passed. The moving-tree 18-target gate exited 100 (48 passed, 2 failed, 95 not run): both `cli_package_derived` failures report an inherited `nodes/worker.json` missing from the child bundle. Production package materialization requires repair outside this plan’s write paths before rerunning failed tests and the aggregate. Remaining test migrations and final format verification are incomplete. Evidence: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/rust-coding-aggregate-2-20261213.log`.
- 2026-12-13 (shared-node admission blocker): Migrated `cli_workflow_derived.rs` and corrected file validation and path-only temp-run expectations in `cli_package_derived.rs`. The focused external-nodeRef publication test fails after installing its lender: database admission uses `NoSharedNodes` in `src/composition/execution/build/db_stage.rs`, outside this plan's write paths. Repair that production resolver, then rerun the focused test, complete remaining migration, and run the required aggregate and format gates. Log: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-ce85d33-node-ref.log`. The workflow-derived migration remains unverified.

- 2026-12-13 (continued migration): The shared-node regression passed at checkpoint `818a5d0`. Migrated run-instance and run-overrides fixtures, corrected the remote removed-flag assertion, and moved the package missing-lender check to admission; focused runs passed 13, 18, 1, and 1 tests respectively. Migrated the self-improve option fixture, with its focused test passing after correcting validation. Workflow-path and self-improve publication fixtures still need migration. The latest moving-tree aggregate ran 127 tests (126 passed, 1 failed) before the package fixture correction; final aggregate and format gates remain pending. Evidence and edit intentions are under `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/`.
- 2026-12-13 (derived validation blocker): The 18-target moving-tree aggregate ran 128 tests (127 passed, 1 failed; 17 not run). `derived_workflow_always_validates_its_transformed_payloads` fails because `workflow validate --file` rejects a derived definition with unresolved inheritance despite its registered parent. The validation/materialization code in `src/commands/workflow/validate.rs` and `src/composition/execution/build/db_stage.rs` is outside this plan's write paths. Repair that path, rerun the failing test, complete the remaining workflow-path migration, and rerun the required aggregate and format gates. Log: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-current-source-aggregate.log`.
- 2026-12-13 (focused recheck): The derived-validation failure reproduced after formatting (0 passed, 1 failed); `cargo fmt -p noko -- --check` passed. Logs: `step6-derived-validation-final.log` and `step6-fmt-final.log` in the plan evidence directory. The full aggregate must be repeated after repair and remaining migration.
- 2026-12-13 (checkpoint c50f815): The 18-target moving-tree aggregate exited 100 (128 passed, 1 failed, 16 not run) on the expected authored-file count. Updated the test to assert the inherited node payload and its export. The focused rerun exited 100 (0 passed, 1 failed): `update-prompt` published version 3 instead of rejecting a derived workflow's parent-owned prompt. Production prompt handling is outside this plan's write paths. Repair it, rerun the focused test, complete remaining migrations, and run the final aggregate and format gates. Logs: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-c50f815-aggregate.log` and `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-c50f815-derived-export.log`.

- 2026-12-13 (derived update blocker): Updated the derived authored declaration and export assertions while retaining runtime payload and prompt ownership coverage. Focused nextest exited 100 (0 passed, 1 failed): dry-run definition update returns `InvalidInput` because the production resolver in `src/commands/workflow/definition.rs` rejects parent lookup. This file is outside the plan write paths. Repair the production resolver, rerun the focused regression, finish workflow-path migration, and run the 18-target and format gates. Log: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-check-agent-derived-authored-rerun.log`.

- 2026-12-13 (workflow-path partial migration): Migrated isolated command setup and removed legacy registration flags in `tests/cli_workflow_paths.rs` and `tests/cli_workflow_paths/definition.rs`; remaining fixtures and removed-option assertions require repair. The scoped `cli_workflow_paths` test exited 100 (0 passed, 2 failed; 12 not run): shared-node fixture has empty steps and the removed-flag negative assertion expects an obsolete diagnostic. Log: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-check-agent-paths-migration.log`. Formatting and the aggregate remain pending.

- 2026-12-13 (shared-node definition blocker): Updated definition fixtures to include valid steps and corrected the removed-option diagnostic while preserving conflict coverage. Focused nextest ran 2 tests (1 passed, 1 failed): both workflows register, but updating the consumer fails with `InvalidInput`; `src/commands/workflow/definition.rs` supplies `NoSharedNodes` to the definition resolver. That production file is outside this plan's write paths. Repair its DB-backed shared-node resolution, rerun the focused test, complete the remaining workflow-path and self-improve migrations, and run the required aggregate and formatting gates. Log and edit intent: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/agent-definition-focused-20261213.log` and `rust-investigation-edit-20261213-01.txt`.

- 2026-12-13 (self-improve prerequisite): The shared-node focused regression passed (1/1). Fixed an invalid empty parent fixture; its focused regression passed (1/1). The self-improve publication test still fails on removed `--mutable` (0/1), and its production path constructs a filesystem-backed catalog in `src/commands/workflow/self_improve.rs` and opens pinned definitions in `crates/services/noko-server/src/workflow_ops/local_apply.rs`. Those paths are outside this plan; DB-backed publication repair is required before faithful migration. Remaining migrations, aggregate, format and clippy checks are pending. Logs: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-current-self-improve-check.log` and `step6-parent-fixture-check.log`.

- 2026-12-13 (fixture and catalog migration): Repaired semantic fixture registration and migrated catalog option expectations and explicit definition import. The scoped 18-target run passed 145/145 tests (5 skipped); `cargo fmt -p noko -- --check` passed. Changed Rust files are 958 and 295 lines. Scoped Clippy passed. Final-source logs: `tmp/d39-config-only-db-workflows/d39-13a-tests-workflow-package-run/step6-borrows-aggregate.log`, `step6-borrows-fmt.log`, and `step6-clippy-recheck.log`. Formal review and workflow finalization remain downstream.
