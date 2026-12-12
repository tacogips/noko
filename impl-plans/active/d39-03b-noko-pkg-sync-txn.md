# Implementation Plan: D39-03B Package Store Non-Blocking Guards, Journal Sync Phase, and Config-Sourced Git

- **Plan ID**: `d39-03b-noko-pkg-sync-txn`
- **Status**: `Ready`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-config-db-workflows.md` (§2.3, §5.2.1, §5.2.2, §5.2.3, §5.2.4, §5.3)
  - `design-docs/specs/design-work-pkg-registry.md` (Binding Baselines, §1.3)
  - `design-docs/specs/decisions.md` (`D39`)
- **Write Paths**:
  - `crates/core/noko-pkg/src/lib.rs`
  - `crates/core/noko-pkg/src/store_lock.rs`
  - `crates/core/noko-pkg/src/pkgtxn.rs`
  - `crates/core/noko-pkg/src/pkgtxn_recover.rs`
  - `crates/core/noko-pkg/src/store_txn.rs`
  - `crates/core/noko-pkg/src/store_txn/flat.rs`
  - `crates/core/noko-pkg/src/store_txn/flat`
  - `crates/core/noko-pkg/src/installed.rs`
  - `crates/core/noko-pkg/src/github.rs`
  - `crates/core/noko-pkg/src/publish/local_git.rs`
  - `crates/core/noko-pkg/src/publish/transport.rs`
  - `crates/core/noko-pkg/src/publish/local/late_record_tests.rs`
  - `crates/core/noko-pkg/src/package_store.rs`
  - `crates/core/noko-pkg/src/package_store/operations.rs`
  - `crates/core/noko-pkg/src/package_store/operations/recovery_tests.rs`
  - `crates/core/noko-pkg/src/package_store/operations/legacy_recovery_tests.rs`
  - `crates/core/noko-pkg/tests/github_contract.rs`
  - `crates/core/noko-pkg/tests/publish_contract.rs`
  - `crates/core/noko-pkg/tests/publish_admission_contract.rs`
  - `crates/core/noko-pkg/tests/publish_git_ownership_contract.rs`
  - `crates/core/noko-pkg/tests/git_cancellation_contract.rs`
  - `crates/core/noko-pkg/tests/installed_integrity.rs`
  - `target/d39-build/d39-03b-noko-pkg-sync-txn`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/d39-build/d39-03b-noko-pkg-sync-txn`

## 1. Intent & Repository Context

Extend `noko-pkg` with the non-SQL package-side primitives needed by D39's atomic journal-bound package-to-DB sync and reader fence: (1) non-blocking `StoreGuard::try_shared` (`LOCK_SH | LOCK_NB`), (2) `Phase::SyncingDb` + optional `DbSyncIntent` persisted in `.pkg-txn.json`, (3) an injectable `PackageDbSyncHook` trait invoked across both changed-lock (`lock_changed == true`) and unchanged-lock (`lock_changed == false`) commit/recovery paths without adding any SQL dependency to `noko-pkg`, (4) `InstalledReader` helpers exposing trusted lockfile digest under the held shared guard, and (5) config-sourced `configured_git_executable` replacing `NOKO_GIT_EXECUTABLE` / `RIELA_GIT_EXECUTABLE`.

## 2. Non-Goals & Forbidden Changes

