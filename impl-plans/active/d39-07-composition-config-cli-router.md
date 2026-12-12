# Implementation Plan: D39-07 Composition Root, `noko config`, DB Workflow Resolver, and Package Sync Bridge

- **Plan ID**: `d39-07-composition-config-cli-router`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**:
  - `d39-01-config-paths-core`
  - `d39-02-sqlite-workflows-schema`
  - `d39-03a-sandbox-retention-appcore`
  - `d39-03b-noko-pkg-sync-txn`
  - `d39-04-surface-inventory`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2, §3, §4.1, §4.4, §5.2, §5.4)
  - `design-docs/specs/command.md` (§2, §4.18, §6.1)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `src/composition/config.rs`
  - `src/composition/package_sync.rs`
  - `src/composition/env.rs`
  - `src/composition/mod.rs`
  - `src/composition/session_store.rs`
  - `src/composition/stores.rs`
  - `src/composition/apple.rs`
  - `src/composition/media.rs`
  - `src/composition/plugin.rs`
  - `src/composition/events.rs`
  - `src/composition/events_dispatch.rs`
  - `src/composition/events_dispatch/persona_grants.rs`
  - `src/composition/serve.rs`
  - `src/composition/serve/application.rs`
  - `src/composition/serve/control.rs`
  - `src/composition/serve/lifecycle.rs`
  - `src/composition/serve/standalone.rs`
  - `src/composition/grants.rs`
  - `src/composition/bots.rs`
  - `src/composition/drones.rs`
  - `src/composition/drones/launch.rs`
  - `src/composition/drones/launch_tests.rs`
  - `src/composition/drones/turn.rs`
  - `src/composition/parents.rs`
  - `src/composition/graphql_bundle.rs`
  - `src/composition/graphql_views.rs`
  - `src/composition/graphql_views/loops.rs`
  - `src/composition/hidden/private.rs`
  - `src/composition/instances/control.rs`
  - `src/composition/execution_factory.rs`
  - `src/composition/execution/resolve.rs`
  - `src/composition/execution/build.rs`
  - `src/composition/execution/build`
  - `src/composition/execution/tests/build.rs`
  - `src/composition/execution/container.rs`
  - `src/composition/execution/container/tests.rs`
  - `src/composition/execution/external_callee.rs`
  - `src/composition/execution/host.rs`
  - `src/composition/execution/provider.rs`
  - `src/composition/execution/single_step.rs`
  - `src/composition/execution/standalone_policy.rs`
  - `src/composition/execution/agent_resume.rs`
  - `src/composition/native_nodes.rs`
  - `src/composition/native_nodes/tests.rs`
  - `src/commands/work/package/local.rs`
  - `src/commands/work/package/publish.rs`
  - `src/commands/maintenance/storage_container.rs`
  - `src/commands/sandbox.rs`
  - `src/cli/toplevel.rs`
  - `src/cli/mod.rs`
  - `src/cli/inventory.rs`
  - `src/cli/positional_help.rs`
  - `src/cli/superseded.rs`
  - `src/commands/mod.rs`
  - `src/commands/config.rs`
  - `target/d39-build/d39-07-composition-config-cli-router`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-07-composition-config-cli-router`

## 1. Intent & Repository Context

Wire the D39 composition root, `noko config {path,show,init,validate,set}` CLI subcommand family, SQLite DB workflow resolver + pinned asset staging + guarded package reader fence, and the `PackageDbSyncHook` SQLite bridge. Retain minimal transitional forwarding shims on legacy composition entrypoints (`LocalSessionStore::open`, `resolve::classify/resolve`) so the `noko` crate compiles cleanly at the end of Wave 2 and all four Wave 3 command-family plans can migrate callers in parallel before Wave 4 (`d39-12`) removes the shims!

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `src/commands/{workflow,run,session,services,maintenance/gc*,maintenance/doctor*,maintenance/storage.rs,plugin,node,rrun,call_step,workflow_call,security,voice,exec}*` or `src/commands/work/{package.rs,package/sync.rs,package/execute.rs,package/support.rs,task*,specialist*}` in this plan (those belong to the 4 parallel Wave 3 plans; ONLY `src/commands/config.rs`, `src/commands/sandbox.rs`, `src/commands/maintenance/storage_container.rs`, and the `noko_pkg::github::{GitEnvironment,git_executable}` call sites in `src/commands/work/package/{local.rs,publish.rs}` are updated here so `cargo check -p noko --bins` compiles cleanly after Wave 1 `d39-03a`/`d39-03b`).
- Do NOT delete transitional shims on `LocalSessionStore::open(Option<&Path>, &Composition)` or `resolve::classify/resolve` yet (Wave 4 `d39-12` removes them once all Wave 3 callers migrate).
- **Mandatory file split**: `src/composition/execution/build.rs` is `952` lines. Extract DB snapshot reconstruction & `0700` `PinnedExecutionRoot` asset staging into a new submodule `src/composition/execution/build/db_stage.rs` so every touched `.rs` file stays strictly `< 1000` lines!

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `src/composition/env.rs:capture`, `src/composition/session_store.rs:LocalSessionStore`, `src/cli/toplevel.rs:TopLevel`, `src/commands/plugin/config.rs` (private `0600` TOML read/write via `noko_fsafe`).

1. `src/composition/config.rs` (new file):
   - Stage A (`ConfigLocation` via `noko_cliargs::config_paths::resolve_config_path`) + Stage B (`ConfigAdmission::{AbsentDefaults(RuntimeConfig), Valid(RuntimeConfig), Invalid(ConfigAdmissionError)}`).
   - `RuntimeConfig` wraps `ResolvedRuntimePaths` + parsed TOML sections (`paths`, `plugin`, `tools`, `sandbox`, `media`, `events`, `serve`, etc.) with `#[serde(deny_unknown_fields)]` on D39 tables and `noko_fsafe::read_private` (`0600`, single link, owner match, `O_NOFOLLOW`, `<= 1 MiB`).
   - Helper `write_config_atomic(loc: &ConfigLocation, content: &str, force: bool)`: ensures `0700` parent, refuses symlinks/non-regular leaves/unsafe parents even with `--force` (leaving target untouched), writes `0600` via `noko_fsafe::write_private`.
   - Typed `set_config_key(loc: &ConfigLocation, key: &str, value: &str)` supporting the exact 10 allowlisted dotted keys from `design-config-db-workflows.md` §3 (`paths.{database,artifact_root,event_root,web_auth_root}`, `plugin.catalog.url`, `tools.{git_executable,voice_helper_path}`, `sandbox.default_container.{profile,runtime,image}`), preserving existing sections, validating full resulting config in memory before atomic write, clearing optional keys on `""`, refusing unknown keys/invalid values (exit `2`), and refusing blind mutation of corrupt files (exit `1`).
