# Implementation Plan: D39-11 `services`, `gc`, `storage`, `doctor`, `plugin`, `auth`, and `voice` Config-Only Migration

- **Plan ID**: `d39-11-cli-services-maint-plugin-commands`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**:
  - `d39-07-composition-config-cli-router`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §5.3, §6.2)
  - `design-docs/specs/command.md` (§4.3, §4.9-§4.17)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `src/commands/services/events.rs`
  - `src/commands/services/events/operations.rs`
  - `src/commands/services/serve.rs`
  - `src/commands/services/graphql.rs`
  - `src/commands/services/graphql/manager.rs`
  - `src/commands/services/graphql/schema.rs`
  - `src/commands/services/graphql/session.rs`
  - `src/commands/services/instance.rs`
  - `src/commands/services/routine.rs`
  - `src/commands/services/routine/schema.rs`
  - `src/commands/maintenance.rs`
  - `src/commands/maintenance/gc.rs`
  - `src/commands/maintenance/gc/targets.rs`
  - `src/commands/maintenance/gc/runtime.rs`
  - `src/commands/maintenance/gc/adapter.rs`
  - `src/commands/maintenance/storage.rs`
  - `src/commands/maintenance/doctor.rs`
  - `src/commands/plugin.rs`
  - `src/commands/plugin/config.rs`
  - `src/commands/plugin/exec.rs`
  - `src/commands/plugin/acquire.rs`
  - `src/commands/security.rs`
  - `src/commands/voice.rs`
  - `target/d39-build/d39-11-cli-services-maint-plugin-commands`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-11-cli-services-maint-plugin-commands`

## 1. Intent & Repository Context

Complete the Wave 3 CLI cleanup across all remaining command families: remove `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, and `--runtime-environment-file` from `events`, `serve`, `graphql`, `instance`, `routine`, `gc`, and `storage compact`; simplify `gc` by retiring the multi-store `--session-store` selection matrix (`Selection::Store`, `TargetKind::Explicit`); remove `NOKO_WEB_AUTH_ROOT` from `security.rs`, `NOKO_PLUGIN_REGISTRY_URL` and legacy `~/.noko/config.toml` reads from `plugin/`, and any ad-hoc env overrides from `voice.rs`; and add unsynced-package-store health checks to `noko doctor`. (`src/commands/sandbox.rs` and `src/commands/maintenance/storage_container.rs` were already migrated in Wave 2 `d39-07`.)

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `src/composition/`, `src/commands/workflow*`, `src/commands/work*`, `src/commands/run*`, or `src/commands/session*`.
- Do NOT remove project-local `.noko/config.toml` policy enforcement in `src/commands/plugin/config.rs` (only consolidate the **user-scope** config path from `ctx.home.join(".noko/config.toml")` to `ctx.config_location().path` per D39 §2.3 & §6.2!).
- Keep every touched `.rs` file strictly under `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `src/commands/maintenance/gc/targets.rs`, `src/commands/security.rs`, `src/commands/plugin/config.rs`, `src/composition/config.rs`.

1. `src/commands/services/{events.rs,events/operations.rs,serve.rs,graphql.rs,graphql/*,instance.rs,routine.rs,routine/schema.rs}`:
   - Remove `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, and `--runtime-environment-file` (fail closed with `UsageError`, exit `2`).
   - Source DB via `LocalSessionStore::open_configured(ctx)`, artifact root via `ctx.runtime_config()?.paths.artifact_root`, event root via `ctx.runtime_config()?.paths.event_root`, and workflow definitions from SQLite `workflows` (removing `temporary-workflows` in `graphql/schema.rs`).
2. `src/commands/maintenance/{gc.rs,gc/targets.rs,gc/runtime.rs,gc/adapter.rs,storage.rs,doctor.rs}` & `src/commands/maintenance.rs`:
   - `gc`: Remove `--session-store`, `Selection::Store`, `TargetKind::Explicit`, and the `--session-store` + `--scope` conflict matrix. Operate directly on the single configured database (`ctx.runtime_config()?.paths.database`, admitted via `noko_retention::store_layout::admit_db_file`) and configured artifact root (`ctx.runtime_config()?.paths.artifact_root`).
   - `storage compact`: Remove `--session-store` and use `ctx.runtime_config()?.paths.database`.
   - `doctor.rs`: Validate `ctx.config_admission()` and check whether any trusted installed package lockfile (user or project) is absent/behind `package_sync_state`, emitting actionable hint `package store not synced to database; run 'noko package sync'`.
3. `src/commands/plugin.rs` & `src/commands/plugin/{config.rs,exec.rs,acquire.rs}`:
   - Replace `NOKO_PLUGIN_REGISTRY_URL` env lookup with `ctx.runtime_config()?.plugin_catalog_url`.
   - Consolidate all user-scope `ctx.home.join(".noko/config.toml")` reads/writes in `plugin/config.rs` and `plugin/exec.rs` onto `ctx.config_location().path` (retaining `working_dir.join(".noko/config.toml")` for project-scope plugin exec policy).
4. `src/commands/security.rs` (`noko auth *`):
   - Replace `NOKO_WEB_AUTH_ROOT` env lookup with `ctx.runtime_config()?.paths.web_auth_root`.
5. `src/commands/voice.rs`:
   - Ensure `voice.rs` uses `ctx.voice_helper_override()` (config-sourced `[tools].voice_helper_path`) with zero ad-hoc env lookups.

## 4. Key Pitfalls & What Not To Do

- Do NOT drop `working_dir.join(".noko/config.toml")` project-level `[plugin.exec]` tightening in `src/commands/plugin/config.rs`; only the user-scope file moves to `ctx.config_location().path`.
- Do NOT break `gc` JSON output schema fields expected by `tests/cli_gc_envelope.rs` except for removing explicit multi-store `--session-store` targeting.
- Do NOT leave `NOKO_WEB_AUTH_ROOT` or `NOKO_PLUGIN_REGISTRY_URL` anywhere in `src/commands/security.rs` or `src/commands/plugin/`.

## 5. Test Cases

- `events`, `serve`, `graphql`, `instance`, `routine`, `gc`, `storage compact` reject `--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file` with exit `2`.
- `noko auth users` reads passkey store from `[paths].web_auth_root` in `config.toml` and ignores `NOKO_WEB_AUTH_ROOT`.
- `noko plugin` reads catalog URL from `[plugin.catalog].url` and user plugin config from `ctx.config_location().path`, ignoring `NOKO_PLUGIN_REGISTRY_URL`.
- `noko gc --dry-run` inspects the configured database file without requiring `--session-store`.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-11-cli-services-maint-plugin-commands" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-11-cli-services-maint-plugin-commands/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --lib -E 'test(commands::maintenance) | test(commands::plugin) | test(commands::security) | test(commands::services)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-11-cli-services-maint-plugin-commands" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-11-cli-services-maint-plugin-commands/build" mise exec -- cargo check -p noko --bins` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] Zero removed CLI path flags or removed `NOKO_*` env vars remain across `services/`, `maintenance/`, `plugin/`, `security.rs`, `voice.rs`.
- [ ] `gc` operates directly on the single configured database and artifact root.
- [ ] `doctor` reports unsynced installed package stores with `run 'noko package sync'`.
- [ ] Every touched `.rs` file `< 1000` lines; `cargo check -p noko --bins` passes.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-11-cli-services-maint-plugin-commands` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- _Pending Wave 3 execution._
