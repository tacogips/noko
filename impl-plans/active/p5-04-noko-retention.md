# IMPL-05 Wave 3: Phase 4 Independent Retention & Garbage Collection (`crates/core/noko-retention`)

**Plan ID**: `p5-04-noko-retention`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p5-dirtxn-retention.md` (T4)
**Depends On**: `p5-01-workspace-scaffolds-archtest`, `p5-02-noko-fsafe-ops`
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md` (§§1.2–1.3, 4.1–4.4, 7.3, 9.1 `D21-W6-08`, 10.1 `IMPL-05-DR-04`, `IMPL-05-DR-05`, `IMPL-05-DR-06`); `formal/NokoSpec/Runtime/RetentionPolicy.lean`

---

## 1. Intent, Context, and Ownership

Implement the Phase 4 independent **Retention and Garbage Collection** crate (`crates/core/noko-retention`) directly over Layer 0 Foundation (`noko-fsafe`, `noko-flock`, `noko-sqlitex`, `noko-procrun`, `noko-clock`) and Phase 4 consumer-side traits with **ZERO dependency on any Phase 5 crate**:

1. Retention configuration discovery and effective policy resolution (`~/.noko/config.json`, `<project>/.noko/config.json`, `.riela` fallback, injected `EnvMap` `NOKO_RETENTION`/`NOKO_RETENTION_AUTOMATIC` with `RIELA_*` fallback, fail-closed `RemovedKey` on `"gc"` or `*_GC_RETENTION_DAYS`).
2. Exclusive per-session execution lock protocol (`SessionExecutionLockRegistry`: `LOCK_EX | LOCK_NB`, `(dev, ino)` verification up to 8 retries, retired-tombstone blocking for normal callers and ID reservation, verified `cleanup_pending = 1` bypass exclusively for resumed pending cleanup).
3. Durable SQLite tombstone write-fence trigger installer (`ensure_session_retention_triggers`) using `PRAGMA table_info(<table>)` column introspection — fencing **ALL THREE** live `workflow_runtime_snapshots` lineage columns (`session_id`, `root_session_id`, and non-null `parent_session_id`) at BOTH `cleanup_pending = 1` and `cleanup_pending = 0`, while preserving legacy `workflow_execution_id` and `reservation_json` schemas without referencing absent columns (`IMPL-05-DR-04`).
4. Whole-family terminal session retention planner (9 protection classes) and transactional tombstone-backed executor (`BeforeTransaction`/`BeforeSecondaryCleanup`/`BeforeFinalCompaction` crash recovery, `BotRuntimeRowDeleter` & `SessionFamilyDeleter` seams).
5. Log retention planner (`LOG_GRACE_INTERVAL = 24h`) and executor with exact 5-field `noko_fsafe::StatInfo` revalidation (`kind == Regular`, `dev`, `ino`, `size`, `mtime_ns`).
6. Symlink-safe fail-closed data garbage collector (`Collector`: aged workflow-history snapshots, event receipts, terminal/orphan handovers, and local git handover refs; unreadable descendant directory returns `false` per `D21-W6-08`; never removes session payloads).

### Write Ownership

