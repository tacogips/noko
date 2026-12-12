# Implementation Plan: D39-13C Integration Test Migration — Plugin, Sandbox, Auth, Voice, and Direct Run Suites

- **Plan ID**: `d39-13c-tests-plugin-sandbox-auth-voice`
- **Status**: `Ready`
- **Wave**: `5`
- **Depends On**:
  - `d39-12-cutover-archtest-and-test-helper`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §6.2, §8)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `tests/chat_end_to_end.rs`
  - `tests/cli_auth.rs`
  - `tests/cli_list_envelopes.rs`
  - `tests/cli_plugin.rs`
  - `tests/cli_plugin_acquire.rs`
  - `tests/cli_sandbox_container.rs`
  - `tests/cli_success_voice.rs`
  - `tests/cli_voice.rs`
  - `tests/examples_conformance.rs`
  - `tests/run_apple_container.rs`
  - `tests/run_apple_container/positive.rs`
  - `tests/run_direct.rs`
  - `tests/run_git_grant.rs`
  - `tests/run_grants.rs`
  - `tests/run_greeting_container.rs`
  - `target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice`

## 1. Intent & Repository Context

Migrate the 15 CLI integration test files (auth, plugin, sandbox, voice, chat, examples conformance, and direct run tests including `tests/run_apple_container/positive.rs`) to `tests/common/config_db.rs` (`IsolatedNokoEnv`), replacing `NOKO_WEB_AUTH_ROOT`, `NOKO_PLUGIN_REGISTRY_URL`, `NOKO_VOICE_HELPER_PATH`, `NOKO_DEFAULT_CONTAINER_*`, legacy `HOME/.noko/config.toml` user config writes, and removed CLI path flags with isolated `XDG_CONFIG_HOME/noko/config.toml` settings and DB-registered workflows.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `tests/common/*`, `src/`, `crates/`, or any test file outside `Write Paths`.
- Do NOT skip tests with `#[ignore]` or remove security/conformance assertions.
- Keep every touched `.rs` file strictly under `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `tests/common/config_db.rs:IsolatedNokoEnv`.

- `tests/cli_auth.rs`: configure `[paths].web_auth_root` in `config.toml` instead of `NOKO_WEB_AUTH_ROOT` (and verify `NOKO_WEB_AUTH_ROOT` is ignored).
- `tests/cli_plugin.rs`, `tests/cli_plugin_acquire.rs`, `tests/cli_list_envelopes.rs`: configure `[plugin.catalog].url` and user-scope `[plugin.exec]` in `XDG_CONFIG_HOME/noko/config.toml` instead of `NOKO_PLUGIN_REGISTRY_URL` / `~/.noko/config.toml`.
- `tests/cli_voice.rs`, `tests/cli_success_voice.rs`: configure `[tools].voice_helper_path` instead of `NOKO_VOICE_HELPER_PATH`.
- `tests/cli_sandbox_container.rs`, `tests/run_greeting_container.rs`, `tests/run_apple_container.rs`, and `tests/run_apple_container/positive.rs` (`line 77`): configure `[sandbox.default_container]` and Apple container settings in `IsolatedNokoEnv`'s `0600` `XDG_CONFIG_HOME/noko/config.toml` instead of `NOKO_DEFAULT_CONTAINER_*` or `HOME/.noko/config.toml`.
- `tests/examples_conformance.rs`, `tests/chat_end_to_end.rs`, `tests/run_direct.rs`, `tests/run_git_grant.rs`, `tests/run_grants.rs`: register fixture workflows in SQLite via `IsolatedNokoEnv` instead of passing `--workflow-definition-dir` / `--session-store` / `--artifact-root`.

## 4. Key Pitfalls & What Not To Do

- Ensure `tests/cli_plugin.rs` and `tests/cli_plugin_acquire.rs` keep `0600` permissions on `XDG_CONFIG_HOME/noko/config.toml` and `0700` on parent dirs when writing `[plugin.exec]` / `[plugin.catalog]` settings.
- In `tests/examples_conformance.rs`, import/register each example bundle into the isolated DB via `noko workflow register` / `import` and run by workflow ID.

## 5. Test Cases

- All 14 integration test binaries pass cleanly against the D39 binary.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --test chat_end_to_end --test cli_auth --test cli_list_envelopes --test cli_plugin --test cli_plugin_acquire --test cli_sandbox_container --test cli_success_voice --test cli_voice --test examples_conformance --test run_apple_container --test run_direct --test run_git_grant --test run_grants --test run_greeting_container` — all pass, exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [x] All 15 files migrated to `IsolatedNokoEnv` and D39 `config.toml` / DB workflow registration.
- [x] All 14 integration test targets pass under scoped nextest on a stable shared tree.
- [x] Every touched `.rs` file `< 1000` lines.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-13c-tests-plugin-sandbox-auth-voice` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.
- **Short Scratch Directory Authorization**: `TMPDIR="$HOME/.noko-tmp"` (mode `0700`, symlink-free, 21-byte path) is explicitly authorized for `tempfile::tempdir()` / `IsolatedNokoEnv` during test execution so macOS Unix domain socket paths stay well within `SUN_LEN`.

## Progress Log

- Partial migration: `cli_auth`, `cli_voice`, `cli_success_voice`, `cli_sandbox_container`, and `run_direct` have initial changes; their behavior remains unverified. The remaining ten files still need migration.
- Blocked: the helper uses `TMPDIR`, currently outside the authorized artifact root; the authorized root is too long for macOS Unix sockets. Authorize a short external scratch directory and its verification environment before resuming. Per-edit evidence is under `tmp/d39-config-only-db-workflows/d39-13c-tests-plugin-sandbox-auth-voice/`.

### Session 2026-12-12: migration resumed

- The short scratch directory was authorized in the amendment above, resolving the prior scratch-path blocker.
- Edited the ten previously outstanding test files to use isolated configuration and database-backed workflow registration; reviewed the five earlier partial migrations for the same contract. Behavioral verification remains pending.
- The scoped formatting check passed. The required 14-target nextest run is building; its results are not yet available. Completion criteria remain open until verification finishes.
- Blocked: `examples/event/conformance.toml` still contains removed `--event-root` and `--session-store` options, while `tests/examples_conformance.rs` currently strips them. The canonical example requires a repair outside this plan's authorized write paths, and the test must stop masking the stale options. Resume after the example path is authorized or its owning plan supplies the repair.
- The focused `run_grants` nextest run was interrupted after blocker discovery (exit 130); behavioral verification remains incomplete.

### Session 2026-12-12: checkpoint verification

- Checkpoint `e80606c` repaired the event example, resolving the prior example ownership blocker. Removed the conformance harness's silent filtering of obsolete path arguments so examples are exercised as written.
- All 15 assigned Rust files are below 1000 lines. Updated two tests to use the current SQLite constructor; the focused chat and grants targets each passed 5 tests.
- The 14-target nextest run executed 19 of 119 tests: 17 passed and two failed. The package-list warning assertion was corrected and passed on focused rerun. The loop-list test still fails: the session has no pinned workflow source, so the production loop command omits it. Repair of session admission or loop policy is outside this plan's write paths; resume after the owning plan repairs it or scope is amended, then rerun the failed test and the full 14-target gate. Completion criteria remain open.
- The final focused loop test reproduced that failure. The crate formatting check also failed on a concurrent change in sibling-owned `tests/cli_work_task_remote.rs`; rerun after its owner formats the file.

### Session 2026-12-12: current checkpoint verification

- The 14-target run at checkpoint `f310d30` ran 30 of 119 tests: 27 passed and three failed in `cli_list_envelopes`. Updated invalid empty-workflow fixtures to include a validated node and step, and created the private application directory required by the routine test.
- Focused rerun: routine and specialist tests passed; history update failed with `InvalidInput`. The CLI constructs the definition service without the authored resolver required to update the version 1 document produced by registration. The required repair is outside this plan's write paths (`src/commands/workflow/definition.rs` and `crates/core/noko-registry/src/definition/service.rs`). Preserve the history assertion and resume after the owning plan repairs definition updates, then rerun the focused test and all 14 targets. The completion criteria remain open.

### Session 2026-12-12: fixture admission and aggregate verification

- The checkpoint's authored-resolver fix passes the focused history regression. Updated fanout rejection tests to check database admission and runtime policy without accepting invalid workflows; installed the example plugin before validation. All three focused regression tests pass.
- The required 14-target nextest command ran 115 of 119 tests: 113 passed and two container image probes failed after approximately five seconds. Both pass when focused. The complete aggregate passes all 119 tests with `NEXTEST_TEST_THREADS=2`, but the unrestricted failures remain unclassified; no completion criterion is marked complete pending disposition of that exact gate.
- Evidence and complete logs are retained in `tmp/d39-config-only-db-workflows/d39-13c-tests-plugin-sandbox-auth-voice/`. Formal reviews and workflow finalization remain downstream.
- Final package clippy passed. The package formatting check failed on sibling-owned `tests/cli_d39_db_workflows_and_packages.rs`; its owner must format that file before the required check can pass.

### Session 2026-12-12: checkpoint f1b5d2d verification

- The unrestricted 14-target nextest command passed all 119 tests; the package formatting check passed. Complete logs are in the plan-local evidence directory as `step6-f1b5-nextest.log` and `step6-f1b5-fmt.log`.
- All 15 assigned Rust files are below 1000 lines and contain `#![forbid(unsafe_code)]`. Verification ran on the shared tree; formal reviews and workflow finalization remain downstream.

