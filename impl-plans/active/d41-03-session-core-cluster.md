# Implementation Plan: D41-03 Atomic `noko-store-sqlite` / `Tx` Consumer Cluster Migration

- **Plan ID**: `d41-03-session-core-cluster`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**: `["d41-01-foundation-sqlitex-turso"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 1–14, 18–21; §4.1–§4.2; §5.3–§5.4; §6.1 boundaries #2–#3; §6.2 Wave 2; §6.3; §7)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-01-foundation-sqlitex-turso.md`
  - **Parallel Siblings (Wave 2)**: `d41-02-memory-turso.md`, `d41-04-knowledge-search-stores.md`, `d41-05-web-x-apple-plugins.md`
  - **Unblocks (Wave 3)**: `d41-06-tasks-store-and-snapshot.md`, `d41-07-bot-orchestrator-mesh.md`, `d41-08-webhooky-plugin-and-harness.md`
  - **Next**: `d41-09-promote-facade-and-remove-sqlite.md`, `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
- **Write Paths**: See manifest `plans[d41-03-session-core-cluster].writePaths` (exact validated set covering `crates/core/noko-store-sqlite/{src,tests}`, `crates/core/noko-work/{src,tests}`, `crates/core/noko-specialist/{src,tests}`, `crates/core/noko-retention/{src,tests}`, exact affected files in `crates/core/noko-runner`, `crates/services/{noko-adapter,noko-graphql,noko-server}`, `crates/tooling/noko-formal-harness` including directory `src/storediff/specialist`, root `src/` session/work/specialist/gc/prune + `src/composition/instances/tui_snapshot.rs`, root `tests/` session-DB integration tests + `tests/serve_autonomy_e2e.rs`, split-safe companion submodule paths `crates/services/noko-graphql/tests/handover_disk/helpers.rs`, `src/composition/execution/resolve/helpers.rs`, `src/composition/execution/tests/build/helpers.rs`, artifact root `target/d41-03`, plus `impl-plans/active/d41-03-session-core-cluster.md`).
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-03"]`

## 1. Intent & Repository Context

`noko-store-sqlite` exposes `SqliteStore`, `Tx<'a>`, `ReadOnlyDatabase`, and `pub use rusqlite::Connection` (`crates/core/noko-store-sqlite/src/lib.rs:36`) across `noko-work`, `noko-specialist` (`*_tx` returning `rusqlite::Result`), `noko-retention`, `noko-adapter`, `noko-graphql`, `noko-server`, `noko-formal-harness`, `noko-runner` dev-tests, and root package `noko` (`src/`).

This plan switches that entire coupled cluster atomically onto `noko_sqlitex::turso::*` while preserving the **single-engine-per-live-file invariant** for the three cross-wave `noko_store_sqlite::Connection` callers whose writers migrate in Wave 3 (`src/composition/instances/tui_snapshot.rs` and `tests/serve_autonomy_e2e.rs` with `noko-tasks` in `d41-06`, and `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs` with `noko-plugin-webhooky-verify` in `d41-08`).

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml` or `Cargo.lock` (`d41-01` already added `noko-sqlitex` to all needed manifests; Wave 2 runs in parallel with `--locked`).
- Do NOT migrate `tui_snapshot.rs`, `tests/serve_autonomy_e2e.rs:373,465`, or `webhooky_security.rs` to Turso yet — temporarily repoint all three to the Wave 1 legacy SQLite `noko_sqlitex::Database` so `tasks.sqlite` and `replay.sqlite` stay 100% SQLite-on-SQLite until `d41-06` and `d41-08`.
- Do NOT weaken `noko-retention` physical scrubbing silently: when a live peer holds `runtime-message-log.sqlite` open, persist `session_retention_scrub_state.pending = 1` and return `RetentionReport::physical_scrub_pending = true`.
- Do NOT touch `noko-tasks`, `noko-bot`, `noko-orchestrator`, `noko-mesh`, `noko-knowledge`, `noko-search`, `noko-memory`, or plugins.
- **File-size guardrail**: `workflows/tests.rs` (996), `remote_handover.rs` (990), `attempt_proof.rs` (984), `crates/services/noko-graphql/tests/handover_disk.rs` (980), `src/composition/execution/tests/build.rs` (980), `src/composition/execution/resolve.rs` (971), `crates/tooling/noko-formal-harness/src/storediff/specialist.rs` (961), `fanout_join.rs` (936), `session.rs` (918) are near `1000` lines; split into authorized submodules (`storediff/specialist/`, `handover_disk/helpers.rs`, `build/helpers.rs`, `resolve/helpers.rs`) if edits approach `1000` lines so `noko-archtest` Rule 7 (`>= 1000` lines) never trips.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/core/noko-store-sqlite/src/{tx.rs,compact.rs,schema/mod.rs,schema/preflight.rs,workflows/schema.rs}` and `crates/core/noko-retention/src/{executor.rs,executor_family.rs,executor_messages.rs}`.

