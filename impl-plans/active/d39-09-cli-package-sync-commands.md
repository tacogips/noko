# Implementation Plan: D39-09 Package CLI Atomic DB Sync, `noko package sync`, and Temp SQLite Runs

- **Plan ID**: `d39-09-cli-package-sync-commands`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**:
  - `d39-07-composition-config-cli-router`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§5.2, §5.3, §5.4, §6.1, §6.2)
  - `design-docs/specs/command.md` (§4.2)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `src/commands/work/package.rs`
  - `src/commands/work/package/sync.rs`
  - `src/commands/work/package/local.rs`
  - `src/commands/work/package/execute.rs`
  - `src/commands/work/package/publish.rs`
  - `src/commands/work/package/support.rs`
  - `target/d39-build/d39-09-cli-package-sync-commands`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-09-cli-package-sync-commands`

## 1. Intent & Repository Context

Wire all package lifecycle mutations (`install`, `update`, `ci`, `checkout`, `remove`) through `SqlitePackageDbSyncHook` so filesystem package transactions and SQLite `workflows`/`workflow_assets`/`package_sync_state` stay atomic under scoped `PackageOwner = (store_scope, canonical_store_root, pkg_name)`. Implement `noko package sync [--scope user|project|all]` for idempotent generation 14 -> 15 reconciliation of already-installed packages, wire direct `package run|temp-run <dir|archive>` through connection-scoped SQLite `temp.ephemeral_workflows`/`temp.ephemeral_workflow_assets`, switch git invocations to `ctx.git_executable()?`, and remove `--workflow-definition-dir` and `--from-registry`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `crates/core/noko-pkg/`, `crates/core/noko-store-sqlite/`, `src/composition/`, or `src/commands/workflow*`.
- Do NOT allow `src/commands/work/package/local.rs` (currently `863` lines!) to reach `1000` lines: place `noko package sync` and DB-sync wiring helpers in the new sibling file `src/commands/work/package/sync.rs`.
- Do NOT fall back to scanning package directories on disk during `noko package run <installed-name>`: fail closed with the actionable hint `package store not synced to database; run 'noko package sync'`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `src/commands/work/package/local.rs`, `src/commands/work/package/execute.rs`, `src/composition/package_sync.rs:SqlitePackageDbSyncHook`.

1. `src/commands/work/package.rs`:
   - Register `sync` subcommand (`noko package sync [--scope user|project|all] [--output text|json]`, default `--scope all`).
   - Reject `--workflow-definition-dir` and `--from-registry` with exit `2` across `package init|run|temp-run|install|update|ci|checkout|remove|status|list`.
   - In `package status` and `package list`: compare trusted lockfile digest against SQLite `package_sync_state` and emit structured hint `package store not synced to database; run 'noko package sync'` whenever an installed store is unsynced or behind.
2. `src/commands/work/package/sync.rs` (new):
   - Implement `pub(super) fn run_sync(ctx: &Composition, scope: SyncScope, output_json: bool) -> Result<ExitStatus, String>`:
     - Selects user store (`~/.noko`) and/or current project store (`<project>/.noko` when present).
     - Opens each store strictly via `noko_pkg::installed::InstalledReader` (enforcing pending-journal denial and SHA-256 lockfile integrity verification — NEVER trusting unchecked files!).
     - Materializes and validates all verified installed packages' workflows via `DefaultValidator::validate_with_payloads`.
     - Holding `InstalledReader`'s shared guard (`StoreGuard::shared` -> short `BEGIN IMMEDIATE` SQLite tx via `reconcile_verified_store_sync`), upserts rows/assets under exact `PackageOwner = (store_scope, canonical_store_root, pkg_name)`, prunes orphaned rows for removed packages in that scope, and stamps `package_sync_state`.
     - Re-running when already synced is a clean exit-`0` no-op with zero revision bumps.
     - Rolls back atomically on corrupt package, pending journal, invalid workflow, or ownership conflict, reporting structured `{scope, package, workflowId, reason}`.
   - Helper `build_sync_hook(ctx, scope, canonical_store_root, operation)` constructing `SqlitePackageDbSyncHook` for `local.rs`.
3. `src/commands/work/package/local.rs`:
   - Pass `SqlitePackageDbSyncHook` into `PackageStore` transactions for `install`, `update`, `ci`, `checkout`, and `remove` (operation-specific ownership checks: `Install`/`Checkout`, `Update`/`Ci`, `Remove`).
   - Replace all 3 `ctx.env.get("NOKO_GIT_EXECUTABLE")` / `ctx.env.get("RIELA_GIT_EXECUTABLE")` sites with `ctx.git_executable()?` (`GitEnvironment { configured_git_executable, .. }`).
4. `src/commands/work/package/execute.rs`:
   - Installed name (`noko package run <installed-name> [--scope project|user]`): resolve strictly from `main.workflows` matching `PackageOwner = (selected_scope, canonical_target_root, installed_name)` via `resolve_db_workflow` (plus caller-visible rows for cross-workflow references); if unsynced, fail closed directing to `noko package sync`.
   - Direct directory or archive (`noko package temp-run <dir|archive>` and `noko package run <dir|archive>`):
     1. Inspect & verify package integrity (`inspect_pinned_package`), materialize ALL workflows + file/dir assets, validate EVERY workflow via `DefaultValidator::validate_with_payloads` (intra-package refs resolved within package batch, external refs strictly against caller-visible `main.workflows`).
     2. Reject immediately (exit `1`) if ANY workflow in the package is invalid.
     3. Populate connection-scoped SQLite `temp.ephemeral_workflows` and `temp.ephemeral_workflow_assets` on the configured SQLite connection, execute via the unified SQLite resolver (`include_ephemeral = true`, never mutating `main.workflows`), and let SQLite drop the `TEMP` tables cleanly on completion/failure/drop.
5. `src/commands/work/package/publish.rs` & `support.rs`:
   - Replace `NOKO_GIT_EXECUTABLE`/`RIELA_GIT_EXECUTABLE` in `publish.rs:91-92` with `ctx.git_executable()?`.
   - Remove `--workflow-definition-dir` handling from `support.rs`.

## 4. Key Pitfalls & What Not To Do

- Do NOT run `Install` / `WorkflowAlreadyExists` checks on `package remove`: `remove` queries existing rows owned by the exact `PackageOwner = (store_scope, canonical_store_root, pkg)` and stages ONLY those IDs in `deletes` (and still stages an empty-mutation intent if the package owns zero workflows so `package_sync_state` advances with the post-remove lock digest!).
- Do NOT write temporary package workflows into `main.workflows`: direct `package run`/`temp-run` MUST use connection-scoped `temp.ephemeral_workflows` / `temp.ephemeral_workflow_assets` so even a crash leaves zero persistent rows!
- Do NOT let `local.rs` exceed `1000` lines.

## 5. Test Cases

- `package install` / `update` / `remove` atomically syncs scoped `PackageOwner` rows and rejects cross-scope/user ownership conflicts without partial state.
- `package sync` reconciles a pre-existing installed package into an empty gen-15 DB; second `package sync` is a zero-revision-bump no-op; corrupt package or pending journal fails closed atomically.
- `package temp-run <dir>` executes valid bundle via `temp.ephemeral_workflows` leaving zero rows in `main.workflows`; invalid secondary workflow in package aborts with exit `1` before execution.
- `package run <installed-name>` on unsynced store returns actionable `run 'noko package sync'` hint instead of scanning disk.

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-09-cli-package-sync-commands" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-09-cli-package-sync-commands/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko --lib -E 'test(commands::work::package)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-09-cli-package-sync-commands" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-09-cli-package-sync-commands/build" mise exec -- cargo check -p noko --bins` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check` — exit `0`.

## 7. Completion Criteria

- [ ] `noko package sync` implemented in `src/commands/work/package/sync.rs`.
- [ ] All package mutations (`install`, `update`, `ci`, `checkout`, `remove`) pass `SqlitePackageDbSyncHook`.
- [ ] Direct `package run`/`temp-run` uses `temp.ephemeral_workflows` with zero persistent mutation.
- [ ] Zero `NOKO_GIT_EXECUTABLE`/`RIELA_GIT_EXECUTABLE`/`--workflow-definition-dir`/`--from-registry` references remain in `src/commands/work/package*`.
- [ ] Every touched `.rs` file `< 1000` lines; `cargo check -p noko --bins` passes.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Decision**: Preventively authorized disjoint `target/d39-build/d39-09-cli-package-sync-commands` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- _Pending Wave 3 execution._
