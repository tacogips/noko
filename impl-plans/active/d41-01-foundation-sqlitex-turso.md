# Implementation Plan: D41-01 Foundation Turso Pin, `noko_fsafe::shared_wal`, and Additive `noko_sqlitex::turso` Facade

- **Plan ID**: `d41-01-foundation-sqlitex-turso`
- **Status**: `Ready`
- **Wave**: `1`
- **Depends On**: `[]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§1–§4, §5.1, §6.1–§6.2 Wave 0, §7)
  - `design-docs/specs/architecture.md` (§3.1 `noko-fsafe`, `noko-sqlitex`, `FoundationDeps`)
  - `design-docs/specs/dependencies.md` (§2.2)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Next (Wave 2 Parallel)**: `d41-02-memory-turso.md`, `d41-03-session-core-cluster.md`, `d41-04-knowledge-search-stores.md`, `d41-05-web-x-apple-plugins.md`
  - **Final Promotion**: `d41-09-promote-facade-and-remove-sqlite.md`
- **Write Paths**:
  - `Cargo.toml`
  - `Cargo.lock`
  - `deny.toml`
  - `crates/foundation/noko-fsafe`
  - `crates/foundation/noko-sqlitex`
  - `crates/foundation/noko-workspace-hack/Cargo.toml`
  - `crates/tooling/noko-archtest/src/rules.rs`
  - `crates/tooling/noko-archtest/tests/boundaries.rs`
  - `crates/core/noko-memory/Cargo.toml`
  - `crates/core/noko-work/Cargo.toml`
  - `crates/core/noko-runner/Cargo.toml`
  - `crates/services/noko-adapter/Cargo.toml`
  - `crates/services/noko-graphql/Cargo.toml`
  - `crates/services/noko-server/Cargo.toml`
  - `crates/tooling/noko-formal-harness/Cargo.toml`
  - `target/d41-01`
  - `impl-plans/active/d41-01-foundation-sqlitex-turso.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-01"]`

## 1. Intent & Repository Context

Owner decision `D41` replaces bundled SQLite (`rusqlite =0.43.0`) with Turso (`turso = "=0.8.4"`) behind `noko-sqlitex`. Because downstream crates currently consume `&rusqlite::Connection`, `rusqlite::Transaction`, `rusqlite::Row`, and `rusqlite::Statement` through `noko-sqlitex`, replacing top-level `noko_sqlitex::*` in Wave 1 would break unmigrated crates.

This foundation plan: (1) pins `turso = "=0.8.4"` in root `Cargo.toml` (coexisting with `rusqlite` until Wave 4) and pre-adds `noko-sqlitex` to the seven downstream manifests that need it so Waves 2–3 run in parallel with `--locked` and zero lockfile races; (2) adds narrow audited Unix `shared_wal` primitives to `noko-fsafe` (already `unsafe_code = "deny"`) and allows the single acyclic `FoundationDeps` edge `("noko-sqlitex", "noko-fsafe")` in `noko-archtest`; and (3) introduces the complete synchronous additive facade `noko_sqlitex::turso::*` backed by `turso::core` and `NoFollowIo` while leaving legacy top-level `noko_sqlitex::*` untouched.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify or remove the existing legacy `rusqlite`-typed top-level `noko_sqlitex::*` API in this plan; all unmigrated crates must continue compiling unchanged.
- Do NOT remove `rusqlite`, `libsqlite3-sys`, `sqlite-plugin`, or `bindgen` yet (removed in `d41-09-promote-facade-and-remove-sqlite`).
- Do NOT relax `unsafe_code = "forbid"` in `crates/foundation/noko-sqlitex/Cargo.toml`; all `unsafe` syscalls (`mmap`/`munmap`, byte-range `fcntl`, Apple `F_FULLFSYNC`) MUST reside strictly inside `crates/foundation/noko-fsafe` with item-scoped `#[allow(unsafe_code)]` and `// SAFETY:` comments.
- Do NOT enable `mimalloc`, `fts`, `experimental_without_rowid`, `experimental_generated_columns`, or `experimental_autovacuum`.
- Do NOT touch Rust source files outside `Write Paths`. Keep every touched Rust file strictly `< 1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/foundation/noko-sqlitex/src/{lib.rs,conn.rs,cancel.rs,options.rs,probe.rs,error.rs}` and `crates/foundation/noko-fsafe/src/sys_unix.rs:fd_path`.