- Do NOT add `rusqlite`, `noko-sqlitex`, or `noko-store-sqlite` to `noko-pkg` (forbidden by `noko-archtest`!). SQLite execution is injected via `PackageDbSyncHook` from `src/composition/package_sync.rs` in Wave 2.
- Do NOT break backward compatibility with legacy pending journals lacking `db_sync_intent` (`#[serde(default, skip_serializing_if = "Option::is_none")]`).
- **Mandatory file split**: `crates/core/noko-pkg/src/store_txn/flat.rs` is currently `973` lines and `store_txn.rs` is `910` lines. Split `flat.rs` into focused submodules under `crates/core/noko-pkg/src/store_txn/flat/` (e.g., `commit.rs`, `db_sync.rs`) BEFORE adding `Phase::SyncingDb` logic so every touched `.rs` file stays strictly `< 1000` lines!

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/core/noko-pkg/src/store_lock.rs:StoreGuard::shared`, `crates/core/noko-pkg/src/store_txn/flat.rs:948-967`, `crates/core/noko-pkg/src/installed.rs:InstalledReader`.

1. `crates/core/noko-pkg/src/store_lock.rs`:
   - Add `StoreLockError::WouldBlock` variant.
   - Add `pub fn try_shared(root: Root) -> Result<Self, StoreLockError>` using `LockFile::try_lock(LockMode::Shared)` (`LOCK_SH | LOCK_NB`), verifying regular single-link `.packages.lock` and `require_current_lock()`, returning `Err(StoreLockError::WouldBlock)` on contention without blocking.
   - Add `pub fn has_pending_journal(&self) -> Result<bool, StoreLockError>` checking whether `.pkg-txn.json` exists inside the pinned root.
2. `crates/core/noko-pkg/src/pkgtxn.rs` & `pkgtxn_recover.rs`:
   - Add `Phase::SyncingDb` between `CommittingLock` and `Committed`.
   - Define `#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase", deny_unknown_fields)] pub struct DbSyncIntent`:
     - `pub sync_tx_id: String`, `pub target_db_authority_id: String`, `pub target_db_path: String`, `pub intent_digest: String`, `pub store_scope: String`, `pub canonical_store_root: String`, `pub after_lock_digest: String`.
   - Add `#[serde(default, skip_serializing_if = "Option::is_none")] pub db_sync_intent: Option<DbSyncIntent>` to the journal record struct.
   - Update `pkgtxn_recover::classify`:
     - Legacy journal (`db_sync_intent.is_none()`): existing `RollBack`/`RollForward` unchanged.
     - `lock_changed == true`: `Preparing | ApplyingTrees`, or `CommittingLock` with `observed_lock == before_lock` -> `RollBack`; `observed_lock == after_lock` (`CommittingLock | SyncingDb | Committed`) -> `RollForward`.
     - `lock_changed == false`: `Preparing | ApplyingTrees` -> `RollBack`; `SyncingDb | Committed` -> `RollForward` (zero redundant lockfile rewrite!).
3. `crates/core/noko-pkg/src/lib.rs`, `store_txn.rs`, `store_txn/flat.rs` (split into `store_txn/flat/`), `package_store.rs`, and `package_store/operations.rs` (plus `operations/{recovery_tests.rs,legacy_recovery_tests.rs}`):
   - Re-export `pub use package_store::{DbSyncIntent, PackageDbSyncHook};` in `crates/core/noko-pkg/src/lib.rs` (and re-export them from `package_store.rs`) so Wave 2 (`d39-07`) can import `noko_pkg::{DbSyncIntent, PackageDbSyncHook}` cleanly.
   - Update the direct `Record { ... }` struct literals in `package_store/operations.rs`, `package_store/operations/recovery_tests.rs`, and `package_store/operations/legacy_recovery_tests.rs` to initialize `db_sync_intent: None`, and add `PackageStore::with_db_sync_hook` in `package_store/operations.rs` threading the optional `&'a dyn PackageDbSyncHook` into `recover(...)` and transaction commit calls.
   - Define `pub trait PackageDbSyncHook`:
     - `fn prepare_intent(&self, guard: &StoreGuard, after_lock_digest: &str) -> Result<Option<DbSyncIntent>, String>;`
     - `fn verify_recovery_authority(&self, intent: &DbSyncIntent) -> Result<(), String>;` (non-mutating Stage 1+2 authority preflight run BEFORE any filesystem rollback or retirement mutation; zero file/dir creation, zero DB writes).
     - `fn on_roll_forward(&self, intent: &DbSyncIntent) -> Result<(), String>;`
     - `fn on_roll_back(&self, intent: &DbSyncIntent) -> Result<(), String>;` (Stage 1+2+3 re-verification + DB claim/staged-batch deletion run AFTER filesystem rollback and BEFORE journal retirement).
     - `fn on_clean_store_startup(&self, canonical_store_root: &Path) -> Result<(), String>;` (cleans pre-journal orphaned claims while holding `StoreGuard::exclusive` after confirming no pending `.pkg-txn.json` exists; MUST receive the canonical **scope root** `<home>/.noko` or `<project>/.noko` via `self.config.scope_root().canonicalize()`, NOT `<scope_root>/packages`).
   - Commit sequence in `store_txn/flat/`:
     1. After `recover(...)` confirms clean store under `StoreGuard::exclusive`, invoke `hook.on_clean_store_startup(&canonical_scope_root)`.
     2. In `Preparing`, call `hook.prepare_intent(guard, after_lock_digest)` and persist `record.db_sync_intent` in `.pkg-txn.json` BEFORE `ApplyingTrees`.
     3. After `ApplyingTrees` verifies live trees:
        - If `record.lock_changed`: transition to `CommittingLock`, persist journal, atomic rename `stage_lock -> lock` + `sync_dir(FullBarrier)`.
        - If `record.db_sync_intent.is_some()`: transition to `Phase::SyncingDb` and persist journal (this is the durable commit decision point when `lock_changed == false`!), then call `hook.on_roll_forward(intent)`. If `on_roll_forward` fails, return error leaving `.pkg-txn.json` on disk in `Phase::SyncingDb` so readers remain fenced!
        - Only after `on_roll_forward` succeeds: advance `record.phase = Phase::Committed`, persist journal, and call `retire(...)`.
     4. On recovery `RollBack` when `record.db_sync_intent.is_some()`:
        - Require `hook.is_some()` (else fail closed `TransactionError::Unsafe` before any filesystem change).
        - FIRST, **BEFORE** any filesystem rollback (`move_verified` backup restore / live vacate), call `hook.verify_recovery_authority(intent)`. If it returns `Err`, abort immediately with ZERO filesystem or DB mutations and leave `.pkg-txn.json` pending!
        - SECOND, execute filesystem rollback (`move_verified` Live->Discard, Backup->Live).
        - THIRD, **AFTER** filesystem rollback and **BEFORE** `retire(...)`, call `hook.on_roll_back(intent)`. If it returns `Err`, abort WITHOUT retiring `.pkg-txn.json`!
        - FOURTH, call `retire(...)`.
     5. On recovery `RollForward` when `record.db_sync_intent.is_some()`:
        - Require `hook.is_some()` (else fail closed `TransactionError::Unsafe`).
        - Call `hook.verify_recovery_authority(intent)` BEFORE any sync/retirement mutation, then `hook.on_roll_forward(intent)` BEFORE advancing to `Phase::Committed` and calling `retire(...)`; if either fails, abort WITHOUT retiring `.pkg-txn.json`!
