# P5 Atomic Directory Transactions (`noko-registry::{pinfs,dirtxn}`) and P4 Independent Retention/GC (`noko-retention`) Implementation Plan

**Plan ID**: `p5-dirtxn-retention`
**Status**: Planning (Gated by Global D17 & D21 Prerequisite)
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md#1-crate-topology-dependency-dag-and-cross-cutting-invariants`, `#3-subsystem-2-atomic-directory-transactions-noko-registrypinfs-noko-registrydirtxn`, `#4-subsystem-3-retention-and-garbage-collection-cratescorenoko-retention`, `#72-formalnokospecruntimedirtxnatomicitylean`, `#73-formalnokospecruntimeretentionpolicylean`, `#8-phase-5-implementation-plan-partitioning-and-child-task-sizing`, `#10-inline-clarifications-baseline-reconciliations-and-residual-open-items`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Global D17/D21 Gate

This plan specifies two distinct, cleanly decoupled subsystems governed by `formal/NokoSpec/Runtime/DirTxnAtomicity.lean` and `formal/NokoSpec/Runtime/RetentionPolicy.lean`:

1. **Phase 5 Atomic Directory Transactions (`crates/core/noko-registry/src/{pinfs,dirtxn}/`)** — descriptor-pinned filesystem conventions, detached owner-only containers, change-set store, generation journal store, audit/preflight stores, authenticated `PinnedRecordCleanup`, staged verification, and the 8-phase crash-safe DirTxn engine (`D21-W6-10`).
2. **Phase 4 Independent Retention and Garbage Collection (`crates/core/noko-retention/`)** — retention config/effective policy, exclusive session execution locks, durable SQLite tombstone write-fence triggers, transactional whole-family terminal retention planner & executor, log retention planner & 5-field stat-revalidation executor, and symlink-safe fail-closed data GC (`D21-W6-08`).

**Critical Phase 4 Independence Rule**: `crates/core/noko-retention` builds and tests independently in Phase 4 directly over Layer 0 Foundation crates (`noko-fsafe`, `noko-flock`, `noko-sqlitex`, `noko-procrun`, `noko-clock`) and Phase 4 consumer-side traits (`SessionFamilyDeleter`, `BotRuntimeRowDeleter`, `TaskStateReader`), with **ZERO dependency on Phase 5 `noko-registry`**.

**Global D17 & D21 Production Start Gate**: Per `design-docs/specs/decisions.md` (`D17`, `D21`), **no Rust code or `Cargo.toml` edit in this plan executes during PLAN-WAVE-6**. Implementation begins only after Wave 6 Lean 4 specifications (`w6-lean-dirtxn-atomicity`, `w6-lean-retention-policy`) and Phase 0 Foundation prerequisites land.

### Additive Layer 0 `noko-fsafe` Consumer Contract (`W6-REC-02`, `W6-OPEN-01`)

To maintain `unsafe_code = "forbid"` and zero raw syscalls in both Phase 4 `noko-retention` and Phase 5 `noko-registry`/`noko-pkgmanager` without editing protected Wave 1 `p0-foundation-fs-flock.md` during Wave 6, Phase 0/4/5 integration supplies these additive `noko-fsafe::Root` methods (`FsafeOps` contract):
- `copy_tree(&self, src_rel: &str, dst_root: &Root, dst_rel: &str) -> Result<(), FsafeError>`
- `sync_tree(&self, rel: &str, mode: SyncMode) -> Result<(), FsafeError>` (regular files first, then directories bottom-up; `SyncMode::{StandardFsync, FullBarrier}` per `W6-OPEN-01`)
- `remove_sealed_tree(&self, rel: &str) -> Result<(), FsafeError>` (restores owner write/exec bits bottom-up as needed to unlink sealed `0444`/`0555` or `0400`/`0500` trees safely without following symlinks)
- `seal_execution_readonly(&self, rel: &str) -> Result<(), FsafeError>` (dirs `0500`, verified source regular files with `source_mode & 0o100 != 0` sealed `0500`, non-executable regular files sealed `0400`, stripping `0o7277` write/group/other/set-id/sticky bits; distinct from data-only `0444`/`0555` `seal_readonly`)
- `unlink_at(&self, rel: &str) -> Result<(), FsafeError>`, `mkdir_at(&self, rel: &str, mode: u32) -> Result<(), FsafeError>`, `rename_at(&self, from_rel: &str, to_rel: &str) -> Result<(), FsafeError>`, `stat_at(&self, rel: &str) -> Result<FileInfo, FsafeError>` (carrying `kind`, `dev`, `ino`, `mode`, `mtime_ns`, `size`), `names_at(&self, rel: &str) -> Result<Vec<String>, FsafeError>`, `standardize_path(&Path) -> Result<PathBuf, FsafeError>`, `realpath_longest_prefix(&Path) -> Result<PathBuf, FsafeError>`.