### 3.1 Workspace Manifests & Supply-Chain (`Cargo.toml`, `Cargo.lock`, `deny.toml`, `noko-workspace-hack`)
- Root `Cargo.toml`:
  - In `[workspace.dependencies]`: add `turso = { version = "=0.8.4", default-features = false, features = ["pure-rust-crypto"] }`.
  - Add `[profile.dev.package.turso_core] opt-level = 3` (keep `[profile.dev.package.libsqlite3-sys]` until Wave 4).
  - In root `[dependencies]`: add `noko-sqlitex = { version = "0.1", path = "crates/foundation/noko-sqlitex" }`.
- Pre-add `noko-sqlitex = { path = "../../foundation/noko-sqlitex" }` to:
  - `[dependencies]` of `crates/core/noko-memory/Cargo.toml`, `crates/core/noko-work/Cargo.toml`, `crates/services/noko-adapter/Cargo.toml`, `crates/services/noko-graphql/Cargo.toml`, `crates/services/noko-server/Cargo.toml`, `crates/tooling/noko-formal-harness/Cargo.toml`.
  - `[dev-dependencies]` ONLY of `crates/core/noko-runner/Cargo.toml` (never `[dependencies]` — preserves `CoreIsolation`).
- `crates/foundation/noko-sqlitex/Cargo.toml`: add `turso.workspace = true` and `noko-fsafe = { path = "../noko-fsafe" }`.
- `deny.toml`: run `cargo deny check advisories bans licenses sources`; if `cfg_block@0.1.1` triggers an unclarified `license-file = "LICENSE"` error, add `[[licenses.clarify]]` for `cfg_block` (`Apache-2.0`, `LICENSE` SHA-256 `408bbc4d10bdf74d8c9b74b64ea4910603257e24133da18edc4d16198e3b4010`).
- Regenerate `Cargo.lock` and keep `crates/foundation/noko-workspace-hack/Cargo.toml` consistent.

### 3.2 `crates/foundation/noko-fsafe`: Audited `shared_wal` Module
- Add `crates/foundation/noko-fsafe/src/shared_wal.rs` (exported as `pub mod shared_wal;` from `src/lib.rs`, Unix impl + clean non-Unix error stubs):
```rust
pub struct SharedMapping { /* Send + Sync; Drop calls munmap */ }
impl SharedMapping {
    pub fn map(fd: BorrowedFd<'_>, offset: u64, len: usize) -> std::io::Result<Self>;
    pub fn ptr(&self) -> std::ptr::NonNull<u8>;
    pub fn len(&self) -> usize;
    pub fn is_empty(&self) -> bool;
}
pub fn open_nofollow(path: &Path, write: bool, create: bool) -> std::io::Result<std::fs::File>;
pub fn full_fsync(file: &std::fs::File) -> std::io::Result<()>;
pub fn byte_lock(fd: BorrowedFd<'_>, offset: u64, exclusive: bool, blocking: bool, ofd: bool) -> std::io::Result<bool>;
pub fn byte_unlock(fd: BorrowedFd<'_>, offset: u64, ofd: bool) -> std::io::Result<()>;
```
- `open_nofollow` MUST pass `O_NOFOLLOW | O_CLOEXEC` at `open(2)` and verify `file.metadata()?.file_type().is_file()` (rejecting FIFOs/directories/devices). `full_fsync` uses `libc::fcntl(fd, libc::F_FULLFSYNC)` on Apple and `sync_all()` elsewhere.

### 3.3 `crates/tooling/noko-archtest`
- `src/rules.rs`: add `("noko-sqlitex", "noko-fsafe")` to the `FoundationDeps` allowlist match.
- `tests/boundaries.rs`: assert `("noko-sqlitex", "noko-fsafe")` is allowed while reverse `("noko-fsafe", "noko-sqlitex")` is rejected.

