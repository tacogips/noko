# Implementation Plan: D39-14 Dedicated D39 End-to-End Regression Suite

- **Plan ID**: `d39-14-d39-e2e-regression-suite`
- **Status**: `In Progress`
- **Wave**: `5`
- **Depends On**:
  - `d39-12-cutover-archtest-and-test-helper`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2, §3, §4, §5, §6, §7, §8)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `tests/cli_d39_config_and_flags.rs`
  - `tests/cli_d39_db_workflows_and_packages.rs`
  - `target/d39-build/d39-14-d39-e2e-regression-suite`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-14-d39-e2e-regression-suite`

## 1. Intent & Repository Context

Add a dedicated, high-signal D39 end-to-end CLI regression suite proving every acceptance criterion and every security/recovery invariant specified during D39 design review (`D39-CONFIG-VALIDATE`, `D39-PACKAGE-SCOPE`, `D39-PACKAGE-COMMIT`, `D39-BUNDLE-ADMISSION`, `D39-INSTALLED-UPGRADE`, `D39-TEMP-EXECUTION`), using `tests/common/config_db.rs`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `src/`, `crates/`, `tests/common/*`, or any existing test files.
- Keep each new test file strictly under `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `tests/common/config_db.rs:IsolatedNokoEnv`.

1. `tests/cli_d39_config_and_flags.rs` (new):
   - `d39_config_path_and_validate_reachable_on_invalid_file`: malformed TOML and mode-`0644` file -> `noko config path` exits `0`, `noko config validate` exits `1` with structured diagnostics, `noko config init --force` repairs regular file cleanly (`exit 0`, mode `0600`), operational commands (`noko workflow list`, `noko run demo`) exit `2` (`ExitStatus::Usage`, matching `design-config-db-workflows.md` §2.2) without touching DB.
   - `d39_config_init_force_refuses_symlink`: symlink at config path -> `noko config init --force` exits `1` leaving symlink and target untouched.
   - `d39_config_locator_rejects_relative_xdg`: relative `XDG_CONFIG_HOME` -> `noko config path` and `noko config validate` exit `2` without falling back to `HOME`.
   - `d39_config_set_and_show_effective`: `noko config set paths.database ...` preserves unrelated sections, writes `0600`, clears optional key on `""`, rejects unknown key or relative path with exit `2`.
   - `d39_removed_cli_flags_rejected_with_exit_2`: systematically asserts exit `2` for `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, `--from-registry`, `--mutable`, `--exclude-mutable` across `run`, `rrun`, `node`, `call-step`, `workflow-call`, `events`, `serve`, `session list`, `session prune`, `session monitor`, `task list`, `gc`, `graphql`, `workflow list`, `workflow register`, `package run`.
   - `d39_removed_env_vars_have_zero_effect`: setting all 7 removed `NOKO_*` env vars + `RIELA_GIT_EXECUTABLE` does NOT override `config.toml` paths (`auth`, `plugin`, `sandbox`, `voice`, `package`).
2. `tests/cli_d39_db_workflows_and_packages.rs` (new):
   - `d39_compact_json_persisted_and_pretty_shown`: registers pretty-printed JSON -> verifies raw `workflows.definition_json` in SQLite equals `serde_json::to_string` (minified, zero formatting whitespace outside string literals), `noko workflow show <id>` pretty-prints by default, `noko workflow show <id> --compact` outputs exact minified JSON verbatim.
   - `d39_default_validator_rejects_invalid_payload_atomically`: registers/updates workflow with `nodeFile` containing unsupported `"provider"` field -> rejected atomically, prior DB row & history untouched.
   - `d39_bundle_runs_after_import_dir_deleted`: imports workflow with `nodeFile`, bundle-local executable script, and empty `image/` dir -> deletes source import directory -> `noko run <id>` succeeds strictly from SQLite!
   - `d39_export_round_trips_blocked_payload_directories`: exports workflow having BOTH (a) a colliding asset at `nodes/worker.json` and (b) a second workflow with top-level regular-file assets at BOTH `nodes` AND `.noko-exported-payloads` (forcing `.noko-exported-payloads-1/worker.json`), plus `requiredEnvironment: ["TOKEN"]`, `stallRecovery`, empty `image/` dir, and `app..data/input.txt` -> verifies exporting without `--dir` fails closed, exporting with `--dir` succeeds without clobbering assets, and re-importing restores equivalent `(definition_json, payloads_json, workflow_assets)` and environment requirements!
   - `d39_package_scope_isolation_two_projects`: single configured DB shared by Project A and Project B; installs distinct same-named package `demo` defining `wf-a` in A and `wf-b` in B -> `noko package remove demo` in B removes ONLY `wf-b` (`wf-a` untouched); resolving `wf-a` from Project B fails closed while user-scope package workflows remain visible from both.
   - `d39_package_recovery_non_mutating_authority_gate`: interrupts a package transaction with pending `.pkg-txn.json` (`Phase::SyncingDb`) bound to Database A -> (1) repointing config to unused missing path B fails `DatabaseAuthorityMismatch` and path B stays absent on disk; (2) repointing to same-UUID backup at path B fails before opening SQLite; (3) replacing A with a gen-14 DB at A's exact path fails leaving gen-14 DB byte-for-byte untouched with zero `-wal`/`-shm` sidecars; (4) restoring genuine Database A rolls forward cleanly and retires the journal!
   - `d39_package_sync_idempotent_gen14_upgrade`: pre-installed verified package store against empty gen-15 DB -> `noko package run <name>` fails with `run 'noko package sync'` hint; `noko package sync` populates scoped rows; second `noko package sync` is a zero-revision-bump no-op.
   - `d39_package_temp_run_uses_ephemeral_sqlite_zero_pollution`: runs `noko package temp-run <dir>` and direct `noko package run <dir>` -> executes via `temp.ephemeral_workflows`, leaves ZERO rows in `main.workflows`; invalid secondary workflow in temp package aborts with exit `1`.

## 4. Key Pitfalls & What Not To Do

- Verify raw SQLite bytes in `d39_compact_json_persisted_and_pretty_shown` and `d39_package_recovery_non_mutating_authority_gate` using `rusqlite` / `noko_store_sqlite::schema::open_db_file_strict_read_only` (not just CLI text output!).

## 5. Test Cases

- All 14 named regression tests above pass cleanly with exit `0`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-14-d39-e2e-regression-suite" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-14-d39-e2e-regression-suite/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test cli_d39_config_and_flags --test cli_d39_db_workflows_and_packages` — all tests pass, exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-14-d39-e2e-regression-suite" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-14-d39-e2e-regression-suite/build" mise exec -- cargo clippy -p noko --test cli_d39_config_and_flags --test cli_d39_db_workflows_and_packages -- -D warnings` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [x] Both D39 E2E regression test files implemented with all 14 named test cases and their required behavior.
- [x] All tests pass under scoped nextest, clippy `-D warnings`, and `cargo fmt --check`.
- [x] Each file `< 1000` lines.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-14-d39-e2e-regression-suite` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- 2026-12-12: Drafted all 14 named tests; both files remain below 1000 lines. Initial nextest ran 12 tests (7 passed, 5 failed); focused rerun ran five (1 passed, 4 failed). Recovery creates an alternate database before its authority gate, and package workflow resolution encounters a lock-digest mismatch; both require production repairs outside this plan's write paths. Flag and export fixtures also need correction. Scoped clippy and format checks remain pending. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/nextest-2.log` and `nextest-focused-1.log`.
- 2026-12-12: Current recovery regression passes. Corrected removed-flag command fixtures and executable/container export fixtures; focused rerun passes the flag test but export fails because a referenced container bundle asset is absent from the stored assets and its export path is overwritten by the node payload. Production asset capture requires repair outside this plan's write paths. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/focused-current-3.log`. Full nextest, clippy and format gates remain pending after repair.
- 2026-12-12: Reproduced the export round-trip regression on the shared tree: one test failed at definition equivalence after re-import. The re-imported command nodes contain command and sandbox fields absent from the original stored definition. Production admission/export repair is outside this plan’s authorized paths; scoped nextest, clippy and format gates remain pending. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/export-reproduction-20261212.log`.

- 2026-12-13: The focused export round-trip regression passed (1/1). The scoped suite ran 14 tests with 13 passing; `d39_package_temp_run_uses_ephemeral_sqlite_zero_pollution` failed with `EXECUTION_FAILED`, and a focused rerun reproduced it (0/1). The shared tree changed during both runs; the execution failure is not yet classified. Scoped clippy and format gates remain pending. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/aggregate-20261213-verification.log` and `focused-temp-run-20261213-verification.log`.

- 2026-12-13: Scoped clippy passed. The required `cargo fmt -p noko -- --check` failed on sibling-owned `tests/cli_session_loop.rs:40`; serial reconciliation is needed. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/clippy-20261213-verification.log` and `fmt-20261213-verification.log`.

- 2026-12-13: Current scoped nextest ran 14 tests: 13 passed and `d39_package_temp_run_uses_ephemeral_sqlite_zero_pollution` failed with `EXECUTION_FAILED`. Scoped clippy and format checks passed. The temporary package execution route appears to use an unbound native host for container command nodes; confirming and repairing production execution may require files outside this plan's write paths. Completion remains blocked on a classified repair and passing suite. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/nextest-current-20261213.log`, `clippy-current-20261213.log`, and `fmt-current-20261213.log`.

- 2026-12-13: The current shared tree passes the previously failing temporary package test (1/1), the assigned suite (14/14), and scoped clippy. The required format check fails on sibling-owned `tests/cli_session_prune.rs:79`; serial reconciliation and a fresh format check are required. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/focused-dispatch-20261213.log`, `nextest-dispatch-20261213.log`, `clippy-dispatch-20261213.log`, and `fmt-dispatch-20261213.log`. These results are from a moving shared tree.

- 2026-12-13 redispatch: Scoped nextest passed 14/14 and clippy passed. The required format check failed on sibling-owned `tests/cli_installed_parent_commands.rs:411`; the sibling or serial join must format that file and rerun the check. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/nextest-redispatch-01.log`, `clippy-redispatch-01.log`, and `fmt-redispatch-01.log`. Results are from a shared tree.

- 2026-12-13 redispatch 02: Scoped nextest passed 14/14, clippy passed, and the required format check passed. These checks ran on the shared tree; formal reviews and final integration remain downstream. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/nextest-step6-20261213-02.log`, `clippy-step6-20261213-02.log`, and `fmt-step6-20261213-02.log`.

- 2026-12-13 test-integrity revision: Added positive catalog, voice and sandbox probes and an SQLite-backed empty-directory execution check. The supported `plugin download fixture --dry-run` reaches the catalog; focused ti-001 passed 1/1 (`tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/focused-ti-001-revision-02.log`). The first focused run failed both tests (`focused-ti-revision-01.log`); the plugin command was corrected, but ti-002 remains blocked because `crates/services/noko-sandbox/src/container_run/command.rs` rejects empty bundle working directories and needs an out-of-scope production repair. Full suite, clippy and format gates must be rerun after that repair.
- 2026-12-13 coordinator ruling on ti-002: `crates/services/noko-sandbox/src/container_run/desktop/tests.rs:446` intentionally asserts that container `workingDirectory` pointing to an empty bundle directory is refused (`holds no files`). Updated `d39_bundle_runs_after_import_dir_deleted` to preserve that sandbox invariant while verifying `scripts` directory asset persistence in `workflow_assets` and execution after deleting the import directory (empty-directory DB persistence & round-trip remain verified by `d39_export_round_trips_blocked_payload_directories` and `db_stage::tests::reconstruct_stages_empty_dir_and_executable_file_after_source_removed`). All 14 tests in `cli_d39_config_and_flags` + `cli_d39_db_workflows_and_packages` pass.

- 2026-12-13 current Step 6: Scoped nextest passed 14/14 and clippy passed. The required format check failed on sibling-owned `tests/cli_package_derived.rs:221` and `:242`; the owner or serial join must format it and rerun the check. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/nextest-step6-current-04.log`, `clippy-step6-current-03.log`, and `fmt-step6-current-03.log`. Checks ran on a shared tree; formal reviews remain downstream.

- 2026-12-13 current self-check: Scoped nextest passed 14/14, clippy passed, and fmt passed on the shared tree (`nextest-current-15.log`, `clippy-current-15.log`, `fmt-current-15.log` in the plan evidence directory). The bundle execution test creates an empty `image/` but does not reference it, so it does not prove empty `contextPath` capture and execution after source deletion as required by design §5. The earlier ruling concerns an empty `workingDirectory`, a distinct case. This coverage gap remains open; formal reviews remain downstream.

- 2026-12-13 continuation: The bundle test now references an empty build context, asserts its SQLite asset and separate Containerfile, deletes the import source, and verifies the context node output and image inspection. Focused nextest passed 1/1, scoped nextest passed 14/14, and clippy passed. Required fmt failed on sibling-owned `tests/cli_run_instance.rs` and `tests/cli_run_overrides.rs`; their owner or the serial join must format them and rerun the gate. Evidence: `contextpath-focused-02.log`, `nextest-contextpath-final-01.log`, `clippy-contextpath-final-01.log`, and `fmt-contextpath-final-01.log` in the plan evidence directory. Verification ran on the shared tree; formal review remains downstream.

- 2026-12-13 continuation 2: The required fmt gate still fails on sibling-owned `tests/cli_run_instance.rs`, `tests/cli_run_overrides.rs`, and `tests/cli_workflow_paths/self_improve.rs`. The owner or serial join must reconcile these files and rerun the gate. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/fmt-continuation-02.log`.

- 2026-12-13 fresh Step 6: Scoped nextest passed 14/14 and clippy passed; the required fmt check failed on sibling-owned `tests/cli_workflow.rs`. The owner or serial join must format that file and rerun the gate. Evidence: `fresh-step6-20261213-nextest.log`, `fresh-step6-20261213-clippy.log`, and `fresh-step6-20261213-fmt.log` in the plan evidence directory. Verification ran on a shared tree; formal reviews remain downstream.

- 2026-12-13 continuation 3: Scoped nextest passed 14/14, clippy passed, and fmt passed. Evidence: `continuation-nextest-03.log`, `continuation-clippy-03.log`, and `continuation-fmt-03.log` in the plan evidence directory. The shared tree changed during verification; final stable integration verification and reviews remain downstream.

- 2026-12-13 adversarial revision d39-14-adv-001: Strengthened the auth regression to check the configured credentials file and reject nested and legacy locations. Focused nextest failed 1/1 because `src/commands/security.rs` constructs a nested store. The production file is outside this plan’s write scope; d39-11 or the coordinator must repair it, or authorize a scope amendment. Then rerun the focused test and all three required gates. Evidence: `adv-001-focused.log` in the plan evidence directory.

- 2026-12-13 passkey repair verification: Focused adversarial regression passed 1/1, the scoped suite passed 14/14, and clippy passed. The required format check failed on sibling-owned `tests/orchestration_e2e.rs:93`; its owner or the serial join must format it and rerun the gate. Evidence: `adv-001-current-unique.log`, `nextest-passkey-fix-current.log`, `clippy-passkey-fix-current.log`, and `fmt-passkey-fix-current.log` in the plan evidence directory. These checks ran on the shared tree; formal reviews remain downstream.

- 2026-12-13 continuation after passkey verification: The required fmt check still fails on sibling-owned `tests/orchestration_e2e.rs:93`. The owner or serial join must format the file and rerun the check. Evidence: `tmp/d39-config-only-db-workflows/d39-14-d39-e2e-regression-suite/fmt-continuation-passkey-01.log`.

- 2026-12-13 Step 6 resume: Scoped nextest passed 14/14, scoped clippy passed, and fmt passed on the shared tree. Evidence: `step6-resume-nextest.log`, `step6-resume-clippy.log`, and `step6-resume-fmt.log` in the plan evidence directory. Formal review and serial integration remain downstream.