4. `crates/core/noko-pkg/src/installed.rs`:
   - Expose `pub fn with_shared_guard_and_lock_digest<T>(&self, f: impl FnOnce(&StoreGuard, Option<&str>) -> Result<T, InstalledError>) -> Result<T, InstalledError>` so the DB reader fence (`src/composition/execution/resolve.rs`) can hold `StoreGuard::shared`, verify `.pkg-txn.json` absence + `guard.require_current_lock()?`, obtain the trusted SHA-256 lockfile digest, and read SQLite while holding the guard.
5. `crates/core/noko-pkg/src/github.rs` & `src/publish/{local_git.rs,transport.rs}`:
   - Replace `noko_git_executable` + `riela_git_executable` dual env-var fields on `GitEnvironment` with `pub configured_git_executable: Option<PathBuf>` (populated from `[tools].git_executable` in `config.toml`), simplifying `git_executable(configured: Option<&Path>, path_env: Option<OsString>, root: &Path)` and updating the 5 `noko-pkg` git/publish tests.

## 4. Key Pitfalls & What Not To Do

- Do NOT retire `.pkg-txn.json` if `on_roll_forward` or `on_roll_back` returns `Err`: leaving the journal in place keeps readers fenced and preserves Database A's claims until the operator restores the matching database!
- Do NOT rewrite the lockfile on the `lock_changed == false` path: transitioning `ApplyingTrees -> SyncingDb` in `.pkg-txn.json` is the exact durable commit decision point.
- Do NOT let `flat.rs`, `store_txn.rs`, or `tests/publish_contract.rs` (currently `958` lines) reach `1000` lines; keep `publish_contract.rs` edits strictly line-neutral.

## 5. Test Cases