### Non-Goals and Pitfalls to Avoid

- NEVER import `noko-registry` from `noko-retention`.
- NEVER write a new generation journal phase transition out of terminal phases `Committed`, `Failed`, or `Recovered` (terminal journal absorption must hold strictly).
- NEVER unlink an unauthenticated `SidecarOnly` orphan marker (including `active.json.sha256`); unlink ONLY when `D_sidecar == sha256(canonical_json(expected_marker(J)))` matches **exactly one** authenticated terminal journal `J` for the locked target.
- NEVER reject a verified `Failed` journal solely because its exact derived `staging_path` still exists (crash between `write(Failed)` and `remove(staging)`).
- NEVER delete logs using only `(dev, ino)` equality; MUST revalidate all 5 attributes (`kind == Regular`, `device`, `inode`, `size`, `modified_at`).
- NEVER return `true` from `descendants_are_older` when a descendant directory cannot be listed (`D21-W6-08`); return `false` (fail-closed) and emit a diagnostic.
- NEVER check only a single `session_id` column across all SQLite retention trigger tables; enforce the exact per-table mapping including BOTH `parentSessionId` and `childSnapshot.session.sessionId` on `workflow_nested_invocations`.

---

## 2. Subtasks and Deliverable Specifications

### T1: `noko-registry::pinfs` — Descriptor-Pinned Registry Filesystem Adapter (Phase 5)
**Parallelizable**: Yes (depends on Phase 0 `noko-fsafe`/`noko-flock`)
**Files**: `crates/core/noko-registry/src/pinfs/{mod.rs,roots.rs,private_dir.rs,detached.rs,topology.rs}`

- `OpenAnchored(base, components, create, hooks)` and `OpenFromSlash(path, create, hooks)` over `noko-fsafe::Root`.
- `require_configured_path_identity()` `(dev, ino)` drift check and `read_within(path, root)`.
- `PrivateDir`: creates `.tmp-<lowercase-uuid>` (`0700`) under destination parent, runs `ValidateTopology` (`CanonicalDirectories`), seals (`0444`/`0555` + `sync_tree`), publishes exclusively via `rename_exclusive` + parent fsync; `Drop`/`close()` removes unpublished staging via `remove_sealed_tree`.
- `Detached`: wraps `noko_fsafe::Container` at `<resolved_tmpdir>/noko-temporary-snapshot-<uuid>/root` (`0700`, recognizing legacy `riela-temporary-snapshot-<uuid>/root`), validates effective UID and `0o077 == 0`, reads/writes canonical JSON + `<name>.sha256` sidecar (`<64-hex>\n`), preserves container when transaction marker exists or injected interruption occurred.

### T2: `noko-registry::dirtxn` — Generation Journal, Change-Set, Audit/Preflight Stores, Target Lock, and Authenticated `PinnedRecordCleanup` (Phase 5)
**Parallelizable**: No (depends on T1)
**Files**: `crates/core/noko-registry/src/dirtxn/{mod.rs,error.rs,boundary.rs,lock.rs,journal.rs,changeset.rs,audit.rs,preflight.rs,cleanup.rs}`