### Session 2026-12-12: test-integrity finding D39-13C-TI-001

- With `--features voice-test-support`, the focused voice run passed 8 tests, including all five previously unexecuted helper tests; the 14-target aggregate passed 124 tests with none skipped. Logs: `ti-001-focused-01.log` and `ti-001-aggregate-01.log` in the plan-local evidence directory.
- The required package formatting check failed on sibling-owned `tests/cli_maintenance.rs`; see `ti-001-fmt-01.log`. Its owner must format that file and the check must be rerun. Verification ran on the shared tree; independent review remains downstream.
- Continuation reran the formatting check; it still fails on the same sibling-owned file. See `ti-001-fmt-02.log` and rerun after its owner formats it.

### Session 2026-12-12: current source verification

- At checkpoint `7ecc8d8`, the default 14-target aggregate passed 119 tests and the voice-enabled aggregate passed 124 tests. The package formatting check passed; the earlier sibling formatting blocker is resolved.
- Complete logs are retained in the plan-local evidence directory as `step6-current-nextest-03.log`, `step6-current-voice-nextest-03.log`, and `step6-current-fmt-03.log`. Verification ran on the shared tree; independent review and workflow finalization remain downstream.

### Session 2026-12-12: continuation verification

- The default aggregate passed 119 tests and the voice-enabled aggregate passed 124 tests, but the shared diff changed during both runs. See `continuation-04-nextest.log`, `continuation-04-voice.log`, and the accompanying digest files in the plan-local evidence directory.
- The package formatting check failed on sibling-owned `tests/cli_installed_parent_commands.rs` and `tests/cli_session_loop.rs`; see `continuation-04-fmt.log`. Rerun the required gates after those files are formatted and the shared tree settles.

