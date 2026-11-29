# IMPL-05 Wave 3: Atomic Directory Transactions & Pinned FS Crate (`crates/core/noko-dirtxn`)

**Plan ID**: `p5-05-noko-dirtxn`
**Status**: Ready
**Parent Umbrellas**: `impl-plans/active/p5-dirtxn-retention.md` (T1–T3)
**Depends On**: `p5-01-workspace-scaffolds-archtest`, `p5-02-noko-fsafe-ops`
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md` (§§1.1–1.3, 3.1–3.2, 7.2, 9.1 `D21-W6-10`, 10.1 `IMPL-05-DR-02`, `IMPL-05-DR-05`, `IMPL-05-DR-06`); `formal/NokoSpec/Runtime/DirTxnAtomicity.lean`

---

## 1. Intent, Context, and Ownership

Implement the dedicated **Atomic Directory Transactions** crate (`crates/core/noko-dirtxn`) owning `pinfs` and `dirtxn` cleanly below `noko-registry` and `noko-pkg` with **zero SQL** and **zero dependency on `noko-work`, `noko-retention`, `noko-registry`, or `noko-pkg`**:

1. `pinfs` (`src/pinfs/*`): descriptor-pinned root openers (`open_anchored`, `open_from_slash`), `(dev, ino)` identity checks, `read_within`, `PrivateDir` (private `.tmp-<uuid>` staging, `validate_topology` / `canonical_directories`, immutable `0444`/`0555` seal, exclusive sibling rename + parent fsync, `Drop` cleanup via `remove_sealed_tree`), and detached owner-only snapshot containers (`Detached`, `<resolved_tmpdir>/noko-temporary-snapshot-<uuid>/root` with legacy `riela-temporary-snapshot-*` read/recovery support, paired canonical JSON + `<name>.sha256` sidecars).
2. `dirtxn` (`src/dirtxn/*`): 21 injectable fault-injection boundaries (`Boundary`, `InjectedInterruption`), exclusive `TargetLock` (`noko-flock` under `<realpath(tmp)>/noko-workflow-target-locks-<euid>/<sha256(ownership_root)>/target.lock`), immutable append-only `GenerationJournalStore` (`%08d-<phase>/{record.json,record.sha256}` with strict `validate_transition` and terminal-phase absorption), `ChangeSetStore`, `OperationAuditStore`, `PreflightAttemptStore`, authenticated `PinnedRecordCleanup` (`MarkerState::{Absent, Complete, SidecarOnly(digest), RecordOnly, NonRegular}` with digest-authenticated unique terminal journal matching including lone final `active.json.sha256`), consumer-side `StagedVerifier` trait (with default `noko-workflow` bundle validator), and the 8-phase commit coordinator & deterministic crash recovery (`CleanupCommitted`, `CleanupFailed` with remaining staging, `CleanupRecovered`, pure `NoOp` on second `recover()`, fail-closed `NoActionAmbiguous` on any unexplained/corrupt state).

### Write Ownership

- **writePaths**: `crates/core/noko-dirtxn/src`, `crates/core/noko-dirtxn/tests`, `impl-plans/active/p5-05-noko-dirtxn.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT import SQLite (`rusqlite`, `noko-sqlitex`, `noko-memory`, `noko-store-sqlite`), `noko-work`, `noko-retention`, `noko-registry`, `noko-pkg`, or any Layer 3/5 plugin.
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/core/noko-dirtxn/Cargo.toml`, `crates/foundation/noko-fsafe/`, `AGENTS.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT use global mutable fault hooks, `std::env::var`, `SystemTime::now()`, or `Utc::now()` in `src/`.
- Do NOT write any outgoing generation journal phase transition from terminal phases (`Committed`, `Failed`, `Recovered`).
- Do NOT unlink an unauthenticated `SidecarOnly`, `RecordOnly`, or `NonRegular` orphan marker.
- Do NOT exceed 1,000 lines in any `.rs` file; keep `[lints] workspace = true` (`unsafe_code = "forbid"`).

---

## 2. Repository Patterns to Follow

- `noko-fsafe` additive `Root` methods (`copy_tree`, `sync_tree`, `sync_dir`, `remove_sealed_tree`, `seal_execution_readonly`, `unlink_at`, `mkdir_at`, `rename_at`, `stat_at`, `names_at`, `standardize_path`, `realpath_longest_prefix`, `current_euid`) and `Container`: `crates/foundation/noko-fsafe/src/{root.rs,tree.rs,ops.rs,path.rs}`.
- `noko-flock` exclusive polling locks: `crates/foundation/noko-flock/src/lib.rs`.
- Formal specification: `formal/NokoSpec/Runtime/DirTxnAtomicity.lean` (`TxnPhase`, `MarkerState`, `DiskState`, `RecoveryAction`, `validateTransition`, `decideRecovery`, `decideDetachedRecovery`, `applyRecovery`, `decideMutableRecovery`, `decideConsolidationRecovery`).

---

## 3. Deliverables and Contracts

### 3.1 `pinfs` (`src/pinfs/{mod.rs,roots.rs,private_dir.rs,detached.rs,topology.rs}`)
- `PinnedRoot` wrapping `noko_fsafe::Root`: `open_anchored(base, components, create, hooks)`, `open_from_slash(path, create, hooks)`, `require_configured_path_identity()`, `read_within(path, root, max_bytes)`.
- `topology.rs`: `validate_topology(root, expected_files, expected_dirs)` + `canonical_directories(files)` verifying exact regular-file and directory sets with zero extra files, symlinks, or special files.
- `private_dir.rs`: `PrivateDir` creating `.tmp-<lowercase-uuid>` (`0700`) under destination parent, verifying topology, sealing (`0444`/`0555` + `sync_tree(SyncMode::StandardFsync)`), publishing via `rename_exclusive` + `sync_dir`, and cleaning up unpublished staging on `Drop`/`close()` via `remove_sealed_tree`.
- `detached.rs`: `Detached` wrapping `noko_fsafe::Container` at `<realpath_longest_prefix(tmp)>/noko-temporary-snapshot-<uuid>/root` (`0700`, recognizing legacy `riela-temporary-snapshot-<uuid>/root`), checking `current_euid()` and `mode & 0o077 == 0`, canonical JSON + `<name>.sha256` sidecar (`<64-hex>\n`) read/write, preserving container on transaction marker or `InjectedInterruption`.

### 3.2 `dirtxn` (`src/dirtxn/{mod.rs,error.rs,boundary.rs,lock.rs,journal.rs,changeset.rs,audit.rs,preflight.rs,cleanup.rs,verify.rs,coordinator.rs,recovery.rs}`)
- `boundary.rs`: 21 `Boundary` variants + injectable `BoundaryHooks` trait (`on_boundary(Boundary) -> Result<(), DirTxnError>`) + `DirTxnError::InjectedInterruption(Boundary)` simulating `SIGKILL` (bypassing cleanup handlers).
- `lock.rs`: `TargetLock` opening `target.lock` under `<realpath_longest_prefix(tmp)>/noko-workflow-target-locks-<current_euid()>/<sha256(ownership_root)>/` (`0700` dir) strictly via `lock_dir.open_lock_file("target.lock", 0o600)` -> `LockFile::from_file(file.try_clone()?)` -> polling `try_lock(LockMode::Exclusive)` (20 ms poll up to 5 s, returning `DirTxnError::TargetLocked` on timeout) -> truncating (`file.set_len(0)`), seeking to `SeekFrom::Start(0)`, writing owner ID directly to `&mut file`, and calling `file.sync_all()` on the exact locked inode (unlocking and dropping both handles on release).
- `journal.rs`: `TxnPhase` (8 phases: `Preparing`, `Prepared`, `Committing`, `LiveMoved`, `Published`, `Committed`, `Failed`, `Recovered`), `GenerationJournalStore` (`<record_path>.generations/%08d-<phase>/{record.json, record.sha256}`, `0444`/`0555`, 1-based contiguous sequence), strict `validate_transition(prev, next)` (only `phase`, `verification` [only from `Preparing`], and monotonic `diagnostics` may change; terminal phases have ZERO outgoing transitions), stale `.tmp-*` cleanup on read.
- `changeset.rs`: `ChangeSetStore` (`proposals/<id>/{proposal.json,proposal.sha256,objects/sha256/<2>/<digest>}` and `change-sets/<id>/{change-set.json,change-set.sha256}`, `0444`/`0555`), `publish_proposal` (`Create|Update|ExecutableBit|Delete` with `before` digest + `expectedAfterBundleDigest` checks), `finalize` (`Accepted` reviews only, 64-zero placeholder `finalizedDigest`).
- `audit.rs` & `preflight.rs`: `OperationAuditStore` (`audits/<txId>.json`, `restores/<restoreId>.json`, `overwrite = false`, recovery-idempotent content equality, ID-sorted verification merge) and `PreflightAttemptStore` (`Attempted -> {Attempted, TransactionStarted, Failed}`, immutable metadata, monotonic diagnostics).
- `cleanup.rs`: `PinnedRecordCleanup` classifying `(record, record.sha256)` via single pinned `Root::stat_at` into `MarkerState::{Absent, Complete, SidecarOnly(String), RecordOnly, NonRegular}`:
  - Normal `read_canonical`: accepts ONLY `Complete` with matching SHA-256 sidecar; fails closed on `SidecarOnly`/`RecordOnly`/`NonRegular`.
  - Cleanup sequence: `unlink_at(record)` -> boundary hook -> `unlink_at(sidecar)` -> `sync_dir`.
  - `remove_authenticated_terminal`: under `TargetLock` AFTER authenticating unique terminal journal `J`, matches `SidecarOnly(d_sidecar)` against `sha256(canonical_json(expected_marker(J)))` requiring **exactly one** matching terminal journal `J`; zero or >1 matches, `RecordOnly`, `NonRegular`, or malformed sidecar fail closed as `NoActionAmbiguous` with zero disk mutation.
- `verify.rs`: Consumer-side `StagedVerifier` trait + `DefaultStagedVerifier` copying staging into sibling `.noko-verify-<uuid>/<workflowId>/`, validating workflow bundle via `noko-workflow`, running optional injected mock-scenario runner in UTF-8 sorted order (`mock-scenario*.json`), and always cleaning up `.noko-verify-*` on every exit path.
- `coordinator.rs` & `recovery.rs`:
  - 8-phase commit ordering (`Preparing -> Prepared -> Committing -> LiveMoved [rename(live, rollback)+fsync] -> Published [rename(staging, live)+fsync] -> Committed [audits+journal] -> cleanup [rollback, StableMetadata, active.json]`); pre-commit failure writes `Failed` -> removes `staging` + fsync -> cleans markers; failure at/after `Committing` performs NO ad-hoc cleanup and defers to `recover()`.
  - Pure `decide_recovery`, `decide_detached_recovery`, and stateful `recover()` handling: nonterminal scan (>1 -> `NoActionAmbiguous`), interrupted terminal cleanup (`CleanupCommitted` keeping `phase = Committed`, `CleanupFailed` removing exact derived `staging_path` keeping `phase = Failed`, `CleanupRecovered` keeping `phase = Recovered`, including lone final `active.json.sha256` authenticated via terminal-journal digest scan), pure `NoOp` on second `recover()`, and fail-closed `NoActionAmbiguous` leaving disk untouched on any ambiguity/corruption.
  - Also export pure recovery decision functions matching `DirTxnAtomicity.lean` for `noko-registry` (`decide_mutable_recovery`, `decide_mutable_deletion_recovery`, `decide_consolidation_recovery`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - For `TargetLock`, NEVER call `write_atomic` on `target.lock` (replacing the inode breaks `flock` mutual exclusion across contenders); ALWAYS open via `lock_dir.open_lock_file("target.lock", 0o600)` + `LockFile::from_file(file.try_clone()?)`, acquire the exclusive lock, and write/truncate/`sync_all()` in-place on the locked `&mut File`.
  - NEVER write a new generation journal entry during `CleanupCommitted`, `CleanupFailed`, or `CleanupRecovered` (violates terminal absorption in `DirTxnAtomicity.lean`).
  - Handle BOTH canonical `.noko-*` markers AND legacy `.riela-*` markers on read/recovery (`W6-REC-03`).
  - Ensure `SyncMode` defaults to `SyncMode::StandardFsync` (configurable opt-in `SyncMode::FullBarrier`).
- **Required test cases (`crates/core/noko-dirtxn/tests/*.rs`, input -> expected)**:
  - **21-boundary & SIGKILL crash matrix (`D21-W6-10`)**: inject `InjectedInterruption` at every single one of the 21 boundaries -> `recover()` converges to `live == before` (`Failed`/`Recovered`) or `live == after` (`Committed`) with consistent audits and zero staging/rollback/marker residue; second `recover()` returns `NoOp`.
  - **Interrupted terminal cleanup**:
    - Crash after `write(Committed)` before `remove(rollback)` -> `CleanupCommitted` removes verified rollback & markers with zero new journal generation.
    - Crash after `write(Failed)` before `remove(staging)` -> `CleanupFailed` removes exact derived `staging_path` & markers with zero new journal generation.
    - Crash after `unlink(active.json)` when rollback and `StableMetadata` are already gone (lone `active.json.sha256`) -> authenticated unique terminal journal cleans sidecar cleanly.
  - **Fail-closed ambiguity**: foreign/unmatched `active.json.sha256`, multi-matching journals, `RecordOnly`, `NonRegular` (symlink/dir), corrupt live digest, or >1 nonterminal journals -> `NoActionAmbiguous` with zero disk mutation.
  - **Journal & ChangeSet**: out-of-order/non-monotonic/post-terminal journal transition -> rejected; `TargetLock` contention -> `TargetLocked`; `ChangeSetStore` replay with wrong `before` digest -> rejected; `StagedVerifier` always cleans `.noko-verify-*` on both pass and error.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo fmt -p noko-dirtxn -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-dirtxn --all-targets --locked --offline -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-dirtxn --locked --offline`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked --offline`

### Completion Criteria
- [ ] `noko-dirtxn::pinfs` and `noko-dirtxn::dirtxn` implemented under `unsafe_code = "forbid"` with zero SQL and every `.rs` file `< 1000` lines
- [ ] All 21 fault-injection boundaries, `DirTxnAtomicity.lean` invariants, terminal cleanup, and authenticated `SidecarOnly` regressions pass
- [ ] All verification commands exit `0` and Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 3 `noko-dirtxn` implementation plan.
**Notes**: Parallelizable with `p5-04-noko-retention`.

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Revision — IMPL-05-PLAN-02)
**Tasks Completed**: Wired `lock.rs` (`TargetLock`) explicitly to `noko_fsafe::Root::open_lock_file` + `LockFile::from_file(file.try_clone()?)` + in-place truncate/seek/write/`sync_all()` on the locked inode (explicitly forbidding `write_atomic` on `target.lock`).

### Session: 2026-11-29 (IMPL-05 Step 6 Partial Implementation)
**Tasks Completed**: Added pure recovery decisions, generation-chain validation, and an exclusive in-place target lock with focused tests.
**Tasks In Progress**: Pinned filesystem, persistent journals and stores, coordinator, authenticated cleanup, and the 21-boundary crash matrix remain unimplemented. Completion criteria remain unchecked.
**Notes**: Scoped final verification is recorded in the Step 6 evidence directory; this implementation is not ready for acceptance.

### Session: 2026-11-29 (IMPL-05 Step 6 Continuation 1)
**Tasks Completed**: Added partial pinned roots, topology and detached records, marker cleanup, and generation journal seams with focused tests.
**Tasks In Progress**: PrivateDir, detached cleanup, remaining stores, coordinator and crash recovery remain incomplete. Journal publication fails closed while private staging cannot be sealed to the exact required modes.
**Blockers**: The public `noko-fsafe` API has no descriptor-based operation to set exact 0444/0555 permissions on private 0700 staging. An authorized foundation API seam is needed; `crates/foundation/noko-fsafe/` is outside this plan's write paths. Completion criteria remain unchecked.