- **21 Fault-Injection Boundaries (`Boundary`)**: injected field hooks (never globals) covering payload-before-sidecar, record, active/stable markers, `live -> rollback`, `staging -> live`, audits, `Committed` journal write, and rollback/stable/active unlinks (including between `unlink(record)` and `unlink(sidecar)`). `InjectedInterruption` simulates `SIGKILL` without running cleanup handlers.
- **`TargetLock`**: exclusive `noko-flock` on `<realpath(tmp)>/noko-workflow-target-locks-<euid>/<sha256(ownership_root)>/target.lock` (`0700` dir, `0600` regular `O_NOFOLLOW`, 20 ms poll / 5 s timeout, retries `EINTR`, returns `DirTxnError::TargetLocked`).
- **`GenerationJournalStore`**: `<record_path>.generations/%08d-<phase>/{record.json, record.sha256}` (`0444`/`0555`, 1-based contiguous sequence). Enforces `validate_transition(prev, next)`: only `phase`, `verification` (only from `Preparing`), and monotonic `diagnostics` may change; terminal phases (`Committed`, `Failed`, `Recovered`) have zero outgoing transitions.
- **`ChangeSetStore`**: immutable `proposals/<id>/...` and `change-sets/<id>/...`, `publish_proposal` (`create|update|executableBit|delete` with `before` digest & `expectedAfterBundleDigest` verification), `finalize` (`Accepted` reviews only, 64-zero placeholder `finalizedDigest`).
- **`OperationAuditStore` & `PreflightAttemptStore`**: recovery-idempotent content equality, ID-sorted verification merge, `Attempted -> {Attempted, TransactionStarted, Failed}`.
- **`PinnedRecordCleanup`**: classifies `(record, record.sha256)` via single no-follow parent dir open into `MarkerState::{Absent, Complete, SidecarOnly(digest), RecordOnly, NonRegular}`:
  - Normal `read_canonical`: accepts ONLY `Complete` with valid SHA-256 sidecar; rejects `SidecarOnly`/`RecordOnly`/`NonRegular`.
  - Cleanup order: `unlink_at(record)` -> optional hook -> `unlink_at(sidecar)` -> `fsync(parent)`.
  - `remove_authenticated_terminal`: under target lock AFTER uniquely authenticating terminal journal `J`, matches `SidecarOnly(D_sidecar)` against `sha256(canonical_json(expected_marker(J)))` (`ActiveMarker { schemaVersion: 1, transactionId: J.tx_id }` for `active.json.sha256`; `StableMetadata(J)` for `<stable_marker>.sha256`) requiring **exactly one** matching terminal journal `J` (zero or >1 matches fail closed as `NoActionAmbiguous` without mutating disk).

### T3: `noko-registry::dirtxn` — 8-Phase Commit/Recovery Coordinator and Staged Verification (Phase 5)
**Parallelizable**: No (depends on T2)
**Files**: `crates/core/noko-registry/src/dirtxn/{verify.rs,coordinator.rs,recovery.rs}`

- **`StagedVerifier`**: copies staging into sibling `.noko-verify-<uuid>/<workflowId>/`, materializes shared-node dependencies, runs `workflow-validate` evidence, executes UTF-8-sorted `mock-scenario*.json` when required (`exit 0`, `completed`, zero unconsumed scripted responses), cleans up on every exit path.
- **8-Phase Commit Ordering**: `Preparing` -> `Prepared` -> `Committing` -> `LiveMoved` (`rename(live, rollback) + fsync(parent)`) -> `Published` (`rename(staging, live) + fsync(parent)`) -> `Committed` (audits persisted; durable commit point) -> post-commit cleanup (`rollback`, `StableMetadata`, `active.json`). Pre-commit failure writes `Failed`, removes `staging` + `fsync(parent)`, then cleans markers. Failures at/after `Committing` perform NO ad-hoc cleanup and defer to `recover()`.
- **Deterministic Crash Recovery (`decide_recovery`, `decide_detached_recovery`, `recover`)**:
  - Nonterminal scan: >1 nonterminal -> `NoActionAmbiguous`; 1 nonterminal -> validates `active.json` + `StableMetadata` + container `(dev, ino)` + `before` digest; `Published` rolls forward writing `Committed` (`live = after`), pre-publish rolls back writing `Failed`/`Recovered` (`live = before`).
  - Interrupted terminal cleanup (zero nonterminal records): discovers owning terminal journal via `Complete` `active.json`, OR digest-matched unique terminal journal for lone `active.json.sha256` (`SidecarOnly(D_sidecar)`), OR matching `StableMetadata`/derived `rollback`/`staging` path. Executes:
    1. `CleanupCommitted` (`phase = Committed`, `live == after`, `staging == absent`, removes verified `rollback` if present, clears markers, writes NO new generation).
    2. `CleanupFailed` (`phase = Failed`, `live == before`, `rollback == absent`, removes exact derived `staging_path` if present + `fsync(parent)`, clears markers, writes NO new generation).
    3. `CleanupRecovered` (`phase = Recovered`, `live == before`, `rollback == absent` AND `staging == absent`, clears markers, writes NO new generation).
  - Second `recover()` is a pure `NoOp`; unexplained corruption or unauthenticated orphan markers return `NoActionAmbiguous` mutating nothing.