2. `src/composition/env.rs` & `src/composition/mod.rs`:
   - `env::capture()` runs Stage A (returning `CaptureError::ConfigLocation` -> CLI exit `2` only on invalid `XDG_CONFIG_HOME` / missing `HOME`) and Stage B (stored in `Composition.config_admission` without aborting capture so `noko config {path,validate,init --force}` are always reachable!).
   - Expose `Composition::config_location(&self) -> &ConfigLocation`, `Composition::config_admission(&self) -> &ConfigAdmission`, `Composition::runtime_config(&self) -> Result<&RuntimeConfig, ConfigAdmissionError>`, `Composition::git_executable(&self) -> Result<Option<PathBuf>, ConfigAdmissionError>`, `Composition::voice_helper_override(&self) -> Option<PathBuf>` (reading `runtime_config().tools.voice_helper_path`, removing `NOKO_VOICE_HELPER_PATH`!).
   - Consolidate all legacy `~/.noko/config.toml` user-scope reads in `src/composition/{apple.rs,media.rs,plugin.rs,events.rs,events_dispatch.rs,events_dispatch/persona_grants.rs,serve.rs,grants.rs,execution/container.rs}` onto `ctx.config_location().path`!
   - Update `src/composition/execution/container.rs` (and `container/tests.rs`, `src/composition/execution/tests/build.rs`), `src/composition/native_nodes.rs` (`lines 176, 224`) and `src/composition/native_nodes/tests.rs` (`line 320`), `src/composition/execution/build.rs` (`line 696`), `src/composition/execution_factory.rs` (`line 347`), `src/commands/maintenance/storage_container.rs` (`lines 23-28`), and `src/commands/sandbox.rs` (`lines 246, 260`) to pass `DefaultContainerOverrides` from `ctx.runtime_config()?.default_container` to `noko_sandbox::ContainerRegistry::resolve*`, `resolve_workflow_*`, and `ServerNativeHost::from_qualified_host_config` (zero `NOKO_DEFAULT_CONTAINER_*` env reads, guaranteeing `cargo check -p noko --bins` and `cargo nextest run -p noko --lib` compile cleanly in Wave 2!).
   - Update `src/composition/bots.rs`, `src/composition/drones/launch.rs`, `src/composition/drones/launch_tests.rs`, and the `noko_pkg::github::{GitEnvironment,git_executable}` call sites in `src/commands/work/package/{local.rs,publish.rs}` to source `git_executable` from `ctx.git_executable()?` instead of `NOKO_GIT_EXECUTABLE`/`RIELA_GIT_EXECUTABLE`.