### Session 2026-12-13: continuation blocked

- The formatting gate still fails on sibling-owned `tests/cli_gc_envelope.rs`, `tests/cli_installed_parent_commands.rs`, and `tests/cli_session_loop.rs`; see `continuation-05-fmt.log` in the plan-local evidence directory. Resume after their owners format them and the shared tree settles, then rerun the required gates.

### Session 2026-12-13: verification resumed

- The default aggregate passed 119 tests, the voice-enabled aggregate passed 124 tests, and package formatting passed. Logs: `step6-current-nextest-06.log`, `step6-current-voice-06.log`, and `step6-current-fmt-06.log` in the plan-local evidence directory.
- All 15 assigned Rust files remain below 1000 lines. Formal reviews and workflow finalization remain downstream.

### Session 2026-12-13: test-integrity finding D39-13C-TI-002

- Removed the test's manual application-directory creation; assertions remain intact. The focused nextest run failed (exit 100; one test failed) with `Trusted built-in configuration unavailable`; see `ti-002-focused-current.log` in the plan-local evidence directory. Earlier aggregate passes included the workaround and do not verify this source.
- Blocked on the out-of-scope `src/commands/services/graphql/schema.rs` `build_schema` prerequisite: it does not ensure `ctx.app_root` exists. Request a coordinator checkpoint fix or a scope amendment. After repair, rerun the focused test, both 14-target aggregates (default and `voice-test-support`), and the formatting check.

### Session 2026-12-13: checkpoint c509b1a verification

- The GraphQL application-directory prerequisite is present. The TI-002 focused regression passed one test; the default 14-target aggregate passed 119 tests and the voice-enabled aggregate passed 124 tests. The package formatting check passed. Logs: `c509-focused.log`, `c509-nextest.log`, `c509-voice.log`, and `c509-fmt.log` in the plan-local evidence directory.
- Formal reviews and workflow finalization remain downstream.
