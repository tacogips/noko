# Implementation Plan: D41-03 Atomic `noko-store-sqlite` / `Tx` Consumer Cluster Migration

- **Plan ID**: `d41-03-session-core-cluster`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**: `["d41-01-foundation-sqlitex-turso", "d41-02-memory-turso"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 1–14, 18–21; §4.1–§4.2; §5.1, §5.3–§5.4; §6.1 boundaries #2–#3; §6.2 Wave 2; §6.3; §7)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-01-foundation-sqlitex-turso.md`
  - **Parallel Siblings (Wave 2)**: `d41-02-memory-turso.md`, `d41-04-knowledge-search-stores.md`, `d41-05-web-x-apple-plugins.md`
  - **Unblocks (Wave 3)**: `d41-06-tasks-store-and-snapshot.md`, `d41-07-bot-orchestrator-mesh.md`, `d41-08-webhooky-plugin-and-harness.md`
  - **Next**: `d41-09-promote-facade-and-remove-sqlite.md`, `d41-10a-clean-imports-core.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
- **Write Paths**: See manifest `plans[d41-03-session-core-cluster].writePaths` (exact validated set covering `crates/core/noko-store-sqlite/{src,tests}`, `crates/core/noko-work/{src,tests}`, `crates/core/noko-specialist/{src,tests}`, `crates/core/noko-retention/{src,tests}`, exact affected files in `crates/core/noko-runner`, `crates/services/{noko-adapter,noko-graphql,noko-server}`, `crates/tooling/noko-formal-harness` including `src/adapters/core/session_store.rs`, `src/storediff/specialist`, and `tests/storediff_session.rs`, root `src/` session/work/specialist/gc/prune + `src/composition/instances/tui_snapshot.rs`, root `tests/` session-DB integration tests + `tests/serve_autonomy_e2e.rs`, split-safe companion submodule paths `crates/services/noko-graphql/tests/handover_disk/helpers.rs`, `src/composition/execution/resolve/helpers.rs`, `src/composition/execution/tests/build/helpers.rs`, artifact root `target`, plus `impl-plans/active/d41-03-session-core-cluster.md`).
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

`noko-store-sqlite` exposes `SqliteStore`, `Tx<'a>`, `ReadOnlyDatabase`, and `pub use rusqlite::Connection` (`crates/core/noko-store-sqlite/src/lib.rs:36`) across `noko-work`, `noko-specialist` (`*_tx` returning `rusqlite::Result`), `noko-retention`, `noko-adapter`, `noko-graphql`, `noko-server`, `noko-formal-harness`, `noko-runner` dev-tests, and root package `noko` (`src/`).