### T4: Phase 4 Independent Retention and Garbage Collection (`crates/core/noko-retention`)
**Parallelizable**: Yes (independent Phase 4 crate; zero `noko-registry` dependency; depends only on Layer 0 Foundation + Phase 4 store traits)
**Files**: `crates/core/noko-retention/Cargo.toml`, `crates/core/noko-retention/src/{lib.rs,error.rs,config.rs,exec_lock.rs,triggers.rs,family.rs,plan.rs,executor.rs,logplan.rs,log_executor.rs,gc.rs,gc_aged.rs,gc_handover.rs,gc_refs.rs}`

- **Config & Policy (`config.rs`)**: `~/.noko/config.json` & `<project>/.noko/config.json` (`.riela` fallback), `NOKO_RETENTION`/`NOKO_RETENTION_AUTOMATIC` (`RIELA_*` fallback), fail-closed `RemovedKey` on `"gc"` or `NOKO_GC_RETENTION_DAYS`/`RIELA_GC_RETENTION_DAYS`, bounds (`min_interval_minutes: 1..=10_080`, `max_age_days: 1..=36_500`, `max_total_bytes: 1..=2^50`, `keep_versions: 0..=10_000`), defaults (`results = 30d`, `logs = 30d`, `messages = NotConfigured`).
- **Exclusive Session Execution Lock (`exec_lock.rs`)**: `SessionExecutionLockRegistry` over `<runtime_store_root>/execution-locks/<session_id>.lock` (`0600`, `O_CREAT | O_RDWR | O_CLOEXEC`, `noko-flock` `LOCK_EX | LOCK_NB`, `(dev, ino)` verification retrying up to 8 times). Normal callers (`allow_retired = false`) check `session_retention_tombstones` (and `session_message_retention_tombstones`) via `StrictReadOnly` SQLite lookup and fail closed with `RetiredSession`/`MessagesRetired` (for BOTH `cleanup_pending = 1` and `0`, fencing `LockReservingWorkflowRuntimeIDGenerator` too). Resumed cleanup (`allow_retired = true`) is permitted ONLY after verifying matching `cleanup_pending = 1` tombstone and `(artifact_root, memory_root)`.
- **Durable SQLite Write-Fence Triggers (`triggers.rs`)**: `ensure_session_retention_triggers` installs (`WHERE tableExists(table)`) `BEFORE INSERT` and `BEFORE UPDATE` triggers matching `riela/Sources/RielaCLI/SessionRetentionTombstones.swift`:
  - Against `session_retention_tombstones` (`RAISE(ABORT, 'session payloads expired under terminal retention')`): `workflow_runtime_snapshots` (`NEW.workflow_execution_id`), `cli_workflow_sessions` (`NEW.session_id`), `workflow_messages` (`NEW.workflow_execution_id`), `workflow_message_payload_index` (`NEW.workflow_execution_id`), `workflow_runtime_executions` (`NEW.workflow_execution_id` AND `NEW.root_session_id`), `workflow_runtime_payloads` (`NEW.root_session_id`), `workflow_runtime_payload_refs` (`NEW.root_session_id`), `workflow_nested_invocations` (**BOTH** `json_extract(NEW.reservation_json, '$.parentSessionId')` AND `json_extract(NEW.reservation_json, '$.childSnapshot.session.sessionId')`).
  - Against `session_message_retention_tombstones` (`RAISE(ABORT, 'workflow messages expired under retention')`): `workflow_messages` and `workflow_message_payload_index` (`NEW.workflow_execution_id`).
