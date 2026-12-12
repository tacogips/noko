# Implementation Plan: D39-13D Integration Test Migration — Inventory, User-Config, and Loose-Workflow Suites

- **Plan ID**: `d39-13d-tests-inventory-config-and-workflows`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**:
  - `d39-12-cutover-archtest-and-test-helper`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §3, §4.4, §5.1, §6.2, §8)
  - `design-docs/specs/command.md` (§2, §4.1, §4.18)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `tests/cli_inventory.rs`
  - `tests/cli_workflow.rs`
  - `tests/cli_workflow_versions.rs`
  - `tests/cli_validate_template_schema.rs`
  - `tests/cli_template_run.rs`
  - `tests/cli_vendor_resume.rs`
  - `tests/cli_media_attachment.rs`
  - `tests/cli_workflow_attachment.rs`
  - `tests/cli_environment.rs`
  - `tests/cli_instance.rs`
  - `tests/cli_send.rs`
  - `tests/cli_serve_external_fanout.rs`
  - `tests/cli_serve_graphql_views.rs`
  - `tests/cli_standalone_installed.rs`
  - `tests/cli_work_specialist.rs`
  - `tests/orchestration_e2e.rs`
  - `tests/drone_launcher.rs`
  - `tests/cli_plugin_bindir.rs`
  - `tests/cli_specialist_tracker.rs`
  - `tests/cli_research.rs`
  - `tests/cli_maintenance.rs`
  - `target/d39-build/d39-13d-tests-inventory-config-and-workflows`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-13d-tests-inventory-config-and-workflows`

## 1. Intent & Repository Context

Migrate the remaining 21 existing integration test files affected by D39's top-level command addition (`TopLevel::Config`, 41 -> 42 commands), retirement of loose `.noko/workflows` / `temporary-workflows` / direct path-based `run` & `workflow validate` invocations, and consolidation of user-scope `HOME/.noko/config.toml` onto `XDG_CONFIG_HOME/noko/config.toml`, using `tests/common/config_db.rs` (`IsolatedNokoEnv`).

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `tests/common/*`, `src/`, `crates/`, or any test file owned by `d39-13a`, `d39-13b`, `d39-13c`, or `d39-14`.
- Do NOT remove project-scope `.noko/config.toml` policy assertions in `tests/cli_maintenance.rs` (only migrate user-scope `HOME/.noko/config.toml` writes to `IsolatedNokoEnv`'s `0600` `XDG_CONFIG_HOME/noko/config.toml`).
- Do NOT skip tests with `#[ignore]` or drop behavioral assertions.
- Keep every touched `.rs` file strictly under `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `tests/common/config_db.rs:IsolatedNokoEnv`.

1. **Command inventory (1 file)**:
   - `tests/cli_inventory.rs` (`line 70`): add `"config"` to the expected top-level command set and update `assert_eq!(expected.len(), 42)` to match `TopLevel::ALL` (`42` commands).
2. **Loose `.noko/workflows` / `temporary-workflows` / direct path-based `workflow validate` & `run` (16 files)**:
   - `tests/cli_validate_template_schema.rs`: pass `--file <path>` when validating an external workflow file via `noko workflow validate --file <path>` (per D39 §5.1).
   - `tests/cli_template_run.rs`: register/import template workflows into the isolated SQLite DB via `IsolatedNokoEnv` before invoking `noko run <id>`.
   - `tests/cli_workflow.rs`, `tests/cli_workflow_versions.rs`, `tests/cli_vendor_resume.rs`, `tests/cli_media_attachment.rs`, `tests/cli_workflow_attachment.rs`, `tests/cli_environment.rs`, `tests/cli_instance.rs`, `tests/cli_send.rs`, `tests/cli_serve_external_fanout.rs`, `tests/cli_serve_graphql_views.rs`, `tests/cli_standalone_installed.rs`, `tests/cli_work_specialist.rs`, `tests/orchestration_e2e.rs`, `tests/drone_launcher.rs`: replace loose `.noko/workflows`, `temporary-workflows`, and direct path-based `noko run <dir>` / `noko workflow run <dir>` fixtures with `IsolatedNokoEnv` + explicit SQLite workflow registration/import (`noko workflow register` / `import`) or `noko package install` / `sync`, running by registered workflow ID.
3. **Legacy user-scope `HOME/.noko/config.toml` (4 files)**:
   - `tests/cli_plugin_bindir.rs` (`line 49`), `tests/cli_specialist_tracker.rs` (`line 28`), `tests/cli_research.rs` (`line 64`), and `tests/cli_maintenance.rs` (`line 767`): migrate user-scope `HOME/.noko/config.toml` writes to `IsolatedNokoEnv`'s `0600` `XDG_CONFIG_HOME/noko/config.toml` while preserving any project-scope `<workspace>/.noko/config.toml` assertions in `tests/cli_maintenance.rs`.

## 4. Key Pitfalls & What Not To Do

- Do NOT alter project-scope `.noko/config.toml` checks in `tests/cli_maintenance.rs` when migrating user-scope `HOME/.noko/config.toml` (`line 767`).
- Ensure every workflow bundle containing `nodeFile` or media/prompt assets is registered as a directory via `noko workflow register <dir>` so `workflow_assets` are persisted in SQLite before running.

## 5. Test Cases

- `tests/cli_inventory.rs` verifies all `42` `TopLevel` commands including `"config"`.
- All 21 integration test binaries compile and pass cleanly against the D39 binary with zero legacy `HOME/.noko/config.toml` user writes or loose `.noko/workflows` discovery assumptions.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-13d-tests-inventory-config-and-workflows" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-13d-tests-inventory-config-and-workflows/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test cli_inventory --test cli_workflow --test cli_workflow_versions --test cli_validate_template_schema --test cli_template_run --test cli_vendor_resume --test cli_media_attachment --test cli_workflow_attachment --test cli_environment --test cli_instance --test cli_send --test cli_serve_external_fanout --test cli_serve_graphql_views --test cli_standalone_installed --test cli_work_specialist --test orchestration_e2e --test drone_launcher --test cli_plugin_bindir --test cli_specialist_tracker --test cli_research --test cli_maintenance` — all pass, exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [x] `tests/cli_inventory.rs` updated to `42` commands including `"config"`.
- [x] All 21 files migrated to `IsolatedNokoEnv`, `--file` external validation, DB workflow registration, and `XDG_CONFIG_HOME/noko/config.toml`.
- [x] All 21 integration test targets pass under scoped nextest.
- [x] Every touched `.rs` file `< 1000` lines.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-13d-tests-inventory-config-and-workflows` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- Partial implementation: `cli_inventory.rs` now expects 42 commands and uses `IsolatedNokoEnv`; `cli_validate_template_schema.rs` uses isolated configuration and `workflow validate --file`. `cli_template_run.rs` registers the bundle and runs its ID. The remaining integration test migrations and required full scoped verification are pending. The crate formatting check found formatting differences in concurrent sibling-owned test files; serial reconciliation is required. Selected-file rustfmt passed. The focused two-target nextest build was interrupted after the shared formatting blocker was established; no behavioral results were obtained.

- 2026-12-12: Migrated `cli_plugin_bindir.rs` to `IsolatedNokoEnv` and its XDG config path, preserving invalid-config assertions. Selected-file rustfmt check passed. The required 21-target nextest command exited 101 before tests: `tests/fixtures/drones/live.rs:167` (outside this plan’s write scope) and four initializers in `tests/drone_launcher.rs` lack `Composition` config fields. The shared fixture requires authorized repair before the aggregate gate can pass; remaining test migrations and behavioral verification are incomplete. Evidence: `tmp/d39-config-only-db-workflows/d39-13d-tests-inventory-config-and-workflows/nextest-initial.log`.

- 2026-12-12: Migrated `tests/cli_environment.rs` to `IsolatedNokoEnv` and database workflow registration. Focused nextest passed 6/6 before formatting-only changes. The pre-edit aggregate compiled and ran 14/142 tests (5 passed, 9 failed) before fail-fast; failures included unregistered fixture workflows in `cli_instance` and `cli_environment`. The former shared-fixture compilation blocker is resolved. Remaining migrations and final aggregate verification are pending. Logs: `tmp/d39-config-only-db-workflows/d39-13d-tests-inventory-config-and-workflows/nextest-current-20261212.log` and `nextest-environment-01.log`.
- Final-source focused `cli_environment` nextest: 6 passed, 0 failed (`nextest-environment-final-02.log`). Crate fmt check exits 1 solely on sibling-owned `tests/cli_gc_ownership.rs` (`fmt-final-02.log`); serial reconciliation is needed. Other assigned migrations and the final aggregate remain incomplete.
- Continuation: migrated `cli_instance.rs` and `cli_vendor_resume.rs` to isolated DB registration; focused nextest passed 19/19 and 1/1 respectively. Migrated the setup in `cli_workflow_versions.rs`, preserving pagination assertions. Its focused test fails after register and two updates: `workflow versions` reports no version history. Production history integration in `src/commands/workflow/` and/or `crates/core/noko-store-sqlite/` is outside this plan's write paths; repair and rerun the test before completing remaining migrations and aggregate verification. Logs: `nextest-instance-continuation-02.log`, `nextest-vendor-continuation-01.log`, `nextest-versions-continuation-01.log` under the plan evidence directory.
- Continuation: corrected the workflow versions pagination fixture to create more than 100 revisions; focused test passed 1/1. Migrated research configuration and maintenance policy fixtures to isolated XDG configuration, preserving project policy assertions; focused targets passed 3/3 and 16/16 respectively. The current 21-target aggregate stopped after 48/142 tests (47 passed, 1 failed): `cli_plugin_bindir::installed_plugin_lifecycle_uses_approved_binary_directory` reports no approved binary directory despite XDG configuration. `src/commands/plugin.rs::admission` calls `src/composition/execution/host.rs::plugin_admission`, which uses `src/composition/plugin.rs::binary_directory` and the HOME-derived path instead of the captured XDG config path; these production files are outside this plan's scope. Repair that upstream and rerun the aggregate. Remaining migrations and final verification are incomplete. Evidence: `nextest-versions-current-04.log`, `nextest-maintenance-current-02.log`, `nextest-research-current-01.log`, and `nextest-aggregate-current-04.log` in the plan evidence directory.

- 2026-12-13: Migrated `cli_specialist_tracker.rs` to `IsolatedNokoEnv` and XDG configuration. Focused nextest ran 2/10 tests and both failed because specialist serving resolves plugin admission through the HOME-derived default instead of the isolated XDG config (`src/commands/work/specialist/serve.rs:179`, `src/composition/plugin.rs:4`); those production files are outside this plan’s write scope. Repair the specialist admission path and rerun the focused target and 21-target aggregate. The aggregate on the moving tree ran 52/142 tests, with 51 passing and one `cli_send` failure caused by its unmigrated mock config; remaining fixture migration is pending. Evidence: `nextest-specialist-step6-20261213.log` and `nextest-step6-20261213.log` in the plan evidence directory.
- Continuation: partially migrated `cli_send.rs` to isolated XDG configuration and registered its failing workflow fixture; the formerly failing interruption test passed 1/1 (`nextest-send-step6-20261213.log`). Remaining `cli_send` and other suite migrations require completion. Crate formatting check exits 1 on sibling-owned `tests/cli_session_loop.rs` (`fmt-final-step6-20261213.log`); reconcile at serial verification.

- 2026-12-13 readiness check: focused `cli_plugin_bindir` and `cli_specialist_tracker` passed 12/12. The required aggregate ran 61/142 tests (60 passed, 1 failed): `cli_send::send_failed_drone_exit1` registers `failing` in SQLite but the production `src/composition/bots.rs` / `src/composition/drones.rs::CompositionWorkflowCatalog` still resolves from filesystem catalogs. These files are outside this plan’s write paths. Repair the production catalog to use registered DB workflows, then complete remaining fixture migrations and rerun focused and aggregate verification. Logs: `nextest-readiness-20261213.log`, `nextest-aggregate-readiness-20261213.log` in the plan evidence directory.
- Continuation: migrated `tests/cli_standalone_installed.rs` to isolated XDG configuration and registered its workflow fixture. Focused nextest passed 2/2 (`nextest-standalone-20261213-01.log`). The pre-edit aggregate ran 66/142 tests (65 passed, 1 failed) at the still-unmigrated `cli_serve_external_fanout` fixture (`nextest-aggregate-20261213-02.log`); remaining migrations and final-source verification are pending.
- Current-source aggregate after the standalone migration: 65 passed, 1 failed, 76 not run; `cli_serve_external_fanout_launches_with_authenticated_token` still uses legacy fixtures and reports trusted built-in configuration unavailable. Formatting check passed. Logs: `nextest-aggregate-standalone-20261213.log`, `fmt-standalone-20261213-01.log`.
- Redispatch: focused `cli_serve_external_fanout` ran 2 tests; both failed with `INVALID_EXECUTION: Trusted built-in configuration unavailable` (`nextest-fanout-redispatch-01.log`). The fixture remains unmigrated. Inspection indicates DB callees are staged as project scope in `src/composition/execution/resolve.rs`, while `src/composition/execution/external_callee.rs` limits that scope to the trusted local principal; the fixture requires a non-local authenticated owner. This production-scope concern needs behavioral confirmation and, if confirmed, an upstream repair before preserving the ownership assertions. Remaining migrations and the aggregate gate remain incomplete.
- 2026-12-13 continuation: migrated `cli_serve_external_fanout.rs` to isolated configuration and DB registration; focused nextest passed 2/2 on the moving shared tree (`nextest-external-fanout-agent-20261213-01.log`). `src/composition/graphql_views/loops.rs::policy` still opens pinned workflow definitions through the filesystem catalog; the mixed-owner GraphQL view fixture depends on this behavior. Repair that production resolver outside this plan's write scope, then migrate `cli_serve_graphql_views.rs` and rerun focused and aggregate verification. Other assigned migrations and final gates remain incomplete.

- 2026-12-13 continuation: migrated `tests/cli_serve_graphql_views.rs` to isolated XDG configuration and SQLite workflow registration, preserving CLI/GraphQL and mixed-owner assertions. Focused nextest passed 2/2 (`nextest-graphql-final-20261213-b.log`). The aggregate ran 83/142 tests, 82 passed and one failed: `cli_validate_template_schema::plain_validate_requires_the_schema_a_plugin_template_reads` receives generic `validation` instead of `missingSchema`. `src/commands/workflow/validate.rs` wraps bundle admission errors as a generic diagnostic before the schema checks; production repair is outside this plan's write paths. Restore structured schema diagnostics there, then rerun the failed target and aggregate. Crate formatting also fails on sibling-owned `tests/cli_package_derived.rs:221`. Remaining fixture migrations and final gates are incomplete. Logs: `nextest-aggregate-20261213-b.log`, `validate-diagnostic-20261213-b.log`, and `fmt-20261213-b.log` in the plan evidence directory. Mixed-owner synthetic pin fields should be reconciled with a DB-derived source pin if the production contract supplies one.

- 2026-12-13 continuation: the previously failing validation diagnostic passes at checkpoint `818a5d05`. Migrated `cli_work_specialist.rs` to isolated HOME/XDG and valid DB registration while retaining its existing catalog-file assertion. Focused nextest ran two tests: one passed and `specialist_catalog_refresh` failed because `src/commands/work/specialist.rs` no longer writes `.noko/specialist-catalog.json`. The plan prohibits dropping behavioral assertions; reconcile the persistence requirement with the production owner before proceeding. The pre-edit aggregate ran 85/142 tests (84 passed, one failed on the former loose fixture). Current crate fmt reports sibling-owned `tests/cli_d39_db_workflows_and_packages.rs`, `tests/cli_run_instance.rs`, and `tests/cli_run_overrides.rs`. Remaining migrations and final gates are incomplete. Evidence: `nextest-recheck-20261213.log`, `nextest-aggregate-checkpoint-818a5d05.log`, `nextest-specialist-repair-02-20261213.log`, and `fmt-specialist-20261213.log` under the plan evidence directory.

- 2026-12-13 continuation: migrated `cli_workflow.rs`, `cli_workflow_attachment.rs`, `cli_media_attachment.rs`, and the catalog fixture in `drone_launcher.rs` to isolated configuration and database registration. Focused workflow and attachment targets passed 6/6 and 2/2. The media target has no runnable tests on macOS (existing Linux-only ignored Docker test). The drone target ran 8 tests: 7 passed and 1 failed because registration rejects the fixture's `tags` field, which the existing catalog assertion requires. Reconcile workflow schema and catalog metadata preservation in production outside this plan's write paths, then rerun the failed test, target, and required aggregate. The pre-migration aggregate ran 119/142 with 118 passed and one attachment failure since fixed. `orchestration_e2e.rs`, final aggregate, and formatting remain pending. Evidence: `nextest-cli-workflow-agent-20261213.log`, `nextest-workflow-attachment-agent-20261213.log`, `nextest-media-attachment-agent-20261213.log`, `nextest-drone-launcher-agent-20261213.log`, and `nextest-aggregate-20261213-c.log` under the plan evidence directory.

- 2026-12-13 continuation: migrated `orchestration_e2e.rs` to isolated HOME/XDG configuration and registered the workflow in SQLite. Previously blocked drone and specialist targets now pass 14/14 and 26/26. The final-source 21-target aggregate passes 142/142 and crate formatting passes; all 21 assigned Rust files are below 1000 lines. Evidence: `nextest-aggregate-final-20261213-d.log` and `fmt-final-20261213-d.log` under the plan evidence directory. Formal reviews and workflow finalization remain downstream.