3. `src/composition/session_store.rs` & `src/composition/stores.rs`:
   - Add `LocalSessionStore::open_configured(ctx: &Composition) -> Result<Self, SessionStoreError>` opening `ctx.runtime_config()?.paths.database` via `noko_store_sqlite::schema::open_db_file` (creating private `0700` parent + `<parent>/.noko/session-locks`) and exposing `database_path(&self) -> &Path`.
   - Temporarily keep `LocalSessionStore::open(path: Option<&Path>, ctx: &Composition)` delegating `None` to `open_configured(ctx)` so Wave 3 plans compile cleanly until `d39-12` deletes the old parameter.
4. `src/composition/execution/resolve.rs`, `src/composition/execution/build/db_stage.rs`, `build.rs`, `external_callee.rs`, `execution_factory.rs`:
   - Implement `resolve_db_workflow(ctx: &Composition, store: &LocalSessionStore, id: &str, scope: Option<PackageScope>, include_ephemeral: bool) -> Result<AdmittedDbSnapshot, ResolutionError>`:
     1. Exact-ID lookup in `temp.ephemeral_workflows` (when `include_ephemeral`), then caller-visible `main.workflows` (computing caller's canonical `<project>/.noko` store root when inside a project, failing closed on project-A rows when called from project B).
     2. For `source_kind == 'user'`: return snapshot immediately (independent of package guards/journals).
     3. For `source_kind == 'package'`: construct `InstalledReader::new(source_store_root.join("packages"), lockfile_root_for(source_scope, &source_store_root))`, call `with_shared_guard_and_lock_digest`, and **WHILE HOLDING `StoreGuard::shared`** re-read row + `package_sync_state` + `workflow_assets` in one short SQLite read tx, verifying `package_sync_state.lock_digest == observed_lock_digest` and matching active `PackageOwner`, then capture immutable snapshot and immediately release the shared guard!
   - Implement `src/composition/execution/build/db_stage.rs`: reconstruct `(WorkflowDefinition, NodePayloads)` in memory from `(definition_json, payloads_json)`; when `assets` is non-empty, create private `0700` `PinnedExecutionRoot`, recreate `asset_kind = 'dir'` rows first in sorted parent-before-child order (`0700`, preserving empty dirs like `image/`), SHA-256-verify and write `asset_kind = 'file'` rows (`0700`/`0600`), `bind_execution` verifying `Directory` vs `Regular`, attach lease, and re-run `DefaultValidator::validate_with_payloads` against live host `ValidationContext`.
   - Implement bundle materialization helper `materialize_bundle_for_db(path: &Path, dep_resolver, trusted_ctx)` capturing resolved definition, materialized `NodePayloads`, and ALL referenced file + directory `workflow_assets` (`nodeFile` assets, bundle-local scripts/commands, `contextPath`/`workingDirectory` including empty dirs, prompt/template files) for `workflow register|import|update` and `package install|update|ci|checkout|sync|temp-run`!
5. `src/composition/package_sync.rs` (new file):
   - Implement `SqlitePackageDbSyncHook` implementing `noko_pkg::PackageDbSyncHook`:
     - `prepare_intent`: resolves same-store dependencies by reusing the ALREADY-HELD `StoreGuard::exclusive` (NEVER acquiring `StoreGuard::shared` on the same store!), cross-store dependencies via non-blocking `StoreGuard::try_shared` (failing closed on `WouldBlock` or pending journal), materializes & validates all package workflows via `DefaultValidator::validate_with_payloads`, executes operation-specific ownership check + `preflight_claim_and_stage_batch` in one short `BEGIN IMMEDIATE` SQLite tx, and returns `DbSyncIntent { sync_tx_id, target_db_authority_id, target_db_path, intent_digest, store_scope, canonical_store_root, after_lock_digest }`.
     - `verify_recovery_authority`: runs non-mutating Stage 1+2 `verify_recovery_authority_non_mutating(&cfg_db, &binding)` (canonical path match + `open_db_file_strict_read_only` gen-15 & `authority_id` check; zero writes, zero dir/file creation) BEFORE any filesystem rollback or retirement mutation!
     - `on_roll_forward`: calls `replay_staged_sync_batch` (re-verifies Stage 1+2 -> Stage 3 `open_existing_gen15_db_file` + in-tx `authority_id` recheck -> verbatim promotion & claim/staged cleanup) BEFORE journal retirement!
     - `on_roll_back`: calls `rollback_staged_sync_batch` (re-verifies Stage 1+2 -> Stage 3 `open_existing_gen15_db_file` + in-tx `authority_id` recheck -> claim/staged cleanup) AFTER filesystem rollback and BEFORE journal retirement!
     - `on_clean_store_startup`: cleans pre-journal orphaned claims for `(store_scope, store_root)` while holding `StoreGuard::exclusive`.
     - Expose `resolve_orphan_claim_outside_tx` helper for non-package catalog writers (ROLLBACK SQLite -> non-blocking `StoreGuard::try_shared` -> delete single `claim_tx_id` ONLY if `.pkg-txn.json` absent -> retry once).
6. `src/cli/{toplevel.rs,mod.rs,inventory.rs,positional_help.rs,superseded.rs}` & `src/commands/{mod.rs,config.rs}`:
   - Add `TopLevel::Config` (`"config"`, `TopLevel::ALL` grows from `41` to `42`) and dispatch `noko config {path,show,init,validate,set}` in `src/commands/config.rs` immediately after Stage A without rejecting on `ConfigAdmission::Invalid` (per §2.2 & §3 exit code matrix: `0`/`1`/`2`).
   - Operational commands (everything except `config {path,validate,init}` and `--help`/`version`) fail closed with exit `1` and structured diagnostic on `ConfigAdmission::Invalid`.

## 4. Key Pitfalls & What Not To Do

- Do NOT fail in `env::capture()` when `config.toml` has malformed TOML or mode `0644`: that makes `noko config validate`, `noko config path`, and `noko config init --force` unreachable! Only Stage A (`XDG_CONFIG_HOME` invalid / `HOME` missing) fails capture (exit `2`).
- Do NOT acquire `StoreGuard::shared` on the same store while holding `StoreGuard::exclusive` during `Preparing` (self-deadlock on `flock`) and do NOT acquire blocking `StoreGuard::shared` on another store while holding an exclusive guard (AB/BA deadlock): always reuse the held exclusive guard for same-store deps and use `StoreGuard::try_shared` for cross-store deps!
- Do NOT hold `StoreGuard::shared` for the duration of a workflow execution: release it immediately after capturing the immutable DB snapshot.
- Do NOT touch `src/commands/{workflow,work,run,session,services,maintenance,plugin}*` in this plan.

## 5. Test Cases

- `noko config path` exits `0` with `{"path","source","exists"}` even when `config.toml` contains corrupt TOML or mode `0644`.
- `noko config validate` exits `0` on absent/valid config, `1` on malformed TOML, unknown key, relative path, symlink, or mode `0644`, `2` on relative `XDG_CONFIG_HOME`.
- `noko config init --force` atomically replaces malformed/loose-mode regular file with `0600` default (exit `0`), and refuses a symlink target with exit `1` leaving symlink and target untouched.
- `noko config set paths.database /tmp/x/noko.sqlite` writes valid `0600` TOML preserving other sections; `noko config set paths.database relative.db` exits `2`; `noko config set` on corrupt file exits `1`.
- `resolve_db_workflow` + `build/db_stage.rs` stages both empty (`image/`) and populated asset dirs, binds executables `0700`, and runs cleanly after original import dir is deleted.
- `SqlitePackageDbSyncHook` same-store dependency resolution reuses held exclusive guard without deadlocking; cross-store contention returns `WouldBlock`/fail-closed immediately.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-07-composition-config-cli-router" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-07-composition-config-cli-router/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --lib -E 'test(composition::config) | test(composition::package_sync) | test(composition::session_store) | test(composition::execution::container) | test(commands::config)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-07-composition-config-cli-router" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-07-composition-config-cli-router/build" mise exec -- cargo check -p noko --bins` — exit `0` (verifies transitional shims keep full binary compiling).
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] `src/composition/config.rs`, `src/composition/package_sync.rs`, `src/composition/execution/build/db_stage.rs`, and `src/commands/config.rs` implemented.
- [ ] `TopLevel::Config` (`42` top-level commands) wired in `src/cli/` and `src/commands/mod.rs`.
- [ ] All legacy `~/.noko/config.toml` user reads in `src/composition/` consolidated to `ctx.config_location().path`.
- [ ] Every touched `.rs` file `< 1000` lines; `cargo check -p noko --bins` and scoped lib tests pass.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