- `StoreGuard::try_shared` succeeds when uncontended and returns `Err(StoreLockError::WouldBlock)` immediately while `StoreGuard::exclusive` is held.
- Changed-lock `RollForward` after crash in `Phase::SyncingDb` replays `on_roll_forward` and retires only after hook returns `Ok`; hook `Err` leaves `.pkg-txn.json` in `Phase::SyncingDb` and `InstalledReader` continues failing closed.
- Unchanged-lock (`lock_changed == false`): crash in `ApplyingTrees` classifies as `RollBack` (calls `on_roll_back`), crash in `SyncingDb` classifies as `RollForward` (calls `on_roll_forward`), zero lockfile rewrite.
- `RollBack` with `verify_recovery_authority` returning `Err` aborts BEFORE any filesystem rollback (live/backup trees untouched, `on_roll_back` not called, `.pkg-txn.json` still pending).
- `RollBack` with `verify_recovery_authority` returning `Ok` executes filesystem rollback FIRST, then calls `on_roll_back` BEFORE retiring `.pkg-txn.json`; `on_roll_back` failure leaves `.pkg-txn.json` pending on disk (never retires prematurely).
- `on_clean_store_startup` receives the canonical scope root (`config.scope_root().canonicalize()`), NOT `<scope_root>/packages`.
- Legacy pending journal without `db_sync_intent` recovers identically to pre-D39 behavior.
- `git_executable` uses `configured_git_executable` when provided and falls back to `PATH` lookup when `None` (zero `RIELA_GIT_EXECUTABLE` fallback).

## 6. Verification Commands

- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-pkg -E 'test(store_txn) | test(pkgtxn) | test(store_lock) | test(installed_integrity) | test(github_contract) | test(publish) | test(recovery)'` — exit `0`.
- `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn/build" mise exec -- cargo clippy -p noko-pkg --all-targets -- -D warnings` — exit `0`.
- `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-pkg -- --check` — exit `0`.

## 7. Completion Criteria

- [x] `StoreGuard::try_shared`, `Phase::SyncingDb`, `DbSyncIntent`, `PackageDbSyncHook`, and `InstalledReader::with_shared_guard_and_lock_digest` implemented.
- [x] `store_txn/flat.rs` split so every file under `crates/core/noko-pkg/src/` is `< 1000` lines.
- [x] `GitEnvironment` uses `configured_git_executable` with zero `NOKO_GIT_EXECUTABLE`/`RIELA_GIT_EXECUTABLE` env semantics.
- [x] Scoped nextest, clippy, and fmt pass.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 1)

- **Blocker addressed**: Adding `db_sync_intent: Option<DbSyncIntent>` to `pkgtxn::Record` requires updating three direct `Record { ... }` struct literals outside `d39-03b`'s original `writePaths`, and exposing `PackageDbSyncHook`/`DbSyncIntent` at crate root for Wave 2 (`d39-07`).
- **Decision**: Authorized exact paths `crates/core/noko-pkg/src/lib.rs`, `crates/core/noko-pkg/src/package_store/operations.rs`, `crates/core/noko-pkg/src/package_store/operations/recovery_tests.rs`, and `crates/core/noko-pkg/src/package_store/operations/legacy_recovery_tests.rs` in `d39-03b-noko-pkg-sync-txn`'s `writePaths` (disjoint from all other plans). Specified `PackageStore::with_db_sync_hook` and crate-root re-exports for `DbSyncIntent` and `PackageDbSyncHook`.

## Amendment 2026-12-12 (blocked-wave-scope-or-contract, round 2)

- **Blockers addressed**: (1) `design-docs/specs/design-config-db-workflows.md` §5.2.3 requires a non-mutating Stage 1+2 authority check BEFORE filesystem rollback and Stage 3 claim/staged-batch deletion AFTER filesystem rollback, whereas `PackageDbSyncHook` exposed only `on_roll_back` (note: `PackageDbSyncHook` is a plan-level interface, not specified in the design doc, so NO design revision is needed); (2) `on_clean_store_startup` must receive the canonical scope root rather than `<scope_root>/packages`; (3) Cargo verification requires a plan-disjoint artifact root and `NOKO_SCCACHE=0`.
- **Decision**: Added `fn verify_recovery_authority(&self, intent: &DbSyncIntent) -> Result<(), String>` to `PackageDbSyncHook` (aligned across both `d39-03b` and Wave 2 `d39-07`), pinned exact `RollBack`/`RollForward` hook ordering in §3 (`verify_recovery_authority` BEFORE filesystem rollback -> filesystem rollback -> `on_roll_back` BEFORE `retire`), pinned `on_clean_store_startup` to pass `self.config.scope_root().canonicalize()`, authorized disjoint `target/d39-build/d39-03b-noko-pkg-sync-txn` in both `writePaths` and `artifactRoots`, and updated §6 verification commands to set `NOKO_SCCACHE=0`, `CARGO_TARGET_DIR`, and `CARGO_BUILD_BUILD_DIR` inside that artifact root.