### 3.4 `crates/foundation/noko-sqlitex`: Additive `pub mod turso` Facade (`src/turso/`)
- Create `src/turso/{mod.rs,conn.rs,io.rs,stmt.rs,value.rs,cancel.rs,options.rs,probe.rs,migrate.rs,error.rs}` (`unsafe_code = "forbid"`), keeping every module well under 500 lines.
- Export `pub mod turso;` from `src/lib.rs` (re-exporting `turso::core::{self, IO, File, OpenFlags, Buffer, Completion, CompletionError, FileId, FileSyncType, MemoryIO, SharedWalLockKind, SharedWalMappedRegion, LimboError, Clock, MonotonicInstant, WallClockInstant}` under `noko_sqlitex::turso::core` so `noko-memory` `BoundIo` needs no direct `turso` dependency).
- Complete synchronous facade contract matching every existing `noko-sqlitex` export and downstream caller method so Waves 2–3 require zero edits to `crates/foundation/noko-sqlitex`:
  - `Database`: `open`, `open_with_io`, `open_in_memory(opts, cancel)`, `connection(&self) -> &Connection`, `connection_mut(&mut self) -> &mut Connection`, `with_transaction`, `interrupt_handle`, `table_names`, `user_version`, `journal_mode`, `close`.
  - `Connection`: `execute`, `execute_batch`, `query_row`, `prepare`, `prepare_cached`, `pragma_query_value`, `pragma_update`, `is_autocommit`, `changes`, `last_insert_rowid`, `transaction(&mut self)`, `transaction_with_behavior(&mut self, behavior)`.
  - `Txn<'conn>`: `connection`, `execute`, `execute_batch`, `query_row`, `prepare`, `prepare_cached`, `commit`, synchronous `Drop` rollback.
  - `Statement<'conn>` / `CachedStatement<'conn>`: `query_map`, `query`, `query_row`, `execute`; `Rows<'stmt>` (`next`); `Row<'row>` (`get<I, T>`, `get_ref`).
  - Parameter & value helpers: `SqlValue`, `Type`, `Null`, `ToSql`, `FromSql`, `Params`, `params!` macro, `params_from_iter`, `OptionalExtension`, `TransactionBehavior`, `OpenMode` (zero-length `Blob(vec![])` bound strictly as `BLOB`).
  - `SqliteOptions` & `AfterOpen`: `AfterOpen = Arc<dyn Fn(&Connection) -> Result<(), SqlitexError> + Send + Sync>`; fields `enable_wal`, `enable_foreign_keys`, `busy_timeout`, `wait_for_locks`, `require_jsonb`, `incremental_auto_vacuum_for_new_file` (documented no-op), `nofollow: true`, `max_supported_version`, `after_open: Option<AfterOpen>`, `multiprocess_wal: true`, `enable_vacuum: false`, `enable_attach: false`; constructors `writable_default()`, `writable_runtime_store_default()`, `read_only_default()`, and `Default`.
  - Schema migration (`src/turso/migrate.rs`, matching `crates/foundation/noko-sqlitex/src/migrate.rs:6–36` verbatim): `Migration { from_version: u32, to_version: u32, apply: fn(&mut Txn<'_>) -> Result<(), SqlitexError> }`, `MigrationReport { initial_version: u32, final_version: u32, applied_steps: usize }`, and unit struct `Migrator` with `Migrator::open_and_migrate(path: &Path, opts: &SqliteOptions, target: u32, migrations: &[Migration], cancel: CancellationToken) -> Result<(Database, MigrationReport), SqlitexError>` and `Migrator::migrate(db: &mut Database, target: u32, migrations: &[Migration]) -> Result<MigrationReport, SqlitexError>`.
  - Feature & WAL probes (`src/turso/probe.rs`): re-export `probe_features`, `probe_wal`, `verify_features` at `noko_sqlitex::turso::*`.
  - `SqlitexError`: `SymlinkRejected`, `FileReplaced`, `InvalidOptions`, `Busy`, `Locked`, `Constraint`, `ReadOnly`, `CantOpen`, `Cancelled`, `FutureSchemaVersion { found, max_supported }`, `UnmigratableSchemaVersion { found, min_supported }`, `QueryReturnedNoRows`, `InvalidQuery`, `FromSqlConversionFailure`, `IntegralValueOutOfRange`, `MissingFeature(&'static str)`, `Io(std::io::Error)`, `Driver(String)`, plus helper predicates `is_busy()`, `is_constraint()`, `is_read_only()`.
- **`NoFollowIo` (`src/turso/io.rs`)**: implements `turso::core::IO` + `File` using `noko_fsafe::shared_wal`:
  - `open_file` and `open_shared_wal_file` enforce kernel `O_NOFOLLOW | O_CLOEXEC` when `nofollow == true` on main DB, `-wal`, and `-tshm`; enforce `!O_CREAT` on main for `OpenMode::ReadWriteExisting`; verify `fstat` `is_file()`; check `expected_main_id: Option<(String, FileId)>` via `fstat` and return `SqlitexError::FileReplaced` on mismatch before any mutation.
  - `file_id` uses `symlink_metadata` (`lstat`) and rejects symlinks.