- **Decision**: Aligned Wave 2 `d39-07-composition-config-cli-router` with the Wave 1 `d39-03a` (`ServerNativeHost::from_qualified_host_config` taking `DefaultContainerOverrides`) and `d39-03b` (`GitEnvironment` / `git_executable` taking `configured_git_executable`) contracts by authorizing exact paths `src/composition/native_nodes/tests.rs`, `src/composition/execution/tests/build.rs`, `src/composition/drones/launch_tests.rs`, `src/commands/work/package/local.rs`, and `src/commands/work/package/publish.rs` in `d39-07`'s `writePaths` (all sequentially ordered before Wave 3 `d39-09` and Wave 4 `d39-12`; zero same-wave overlap with sibling Wave 2 plan `d39-06`). Keep edits to `src/composition/execution/tests/build.rs` (`986` lines) strictly line-neutral.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Aligned `SqlitePackageDbSyncHook` in `src/composition/package_sync.rs` with `d39-03b`'s additive `PackageDbSyncHook::verify_recovery_authority` method (Stage 1+2 non-mutating check before filesystem rollback, distinct from `on_roll_back`/`on_roll_forward` Stage 3 DB mutation), authorized disjoint `target/d39-build/d39-07-composition-config-cli-router` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- _Pending Wave 2 execution._
