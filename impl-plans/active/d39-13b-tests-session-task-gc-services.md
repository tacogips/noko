# Implementation Plan: D39-13B Integration Test Migration — Session, Task, GC, and Services Suites

- **Plan ID**: `d39-13b-tests-session-task-gc-services`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**:
  - `d39-12-cutover-archtest-and-test-helper`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §6.2, §8)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `tests/work_task_support/mod.rs`
  - `tests/cli_work_task.rs`
  - `tests/cli_work_task_cross_workflow.rs`
  - `tests/cli_work_task_remote.rs`
  - `tests/cli_task_takeover.rs`
  - `tests/cli_success_task.rs`
  - `tests/cli_session_loop.rs`
  - `tests/cli_session_prune.rs`
  - `tests/cli_session_reconcile.rs`
  - `tests/cli_session_terminal.rs`
  - `tests/cli_success_loop.rs`
  - `tests/cli_success_coverage.rs`
  - `tests/cli_gc_envelope.rs`
  - `tests/cli_gc_ownership.rs`
  - `tests/cli_gc_retention.rs`
  - `tests/cli_events.rs`
  - `tests/cli_events_parity.rs`
  - `tests/cli_graphql.rs`
  - `tests/cli_routine.rs`
  - `tests/cli_serve.rs`
  - `tests/cli_serve_monitor.rs`
  - `target/d39-build/d39-13b-tests-session-task-gc-services`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-13b-tests-session-task-gc-services`

## 1. Intent & Repository Context

Migrate `tests/work_task_support/mod.rs` and the 20 session, task, loop, GC, events, GraphQL, routine, and serve CLI integration test files to `tests/common/config_db.rs` (`IsolatedNokoEnv`), removing all `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, and `--from-registry` CLI arguments and updating GC tests to reflect single-configured-database GC semantics.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `tests/common/*`, `src/`, `crates/`, or any test file outside `Write Paths`.
- Do NOT skip tests with `#[ignore]`; convert multi-store `gc --session-store` flag tests in `cli_gc_envelope.rs`/`cli_gc_ownership.rs`/`cli_gc_retention.rs` to verify single-configured-DB GC plus exit-`2` rejection of `--session-store`.
- Keep every touched `.rs` file strictly under `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `tests/common/config_db.rs:IsolatedNokoEnv`.

- `tests/work_task_support/mod.rs`: replace `--session-store` / `--workflow-definition-dir` plumbing with `IsolatedNokoEnv` + DB workflow seeding so all 5 task integration tests (`cli_work_task`, `cli_work_task_cross_workflow`, `cli_work_task_remote`, `cli_task_takeover`, `cli_success_task`) share clean config-only isolation.
- Session, loop, coverage, GC, events, GraphQL, routine, serve tests: wire `IsolatedNokoEnv` (`[paths].{database,artifact_root,event_root}`) and seed fixture workflows in SQLite.

## 4. Key Pitfalls & What Not To Do

- Remember that `cli_events.rs`, `cli_events_parity.rs`, `cli_routine.rs`, and `cli_serve_monitor.rs` previously passed `--event-root` and `--runtime-environment-file`: point `[paths].event_root` in the isolated `config.toml` instead and verify those flags fail with exit `2` where explicitly tested.
- Preserve `package_status_remove_success` in `tests/cli_success_coverage.rs` verifying full DB-synced package remove.

## 5. Test Cases

- All 20 integration test binaries pass with zero removed CLI path flags in test invocations (except explicit exit-`2` rejection assertions).

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-13b-tests-session-task-gc-services" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-13b-tests-session-task-gc-services/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test cli_work_task --test cli_work_task_cross_workflow --test cli_work_task_remote --test cli_task_takeover --test cli_success_task --test cli_session_loop --test cli_session_prune --test cli_session_reconcile --test cli_session_terminal --test cli_success_loop --test cli_success_coverage --test cli_gc_envelope --test cli_gc_ownership --test cli_gc_retention --test cli_events --test cli_events_parity --test cli_graphql --test cli_routine --test cli_serve --test cli_serve_monitor` — all pass, exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [x] `tests/work_task_support/mod.rs` and all 20 integration test files migrated to `IsolatedNokoEnv`.
- [x] All 20 integration test targets pass under scoped nextest.
- [x] Every touched `.rs` file `< 1000` lines.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-13b-tests-session-task-gc-services` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- 2026-12-12: Migrated `cli_session_terminal`, `cli_session_reconcile`, `cli_events_parity`, and `cli_success_loop` to `IsolatedNokoEnv`; scoped behavioral verification remains pending. The remaining migration is blocked by `src/commands/maintenance/gc/targets.rs` selecting a separate project database, contrary to the single-configured-database GC contract. Correct that out-of-scope production behavior before completing GC test migration and the full verification gates.
- 2026-12-12: Rechecked the prior GC blocker at checkpoint `589c942`; project GC now selects `runtime.paths.database` and `runtime.paths.artifact_root`. The remaining test migrations and scoped behavioral verification are still pending.
- 2026-12-12: Migrated `cli_success_task`, `cli_work_task`, and `cli_work_task_cross_workflow` cases to isolated configuration and DB-backed workflows; converted one GC flag-rejection case. Focused nextest runs passed 3, 10, 8, and 1 tests respectively. The shared task helper, remaining suites, and full 20-target verification remain incomplete.

- 2026-12-12: Migrated `cli_gc_retention`, `cli_gc_ownership`, `cli_session_prune`, and `cli_success_coverage` to isolated configuration; the latter remains unverified. Scoped `cli_session_prune` nextest ran 8 tests: 7 passed, 1 failed (exit 100). `prune_only_processes_the_configured_store_and_artifact_root` shows an unmarked artifact under the configured root remains pending with `artifactRootNotBoundToStore`, contrary to D39 §6.2. Complete log: `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/cli-session-prune-focused-01.log`. The necessary repair is in out-of-scope `src/commands/session/prune.rs` (configured database and artifact-root binding). Resume after that production behavior is repaired and accepted, then rerun the failed test and finish remaining migrations and required verification.

- 2026-12-12: Migrated `tests/cli_task_takeover.rs` to isolated config and DB-registered fixtures. Focused nextest before formatting passed 5 tests with 1 existing ignored test (exit 0); log: `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/cli-task-takeover-focus-01.log`. The previous prune blocker was rechecked at checkpoint `e80606c`: its focused regression passed (1 test, exit 0), log: `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/cli-session-prune-recheck-e80606c.log`. Shared helper and remaining suites still need migration; the complete 20-target nextest and format gates remain pending.

- 2026-12-12: Migrated `cli_work_task_remote.rs` and `cli_routine.rs` to isolated configuration. Remote focused nextest ran 9 tests: 7 passed and 2 failed (exit 100; `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/cli-work-task-remote-focus-01.log`). After a fixture correction and child-process diagnostics, the two-test retry ran 2 tests: 1 passed and `task_takeover_build_failure_does_not_reserve_attempt` failed (exit 100; `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/cli-work-task-remote-retry-02.log`): a corrupted catalog definition was accepted and takeover succeeded. `src/composition/execution/resolve.rs` and `src/commands/work/task/remote.rs` are outside this plan; repair and accept pre-takeover catalog admission, then rerun the failing test and required 20-target verification. Routine focused nextest ran 10 tests: 6 passed and 4 failed (exit 100; `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/cli-routine-focus-01.log`); fixture setup and removed flag were corrected, and failed-test verification remains pending. The shared helper and remaining suites are still unmigrated.

- 2026-12-12: At checkpoint `f310d30`, the previously failing takeover admission regression passed (1 test; `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/takeover-check-f310d30.log`). The four prior routine failures were retried: three passed, while `completing_routine_deactivates_workflow` failed registration with an invalid fixture. The fixture now registers successfully, but routine creation fails with `INVALID_ROUTINE` (1 test, exit 100; `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/routine-fixture-retry-02.log`). Source inspection indicates `src/composition/graphql_bundle.rs` and `crates/services/noko-server/src/builtin_execution/compose.rs` wire the activator to the legacy filesystem catalog rather than the configured SQLite registry; these production paths are outside this plan. Repair and accept DB-backed routine activation, then rerun the failing regression, complete remaining migrations, and run the required 20-target and format gates.

- 2026-12-12: At checkpoint `49cf349`, the routine activation regression passed (1 test; `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/routine-readiness-02.log`), resolving the previous prerequisite. Removed unused task helper commands that still passed `--session-store`. The diagnostic 20-target run failed on unmigrated event tests (`tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/aggregate-readiness-01.log`); remaining migration and final verification are pending.
- 2026-12-12: The five task-helper consumer targets passed 35 tests (1 previously ignored; `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/helper-check-01.log`); `cargo fmt -p noko -- --check` passed (`tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/fmt-check-01.log`). The shared fixture and remaining service suites still require migration.
- 2026-12-12: Migrated `tests/cli_graphql.rs` to `IsolatedNokoEnv`, registered workflow fixtures in SQLite, and removed `--session-store`. After targeted fixture corrections, all 13 GraphQL tests passed (`tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/graphql-migration-05.log`). The event, session-loop, GC envelope, serve and shared task fixture migrations and full acceptance gates remain pending.
- 2026-12-12: Selected-file rustfmt check passed for `tests/cli_graphql.rs`; package `cargo fmt -p noko -- --check` failed on sibling-owned `tests/cli_d39_db_workflows_and_packages.rs` (`tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/continuation-fmt-01.log`). Resume the package gate after the owning plan formats that file.
- 2026-12-12: Partially migrated `tests/cli_events.rs` to isolated configuration and DB workflow registration. Focused nextest ran 12 tests: 9 passed and 3 failed (`tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/events-migration-01.log`). Two persona-router fixtures need valid plugin configuration. The duplicate-grant regression exposed an out-of-scope production blocker: `src/commands/services/events/operations.rs` calls `persona_grants::load(&ctx.home, ...)`, and `src/composition/events_dispatch/persona_grants.rs` reads `HOME/.config/noko/config.toml` instead of the admitted XDG config path. Repair and accept that production wiring, then rerun the three failed cases, finish event fixture cleanup and remaining migration, and run the required gates. Five unused event-test locals and an outdated home-path assertion also require cleanup.
- 2026-12-12: The three prior event regressions now pass with the current production configuration wiring. Updated the chat serve fixture to supply its credential via the supported stdin runtime environment channel, removed unused locals and an obsolete database-path assertion. The focused chat regression passed (1 test), followed by all 21 event tests (`tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/events-current-06.log`). Session-loop, GC envelope, serve, serve-monitor and shared task fixture migrations and the full 20-target verification remain incomplete.
- 2026-12-12: Migrated `cli_serve_monitor.rs` to isolated configuration and DB workflows; both tests passed (`tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/serve-monitor-migration-01.log`). Migrated `cli_serve.rs`; the full target ran 22 tests with 21 passing and `unavailable_passkey_store_does_not_disable_server` failing (`tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/serve-migration-03.log`). The test writes invalid credentials under configured `paths.web_auth_root`, but `src/composition/serve/application.rs` constructs `PasskeyService` from HOME and `crates/services/noko-server/src/passkeys/storage.rs` hard-codes `.noko/web-auth`. Both production paths are outside this plan. Repair and accept configured web-auth wiring, then rerun the failing regression, finish session-loop, GC envelope and shared task fixture migration, and run the required gates.
- 2026-12-13: Migrated session-loop, GC-envelope and shared task helper consumers to isolated configuration; the session-loop target passed 13 tests, GC-envelope passed 21, and five helper consumers passed 35 (one pre-existing ignored). The prior web-auth regression passed. The aggregate remains blocked: `cli_success_loop::loop_promote_success` fails because bundle registration serializes the typed workflow model and discards authored loop-readiness metadata required by promotion. See `src/composition/execution/build/db_stage.rs`, `crates/core/noko-workflow/src/loop_model.rs`, and `crates/core/noko-pkg/src/loop_readiness.rs`; these production paths are outside this plan. Focused failure log: `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/loop-promote-agent-01.log`; aggregate log: `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/aggregate-agent-03.log`. Preserve validated readiness metadata in production, then rerun the focused regression, the complete 20-target nextest and format gates. Completion criteria remain unchecked pending those gates.

- 2026-12-13: At checkpoint `e2bd624`, the loop-promotion regression passed (1 test), the full 20-target nextest passed (169 tests, 1 previously ignored), and `cargo fmt -p noko -- --check` passed. Logs: `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/loop-readiness-current-01.log`, `aggregate-current-01.log`, and `fmt-current-01.log`. All 21 assigned Rust files use isolated configuration, forbid unsafe code, and are under 1000 lines. Formal review and workflow finalization remain pending.

- 2026-12-13: Addressed test-integrity revisions by removing GraphQL app-root precreation and restoring GC refusal, takeover admission, and pending-loop assertions. GC passed 1 test and session loop passed 13; format passed. Fresh-home GraphQL failed opening `.noko` (`revision-graphql-diagnostic-01.log`); `src/commands/services/graphql/schema.rs` must ensure `ctx.app_root` exists. The takeover regression reported workflow validation failure only after a `takeoverTask` request (`revision-remote-02.log`); `src/commands/work/task/remote.rs` must reject the invalid workflow before that request. Both production paths are outside this plan. After upstream repair, rerun the failing focused tests, the three GraphQL/routine/coverage targets, and the full 20-target gate. Logs are under `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/`.

- 2026-12-13: At checkpoint `c509b1a`, the current production fixes resolve the prior GraphQL and takeover failures. The full 20-target nextest passed 169 tests with one previously ignored test; package format check passed. Logs: `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/aggregate-step6-c509b1a.log` and `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/fmt-step6-c509b1a.log`. Formal review and workflow finalization remain pending.

- 2026-12-13: Restored review-requested coverage for unmarked bound-root GC, all-scope retention prevalidation, terminal sessions after workflow deletion, and pending cleanup after an artifact-root change (d39-13b-ti-01 through ti-04). Four focused regressions passed; the final 20-target run passed 169 tests with one previously ignored, and format check passed. Logs: `tmp/d39-config-only-db-workflows/d39-13b-tests-session-task-gc-services/revision-ti01-01.log` through `revision-ti04-01.log`, `revision-aggregate-02.log`, and `revision-fmt-02.log`. Independent review remains pending.