### 3.1 `crates/core/noko-store-sqlite` (49 files)
- `src/lib.rs`: change `pub use rusqlite::Connection;` -> `pub use noko_sqlitex::turso::Connection;`.
- `src/tx.rs`: update `Tx<'a>` to borrow `&'a noko_sqlitex::turso::Connection` / `&'a noko_sqlitex::turso::Txn<'_>`; preserve `Tx::new`, `Tx::from_connection`, `Tx::connection(&self) -> &noko_sqlitex::turso::Connection`.
- `src/workflows/schema.rs` & `src/workflows/ephemeral.rs`: drop `WITHOUT ROWID` from the 7 catalog tables and 2 temp tables; preserve EVERY `PRIMARY KEY`, `NOT NULL`, `CHECK` (`GLOB`, `CAST AS BLOB`, `instr(X'00')`, `json_valid`, `json_type`), `FOREIGN KEY ... ON DELETE CASCADE`, and partial index `idx_workflows_package_owner` verbatim.
- `src/schema/{mod.rs,preflight.rs,staged.rs}`:
  - Expand `PinnedInspection` to 5 entries `[main, -wal, -shm, -journal, -tshm]`, pinning `-shm` and `-tshm` by `(dev, ino)` identity only (never copying either into `StagedCopy`).
  - In `open_strict_read_only_once`: open `StagedCopy` directly via `OpenMode::ImmutableReadOnly` (`NoFollowIo`), removing the SQLite-only `PRAGMA journal_mode = DELETE` recovery step while keeping `pinned.verify_unchanged()?`.
  - Keep `require_jsonb: true` and `multiprocess_wal: true` on normal opens.
- `src/compact.rs`:
  - `page_stats(path)` uses `OpenMode::StrictReadOnly`.
  - `vacuum(path, allow_live_vacuum)` opens exclusively (`OpenMode::ReadWriteExisting`, `multiprocess_wal = false`, `enable_vacuum = true`, `wait_for_locks = false`); maps `LockingError`/`Busy` to `"vacuum refused: database is in use: ..."` (fail-closed even when `allow_live_vacuum == true`, documented explicitly); runs `VACUUM` + verified `PRAGMA wal_checkpoint(TRUNCATE)` (`busy == 0 && log == checkpointed && wal_len == 0`); if `session_retention_scrub_state` exists, clears `pending = 0` + final verified `TRUNCATE`.

### 3.2 `crates/core/noko-work` & `crates/core/noko-specialist`
- Migrate all `rusqlite::*` calls and `noko-specialist`'s `*_tx` functions (`transport_store.rs`, `lease.rs`, `status_reply.rs`, `delivery.rs`, `monitor.rs`) from `rusqlite::Result` to `noko_sqlitex::turso::SqlitexError` (or `SpecialistError`).
- Update callers in `src/commands/work/{specialist,task}/` and `crates/tooling/noko-formal-harness/src/storediff/`.