This plan switches that entire coupled cluster atomically onto `noko_sqlitex::turso::*` while:
1. Replacing on-disk `/tmp/noko-schema-*` `StagedCopy` in `noko-store-sqlite` with checked fallible pure-RAM `PinnedInspection` streaming into `Zeroizing<Vec<u8>>` handed directly to `Database::open_memory_readonly_snapshot` (single-copy, zero named disk files, zero double-buffer peak RAM);
2. Implementing complete non-silent physical scrubbing in `noko-retention` across results (`executor_family.rs`) AND all three messages routes (`executor_messages.rs`), with shared post-handle-drop `finalize_physical_scrub`, strict `pending == 1` vs `pending == 0` ordinary-WAL separation, and caller-visible `physical_scrub_pending` / `ReclamationReport::warning` reporting (`D41-RETENTION-SCRUB`, `D41-RETENTION-SCRUB-STATE`); and
3. Preserving the **single-engine-per-live-file invariant** for the three cross-wave `noko_store_sqlite::Connection` callers whose writers migrate in Wave 3 (`src/composition/instances/tui_snapshot.rs` and `tests/serve_autonomy_e2e.rs` with `noko-tasks` in `d41-06`, and `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs` with `noko-plugin-webhooky-verify` in `d41-08`).

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml` or `Cargo.lock` (`d41-01` already added `noko-sqlitex` — including promoting `noko-sqlitex` to `[dependencies]` in `crates/core/noko-specialist/Cargo.toml` — and `zeroize.workspace = true` to all needed manifests; Wave 2 runs in parallel with `--offline --locked`).
- Do NOT migrate `tui_snapshot.rs`, `tests/serve_autonomy_e2e.rs:373,465`, or `webhooky_security.rs` to Turso yet — temporarily repoint all three to the Wave 1 legacy SQLite `noko_sqlitex::Database` so `tasks.sqlite` and `replay.sqlite` stay 100% SQLite-on-SQLite until `d41-06` and `d41-08`.
- Do NOT create named plaintext staging files on disk under `/tmp` or `TMPDIR` in `noko-store-sqlite`'s read-only inspection path (`D41-SNAPSHOT-PAYLOAD-LIFETIME`).
- Do NOT weaken `noko-retention` physical scrubbing, dry-run non-mutation, tombstone fences, or existing CLI JSON fields; never conflate ordinary `pending == 0` WAL traffic with `pending == 1` deferred physical scrubbing (`D41-RETENTION-SCRUB-STATE`).
- Do NOT touch `noko-tasks`, `noko-bot`, `noko-orchestrator`, `noko-mesh`, `noko-knowledge`, `noko-search`, `noko-memory`, or plugins.
- **File-size guardrail**: `workflows/tests.rs` (996), `remote_handover.rs` (990), `attempt_proof.rs` (984), `tests/rerun_history.rs` (981), `crates/services/noko-graphql/tests/handover_disk.rs` (980), `src/composition/execution/tests/build.rs` (980), `src/composition/execution/resolve.rs` (971), `crates/tooling/noko-formal-harness/src/storediff/specialist.rs` (961), `fanout_join.rs` (936), `session.rs` (918) are near `1000` lines; split into authorized submodules (`storediff/specialist/`, `handover_disk/helpers.rs`, `build/helpers.rs`, `resolve/helpers.rs`, or submodules inside directory-owned `src/`/`tests/`) so EVERY touched Rust file stays strictly `< 1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/core/noko-store-sqlite/src/{tx.rs,compact.rs,schema/mod.rs,schema/preflight.rs,schema/staged.rs,workflows/schema.rs}`, `crates/core/noko-retention/src/{executor.rs,executor_family.rs,executor_messages.rs,report.rs}`, and `src/commands/maintenance/gc/runtime.rs`.

### 3.1 `crates/core/noko-store-sqlite` (49 files)
- `src/lib.rs`: change `pub use rusqlite::Connection;` -> `pub use noko_sqlitex::turso::Connection;`.
- `src/tx.rs`: update `Tx<'a>` to borrow `&'a noko_sqlitex::turso::Connection` / `&'a noko_sqlitex::turso::Txn<'_>`; preserve `Tx::new`, `Tx::from_connection`, `Tx::connection(&self) -> &noko_sqlitex::turso::Connection`.
- `src/workflows/schema.rs` & `src/workflows/ephemeral.rs`: drop `WITHOUT ROWID` from the 7 catalog tables and 2 temp tables; preserve EVERY `PRIMARY KEY`, `NOT NULL`, `CHECK` (`GLOB`, `CAST AS BLOB`, `instr(X'00')`, `json_valid`, `json_type`), `FOREIGN KEY ... ON DELETE CASCADE`, and partial index `idx_workflows_package_owner` verbatim.
- `src/schema/{mod.rs,preflight.rs,staged.rs}` (**Pure-RAM single-copy inspection**, `D41-SNAPSHOT-PAYLOAD-LIFETIME`, `D41-MEMORY-SNAPSHOT-IDENTITY`, `D41-SNAPSHOT-ALLOCATION-FAILURE`):
  - Expand `PinnedInspection` to 5 entries `[main, -wal, -shm, -journal, -tshm]`, pinning `-shm` and `-tshm` by `(dev, ino)` identity only (neither read into the snapshot).
  - Replace on-disk `/tmp/noko-schema-*` `StagedCopy` with a checked fallible pure-RAM capture: stream pinned `[main]` (plus `[-wal]` when present/non-empty) once directly into `Zeroizing<Vec<u8>>` (`zeroize.workspace = true`, pre-added in `d41-01`) via `usize::try_from` + `Vec::try_reserve_exact` + 64 KiB chunks while verifying exact `(device, inode, size, SHA-256)` against `PinnedInspection` (mapping mid-read growth/mismatch to `StoreError::ConcurrentProbeMutation` and overflow/`TryReserveError` allocation refusal to recoverable `StoreError::Backend`) and running bounded-scratch `pinned.verify_unchanged()?` (preserving `StoreError::OrphanSidecarsPresent`).
  - Pass `(main_bytes, wal_bytes)` directly to **`noko_sqlitex::turso::Database::open_memory_readonly_snapshot(main_bytes, wal_bytes, &options, cancel)`** (removing both the SQLite-only `PRAGMA journal_mode = DELETE` recovery step and any named disk staging files).
  - Keep `require_jsonb: true` and `multiprocess_wal: true` on normal opens.
- `src/compact.rs`:
  - `page_stats(path)` uses `OpenMode::StrictReadOnly`.
  - `vacuum(path, allow_live_vacuum)` opens exclusively (`OpenMode::ReadWriteExisting`, `multiprocess_wal = false`, `enable_vacuum = true`, `wait_for_locks = false`); maps `LockingError`/`Busy` to `"vacuum refused: database is in use: ..."` (fail-closed even when `allow_live_vacuum == true`, documented explicitly); runs `VACUUM` + verified `PRAGMA wal_checkpoint(TRUNCATE)` (`busy == 0 && log == checkpointed && wal_len == 0`); if `session_retention_scrub_state` exists, clears `pending = 0` + final verified `TRUNCATE`.

### 3.2 `crates/core/noko-work` & `crates/core/noko-specialist`
- Migrate all `rusqlite::*` calls and `noko-specialist`'s `*_tx` functions (`transport_store.rs`, `lease.rs`, `status_reply.rs`, `delivery.rs`, `monitor.rs`) from `rusqlite::Result` to `noko_sqlitex::turso::SqlitexError` (or `SpecialistError`).
- Update callers in `src/commands/work/{specialist,task}/` and `crates/tooling/noko-formal-harness/src/storediff/`.

### 3.3 `crates/core/noko-retention` & `src/commands/maintenance/gc/runtime.rs`: Non-Silent Physical Scrubbing Across Results & Messages (`D41-RETENTION-SCRUB`, `D41-RETENTION-SCRUB-STATE`)
- Create a focused submodule (e.g. `crates/core/noko-retention/src/scrub.rs`) owning `session_retention_scrub_state` helpers and `finalize_physical_scrub`:
  - Schema: `CREATE TABLE IF NOT EXISTS session_retention_scrub_state (id INTEGER PRIMARY KEY CHECK (id = 1), pending INTEGER NOT NULL CHECK (pending IN (0, 1)))`.
  - **Atomic marking on ALL payload-removing transactions**: Remove silent no-op `PRAGMA secure_delete = ON` and atomically upsert `pending = 1` inside `BEGIN IMMEDIATE` before `COMMIT` across:
    1. Results path (`executor_family.rs`: `execute_family_mode`); AND
    2. ALL THREE messages routes (`executor_messages.rs`): (a) `execute_message_family`, (b) `execute_orphan`, (c) `recover_tombstoned_messages` (whenever `delete_messages` runs).
  - Remove `PRAGMA incremental_vacuum(64)`.
  - **Shared post-handle-drop `finalize_physical_scrub`** invoked by BOTH `run_retention_mode` (results, after `RetentionFaultPoint::BeforeFinalCompaction`) AND `run_messages` (messages, after all message handles/guards drop and honoring `RetentionFaultPoint::BeforeFinalCompaction`), skipped strictly on `run.dry_run == true` (dry-run performs zero DB writes, never creates `session_retention_scrub_state`, never runs `VACUUM`, and leaves main + `-wal` byte-identical; it may only inspect an existing `session_retention_scrub_state` read-only):
    - **State A (`pending == 0` or table absent AND zero payload deletions committed in this run)**: Physical erasure is NOT pending even when `wal_len > 0` from ordinary peer writes or a leftover Stage B marker-clear frame. Do NOT require an exclusive open, do NOT set `physical_scrub_pending = true`, and do NOT emit a warning; run a non-blocking `PRAGMA wal_checkpoint(PASSIVE)` on a normal `mp_wal` handle (ignoring busy frames cleanly).
    - **State B (`pending == 1`, either newly marked or durable from a prior contended/crashed run even when the current apply selects 0 new families)**: Attempt exclusive Turso open (`OpenMode::ReadWriteExisting`, `multiprocess_wal = false`, `enable_vacuum = true`, `wait_for_locks = false`, `NoFollowIo`):
      - On quiescent success: Stage A (`VACUUM` + verified `PRAGMA wal_checkpoint(TRUNCATE)` asserting `busy == 0 && log == checkpointed && wal_len == 0`; any error leaves `pending = 1` and returns `Err`) -> Stage B (`BEGIN IMMEDIATE; UPDATE session_retention_scrub_state SET pending = 0 WHERE id = 1; COMMIT;` + verified `PRAGMA wal_checkpoint(TRUNCATE)`), set `report.physical_scrub_pending = false`.
      - On live-peer contention (`SqlitexError::Busy` / `Locked`): leave durable `pending = 1` on disk, run `PRAGMA wal_checkpoint(PASSIVE)` on a normal `mp_wal` handle, and set `report.physical_scrub_pending = true`.
- **Caller-visible reporting contract**:
  - `crates/core/noko-retention/src/executor.rs`: add `pub physical_scrub_pending: bool` (default `false`) to `RetentionReport`.
  - `crates/core/noko-retention/src/report.rs`:
    - Update `space()` to open via `noko_sqlitex::turso::Database::open(..., OpenMode::StrictReadOnly, ...)`.
    - Add `#[serde(default, skip_serializing_if = "is_false")] pub physical_scrub_pending: bool` (with local helper `fn is_false(v: &bool) -> bool { !*v }`) to `CategoryReport` (initialized `false` in `CategoryReport::inactive`), so clean JSON snapshots stay unchanged while deferred scrubs serialize `"physicalScrubPending": true`.
    - Add `ReclamationReport::observe_with_scrub_pending(database: &Path, file_bytes_before: u64, vacuum_ran: bool, physical_scrub_pending: bool) -> Self` (keeping `ReclamationReport::observe` calling it with `false` for compatibility) setting `report.warning = Some("physical scrub pending: close live peers and run quiescent retention or `noko storage compact --apply`".into())` ONLY when `physical_scrub_pending == true` (leaving `warning = None` when `pending == 0` and clean).
  - `src/commands/maintenance/gc/runtime.rs`:
    - `add` (line 424): `total.physical_scrub_pending |= next.physical_scrub_pending;`.
    - `category` (line 309): `value.physical_scrub_pending = report.physical_scrub_pending;`.
    - `legacy` (line 441): preserve all existing camelCase keys and include `"physicalScrubPending": true` when `r.physical_scrub_pending` is true.
    - Line 300: compute `physical_scrub_pending = outcome.results.as_ref().is_some_and(|r| r.physical_scrub_pending) || outcome.messages.as_ref().is_some_and(|r| r.physical_scrub_pending)` and pass to `ReclamationReport::observe_with_scrub_pending`.