## Progress Log

- 2026-12-12: Partial implementation added shared-guard, Git configuration, journal and hook changes, and split the flat transaction implementation. These changes are unverified and all completion criteria remain open.
- Blocked: design §5.2.3 requires a non-mutating database authority check before filesystem rollback and claim deletion after rollback; the specified hook exposes only `on_roll_back`, which combines these operations. Reconcile the hook interface and design before resuming.
- Remaining work includes correcting the clean-start hook's canonical store root, completing crash/recovery tests, and running the required scoped verification.

- 2026-12-12 (round 4): Added the amended recovery authority preflight, canonical scope-root startup, and changed/unchanged-lock recovery tests. Initial verification identified test compilation, lint, and formatting issues; corrections were applied and verification is in progress. Completion criteria remain open pending passing checks.

- 2026-12-12 (verification): Scoped nextest passed 90 tests; installed_integrity and github_contract passed 22 tests; clippy and fmt passed. One scoped test was reported leaky. Review and workflow finalization remain downstream.

- 2026-12-12 (test integrity revision): Added reader-fence, pending-journal, recovery-phase, missing-hook, lock inode, callback and classification assertions for TEST-002/003. TEST-001 executes all seven integration binaries. Scoped Rust source SHA-256 (sorted path, NUL, file SHA-256 bytes): `c11081173f7a9ea14729a09d0217964768f7f71dff18f5c86852d348fa3213d2`.
  - `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-pkg -E 'test(store_txn) | test(pkgtxn) | test(store_lock) | test(installed_integrity) | test(github_contract) | test(publish) | test(recovery)'`: exit 0, 91 passed; log `tmp/d39-config-only-db-workflows/d39-03b-noko-pkg-sync-txn/nextest-review-agent-20261212115359.log`.
  - `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-pkg --test installed_integrity --test github_contract --test publish_contract --test publish_admission_contract --test publish_git_ownership_contract --test git_cancellation_contract --test store_lock_contract`: exit 0, 62 passed; log `tmp/d39-config-only-db-workflows/d39-03b-noko-pkg-sync-txn/seven-review-agent-20261212115439.log`.
  - `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn/build" mise exec -- cargo clippy -p noko-pkg --all-targets -- -D warnings`: exit 0, passed; log `tmp/d39-config-only-db-workflows/d39-03b-noko-pkg-sync-txn/clippy-review-agent-20261212115449.log`.
  - `CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko-pkg -- --check`: exit 0, passed; log `tmp/d39-config-only-db-workflows/d39-03b-noko-pkg-sync-txn/fmt-review-agent-20261212115457.log`.
  - `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-pkg --test installed_integrity`: exit 0, 15 passed; log `tmp/d39-config-only-db-workflows/d39-03b-noko-pkg-sync-txn/installed-review-agent-20261212115503.log`.
  - `CARGO_TERM_QUIET=true NOKO_SCCACHE=0 CARGO_TARGET_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn" CARGO_BUILD_BUILD_DIR="$PWD/target/d39-build/d39-03b-noko-pkg-sync-txn/build" NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-pkg -E 'test(store_lock)'`: exit 0, 3 passed; log `tmp/d39-config-only-db-workflows/d39-03b-noko-pkg-sync-txn/lock-review-agent-20261212115512.log`.

- 2026-12-12 (adversarial revision): Corrected checkpoint intent handoff, settled terminal replay, and recovery diagnostic propagation; added lifecycle and crash-recovery regressions. Final scoped Rust source SHA-256: `76277292668f0d4504060cc57142b37e212dfa01a4888f456b35ea2a6250ca1f`. Assigned nextest: 94 passed; seven integration binaries: 62 passed; clippy and fmt: exit 0. Complete logs: `tmp/d39-config-only-db-workflows/d39-03b-noko-pkg-sync-txn/nextest-final2-agent-20261212121249.log`, `seven-final2-agent-20261212121342.log`, `clippy-final2-agent-20261212121328.log`, `fmt-final2-agent-20261212121336.log`.