### 3.3 `crates/core/noko-retention`: Non-Silent Physical Scrubbing
- Ensure `CREATE TABLE IF NOT EXISTS session_retention_scrub_state (id INTEGER PRIMARY KEY CHECK (id = 1), pending INTEGER NOT NULL CHECK (pending IN (0, 1)))`.
- Inside `executor_family.rs` and `executor_messages.rs` deletion `BEGIN IMMEDIATE` transactions: remove silent no-op `PRAGMA secure_delete = ON` and atomically upsert `pending = 1`.
- Remove `PRAGMA incremental_vacuum(64)`.
- During `BeforeFinalCompaction` (`executor.rs`): attempt exclusive Turso open (`multiprocess_wal = false, enable_vacuum = true, wait_for_locks = false`):
  - On success: run `VACUUM` + verified `PRAGMA wal_checkpoint(TRUNCATE)`, clear `pending = 0` + final verified `TRUNCATE`, set `physical_scrub_pending = false`.
  - On live-peer contention (`Busy`/`LockingError`): keep `pending = 1` durably on disk, run `PRAGMA wal_checkpoint(PASSIVE)` on a normal `mp_wal` handle, and set `RetentionReport::physical_scrub_pending = true`.

### 3.4 Downstream Cluster Callers, Root `tests/`, & Cross-Wave Legacy Preservation
- Update `crates/services/noko-adapter`, `crates/services/noko-graphql`, `crates/services/noko-server`, `crates/core/noko-runner/{src/runner/execution/tests/riela_resume.rs,tests/{fanout_external,rerun_review_findings,route_publication}.rs}`, `crates/tooling/noko-formal-harness` (`storediff/*`, `adapters/core/nested_fanout.rs`, `adapters/runtime/*`, `tests/{interop_session,session_migration}.rs`), root `src/` session/work/specialist/gc/prune callers, and root `tests/` session-DB integration tests (`tests/cli_gc_envelope.rs`, `tests/cli_gc_retention.rs`, `tests/cli_gc_support/mod.rs`, `tests/cli_run_overrides.rs`, `tests/work_task_support/mod.rs`, `tests/cli_bundle_container_command.rs`, `tests/bundle_command_support/mod.rs`, `tests/cli_d39_db_workflows_and_packages.rs`, `tests/cli_serve_monitor.rs`, `tests/run_direct.rs`, plus any owned session-DB `.connection()` test callers in `writePaths`) to use `noko_sqlitex::turso::*` / updated `noko-store-sqlite::Tx` / `noko-specialist::*_tx`.
- **Cross-wave single-engine preservation**:
  - `src/composition/instances/tui_snapshot.rs` (lines 51–56 & test line 152): switch from `noko_store_sqlite::Connection::open` to legacy SQLite `noko_sqlitex::Database::open(&path, OpenMode::StrictReadOnly, ...)` (stays SQLite-on-SQLite with `noko-tasks` until `d41-06`).
  - `tests/serve_autonomy_e2e.rs` (lines 373 & 465 opening live `tasks.sqlite`): switch from `noko_store_sqlite::Connection::open` to legacy SQLite `noko_sqlitex::Database::open(&root.join("tasks.sqlite"), OpenMode::ReadWriteExisting, ...)` so `tasks.sqlite` stays SQLite-on-SQLite with `noko-tasks` until atomic cutover in `d41-06`.
  - `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs` (lines 340, 461, 477, 527): switch from `noko_store_sqlite::Connection::open` to legacy SQLite `noko_sqlitex::Database::open(&path, OpenMode::ReadWriteCreate, ...)` (stays SQLite-on-SQLite with `noko-plugin-webhooky-verify` until `d41-08`).

## 4. Key Pitfalls & What Not To Do

- Do NOT leave `noko-formal-harness` `interop_session` or `session_migration` expecting SQLite rollback-journal sidecar behavior; align to greenfield Turso WAL + `-tshm` pinning.
- Do NOT use `execute` for `PRAGMA wal_checkpoint(TRUNCATE)` — read and assert `(busy == 0 && log == checkpointed && wal_len == 0)`.
- Do NOT break `src/commands/tui/busy_turn_test.rs`, `src/composition/serve/control.rs`, or `src/composition/serve/control_transport_tests.rs` (`noko_orchestrator::db::open` remains legacy SQLite until `d41-07`).

## 5. Test Cases