### 3.4 Downstream Cluster Callers, Root `tests/`, & Cross-Wave Legacy Preservation
- Update `crates/services/noko-adapter`, `crates/services/noko-graphql`, `crates/services/noko-server`, `crates/core/noko-runner/{src/runner/execution/tests/riela_resume.rs,tests/{fanout_external,rerun_review_findings,route_publication}.rs}`, `crates/tooling/noko-formal-harness` (`storediff/*`, `adapters/core/{nested_fanout,session_store}.rs`, `adapters/runtime/*`, `tests/{interop_session,session_migration,storediff_session}.rs`), root `src/` session/work/specialist/gc/prune callers, and root `tests/` session-DB integration tests to use `noko_sqlitex::turso::*` / updated `noko-store-sqlite::Tx` / `noko-specialist::*_tx`.
- **Cross-wave single-engine preservation**:
  - `src/composition/instances/tui_snapshot.rs` (lines 51–56 & test line 152): switch from `noko_store_sqlite::Connection::open` to legacy SQLite `noko_sqlitex::Database::open(&path, OpenMode::StrictReadOnly, ...)` (stays SQLite-on-SQLite with `noko-tasks` until `d41-06`).
  - `tests/serve_autonomy_e2e.rs` (lines 373 & 465 opening live `tasks.sqlite`): switch from `noko_store_sqlite::Connection::open` to legacy SQLite `noko_sqlitex::Database::open(&root.join("tasks.sqlite"), OpenMode::ReadWriteExisting, ...)` until `d41-06`.
  - `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs` (lines 340, 461, 477, 527): switch from `noko_store_sqlite::Connection::open` to legacy SQLite `noko_sqlitex::Database::open(&path, OpenMode::ReadWriteCreate, ...)` until `d41-08`.

