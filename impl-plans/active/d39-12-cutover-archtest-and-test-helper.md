# Implementation Plan: D39-12 Composition Cutover, `noko-archtest` Enforcement, and Shared Test Helper

- **Plan ID**: `d39-12-cutover-archtest-and-test-helper`
- **Status**: `Ready`
- **Wave**: `4`
- **Depends On**:
  - `d39-08-cli-workflow-commands`
  - `d39-09-cli-package-sync-commands`
  - `d39-10-cli-run-session-task-commands`
  - `d39-11-cli-services-maint-plugin-commands`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §4.1, §4.4, §6.1, §6.2, §8)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `src/composition/session_store.rs`
  - `src/composition/execution/resolve.rs`
  - `src/composition/execution/build.rs`
  - `src/composition/execution/build_work_tests.rs`
  - `src/composition/execution/tests.rs`
  - `src/composition/execution/tests/apple_local.rs`
  - `src/composition/execution/tests/attachment.rs`
  - `src/composition/execution/tests/build.rs`
  - `src/composition/execution/tests/cross_workflow.rs`
  - `src/composition/execution/tests/cross_workflow/native.rs`
  - `src/composition/execution/tests/cross_workflow/kill/local.rs`
  - `src/composition/execution/tests/external_callee_tests.rs`
  - `src/composition/execution/tests/git_grant.rs`
  - `src/composition/execution/tests/inbound.rs`
  - `src/composition/execution/tests/mounts.rs`
  - `src/composition/execution/tests/overrides.rs`
  - `src/composition/execution/tests/run_smoke.rs`
  - `src/composition/execution_factory.rs`
  - `src/composition/execution_factory_fanout_tests.rs`
  - `src/composition/execution_factory_instance_tests.rs`
  - `src/composition/execution_factory_loopback_tests.rs`
  - `src/composition/native_nodes/tests.rs`
  - `src/composition/graphql_views/tests.rs`
  - `src/composition/serve/control_tests.rs`
  - `src/composition/serve/tui_plugin/catalog_tests.rs`
  - `src/composition/serve/autonomy_serve_tests.rs`
  - `src/composition/drones/launch_tests.rs`
  - `crates/tooling/noko-archtest/src/lib.rs`
  - `crates/tooling/noko-archtest/src/scan.rs`
  - `tests/common/mod.rs`
  - `tests/common/config_db.rs`
  - `target/d39-build/d39-12-cutover-archtest-and-test-helper`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-12-cutover-archtest-and-test-helper`

## 1. Intent & Repository Context

Now that all four Wave 3 command plans have migrated off legacy composition shims: (1) delete the transitional Wave 2 shims in `src/composition/` so `LocalSessionStore::open(ctx: &Composition)` has NO optional path parameter and `src/composition/execution/resolve.rs` has ZERO filesystem `WorkflowRef::{Path,DefinitionDir}` or `MutableRegistry` discovery; (2) migrate all `src/composition/` internal unit tests away from legacy `~/.noko/config.toml`, `NOKO_*` env vars, and filesystem workflow dirs; (3) add permanent D39 compile/test-time enforcement rules to `noko-archtest`; and (4) create the reusable `tests/common/config_db.rs` integration test isolation helper so all four Wave 5 integration-test plans can run in parallel.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any individual integration test under `tests/*.rs` yet (those belong to the 4 parallel Wave 5 plans).
- Do NOT false-positive in `noko-archtest` on the child-env denylist prefix `"NOKO_DEFAULT_CONTAINER_"` in `crates/services/noko-sandbox/src/policy.rs` or on `#[cfg(test)]` code / rejection-error diagnostics.
- Do NOT touch `.gitleaks.toml` or `testdata/audit/signoff.toml`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/tooling/noko-archtest/src/scan.rs`, `tests/work_task_support/mod.rs`.

1. `src/composition/{session_store.rs,execution/resolve.rs,execution/build.rs,execution_factory.rs}`:
   - Collapse `LocalSessionStore::open_configured(ctx)` -> `LocalSessionStore::open(ctx: &Composition)` (removing the transitional `Option<&Path>` signature and updating its unit tests).
   - Remove legacy `WorkflowRef::{Path,DefinitionDir}`, `classify`, and `MutableRegistry` / `temporary-workflows` runtime scanning from `resolve.rs`, `build.rs`, and `execution_factory.rs`.
   - Update all internal unit tests under `src/composition/` listed in `Write Paths` (including `execution_factory_fanout_tests.rs` and `execution_factory_instance_tests.rs`, which previously wrote `.noko/workflows` and called `LocalSessionStore::open(Some(...), &ctx)`) to configure isolated `Composition` instances (`config_location` pointing to `<tmp>/xdg/noko/config.toml` mode `0600`) and register workflows into the test SQLite DB rather than using `.noko/workflows` / `temporary-workflows` or removed `NOKO_*` env vars.
2. `crates/tooling/noko-archtest/src/{lib.rs,scan.rs}`:
   - Add `RuleId::RemovedPathEnvVars` and `RuleId::RemovedCliPathFlags` (wired into `scan::check_files`):
     - `RemovedPathEnvVars`: scans production `.rs` files under `src/` and `crates/` (skipping `#[cfg(test)]` modules and `tests/`) forbidding the exact 8 removed env-var literals: `"NOKO_WEB_AUTH_ROOT"`, `"NOKO_PLUGIN_REGISTRY_URL"`, `"NOKO_GIT_EXECUTABLE"`, `"RIELA_GIT_EXECUTABLE"`, `"NOKO_VOICE_HELPER_PATH"`, `"NOKO_DEFAULT_CONTAINER_PROFILE"`, `"NOKO_DEFAULT_CONTAINER_RUNTIME"`, `"NOKO_DEFAULT_CONTAINER_IMAGE"`.
     - `RemovedCliPathFlags`: scans production `.rs` files under `src/cli/` and `src/commands/` forbidding option-parsing matches for `"--session-store"`, `"--artifact-root"`, `"--workflow-definition-dir"`, `"--event-root"`, `"--runtime-environment-file"`, `"--from-registry"`.
   - Add unit tests in `noko-archtest` confirming both positive rejection and zero false positives on the current workspace.
3. `tests/common/mod.rs` & `tests/common/config_db.rs` (new):
   - Provide `pub struct IsolatedNokoEnv` backed by `tempfile::TempDir`:
     - Creates private `0700` `<tmp>/xdg/noko`, `<tmp>/home`, `<tmp>/data/{db,artifacts,events,web-auth}`, writes `0600` `<tmp>/xdg/noko/config.toml` setting `[paths]` (`database`, `artifact_root`, `event_root`, `web_auth_root`) and optional `[plugin.catalog]`, `[tools]`, `[sandbox.default_container]`.
     - `pub fn command(&self) -> std::process::Command`: spawns `env!("CARGO_BIN_EXE_noko")` with `XDG_CONFIG_HOME=<tmp>/xdg`, `HOME=<tmp>/home`, and removes any inherited `NOKO_*` env vars from the test runner environment.
     - `pub fn set_config(&self, toml_body: &str)` (writes `0600` config atomically).
     - `pub fn register_workflow_path(&self, path: &Path)` / `pub fn register_workflow_json(&self, id: &str, json: &str)` / `pub fn import_workflows(&self, dir: &Path)`: seeds workflows into the isolated SQLite DB via `noko workflow register|import` (asserting success).
     - Accessors `database_path()`, `artifact_root()`, `event_root()`, `web_auth_root()`, `config_path()`, `home_dir()`, `xdg_dir()`.

## 4. Key Pitfalls & What Not To Do

- Do NOT leave any dead `#[allow(dead_code)]` shims behind in `src/composition/`: after this plan, `mise run archtest` and `cargo clippy -p noko --lib --bins -- -D warnings` MUST both pass cleanly!
- **Near-1000-line file cap (`F-D39-PLAN-07`)**: `src/composition/execution/tests/build.rs` is already `986` lines. Keep edits strictly line-neutral or shorter so it stays strictly `< 1000` lines!
- Make sure `IsolatedNokoEnv::command()` sets `0600` permissions on `<tmp>/xdg/noko/config.toml` and `0700` on `<tmp>/xdg/noko` and `<tmp>/data/*`, matching D39's strict private admission rules.

## 5. Test Cases

- `noko --lib` composition unit tests pass with zero removed env vars and zero `temporary-workflows` usage.
- `mise run archtest` passes with zero violations across the workspace, including `RemovedPathEnvVars` and `RemovedCliPathFlags`.
- `noko-archtest` unit tests verify a synthetic file containing `"NOKO_GIT_EXECUTABLE"` or `"--session-store"` is flagged.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-12-cutover-archtest-and-test-helper" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-12-cutover-archtest-and-test-helper/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --lib` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-12-cutover-archtest-and-test-helper" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-12-cutover-archtest-and-test-helper/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-archtest` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-12-cutover-archtest-and-test-helper" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-12-cutover-archtest-and-test-helper/build" mise run archtest` — exit `0`, zero violations.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-12-cutover-archtest-and-test-helper" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-12-cutover-archtest-and-test-helper/build" mise exec -- cargo clippy -p noko --lib --bins -p noko-archtest --all-targets -- -D warnings` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -p noko-archtest -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] All transitional shims removed from `src/composition/` and all composition unit tests pass.
- [ ] `RemovedPathEnvVars` and `RemovedCliPathFlags` implemented in `noko-archtest` and `mise run archtest` exits `0`.
- [ ] `tests/common/config_db.rs` implemented and compiles cleanly.
- [ ] Every touched `.rs` file `< 1000` lines; clippy and fmt pass.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-12-cutover-archtest-and-test-helper` in both `writePaths` and `artifactRoots`, and updated §6 verification commands (including `mise run archtest`) to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- _Pending Wave 4 execution._