- **Terminal Session-Family Planner & Executor (`family.rs`, `plan.rs`, `executor.rs`)**:
  - Whole-family connected components over `parent_id`/`root_id`; 9 protection classes (`KeptWorkflow`, `UnresolvedLineage`, `RootOutsideScope`, `NonterminalOrConflictingStatus`, `UnknownOrFutureTimestamp`, `ActiveLease`, `ActiveWorkTask`, `PendingHandover`, `Pinned`); oldest-first `(updated_at ASC, root_id ASC)` selection bounded by `family_limit`.
  - Strict read-only `dry_run = true`; missing DB -> empty report; `ForeignDatabase` guard.
  - Live execution: (1) resume `cleanup_pending = 1` tombstones FIRST under exclusive lock (`allow_retired = true`; root mismatch -> `pendingRootsMismatch`; contention -> `executionLocked`), (2) acquire exclusive execution locks (`allow_retired = false`) for every family member, (3) inside ONE `BEGIN IMMEDIATE` transaction (`PRAGMA secure_delete = ON`, triggers installed) revalidate complete family membership + all 9 protections (`changedDuringAdmission` on drift/new protection), insert `session_retention_tombstones(..., cleanup_pending = 1)`, invoke `BotRuntimeRowDeleter::delete_runtime_rows` then `SessionFamilyDeleter::delete_family_tx` on the SAME transaction handle, (4) perform idempotent secondary artifact/memory cleanup under pinned `noko-fsafe::Root` (`secondaryOwnershipChanged` skip) while still holding exclusive locks, then clear `cleanup_pending = 0, payload_bytes = 0`, (5) `Finalize` sweeps orphan lock files (`LOCK_EX | LOCK_NB` + `(dev, ino)`) and compacts; `cap_achieved` iff `remaining_bytes <= max_bytes && pending_cleanup_count == 0`.
- **Log Retention (`logplan.rs`, `log_executor.rs`)**: protects symlinks, dirs, non-regular, hidden files, and files within `LOG_GRACE_INTERVAL = 24h`; pre-unlink `fstatat(AT_SYMLINK_NOFOLLOW)` revalidates ALL 5 attributes (`kind == Regular`, `device`, `inode`, `size`, `modified_at`), aborting unlink as `changedDuringAdmission` on any mismatch (including same-inode append).
- **Data Garbage Collector (`gc.rs`, `gc_aged.rs`, `gc_handover.rs`, `gc_refs.rs`)**: scans `.noko` and `.riela` roots via `noko-fsafe::Root` (`O_NOFOLLOW`) for aged snapshots, event receipts, terminal/orphan handovers, and local git handover refs (`refs/noko/handovers/*`, `refs/riela/handovers/*`, 10s argv-only `noko-procrun`); never removes session payloads (`removed_session_count == 0`); unreadable descendant directory returns **`false`** (`D21-W6-08`); missing/unreadable task DB skips all handovers and git refs; live in EITHER `.noko` or `.riela` DB keeps handover protected.

---

## 3. Required Test Cases (`input -> expected outcome`)

- **DirTxn 21-boundary & SIGKILL matrix (`W6-DES-01`, `D21-W6-10`)**:
  - Crash at each of 21 boundaries -> `recover()` converges to `live = before` (`Failed`/`Recovered`) or `live = after` (`Committed`), zero staging/rollback/marker residue, second `recover()` returns `NoOp`.
  - Crash after `write(Committed)` before `remove(rollback)` -> `CleanupCommitted` removes verified rollback & markers while keeping `phase = Committed` (zero new journal generation).
  - Crash after `write(Failed)` before `remove(staging)` -> `CleanupFailed` removes exact derived `staging_path` & markers while keeping `phase = Failed`.
  - Crash after `unlink(active.json)` when `rollback` and `StableMetadata` are already gone (lone `active.json.sha256` remains) -> `remove_authenticated_terminal` matches unique terminal journal digest and cleans sidecar; foreign/unmatched or multi-matching `active.json.sha256`, `RecordOnly`, or `NonRegular` -> `NoActionAmbiguous` with zero disk mutation.