## 4. Key Pitfalls & What Not To Do

- Do NOT use `std::ops::Not::is_false` in serde attributes (does not exist in `std`); use a local `fn is_false(v: &bool) -> bool { !*v }`.
- Do NOT leave `noko-formal-harness` `interop_session`, `session_migration`, or `storediff_session` expecting SQLite rollback-journal sidecar behavior; align to greenfield Turso WAL + `-tshm` pinning.
- Do NOT use `execute` for `PRAGMA wal_checkpoint(TRUNCATE)` — query and assert `(busy == 0 && log == checkpointed && wal_len == 0)`.
- Do NOT break `src/commands/tui/busy_turn_test.rs`, `src/composition/serve/control.rs`, or `src/composition/serve/control_transport_tests.rs` (`noko_orchestrator::db::open` remains legacy SQLite until `d41-07`).

## 5. Test Cases

- `noko-store-sqlite`:
  - Existing 49-file test suite (including gen-15 workflows catalog DDL, partial index, `CHECK` constraints, fanout, pure-RAM `PinnedInspection`) passes on Turso with zero `/tmp/noko-schema-*` files created.
  - Session-store crash recovery: child `abort()` mid-`BEGIN IMMEDIATE` rolls back; uncheckpointed WAL recovers all committed rows; interrupted open recovers cleanly (`integrity_check = ok`).
  - Multi-process contention: concurrent `BEGIN IMMEDIATE` (`busy_timeout=0` -> `Busy`; `busy_timeout=5s` waits & commits).
  - Read-only inspection: live main + non-empty `-wal` SHA-256 unchanged, zero `-tshm`/`-shm` created, succeeds in `0500` dir, zero staging files in `TMPDIR` while held or after child `abort()`.
  - Compaction: exclusive `vacuum` shrinks file + `wal_len == 0`; live peer causes fail-closed `"database is in use"` error.