- **Open & Preflight Invariants (`src/turso/conn.rs`)**:
  - Fail closed with `SqlitexError::InvalidOptions` if `opts.enable_vacuum && opts.multiprocess_wal`.
  - When `writable && existing && opts.max_supported_version.is_some()`: open `NoFollowIo` `ReadOnly` preflight, verify `PRAGMA user_version <= max`, capture open-fd `FileId`, and bind writable open to that exact `FileId`.
  - Read-only modes (`ReadOnly`, `StrictReadOnly`, `ImmutableReadOnly`, `StrictReadOnlyImmutableFallback`) MUST NEVER retry writable.
  - `verify_features(conn, require_jsonb)` probes `SELECT jsonb('{"a":1}')` (cached via `AtomicU8`); no generated-columns probe; returns `Ok(())` without DDL when `!require_jsonb`.
  - Retry `LimboError::SchemaUpdated` transparently (up to 3 attempts via `conn.maybe_reparse_schema()`).
  - Port `CancelWatcher` (`HoldGuard` + `conn.interrupt()` + `set_progress_handler(1_000)`) and cancellation-aware `set_busy_handler` (25 ms cap).

## 4. Key Pitfalls & What Not To Do

- Do NOT call `conn.execute("PRAGMA wal_checkpoint(TRUNCATE)", ())` — in Turso `0.8.4`, `PRAGMA wal_checkpoint(...)` returns a row and `execute` raises `Misuse("unexpected row during execution")`; always read and drain the row via query!
- Do NOT route `NoFollowIo` through `turso::core::UnixIO` (which omits `O_NOFOLLOW`) or rely on `symlink_metadata` alone before `open(2)`.
- Do NOT allow `turso_core::OpenFlags::Create` to pass `O_CREAT` on main DB during `OpenMode::ReadWriteExisting`.
- Do NOT forget `#[allow(unsafe_code)]` + `// SAFETY:` comments in `noko-fsafe/src/shared_wal.rs` and verify zero crate-level `#![allow(unsafe_code)]` (`noko-archtest` Rule 4).

## 5. Test Cases

- `noko-fsafe::shared_wal`: `open_nofollow` rejects direct symlink with `ELOOP`, rejects directory/FIFO, `SharedMapping` maps and unmaps aligned and unaligned offsets, `byte_lock`/`byte_unlock` round-trip.
- `noko-sqlitex` (`tests/turso_regressions.rs`, `tests/turso_nofollow_and_recovery.rs`, `tests/turso_cancellation_and_modes.rs`, `tests/turso_watcher_threads.rs`):
  - Direct symlink rejected across `ReadOnly`, `ReadWriteExisting`, `ReadWriteCreate + multiprocess_wal`.
  - Synchronized leaf-to-symlink swap between pre-open check and `open_file` -> rejected with target and sidecars byte-identical.
  - `-wal` and `-tshm` sidecar symlinks rejected without mutating victim files.
  - Regular-file replacement between `ReadOnly` `user_version` preflight and writable open -> `SqlitexError::FileReplaced` without mutating replacement file.
  - Interrupted new-file `BEGIN IMMEDIATE` schema init (`SIGABRT` / I/O `pwrite` fault before `user_version = 1` commit) -> read-only admission sees `user_version = 0`, retry succeeds with `integrity_check = ok`.
  - Interrupted reopen of 50-row uncheckpointed WAL (`pread` fault / child `SIGABRT`) -> retry recovers all 50 rows with `integrity_check = ok`.
  - Multi-process `BEGIN IMMEDIATE` contention (`busy_timeout=0` -> `Busy`, `busy_timeout=5s` waits & commits, `CancellationToken` interrupts busy wait, cross-process DDL `SchemaUpdated` retry).
  - Recursive CTE cancelled via `CancellationToken` inside `#[tokio::test(flavor = "current_thread")]` -> `SqlitexError::Cancelled`.
  - Zero-length `SqlValue::Blob(vec![])` stores `typeof = 'blob'`; P15 JSON subquery boundary passes; `enable_vacuum && multiprocess_wal` returns `InvalidOptions`; `Database::open_in_memory`, `user_version`, `journal_mode`, `params_from_iter`, `Statement::{query_map, query, query_row, execute}`, `Connection::transaction`, `Migrator` (`open_and_migrate`, `UnmigratableSchemaVersion`, `FutureSchemaVersion`), `probe_wal`, `probe_features`, and `verify_features` (caching) all pass.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP="$(python3 -c 'import os,tempfile; print(os.path.realpath(tempfile.gettempdir()))')"`:

1. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-01 cargo check -p noko-fsafe -p noko-sqlitex -p noko-tasks -p noko-store-sqlite -p noko-formal-harness --all-targets` -> exit `0`.
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-01 cargo nextest run -p noko-fsafe -p noko-sqlitex -p noko-archtest` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-01 cargo clippy -p noko-fsafe -p noko-sqlitex -p noko-archtest --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-01 cargo fmt -p noko-fsafe -p noko-sqlitex -p noko-archtest -- --check` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-01 cargo audit` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-01 cargo deny check advisories bans licenses sources` -> exit `0`.