- **Retention locks, triggers, and crash restarts (`W6-DES-04`)**:
  - `BeforeTransaction`, `BeforeSecondaryCleanup`, and `BeforeFinalCompaction` crash injections -> no partial family deletion; restart resumes ONLY pending tombstones under exclusive lock; contended concurrent resumer skips as `executionLocked`; mismatched `(artifact_root, memory_root)` skips as `pendingRootsMismatch`.
  - `ensure_session_retention_triggers` `INSERT` and `UPDATE` matrix across ALL 8 tables + 2 message-only tables, tested both while `cleanup_pending = 1` AND after `cleanup_pending = 0`: retired session aborts; `workflow_nested_invocations` aborts on `(parent=retired, child=live)` AND `(parent=live, child=retired)` while permitting `(parent=live, child=live)`; `workflow_runtime_executions` aborts on either retired `workflow_execution_id` or retired `root_session_id`; legacy DB missing optional tables installs cleanly without error.
  - Normal caller / ID generator attempting to lock retired session (`cleanup_pending = 1` or `0`) -> `RetiredSession`.
  - Family gains new child session or active lease between plan and `BEGIN IMMEDIATE` -> aborted as `changedDuringAdmission`, zero rows deleted.
- **Log 5-field stat revalidation**: in-place append to old regular log preserving `(dev, ino)` while changing `size`/`modified_at` -> unlink aborted as `changedDuringAdmission`, 24h grace window preserved; symlink/hidden/recent logs never selected.
- **GC fail-closed (`D21-W6-08`)**: unreadable subdirectory inside aged snapshot -> `descendants_are_older` returns `false`, snapshot preserved with diagnostic; symlinked root or task dir skipped; missing/corrupt task DB skips all handovers and git refs; task live in `.riela` DB while terminal/absent in `.noko` DB -> protected.

---

## 4. Verification Commands and Completion Criteria

Executed only after the global D17 & D21 gate is satisfied:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-retention` -> exits `0` (verifies Phase 4 crate builds and tests independently without `noko-registry`).
2. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-registry -- pinfs dirtxn` -> exits `0` (21-boundary, SIGKILL, `CleanupCommitted`/`CleanupFailed`/`CleanupRecovered`, and authenticated `SidecarOnly` tests pass).
3. `CARGO_TERM_QUIET=true cargo clippy -p noko-retention -p noko-registry --all-targets -- -D warnings` -> exits `0`.
4. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest` -> exits `0` (verifies zero `noko-retention -> noko-registry` edge, zero `unsafe`, every `.rs` file `< 1000` lines).

### Completion Criteria

- [ ] T1-T3 (`noko-registry::{pinfs,dirtxn}`) and T4 (independent Phase 4 `noko-retention`) implemented cleanly under `unsafe_code = "forbid"` and `< 1000` lines/file
- [ ] All `DirTxnAtomicity.lean` and `RetentionPolicy.lean` invariants and `D21-W6-08`/`D21-W6-10` remediations verified by automated tests
- [ ] All verification commands exit `0`
- [ ] Progress Log updated

---

## 5. Progress Log

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Authored gated Phase 5 DirTxn + Phase 4 independent Retention implementation plan from accepted `design-docs/specs/design-work-pkg-registry.md`.
**Notes**: Gated by D17/D21; Rust implementation begins after Wave 6 Lean 4 specifications (`w6-lean-dirtxn-atomicity`, `w6-lean-retention-policy`) and Phase 0 `noko-fsafe` additive `FsafeOps` contract land.

## Related Plans

- **Governed By**: `impl-plans/completed/w6-lean-dirtxn-atomicity.md` (`formal/NokoSpec/Runtime/DirTxnAtomicity.lean`), `impl-plans/completed/w6-lean-retention-policy.md` (`formal/NokoSpec/Runtime/RetentionPolicy.lean`)
- **Depends On**: `p0-foundation-workspace.md`, `p0-foundation-fs-flock.md`, `p0-foundation-sqlite-process.md`
- **Next**: `p5-pkg-registry.md` (consumes `noko-registry::{pinfs,dirtxn}`)