- `noko-retention` (`--test executor_messages` and results tests):
  - **Positive quiescent scrub (results & all 3 messages routes)**: deleting inline and overflow sentinel payloads across ordinary-family, orphan, and tombstone-recovery routes leaves zero sentinel bytes in main DB and `-wal` when quiescent (`pending == 0`, `physical_scrub_pending == false`, `ReclamationReport::warning.is_none()`), INCLUDING while a read-only `MemoryReadSnapshot` reader is held open or after it aborts (zero staging files in `TMPDIR`).
  - **Positive contention & deferred zero-deletion recovery**: under live-peer writable contention, messages-only retention preserves durable `session_retention_scrub_state.pending == 1`, surfaces `physical_scrub_pending == true` across `RetentionReport`, `CategoryReport`, and `ReclamationReport::warning`, and a subsequent quiescent messages-only apply with **zero new deletions** completes the deferred scrub, clears `pending = 0`, sets `physical_scrub_pending == false`, and erases all sentinel bytes from main and `-wal`.
  - **Negative clear-marker contended-WAL test (`D41-RETENTION-SCRUB-STATE`)**: after a completed quiescent scrub (`pending == 0`), a live peer commits an ordinary non-deletion write into `-wal` (`wal_len > 0`) while holding the store open, then messages-only retention runs with zero eligible deletions -> assert `physical_scrub_pending == false`, `CategoryReport::physical_scrub_pending == false`, and `ReclamationReport::warning.is_none()`.
  - **Dry-run non-mutation**: `dry_run == true` on both results and messages leaves main DB and `-wal` byte-identical (never creating `session_retention_scrub_state` or running `VACUUM`).