## 7. Completion Criteria

- [ ] `turso = "=0.8.4"` pinned in `Cargo.toml`, `Cargo.lock` locked, `deny.toml` passes workspace `cargo deny check` and `cargo audit`.
- [ ] `noko_fsafe::shared_wal` implemented under audited `unsafe_code = "deny"` and `("noko-sqlitex", "noko-fsafe")` passes `noko-archtest`.
- [ ] `noko_sqlitex::turso::*` facade + `NoFollowIo` implemented with `unsafe_code = "forbid"`, legacy top-level `noko_sqlitex::*` untouched.
- [ ] All ported and new Turso regression, `nofollow`, interrupted-open, cancellation, watcher, and multi-process tests pass.
- [ ] All verification commands above exit `0` and progress log is updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-01` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-01"]`), and pass `CARGO_TARGET_DIR=target/d41-01` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-01`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Revised §3.4 and §5 per `D41-PLAN-02` to include complete `Migrator`, `probe_wal`/`probe_features`, `SqliteOptions` presets/hooks, `Database`/`Connection`/`Statement` methods, `params_from_iter`, and conversion/query error variants.
- 2026-12-13: Corrected `Migration`, `MigrationReport`, and `Migrator` fields and signatures in §3.4 per `D41-PLAN-06` to match `crates/foundation/noko-sqlitex/src/migrate.rs:6–36` verbatim.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-01` and pass `CARGO_TARGET_DIR=target/d41-01` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-01`, superseding the generic Fast Verification `sccache` default.

- 2026-12-13: Implementation started: pinned Turso and added planned manifest and architecture edges, drafted the shared WAL bridge, and added disconnected Turso migration/options modules. The facade, NoFollowIo, regression suite and final gates remain incomplete. Offline Cargo metadata could not fetch uncached antithesis_sdk 0.3.0; resolve the authorized dependency-cache location before completing verification.
- 2026-12-13 (architect): Wave 1-3 blocker was environmental: the Terra sandbox ran Cargo offline and `turso =0.8.4` and its transitive crates were not in the shared Cargo registry cache. Ran `cargo fetch --locked` outside the sandbox; `cargo metadata --offline` and `cargo check --offline -p noko-sqlitex -p noko-fsafe` now succeed. Verification commands stay as planned (`RUSTC_WRAPPER=` and Cargo default home); no new artifact roots needed for downloads.
- 2026-12-13: Blocking shared-WAL byte locks now retry interrupted system calls; focused shared-WAL nextest passed 4 tests. An additive partial Turso module exports error classification, core IO types, owned values, parameter/result and core value conversions, positional parameter adapters, and row lookup; 7 targeted Turso tests passed. An initial Unix NoFollowIo implementation passed 2 focused tests for direct and sidecar symlinks, inode replacement, and missing-file behavior. Database integration, the rest of the facade, recovery and multiprocess coverage, and section 6 gates remain incomplete.
- 2026-12-13: Aligned whole-file locking with Turso's fcntl lock domain; a subprocess contention test passed. NoFollowIo now records typed symlink and replacement failures for future Database translation. The three-crate clippy command passed. Database API error mapping and its regression tests remain incomplete.
- 2026-12-13: A focused Turso core test created and queried a database through NoFollowIo, but its subsequent read-only reopen failed with a WAL coordination lock error. The read-only path remains unresolved and requires a non-mutating coordination mechanism and a passing rerun; the previous clippy run predates this regression addition.
- 2026-12-13: `cargo nextest run -p noko-sqlitex --lib -E 'test(core_can_read_and_write_using_nofollow_io)'` exited 100 (1 failed); full log: `tmp/d41-turso-storage-migration/d41-01-foundation-sqlitex-turso/nofollow-engine-reopen-20261213.log`. The accepted design cites standalone `scratch/probe-084`, but that source directory is absent from this checkout. Resume when the probe or another verified non-mutating WAL coordination mechanism is available, then implement and rerun the required regression.