- `noko-store-sqlite`:
  - Existing 49-file test suite (including gen-15 workflows catalog DDL, partial index, `CHECK` constraints, fanout, `StagedCopy`) passes on Turso.
  - Session-store crash recovery: child `abort()` mid-`BEGIN IMMEDIATE` rolls back; uncheckpointed WAL recovers all committed rows; interrupted open recovers cleanly (`integrity_check = ok`).
  - Multi-process contention: concurrent `BEGIN IMMEDIATE` (`busy_timeout=0` -> `Busy`; `busy_timeout=5s` waits & commits).
  - Read-only inspection: live main + non-empty `-wal` SHA-256 unchanged, zero `-tshm`/`-shm` created, succeeds in `0500` dir.
  - Compaction: exclusive `vacuum` shrinks file + `wal_len == 0`; live peer causes fail-closed `"database is in use"` error.
- `noko-retention`:
  - Quiescent delete physically erases inline + overflow sentinel bytes from main and `-wal` (`wal_len == 0`, `physical_scrub_pending == false`, `pending == 0`).
  - Live peer holding `runtime-message-log.sqlite` open -> `physical_scrub_pending == true` and `session_retention_scrub_state.pending == 1`; subsequent quiescent `compact::vacuum` or retention run clears `pending == 0` and erases bytes.
- `noko-work`, `noko-specialist`, `noko-adapter`, `noko-graphql`, `noko-server`, `noko-formal-harness`: existing suites pass on Turso.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP`:

1. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-03 cargo check --locked -p noko -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention -p noko-adapter -p noko-graphql -p noko-server -p noko-formal-harness -p noko-runner --all-targets` -> exit `0`.
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-03 cargo nextest run --locked -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-03 cargo nextest run --locked -p noko-adapter -p noko-graphql -p noko-server` -> exit `0`.
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-03 cargo nextest run --locked -p noko-formal-harness -E 'test(storediff) | test(interop_session) | test(session_migration)'` -> exit `0`.
5. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-03 cargo nextest run --locked -p noko-runner -E 'test(fanout_external) | test(rerun_review_findings) | test(route_publication) | test(riela_resume)'` -> exit `0`.
6. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-03 cargo nextest run --locked -p noko -E 'test(cli_gc) | test(cli_run_overrides) | test(cli_bundle_container_command) | test(cli_d39_db_workflows_and_packages) | test(cli_serve_monitor) | test(run_direct) | test(serve_autonomy_e2e)'` -> exit `0`.
7. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-03 cargo clippy --locked -p noko -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention -p noko-adapter -p noko-graphql -p noko-server -p noko-formal-harness -p noko-runner --all-targets -- -D warnings` -> exit `0`.
8. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-03 cargo fmt -p noko -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention -p noko-adapter -p noko-graphql -p noko-server -p noko-formal-harness -p noko-runner -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-store-sqlite`, `noko-work`, `noko-specialist`, `noko-retention`, `noko-adapter`, `noko-graphql`, `noko-server`, `noko-formal-harness` (`storediff`/session), `noko-runner` tests, and session/work/specialist `src/` and root `tests/` callers migrated to `noko_sqlitex::turso::*`.
- [ ] `tui_snapshot.rs`, `tests/serve_autonomy_e2e.rs:373,465`, and `webhooky_security.rs` temporarily repointed to legacy SQLite `noko_sqlitex::Database` (single engine per live file preserved).
- [ ] Session-store crash-recovery, interrupted-open, multi-process contention, read-only inspection, and `noko-retention` secure-deletion tests pass.
- [ ] Every touched file is `< 1000` lines; all verification commands exit `0`; progress log updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-03` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-03"]`), and pass `CARGO_TARGET_DIR=target/d41-03` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-03`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Revised per `D41-PLAN-01`, `D41-PLAN-03`, and `D41-PLAN-04` to add root `tests/` session callers and temporary legacy SQLite preservation for `tests/serve_autonomy_e2e.rs`, split-safe submodule paths for near-1000-line files, and complete `nextest`/`clippy`/`fmt` gates across `noko`, `noko-formal-harness`, and `noko-runner`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-03` and pass `CARGO_TARGET_DIR=target/d41-03` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-03`, superseding the generic Fast Verification `sccache` default.