- `noko-work`, `noko-specialist`, `noko-adapter`, `noko-graphql`, `noko-server`, `noko-formal-harness`: existing suites pass on Turso.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked -p noko -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention -p noko-adapter -p noko-graphql -p noko-server -p noko-formal-harness -p noko-runner --all-targets` -> exit `0`.
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-retention --test executor_messages` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention` -> exit `0`.
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-adapter -p noko-graphql -p noko-server` -> exit `0`.
5. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-formal-harness -E 'test(storediff) | test(interop_session) | test(session_migration)'` -> exit `0`.
6. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-runner -E 'test(fanout_external) | test(rerun_review_findings) | test(route_publication) | test(riela_resume)'` -> exit `0`.
7. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko -E 'test(cli_gc) | test(cli_run_overrides) | test(cli_bundle_container_command) | test(cli_d39_db_workflows_and_packages) | test(cli_serve_monitor) | test(run_direct) | test(serve_autonomy_e2e)'` -> exit `0`.
8. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention -p noko-adapter -p noko-graphql -p noko-server -p noko-formal-harness -p noko-runner --all-targets -- -D warnings` -> exit `0`.
9. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko -p noko-store-sqlite -p noko-work -p noko-specialist -p noko-retention -p noko-adapter -p noko-graphql -p noko-server -p noko-formal-harness -p noko-runner -- --check` -> exit `0`.

## 7. Completion Criteria

- [x] `noko-store-sqlite`, `noko-work`, `noko-specialist`, `noko-retention`, `noko-adapter`, `noko-graphql`, `noko-server`, `noko-formal-harness` (`storediff`/session), `noko-runner` tests, and session/work/specialist `src/` and root `tests/` callers migrated to `noko_sqlitex::turso::*`.
- [x] `noko-store-sqlite` read-only inspection uses single-copy pure-RAM `PinnedInspection` -> `Database::open_memory_readonly_snapshot` with zero named disk staging files.
- [x] `noko-retention` physical scrubbing covers results AND all 3 messages routes with `finalize_physical_scrub`, strict `pending == 1` vs `pending == 0` ordinary-WAL separation, caller-visible `physical_scrub_pending` / `ReclamationReport::warning` propagation, and all 4 `executor_messages` tests passing.
- [x] `tui_snapshot.rs`, `tests/serve_autonomy_e2e.rs:373,465`, and `webhooky_security.rs` temporarily repointed to legacy SQLite `noko_sqlitex::Database` (single engine per live file preserved).
- [x] Every touched file is `< 1000` lines; all verification commands exit `0`; progress log updated.

## Amendment 2026-12-14 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) blocked in Step 6 because §6 required `CARGO_TARGET_DIR=target/d41-01`, whereas Step 6 fanout instructions prohibit overriding `CARGO_TARGET_DIR` and defer shared build-output mutations to serial verification.
- **Decision**:
  1. Remove `CARGO_TARGET_DIR=target/d41-*` from every Cargo verification command across all 13 pending D41 plans. NEVER override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`).
  2. Replace `target/d41-*` in `writePaths` and `artifactRoots` with Cargo's exact default output paths inside `target/`: `["target"]` (excluding live Riela logs under `target/TURSO`).
  3. Order all 13 pending D41 plans serially via `dependsOn` (`d41-01` -> `d41-02` -> `d41-03` -> `d41-04` -> `d41-05` -> `d41-06` -> `d41-07` -> `d41-08` -> `d41-09` -> `d41-10a` -> `d41-10b` -> `d41-10c` -> `d41-11`) so every plan executes in a single-plan serial wave with exclusive ownership of Cargo's default output paths and zero same-level write clashes.
- **Verification**: Run every §6 Cargo command verbatim with `--offline` (and `--locked` where specified), `env RUSTC_WRAPPER=` (`sccache` disabled), symlink-free `REAL_TMP`, and NO `CARGO_TARGET_DIR` override.


### Linux-only verification (architect amendment 2026-12-14)

The host is macOS (APFS rejects non-UTF-8 file names), so Linux-only regressions such as the non-UTF-8 file name test cannot run natively. Use this path instead; it does not need cargo inside a container:

1. Cross-lint: `mise exec -- env RUSTC_WRAPPER= CC_aarch64_unknown_linux_gnu=target/zig-cross/cc-aarch64-linux AR_aarch64_unknown_linux_gnu=target/zig-cross/ar-aarch64-linux cargo clippy --offline --target aarch64-unknown-linux-gnu -p <crate> --all-targets -- -D warnings`
2. Run on Linux: `target/zig-cross/run-linux-tests.sh -p <crate> --test <test-target> [-- <test filter>]`. It cross-builds the test binary with zig and runs it in an `ubuntu:24.04` container on the local colima VM (no network).
3. If the container runtime is unreachable from the implementation sandbox, do not block. Complete step 1 plus `cargo test --no-run` for the Linux target, record the exact `run-linux-tests.sh` command in the progress log as pending, and finish the plan. The architect runs it after the wave and records the result.

Both wrapper scripts live in the regenerable `target/zig-cross/` directory and are not committed. The architect verified this path on 2026-12-14 with `run-linux-tests.sh -p noko-fsafe --test shared_wal_lock` (1 passed).

## Implementer notes 2026-12-14

Where the plan met real facade or Turso behaviour, these fail-closed decisions were taken:

1. **Riela generation-13 stores are refused.** Turso 0.8.4 cannot parse `GENERATED ALWAYS AS (...) STORED` columns (or indexed `WITHOUT ROWID` tables), so the captured Riela schemas cannot be materialized or loaded. Store admission of such a file returns an error naming the generated-column limitation, without migrating or writing anything. The tests were rewritten as refusal tests instead of migration tests:
   - `noko-store-sqlite/tests/riela_gen13.rs`
   - `noko-runner` `riela_resume` (a real `sqlite3`-built capture now fails at `schema::open`; the file bytes are unchanged and nothing is dispatched)
   - `noko-formal-harness/tests/interop_session.rs` (the capture is refused and SD-2 replay stays `Err`)

   The Riela import branch in `schema/migrate.rs` still compiles but cannot be reached under Turso. Removing it is left to the owner.