- **writePaths**: `crates/core/noko-retention/src`, `crates/core/noko-retention/tests`, `impl-plans/active/p5-04-noko-retention.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT import `noko-work`, `noko-dirtxn`, `noko-registry`, `noko-pkg`, or any Layer 3/5 plugin crate.
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/core/noko-retention/Cargo.toml`, `crates/core/noko-store-sqlite/`, `AGENTS.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT call `std::env::var`, `SystemTime::now()`, `Utc::now()`, or shell commands (`sh -c`) in `src/`; inject `EnvMap`, `Arc<dyn Clock>`, and `ProcessRunner`.
- Do NOT hardcode legacy-only column names (`NEW.workflow_execution_id` or `NEW.reservation_json`) in triggers without checking `PRAGMA table_info`, and NEVER omit `root_session_id` or `parent_session_id` when present on `workflow_runtime_snapshots` (`IMPL-05-DR-04`).
- Do NOT return `true` from `descendants_are_older` when listing any descendant fails (`D21-W6-08`).
- Do NOT delete logs using only `(dev, ino)` equality; MUST revalidate all 5 fields (`kind`, `dev`, `ino`, `size`, `mtime_ns`).
- Do NOT exceed 1,000 lines in any `.rs` file; keep `[lints] workspace = true` (`unsafe_code = "forbid"`).

---

## 2. Repository Patterns to Follow

- `noko-fsafe` additive `Root::stat_at -> StatInfo`, `unlink_at`, `names_at`, `remove_sealed_tree`: `crates/foundation/noko-fsafe/src/ops.rs`.
- `noko-flock` non-blocking exclusive lock: `crates/foundation/noko-flock/src/lib.rs:{LockFile, LockMode}`.
- Live gen-13 SQLite schema (for dev-dependency integration tests): `crates/core/noko-store-sqlite/src/session.rs:SCHEMA`, `crates/core/noko-store-sqlite/src/journal.rs:SCHEMA`.
- Formal specification: `formal/NokoSpec/Runtime/RetentionPolicy.lean`.

---

## 3. Deliverables and Contracts

### 3.1 Config, Policy, Locks, and Triggers (`src/{lib.rs,error.rs,config.rs,exec_lock.rs,triggers.rs}`)
- `config.rs`: `EnvMap = BTreeMap<String, String>`, `RetentionConfig`, `CategoryPolicy`, `DefinitionRetention`, `EffectiveRetentionPolicy`, `load_effective_policy(home, project, env)`. Fails closed on conflicting distinct non-empty `NOKO_*` vs `RIELA_*`, top-level `"gc"` key, or `*_GC_RETENTION_DAYS` (`RetentionError::RemovedKey`), and out-of-range bounds (`min_interval_minutes: 1..=10_080`, `max_age_days: 1..=36_500`, `max_total_bytes: 1..=1<<50`, `keep_versions: 0..=10_000`, `keep_workflow_ids` on `results` only). Defaults: `automatic = true`, `min_interval_minutes = 60`, `results = 30d`, `logs = 30d`, `messages = NotConfigured`.
- `exec_lock.rs`: `SessionExecutionLockRegistry` managing `<runtime_store_root>/execution-locks/<session_id>.lock` via pinned `locks_root.open_lock_file(&lock_name, 0o600)` -> `LockFile::from_file(file.try_clone()?)` -> `try_lock(LockMode::Exclusive)` -> verifying `opened_info.identity == locks_root.stat_at(&lock_name)?.info.identity` (retrying up to 8 times on concurrent unlink; unlocking and dropping both handles on release). `acquire(session_id, opts)` checks tombstones via `OpenMode::StrictReadOnly` when `allow_retired == false` (blocking BOTH `cleanup_pending = 1` and `0` with `RetiredSession` / `MessagesRetired`). `allow_retired == true` is internal/restricted to verified `cleanup_pending = 1` tombstones with matching `(artifact_root, memory_root)`.
- `triggers.rs`: `ensure_session_retention_tables(conn)` (creates `session_retention_tombstones` and `session_message_retention_tombstones` if absent) and `ensure_session_retention_triggers(conn)` inspecting `PRAGMA table_info(<table>)` for each of the 8 session tables + 2 message tables:
  - `workflow_runtime_snapshots`: builds exact `WHERE` predicate over ALL present identity columns from `{session_id | workflow_execution_id}` plus `root_session_id` (when present) and `parent_session_id` (when present, guarded by `NEW.parent_session_id IS NOT NULL`). On live `noko-store-sqlite`: `EXISTS(SELECT 1 FROM session_retention_tombstones WHERE session_id = NEW.session_id OR session_id = NEW.root_session_id OR (NEW.parent_session_id IS NOT NULL AND session_id = NEW.parent_session_id))`. On legacy `workflow_execution_id`-only table: references ONLY `NEW.workflow_execution_id`.
  - `workflow_runtime_executions`: `NEW.session_id` (or `NEW.workflow_execution_id`) AND `NEW.root_session_id` (when present).
  - `workflow_nested_invocations`: BOTH `NEW.parent_session_id` and `NEW.child_session_id` when those columns exist, else BOTH `json_extract(NEW.reservation_json, '$.parentSessionId')` and `json_extract(NEW.reservation_json, '$.childSnapshot.session.sessionId')`.
  - Remaining tables (`cli_workflow_sessions`, `workflow_messages`, `workflow_message_payload_index`, `workflow_runtime_payloads`, `workflow_runtime_payload_refs`) bound when present, skipped cleanly when absent. Installs both `BEFORE INSERT` and `BEFORE UPDATE` triggers with `RAISE(ABORT, 'session payloads expired under terminal retention')` / `'workflow messages expired under retention'`.

### 3.2 Terminal Session-Family Planner & Executor (`src/{family.rs,plan.rs,executor.rs}`)
- `family.rs` & `plan.rs`: Connected components over `(parent_id, root_id)`, all 9 `ProtectionReason` variants (`KeptWorkflow`, `UnresolvedLineage`, `RootOutsideScope`, `NonterminalOrConflictingStatus`, `UnknownOrFutureTimestamp`, `ActiveLease`, `ActiveWorkTask`, `PendingHandover`, `Pinned(String)`), checked byte sums, oldest-first `(updated_at ASC, root_id ASC)` selection bounded by `family_limit`.
- `executor.rs`: Consumer-side traits `SessionFamilyDeleter`, `BotRuntimeRowDeleter`, `TaskStateReader`, injectable `RetentionFaultHook` (`BeforeTransaction`, `BeforeSecondaryCleanup`, `BeforeFinalCompaction`), strictly read-only `dry_run = true`, `ForeignDatabase` guard, ordered live execution: (1) resume `cleanup_pending = 1` tombstones FIRST under exclusive lock (`pendingRootsMismatch` / `executionLocked` skips), (2) lock all family members exclusively, (3) single `BEGIN IMMEDIATE` transaction (`PRAGMA secure_delete = ON`, triggers installed) revalidating membership + all 9 protections (`changedDuringAdmission` abort), inserting `cleanup_pending = 1` tombstones, running `BotRuntimeRowDeleter` then `SessionFamilyDeleter` on the same transaction, (4) pinned secondary artifact/memory cleanup (`secondaryOwnershipChanged` skip) + finalizing `cleanup_pending = 0, payload_bytes = 0`, (5) orphan lock sweep + compaction; `cap_achieved` iff `remaining_bytes <= max_bytes && pending_cleanup_count == 0`.

### 3.3 Log Retention & Symlink-Safe Data GC (`src/{logplan.rs,log_executor.rs,gc.rs,gc_aged.rs,gc_handover.rs,gc_refs.rs}`)
- `logplan.rs` & `log_executor.rs`: Classifies `LogEntryKind::{Regular, Symlink, Directory, Other}` via `noko_fsafe::Root::stat_at`, protects symlinks/dirs/other/hidden/recent (`now - modified_at < 86_400s`), revalidates ALL 5 `StatInfo` fields (`kind == Regular`, `dev`, `ino`, `size`, `mtime_ns`) immediately before `Root::unlink_at`, aborting as `changedDuringAdmission` on any mismatch.
- `gc.rs`, `gc_aged.rs`, `gc_handover.rs`, `gc_refs.rs`: `GCScope::{User, Project, All}` over `.noko` + existing `.riela` via `noko_fsafe::Root` (`O_NOFOLLOW`), aged snapshots & event receipts (`descendants_are_older` returns `false` on any listing/stat failure per `D21-W6-08`), terminal/orphan handovers (missing/corrupt DB skips all; live in EITHER `.noko` or `.riela` protects), local git handover refs (`refs/noko/handovers/*`, `refs/riela/handovers/*`) via argv-only `noko-procrun` (10s timeout), guaranteeing `report.removed_session_count == 0`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Open `<session_id>.lock` strictly via `locks_root.open_lock_file(&lock_name, 0o600)` paired with `LockFile::from_file(file.try_clone()?)` and verify `opened_info.identity == locks_root.stat_at(&lock_name)?.info.identity` under the held lock (retrying up to 8 times on concurrent unlink) — NEVER bypass `noko-fsafe` with raw `std::fs::OpenOptions` or `rustix`.
  - `session::save` writes `workflow_runtime_snapshots` BEFORE writing any `workflow_runtime_executions` rows; testing a zero-executions snapshot against retired `root_session_id` and `parent_session_id` is mandatory (`IMPL-05-DR-04`).
  - Always test triggers against BOTH `cleanup_pending = 1` AND `cleanup_pending = 0` so clearing `cleanup_pending` never weakens the durable fence.
  - Never mutate disk or create `-wal`/`-shm` files on `dry_run = true`.
- **Required test cases (`crates/core/noko-retention/tests/*.rs`, input -> expected)**:
  - **Live `noko-store-sqlite` trigger matrix (`IMPL-05-DR-04`)**:
    - On live gen-13 DDL (`workflow_runtime_snapshots`, `workflow_runtime_executions`, `workflow_nested_invocations`, etc.) at BOTH `cleanup_pending = 1` and `0`: `INSERT` and `UPDATE` with retired `session_id`, retired `root_session_id`, OR retired `parent_session_id` -> all abort; `noko-store-sqlite::session::save` with `executions: vec![]` referencing retired root or parent -> aborts at snapshot table; live root (`parent_session_id IS NULL`) and live child (`parent_session_id` live) -> succeed.
    - `workflow_nested_invocations` with `(parent=retired, child=live)` and `(parent=live, child=retired)` -> abort; `(live, live)` -> succeeds.
    - Legacy `workflow_execution_id`-only `workflow_runtime_snapshots` and legacy `reservation_json` `workflow_nested_invocations` -> install cleanly without absent-column errors and block retired IDs while allowing live rows; message-only tombstones fence `workflow_messages` + `workflow_message_payload_index`.
  - **Locks, admission drift, and crash restarts**:
    - Normal caller / ID generator locking retired session (`cleanup_pending = 1` or `0`) -> `RetiredSession`.
    - `BeforeTransaction`, `BeforeSecondaryCleanup`, `BeforeFinalCompaction` crash injections -> zero partial family deletion; restart resumes pending tombstones under exclusive lock; contended resumer -> `executionLocked`; root mismatch -> `pendingRootsMismatch`; family gaining child or lease before `BEGIN IMMEDIATE` -> `changedDuringAdmission`.
  - **Log 5-field stat revalidation**: in-place append preserving `(dev, ino)` while changing `size`/`mtime_ns` -> `changedDuringAdmission` (file preserved); symlink/hidden/within-24h files -> never selected.
  - **GC fail-closed (`D21-W6-08`)**: unreadable subdirectory inside aged snapshot (`0o000` mode in test, restored on drop) -> `descendants_are_older` returns `false`, preserved with diagnostic; symlinked root/task dir skipped; missing/corrupt task DB skips all handovers & git refs; task live in `.riela` while terminal in `.noko` -> protected; `removed_session_count == 0`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo fmt -p noko-retention -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-retention --all-targets --locked --offline -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-retention -p noko-store-sqlite --locked --offline`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked --offline`

### Completion Criteria
- [ ] `noko-retention` builds and tests independently with zero Phase 5 imports and every `.rs` file `< 1000` lines under `unsafe_code = "forbid"`
- [ ] All `RetentionPolicy.lean`, `D21-W6-08`, and `IMPL-05-DR-04` trigger/lock/crash/5-field-log/GC regressions pass
- [ ] All verification commands exit `0` and Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 3 independent `noko-retention` implementation plan.
**Notes**: Parallelizable with `p5-05-noko-dirtxn`.

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Revision — IMPL-05-PLAN-02)
**Tasks Completed**: Wired `exec_lock.rs` explicitly to `noko_fsafe::Root::open_lock_file` + `LockFile::from_file(file.try_clone()?)` + `stat_at` `(dev, ino)` verification.

### Session: 2026-11-29 (IMPL-05 Step 6 Partial Implementation)
**Progress**: Added initial configuration, lock, trigger, family planning, log retention and descendant-age modules with focused tests.
**Remaining**: Implement the transactional family executor, verified pending-cleanup lock bypass, full garbage collector, and complete live-schema, crash-restart and other required regressions. Completion criteria remain unchecked pending implementation and verification.

### Session: 2026-11-29 (IMPL-05 Step 6 Continuation 1)
**Progress**: Added verified pending cleanup locking and recovery, a transactional family admission seam, collector scope and handover/ref cleanup paths, and expanded live and legacy trigger tests.
**Remaining**: Complete executor orchestration, dry-run and message-only behavior, pinned secondary cleanup, lock sweeping and compaction; verify collector concurrency safety and complete the required fault and GC regressions. Completion criteria remain unchecked.

### Session: 2026-11-29 (IMPL-05 Step 6 Continuation 2)
**Progress**: Added results-retention orchestration, read-only dry run, bounded lock sweep and compaction, symlinked-ancestor rejection, and corrupt-database and local Git tests.
**Remaining**: Implement message-only retention, concrete pinned secondary cleanup and live store adapters; resolve collector and lock-sweep concurrency safety and complete the fault and recovery matrix. Completion criteria remain unchecked.