2. **`WITHOUT ROWID` was dropped** from the gen-15 workflow catalog DDL (`workflows/schema.rs`, `workflows/ephemeral.rs`), because Turso rejects it. Primary keys and uniqueness are unchanged.
3. **Compound `SELECT` inside `EXISTS` is rewritten as `EXISTS(...) OR EXISTS(...)`** (`payload.rs`, `noko-work` `report/suspension.rs`). Turso rejects compound selects in WHERE subqueries. The result is semantically identical.
4. **A hot rollback `-journal` fails closed.** A non-empty `-journal` next to a session store is refused before any capture, and no staging file is written. Turso has no rollback-journal recovery.
5. **`-shm` and `-tshm` are pinned by lstat identity only and never opened.** `PinnedInspection` has five entries: `[main, -wal, -shm, -journal, -tshm]`. Shared-memory rewrites or growth by a live peer are not treated as mutations; replacement or a symlink is.
6. **In-process liveness registry (`schema/live.rs`).** POSIX fcntl locks are per process, so closing any descriptor on a live inode drops that process's locks.
   - Every store-admitted writable `Database` is registered by `(dev, ino)` under a global admission mutex.
   - Lock order is the per-root schema flock first, then the admission mutex.
   - Read-only inspection of a live inode attaches through the facade's live `query_only` view instead of pinning content descriptors.
   - `compact::open_exclusive` refuses a registered inode with `Locked`.
   - New public opener `schema::open_live_writable(path)`, for maintenance callers such as retention and fixtures that must not bypass the registry.

   Residual risk: a facade `Database` opened on a session store outside these openers (raw test writers, other crates) is invisible to the registry.
7. **`vacuum(path, allow_live_vacuum)` never bypasses the exclusive lock.** `allow_live_vacuum == true` is still fail-closed with "vacuum refused: database is in use". This applies to both in-process (registry) and cross-process peers.
8. **`ReadOnlyDatabase::transaction()` was added**, replacing rusqlite's `unchecked_transaction` for read-only snapshot callers (`noko-work` `request.rs`).
9. **The old delete-mode header recheck was removed.** Turso stores are always WAL, and identity plus content is pinned by `PinnedInspection`.
10. **`noko-specialist` test fixtures open through `noko_store_sqlite::schema::open`** in a private tempdir, because the crate has no `tokio-util` dependency to build a facade `CancellationToken`. Cargo manifests were not touched.
11. **Turso enforces foreign keys immediately.** `PRAGMA defer_foreign_keys` is silently ignored. The `storediff::work` fixture that re-keyed a task now does insert, re-point, delete.
12. **Turso adds internal tables for `AUTOINCREMENT`** (`__turso_internal_seq_*`). Table-dropping replay loops (`storediff/migration.rs`, `interop_session`) skip them.
13. **Turso error text is prefixed** (for example `Turso driver error: reject`). The formal `RemoteReport` adapter accepts the prefixed trigger message.
14. **Turso leaves `-wal` and `-tshm` files on disk after close.**
    - Tests that asserted the WAL was absent now compare WAL bytes (or the directory listing) before and after.
    - The `-tshm` bytes are excluded from file comparisons.
15. **Retention scrub marking.**
    - Messages routes mark `pending = 1` only when the transaction removed at least one row.
    - Results families always mark, because tombstones and payload deletion commit together.
    - `finalize_physical_scrub` treats the durable marker as authoritative and also completes scrubs deferred by earlier contended runs.
    - Turso ignores `PRAGMA secure_delete` and cannot run `incremental_vacuum`, so both were removed.
    - Retention write handles go through `schema::open_live_writable`.
16. **Cross-wave files repointed to the legacy engine** (single engine per live file):
    - `src/composition/instances/tui_snapshot.rs`: `StrictReadOnly`, plus a `ReadWriteExisting` test fixture.
    - `tests/serve_autonomy_e2e.rs`: `ReadWriteExisting`, both sites.
    - `webhooky_security.rs`: `ReadWriteCreate`.
17. **Store transactions probe the schema after `BEGIN`.** Turso fails a statement inside an explicit transaction with `SchemaChanged` when another process (for example `noko serve`) changed the schema. The `SqliteStore::transaction` and `immediate_transaction` closures are `FnOnce` and cannot be re-run. The store therefore:
    - probes `sqlite_schema` right after `BEGIN`;
    - on a stale schema, rolls back the empty transaction, reparses in autocommit, and retries `BEGIN` (at most 3 times).

    The probe also pins the read snapshot. A schema change while the closure runs still fails closed.
18. **The Riela refusal is typed, and the operator message changed.** The retention `store_layout` maps the engine's generated-column refusal to `RielaGeneration13`. The message no longer suggests the in-place migration, which is now impossible. `cli_gc_envelope::riela_store_with_private_permissions_can_be_migrated` became `..._is_refused_without_migration`.

## Progress Log

- 2026-12-13: Plan authored and amended (round 1 `target/d41-03`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): replaced on-disk `StagedCopy` with single-copy pure-RAM `PinnedInspection` -> `Database::open_memory_readonly_snapshot`, specified complete `noko-retention` §5.4 results + all-3-messages-routes scrubbing, `D41-RETENTION-SCRUB-STATE` strict clear-marker separation, `CategoryReport`/`ReclamationReport`/`gc/runtime.rs` reporting, added `session_store.rs` and `storediff_session.rs` to `writePaths`, added explicit `--test executor_messages` gate, and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-03`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-01-foundation-sqlitex-turso", "d41-02-memory-turso"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.

- 2026-12-14 (implementation, d41-03): Migrated the session-store cluster to `noko_sqlitex::turso`. Deviations and residual risks are in "Implementer notes 2026-12-14" above.
  - Store:
    - Pure-RAM `PinnedInspection` (5 entries).
    - Liveness registry `schema/live.rs`.
    - `schema/migrate.rs`.
    - `schema::open_live_writable`.
    - `SqliteStore` transactions probe the schema after `BEGIN` and retry when it is stale. This fixes cross-process `SchemaChanged` under `noko serve`.
    - New `tests/turso_guarantees.rs`: crash recovery, multi-process contention, read-only inspection in a 0500 directory, compaction.
  - Retention:
    - New `src/scrub.rs` (`mark_pending`, `read_pending`, `finalize_physical_scrub`), wired into results and all three message routes.
    - `physical_scrub_pending` added to `RetentionReport`, `CategoryReport` and `ReclamationReport::observe_with_scrub_pending`. Root `gc/runtime.rs` propagates it through `add`, `category`, `legacy` and the reclamation report.
    - Four scrub tests in `tests/executor_messages/scrub.rs`.
    - Riela stores now map to the typed refusal.
  - Callers: noko-work, noko-specialist, noko-runner, noko-adapter (`builtin_kv` lock fixture now holds the lock through the Turso facade), noko-graphql, noko-server, noko-formal-harness, root `src/` and `tests/`.
  - Cross-wave files repointed to legacy `noko_sqlitex::Database`:
    - `tui_snapshot.rs`
    - `serve_autonomy_e2e.rs`, both sites
    - `webhooky_security.rs`
  - Verification (macOS):
    - §6.1: `cargo check --all-targets` passes for all 10 crates.
    - §6.2: executor_messages, 9 passed.
    - §6.3: store 214, work, specialist and retention 54 passed. Store plus all dependents were rerun after the transaction change: 1483 passed, 4 skipped.
    - §6.4: noko-adapter, noko-graphql (269) and noko-server (464, 3 skipped) passed.
    - §6.5: noko-formal-harness passed in full, including `tier1`.
    - §6.6: noko-runner targets passed.
    - §6.7: the root filtered set passed, 117 tests including `cli_gc*`, `cli_run_overrides`, `cli_bundle_container_command`, `cli_d39*`, `cli_serve_monitor`, `run_direct`, `serve_autonomy_e2e`, `tui_snapshot`, `busy_turn` and `serve::control`. The last fixes were re-verified by rerunning the failing binaries.
    - §6.8: clippy `-D warnings` is clean.
    - §6.9: fmt `--check` is clean.
    - Every touched file is under 1000 lines, and no Cargo manifests changed.
  - Linux:
    - aarch64 cross-clippy `-D warnings` is clean for noko-store-sqlite and noko-retention.
    - `run-linux-tests.sh -p noko-store-sqlite --test turso_guarantees`: 5 passed.
    - `run-linux-tests.sh -p noko-retention --test executor_messages`: 9 passed.


**Architect ruling 2026-12-14**:
- Accepted the 18 implementer notes.
- Refusing Riela generation-13 stores is accepted for now, with the new operator message. Turso 0.8.4 cannot load their stored generated columns. This drops in-place Riela store import and is surfaced to the owner as a behaviour change.
- The unreachable Riela import branch in `schema/migrate.rs` is removed in d41-10a, unless the owner asks to keep import support through an offline converter.
- `src/commands/mesh.rs` `unchecked_transaction` on noko-tasks stores is handed to d41-06.
