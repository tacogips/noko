# Implementation Plan: D41-01 Foundation Turso Pin, `noko_fsafe::shared_wal`, and Additive `noko_sqlitex::turso` Facade

- **Plan ID**: `d41-01-foundation-sqlitex-turso`
- **Status**: `Ready`
- **Wave**: `1`
- **Depends On**: `[]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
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
  - `crates/core/noko-specialist/Cargo.toml`
  - `crates/core/noko-store-sqlite/Cargo.toml`
  - `crates/core/noko-work/Cargo.toml`
  - `crates/core/noko-runner/Cargo.toml`
  - `crates/services/noko-adapter/Cargo.toml`
  - `crates/services/noko-graphql/Cargo.toml`
  - `crates/services/noko-server/Cargo.toml`
  - `crates/tooling/noko-formal-harness/Cargo.toml`
  - `target`
  - `impl-plans/active/d41-01-foundation-sqlitex-turso.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

Owner decision `D41` replaces bundled SQLite (`rusqlite =0.43.0`) with Turso (`turso = "=0.8.4"`, `default-features = false`, `features = ["pure-rust-crypto"]`) behind `noko-sqlitex`. Because downstream crates currently consume `&rusqlite::Connection`, `rusqlite::Transaction`, `rusqlite::Row`, and `rusqlite::Statement` through `noko-sqlitex`, replacing top-level `noko_sqlitex::*` in Wave 1 would break unmigrated crates.

**Committed baseline at Run 2 HEAD (`543569e9457caa3c910bba7daec12768e380e5c3`, building on WIP `7463889`)**:
- Root `Cargo.toml` and `Cargo.lock` already pin `turso = "=0.8.4"` (`pure-rust-crypto`) and `[profile.dev.package.turso_core] opt-level = 3`.
- Root `Cargo.toml` and the 7 downstream manifests (`noko-memory`, `noko-work`, `noko-runner` dev-dep, `noko-adapter`, `noko-graphql`, `noko-server`, `noko-formal-harness`) already pre-wire `noko-sqlitex`.
- `("noko-sqlitex", "noko-fsafe")` is already allowed in `crates/tooling/noko-archtest/{src/rules.rs,tests/boundaries.rs}`.
- `crates/foundation/noko-fsafe/src/shared_wal.rs` & `shared_wal_other.rs` exist, EXCEPT `shared_wal.rs:314-339` (`whole_file_lock_conflicts_across_processes`) calls `std::env::var_os` inside `src/`, causing 3 `noko-archtest` `EnvIsolation` failures.
- Partial `crates/foundation/noko-sqlitex/src/turso/{error,io,migrate,mod,options,row,value}.rs` exist (`migrate.rs` and `options.rs` are not yet wired into `turso/mod.rs`), `NoFollowIo::with_read_only()` disables shared-WAL coordination, and the 30-test committed compatibility probe suite (`crates/foundation/noko-sqlitex/tests/turso_compat/`) + 3 binary fixtures (`testdata/turso_compat/`) pass.

**Run 3 resume state (HEAD `6c9ff2f`)**:
- At HEAD `6c9ff2f` (`6c9ff2f798316b558266f434451c1befcd638808`), the Wave 1 workspace wiring, `noko-fsafe` `EnvIsolation` relocation, and `noko_sqlitex::turso::*` facade are already wired, formatted, and passing: `zeroize.workspace = true` is present in `noko-sqlitex` and `noko-store-sqlite`, `noko-sqlitex` is promoted to `[dependencies]` in `noko-specialist`, `Cargo.lock` is updated, `whole_file_lock_conflicts_across_processes` is relocated to `crates/foundation/noko-fsafe/tests/shared_wal_lock.rs`, `src/turso/*` and `tests/turso_*.rs` are wired and formatted, `tests/turso_compat/features_and_gaps.rs` asserts the legacy P15 parsed JSON shapes (30/30 passing), and `noko-sqlitex` + `noko-fsafe` pass 184/184 tests (`noko-archtest` clean).
- Remaining `d41-01` deltas to close from HEAD `6c9ff2f`:
  1. Add `SqlitexError::SchemaChanged`, `SqlitexError::is_schema_changed(&self) -> bool`, and `From<LimboError>` mapping `LimboError::SchemaUpdated => SqlitexError::SchemaChanged` in `crates/foundation/noko-sqlitex/src/turso/error.rs` (currently falling through to untyped `SqlitexError::Driver(String)` at `error.rs:75-91`).
  2. Gate `LimboError::SchemaUpdated` retry in `Connection::prepare` (`crates/foundation/noko-sqlitex/src/turso/conn.rs:36-38`) on `self.inner.get_auto_commit()` (matching `Statement::step` at `src/turso/stmt.rs:89-96`, which checks `self.connection.get_auto_commit() && !self.returned_row`), failing closed with `SqlitexError::SchemaChanged` otherwise.
  3. Add the fail-closed `SchemaChanged` unit/integration regression tests in §5 covering typed mapping, explicit-transaction `prepare` and `step` fail-closed behavior, post-row `step` fail-closed behavior, and autocommit pre-row bounded retry.
  4. In `Database::finish_open` (`crates/foundation/noko-sqlitex/src/turso/conn.rs:436-443`), set `PRAGMA synchronous = NORMAL` when `writable && opts.enable_wal` and leave `PRAGMA synchronous = FULL` (`2`) when `writable && !opts.enable_wal` per `design-docs/specs/design-turso-storage.md:219`, and port `wal_uses_synchronous_normal_and_other_modes_keep_the_default` into `crates/foundation/noko-sqlitex/tests/turso_cancellation_and_modes.rs`.
  5. Rerun all §6 verification commands and update the progress log.

This plan completes the remaining Wave 1 foundation work: (1) add `zeroize.workspace = true` to `noko-sqlitex`, pre-add `zeroize.workspace = true` to `noko-store-sqlite`, and promote `noko-sqlitex = { path = "../../foundation/noko-sqlitex" }` from `[dev-dependencies]` to `[dependencies]` in `crates/core/noko-specialist/Cargo.toml` so Wave 2 runs in parallel with `--offline --locked` and zero lockfile races; (2) move `whole_file_lock_conflicts_across_processes` out of `noko-fsafe/src/shared_wal.rs` into `crates/foundation/noko-fsafe/tests/shared_wal_lock.rs` so `noko-archtest` `EnvIsolation` passes cleanly; and (3) complete the synchronous additive `noko_sqlitex::turso::*` facade (`conn`, `stmt`, `cancel`, `probe`, `snapshot`, `migrate`, `options`, lossless native-path `NoFollowIo`) with pure-RAM non-mutating read-only WAL snapshots (`MemoryReadSnapshot` + `ReadOnlyMemorySnapshotIo` + `Database::open_memory_readonly_snapshot`), leaving legacy top-level `noko_sqlitex::*` untouched.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify or remove the existing legacy `rusqlite`-typed top-level `noko_sqlitex::*` API in this plan; all unmigrated crates must continue compiling unchanged.
- Do NOT remove `rusqlite`, `libsqlite3-sys`, `sqlite-plugin`, or `bindgen` yet (removed in `d41-09-promote-facade-and-remove-sqlite`).
- Do NOT relax `unsafe_code = "forbid"` in `crates/foundation/noko-sqlitex/Cargo.toml`; all `unsafe` syscalls (`mmap`/`munmap`, byte-range `fcntl`, Apple `F_FULLFSYNC`) MUST reside strictly inside `crates/foundation/noko-fsafe` with item-scoped `#[allow(unsafe_code)]` and `// SAFETY:` comments.
- Do NOT create named plaintext staging files on disk (e.g. under `/tmp` or `TMPDIR`) for read-only inspection, do NOT retry read-only opens writable, and do NOT open a live path directly without WAL coordination based on an earlier absent/empty `-wal` check or public `OpenMode::ImmutableReadOnly` alone.
- Do NOT call `Statement::run_collect_rows()` or `Statement::run_ignore_rows()` in `turso_core 0.8.4` (they mis-map `StepResult::Interrupt` to `LimboError::Busy`; Row 19).
- Do NOT enable `mimalloc`, `fts`, `experimental_without_rowid`, `experimental_generated_columns`, or `experimental_autovacuum`.
- Do NOT touch Rust source files outside `Write Paths`. Keep every touched Rust file strictly `< 1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/foundation/noko-sqlitex/src/{lib.rs,conn.rs,cancel.rs,options.rs,probe.rs,error.rs}`, `crates/foundation/noko-sqlitex/tests/turso_compat/{support.rs,readonly_races_and_paths.rs}`, and `crates/foundation/noko-fsafe/src/sys_unix.rs:fd_path`.

### 3.1 Workspace Manifests & `zeroize` Pre-Wiring (`Cargo.toml`, `Cargo.lock`, `deny.toml`, `noko-workspace-hack`)
- Verify root `Cargo.toml` pins `turso = { version = "=0.8.4", default-features = false, features = ["pure-rust-crypto"] }` and `[profile.dev.package.turso_core] opt-level = 3`, and verify all 7 pre-wired `noko-sqlitex` manifests (`noko-memory`, `noko-work`, `noko-runner` dev-dep only, `noko-adapter`, `noko-graphql`, `noko-server`, `noko-formal-harness`).
- `crates/foundation/noko-sqlitex/Cargo.toml`: add `zeroize.workspace = true` (already pinned in root `Cargo.toml` as `zeroize = { version = "=1.9.2" }` and cached offline).
- `crates/core/noko-store-sqlite/Cargo.toml`: pre-add `zeroize.workspace = true` so Wave 2 `d41-03` can stream pure-RAM `PinnedInspection` into `Zeroizing<Vec<u8>>` with `--offline --locked` and zero lockfile edits.
- `crates/core/noko-specialist/Cargo.toml`: promote `noko-sqlitex = { path = "../../foundation/noko-sqlitex" }` from `[dev-dependencies]` to `[dependencies]` (removing the duplicate `[dev-dependencies]` entry) so Wave 2 `d41-03` compiles all 7 library files in `crates/core/noko-specialist/src/` under `--offline --locked` (`noko-specialist` already depends on `noko-store-sqlite -> noko-sqlitex` in its normal closure, preserving all `noko-archtest` rules).
- Keep `Cargo.lock`, `deny.toml`, and `crates/foundation/noko-workspace-hack/Cargo.toml` consistent and offline-passing (`cargo audit --no-fetch`, `cargo deny --offline check advisories bans licenses sources`).

### 3.2 `crates/foundation/noko-fsafe`: Audited `shared_wal` Module & `EnvIsolation` Fix
- Retain audited safe helpers in `crates/foundation/noko-fsafe/src/shared_wal.rs` (Unix) and `shared_wal_other.rs` (non-Unix):
  `SharedMapping::{map, ptr, len, is_empty}`, `open_nofollow`, `full_fsync`, `file_lock`, `file_unlock`, `byte_lock`, `byte_unlock`.
- **Mandatory `noko-archtest` fix**: Move `whole_file_lock_conflicts_across_processes` out of `crates/foundation/noko-fsafe/src/shared_wal.rs:314-339` into a dedicated integration test file `crates/foundation/noko-fsafe/tests/shared_wal_lock.rs` (zero `std::env::var_os` inside `crates/foundation/noko-fsafe/src/`).

### 3.3 `crates/tooling/noko-archtest`
- Verify `("noko-sqlitex", "noko-fsafe")` remains allowed in `src/rules.rs` and tested (forward allowed, reverse rejected) in `tests/boundaries.rs`, and verify the full `noko-archtest` crate passes with zero `EnvIsolation` failures.

### 3.4 `crates/foundation/noko-sqlitex`: Complete Additive `pub mod turso` Facade (`src/turso/`)
- Complete and wire `src/turso/{mod.rs,conn.rs,io.rs,snapshot.rs,stmt.rs,row.rs,value.rs,cancel.rs,options.rs,probe.rs,migrate.rs,error.rs}` (`unsafe_code = "forbid"`), keeping every module well under 500 lines.
- Export `pub mod turso;` from `src/lib.rs`, re-exporting `turso::core::{FileId, FileSyncType, SharedWalLockKind, SharedWalMappedRegion, Buffer, Clock, Completion, CompletionError, DatabaseOpts, File, IO, LimboError, MemoryIO, MonotonicInstant, OpenFlags, OpenOptions, SqliteDialect, StepResult, WallClockInstant}` under `noko_sqlitex::turso::core` so `noko-memory` `BoundIo` needs no direct `turso` dependency.
- Complete synchronous facade contract matching every existing `noko-sqlitex` export and downstream caller method so Waves 2–3 require zero edits to `crates/foundation/noko-sqlitex`:
  - `Database`: `open`, `open_with_io`, `open_in_memory(opts, cancel)`, `open_memory_readonly_snapshot(main_bytes: Vec<u8>, wal_bytes: Option<Vec<u8>>, opts: &SqliteOptions, cancel: CancellationToken) -> Result<Self, SqlitexError>`, `connection(&self) -> &Connection`, `connection_mut(&mut self) -> &mut Connection`, `with_transaction`, `interrupt_handle`, `table_names`, `user_version`, `journal_mode`, `close`.
  - `Connection`: `execute`, `execute_batch`, `query_row`, `prepare`, `prepare_cached`, `pragma_query_value`, `pragma_update`, `is_autocommit`, `is_interrupted`, `changes`, `last_insert_rowid`, `transaction(&mut self)`, `transaction_with_behavior(&mut self, behavior)`.
  - `Txn<'conn>`: `connection`, `execute`, `execute_batch`, `query_row`, `prepare`, `prepare_cached`, `commit`, synchronous `Drop` rollback.
  - `Statement<'conn>` / `CachedStatement<'conn>`: `query_map`, `query`, `query_row`, `execute`; `Rows<'stmt>` (`next`); `Row<'row>` (`get<I, T>`, `get_ref`).
  - Parameter & value helpers: `SqlValue`, `Type`, `Null`, `ToSql`, `FromSql`, `Params`, `params!` macro, `params_from_iter`, `OptionalExtension`, `TransactionBehavior`, `OpenMode` (zero-length `Blob(vec![])` bound strictly as `BLOB`).
  - `SqliteOptions` & `AfterOpen`: preserve exact fields and constructors in `src/turso/options.rs` (`enable_wal`, `enable_foreign_keys`, `busy_timeout`, `wait_for_locks`, `require_jsonb`, `incremental_auto_vacuum_for_new_file`, `nofollow`, `max_supported_version`, `after_open`, `multiprocess_wal`, `enable_vacuum`, `enable_attach`; `writable_default`, `writable_runtime_store_default`, `read_only_default`, `Default`).
  - Schema migration (`src/turso/migrate.rs`, matching `src/migrate.rs:6–36` verbatim): `Migration`, `MigrationReport`, `Migrator::{open_and_migrate, migrate}`.
  - Feature & WAL probes (`src/turso/probe.rs`): `probe_features`, `probe_wal`, `verify_features` (JSONB probe `SELECT jsonb('{"a":1}')` cached via `AtomicU8`; no generated-columns probe; returns `Ok(())` without DDL when `!require_jsonb`).
  - `SqlitexError`: retain all variants and helper predicates (`is_busy`, `is_constraint`, `is_read_only`), and define typed variant `SqlitexError::SchemaChanged`, helper predicate `SqlitexError::is_schema_changed(&self) -> bool`, and `From<LimboError>` mapping `LimboError::SchemaUpdated => SqlitexError::SchemaChanged` in `crates/foundation/noko-sqlitex/src/turso/error.rs` (fixing HEAD `6c9ff2f` `error.rs:75-91`, where `LimboError::SchemaUpdated` currently falls through to untyped `SqlitexError::Driver(String)`).

### 3.5 Pure-RAM Read-Only Snapshots (`src/turso/snapshot.rs`: `D41-RO-WAL`, `D41-SNAPSHOT-PAYLOAD-LIFETIME`, `D41-MEMORY-SNAPSHOT-IDENTITY`, `D41-SNAPSHOT-ALLOCATION-FAILURE`)
- Reference pattern: `crates/foundation/noko-sqlitex/tests/turso_compat/support.rs:ReadOnlyMemorySnapshotIo` and `capture_stable_readonly_memory_snapshot`.
- **Per-snapshot isolation**: Both `MemoryReadSnapshot::open_readonly` (used by `ReadOnly`, `StrictReadOnly`, `StrictReadOnlyImmutableFallback`, `ImmutableReadOnly`, and writable preflight `user_version` check) AND `Database::open_memory_readonly_snapshot` MUST:
  1. Allocate a monotonic process-unique `snapshot_id: u64` (`AtomicU64::fetch_add(1, Ordering::Relaxed)` starting at `1`) inside `ReadOnlyMemorySnapshotIo`, with unique virtual path `noko-mem-snapshot-{id}.db` / `noko-mem-snapshot-{id}.db-wal` and unique `FileId { dev: u64::MAX, ino: id * 2 }` / `ino: id * 2 | 1` (never live source inode).
  2. Open via **`turso::core::Database::do_open(io, &main_key, OpenOptions::new(Arc::new(SqliteDialect)).flags(OpenFlags::ReadOnly | OpenFlags::NoLock).db_opts(DatabaseOpts::new()))`** (`use_registry = false`, bypassing Turso's `DATABASE_MANAGER` cache while preserving full WAL replay).
- **Checked sizing, fallible allocation, & bounded-scratch Pass 2**:
  1. **Pass 1**: Open live `main` and lossless `append_os_suffix(live_main, "-wal")` via `O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK` (`SymlinkRejected` on symlink, `CantOpen` on unreadable `-wal`, NEVER retry writable). Convert `meta.len()` with `usize::try_from`, allocate strictly with fallible `Vec::try_reserve_exact`, read in fixed 64 KiB chunks checking `CancellationToken` between chunks, wrap in `Zeroizing<Vec<u8>>`. Map any `usize` overflow or `TryReserveError` immediately to recoverable `SqlitexError::Io(io::Error::new(ErrorKind::OutOfMemory, ...))` without aborting or creating disk files. Classify mid-read growth or shrink immediately as a retriable concurrent mutation without unbounded allocation.
  2. **WAL magic guard**: On any non-empty `-wal` (or non-empty `wal_bytes` passed to `open_memory_readonly_snapshot`), validate `len >= 32` and magic `[0x37, 0x7f, 0x06, 0x82]` or `[0x37, 0x7f, 0x06, 0x83]`; fail closed with `SqlitexError::CantOpen` / `Driver("corrupt WAL header")` on mismatch (preserving `immutable_fallback_checks_generation_and_denies_existing_wal`).
  3. **Pass 2 (bounded-scratch verification)**: Allocate ONLY a single fixed 64 KiB scratch buffer (never a second full copy of `main` or `-wal`) and re-open live `main` and `-wal` via `O_NOFOLLOW` to verify `(st_dev, st_ino, st_size)` and chunk-by-chunk byte equality against Pass 1 buffers (and `NotFound` when `wal_pre` was `None`), checking `CancellationToken`. On race mismatch: retry with bounded backoff `1..25 ms` up to `opts.busy_timeout` when `opts.wait_for_locks`, else fail closed with `SqlitexError::Busy`.
  4. Immediately close live `main`/`-wal` fds, open `ReadOnlyMemorySnapshotIo` via `Database::do_open`, and probe `SELECT count(*) FROM sqlite_schema`.

### 3.6 Lossless Native Unix Paths (`src/turso/io.rs`: `D41-NATIVE-PATH`) & Writable Open/Cancellation Invariants (`src/turso/{conn,stmt,cancel}.rs`)
- **Lossless native paths**: Use `append_os_suffix(base: &Path, suffix: &str) -> PathBuf` everywhere; NEVER `to_string_lossy()` / `Path::display()` for filesystem identity, `open(2)`, or sidecar naming. Inside writable `NoFollowIo`, store native `main_os: PathBuf` + injective lowercase-hex ASCII `logical_main: String` (anchored under UTF-8 parent when valid UTF-8 so Turso's `statfs` check inspects the real mount, else `.noko-native-<hex>`) + `resolve_native_path(&self, requested: &str) -> PathBuf` mapping `logical_main` and `logical_main + suffix` back to exact native bytes.
- **Writable open, initialization PRAGMAs, & preflight binding (`src/turso/conn.rs`)**:
  - Fail closed with `SqlitexError::InvalidOptions` if `opts.enable_vacuum && opts.multiprocess_wal`.
  - When `writable && existing && opts.max_supported_version.is_some()`: run non-mutating `MemoryReadSnapshot` preflight capturing live main fd `fstat` `FileId { dev, ino }`, verify `PRAGMA user_version <= max`, and bind writable `NoFollowIo` to `expected_main_id = Some(admitted_id)` (failing closed with `SqlitexError::FileReplaced` on mismatch before WAL/lock/PRAGMA mutation).
  - **WAL & `synchronous` initialization (`Database::finish_open`, `src/turso/conn.rs:436-443`, per `design-docs/specs/design-turso-storage.md:219`)**: when `writable && opts.enable_wal`, verify `PRAGMA journal_mode = WAL` returns `"wal"` and call `database.conn.pragma_update(None, "synchronous", "NORMAL")?` (matching legacy `crates/foundation/noko-sqlitex/src/conn.rs:180`); when `writable && !opts.enable_wal`, leave `PRAGMA synchronous = FULL` (`2`) untouched (and never weaken downstream explicit `FULL` overrides in `noko-search` or `noko-orchestrator`).
  - **Fail-closed `SchemaUpdated` retry contract (`Connection::prepare` & `Statement::step`, per `design-docs/specs/design-turso-storage.md:116,223`)**: BOTH `Connection::prepare` (`src/turso/conn.rs:36-38`) AND `Statement::step` (`src/turso/stmt.rs:89-96`) MUST check `self.inner.get_auto_commit()` (`self.connection.get_auto_commit()` in `Statement::step`, plus `!self.returned_row` in `Statement::step`) before calling `maybe_reparse_schema()` and retrying (bounded to 3 attempts). Inside an explicit transaction (`!get_auto_commit()`) or after any row has been returned (`self.returned_row`), do NOT call `maybe_reparse_schema()` and do NOT replay: fail closed immediately with `SqlitexError::SchemaChanged` so the caller retries the whole transaction (and propagate `SqlitexError::SchemaChanged` if all 3 autocommit pre-row retries exhaust). Fix HEAD `6c9ff2f`'s two bugs: `src/turso/conn.rs:36-38` currently retries `LimboError::SchemaUpdated` unconditionally without checking `self.inner.get_auto_commit()`, and `src/turso/error.rs:75-91` falls through to `SqlitexError::Driver(String)`.
- **Statement stepping & idle-safe cancellation (`src/turso/{stmt,cancel}.rs`, Row 19)**:
  - Always step statements via `Statement::step()` or `Statement::run_with_row_callback(...)` — NEVER `run_collect_rows()` or `run_ignore_rows()`.
  - Cancellation-aware `set_busy_handler` (exponential backoff capped at 25 ms up to `opts.busy_timeout`, checking `CancellationToken` on every tick) + `CancelWatcher` (`HoldGuard` + `conn.interrupt()` + `set_progress_handler(1_000, ...)` checking `cancel.is_cancelled()` + pre-op `check_cancel(&self.cancel)?` + `Connection::is_interrupted()` checking `cancel.is_cancelled() || inner.is_interrupted()`).

## 4. Key Pitfalls & What Not To Do

- Do NOT call `conn.execute("PRAGMA wal_checkpoint(TRUNCATE)", ())` — in Turso `0.8.4`, `PRAGMA wal_checkpoint(...)` returns a row and `execute` raises `Misuse("unexpected row during execution")`; always query and drain the row!
- Do NOT route `NoFollowIo` through `turso::core::UnixIO` (omits `O_NOFOLLOW`) or rely on `symlink_metadata` alone before `open(2)`.
- Do NOT allow `turso_core::OpenFlags::Create` to pass `O_CREAT` on main DB during `OpenMode::ReadWriteExisting`.
- Do NOT use `Database::open` / `open_file_with_flags` for `ReadOnlyMemorySnapshotIo` — always use `Database::do_open` (`use_registry = false`) with monotonic `snapshot_id`/`FileId` so overlapping snapshots never collide in Turso's global `DATABASE_MANAGER`.
- Do NOT leave `std::env::var_os` inside `crates/foundation/noko-fsafe/src/shared_wal.rs` (`noko-archtest` `EnvIsolation`).
- Do NOT retry `LimboError::SchemaUpdated` without checking `self.inner.get_auto_commit()` in `Connection::prepare` (`src/turso/conn.rs:36-38`) AND `self.connection.get_auto_commit() && !self.returned_row` in `Statement::step` (`src/turso/stmt.rs:89-96`), and do NOT allow `LimboError::SchemaUpdated` to fall through to untyped `SqlitexError::Driver(String)` in `src/turso/error.rs:75-91` — fail closed with `SqlitexError::SchemaChanged`.
- Do NOT omit `pragma_update(None, "synchronous", "NORMAL")` when `writable && opts.enable_wal` in `Database::finish_open` (`src/turso/conn.rs:436-443`), and do NOT lower `PRAGMA synchronous` below `FULL` (`2`) when `writable && !opts.enable_wal`.
- Do NOT weaken or remove any of the 30 tests in `crates/foundation/noko-sqlitex/tests/turso_compat/`.

## 5. Test Cases

- `noko-fsafe`: `shared_wal` unit tests (`open_nofollow` symlink/dir/FIFO rejection, `SharedMapping`, `byte_lock`/`byte_unlock`) + `tests/shared_wal_lock.rs` (`whole_file_lock_conflicts_across_processes`).
- `noko-sqlitex` (`tests/turso_compat/` 30 tests + `tests/turso_regressions.rs`, `tests/turso_nofollow_and_recovery.rs`, `tests/turso_cancellation_and_modes.rs`, `tests/turso_watcher_threads.rs`):
  - Direct symlink rejected across `ReadOnly`, `ReadWriteExisting`, `ReadWriteCreate + multiprocess_wal`.
  - Synchronized leaf-to-symlink swap between pre-open check and `open_file` -> rejected with target and sidecars byte-identical.
  - `-wal` and `-tshm` sidecar symlinks rejected without mutating victim files.
  - Regular-file replacement between `ReadOnly` `user_version` preflight and writable open -> `SqlitexError::FileReplaced` without mutating replacement file.
  - Non-mutating read-only inspection of uncheckpointed multiprocess WAL via `MemoryReadSnapshot` (exact committed rows, uncommitted writer excluded, `0500` dir succeeds, zero `-tshm` created, SHA-256 unchanged, synchronized checkpoint/reset and absent->present WAL races, zero named staging files in `TMPDIR` while held AND after child `abort()`, quiescent source scrub succeeds while snapshot held or after abort).
  - Overlapping pure-RAM snapshots (`MemoryReadSnapshot` AND `Database::open_memory_readonly_snapshot`) across distinct sources and distinct WAL generations -> each returns its own rows and `user_version`.
  - Checked fallible allocation refusal -> recoverable `OutOfMemory` error without process termination or disk staging; corrupt/truncated `-wal` -> fail-closed `CantOpen` / `Driver`; unreadable `-wal` -> `CantOpen` without writable retry.
  - Linux (`#[cfg(target_os = "linux")]`): `immutable_read_only_accepts_non_utf8_path` AND `non_utf8_uncheckpointed_wal` (non-UTF-8 `0xff` DB + non-empty `-wal` -> exact committed rows and zero source mutation).
  - Interrupted new-file `BEGIN IMMEDIATE` schema init (`SIGABRT` / `pwrite` fault before `user_version = 1` commit) -> read-only admission sees `user_version = 0`, retry succeeds with `integrity_check = ok`.
  - Interrupted reopen of 50-row uncheckpointed WAL -> retry recovers all 50 rows with `integrity_check = ok`.
  - Multi-process `BEGIN IMMEDIATE` contention (`busy_timeout=0` -> `Busy`, `busy_timeout=5s` waits & commits, `CancellationToken` interrupts busy wait, cross-process DDL `SchemaUpdated` retry).
  - Fail-closed `SchemaChanged` regressions (`src/turso/{error.rs,conn.rs,stmt.rs}` and `tests/turso_cancellation_and_modes.rs`):
    - `SqlitexError::from(LimboError::SchemaUpdated)` -> `SqlitexError::SchemaChanged` and `is_schema_changed() == true`.
    - `LimboError::SchemaUpdated` during `Connection::prepare` or `Statement::step` inside an explicit transaction (`!is_autocommit()`) -> fails closed immediately with `SqlitexError::SchemaChanged` without calling `maybe_reparse_schema()` or retrying.
    - `LimboError::SchemaUpdated` during `Statement::step` after a row has been returned -> fails closed immediately with `SqlitexError::SchemaChanged` without resetting or replaying.
    - `LimboError::SchemaUpdated` on an autocommit pre-row statement -> retries transparently up to 3 attempts (and returns `SqlitexError::SchemaChanged` on exhaustion).
  - Recursive CTE cancelled via `CancellationToken` inside `#[tokio::test(flavor = "current_thread")]` -> `SqlitexError::Cancelled`; pre-cancelled token on idle connection -> `SqlitexError::Cancelled`.
  - Ported `wal_uses_synchronous_normal_and_other_modes_keep_the_default` (from `crates/foundation/noko-sqlitex/tests/cancellation_and_modes.rs:129-146`) in `crates/foundation/noko-sqlitex/tests/turso_cancellation_and_modes.rs`: writable open with `enable_wal: true` -> `journal_mode == "wal"` and `PRAGMA synchronous == 1` (`NORMAL`); writable open with `enable_wal: false` -> `PRAGMA synchronous == 2` (`FULL`).
  - Zero-length `SqlValue::Blob(vec![])` stores `typeof = 'blob'`; ported P15 `feature_probe_blob_and_json_boundary` in `tests/turso_regressions.rs` asserts parsed `serde_json::Value` shapes `["{\"k\":1}"]` (unwrapped subquery) vs `[{"k":1}]` (explicit `json(d)`); `enable_vacuum && multiprocess_wal` returns `InvalidOptions`; `open_in_memory`, `user_version`, `journal_mode`, `params_from_iter`, `Statement::{query_map, query, query_row, execute}`, `Connection::transaction`, `Migrator`, `probe_wal`, `probe_features`, `verify_features` all pass.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline -p noko-fsafe -p noko-sqlitex -p noko-tasks -p noko-store-sqlite -p noko-specialist -p noko-formal-harness --all-targets` -> exit `0`.
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline -p noko-sqlitex --test turso_compat` -> exit `0` (all 30 probe tests pass).
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline -p noko-fsafe -p noko-sqlitex -p noko-archtest` -> exit `0` (zero `EnvIsolation` failures).
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline -p noko-fsafe -p noko-sqlitex -p noko-archtest --all-targets -- -D warnings` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-fsafe -p noko-sqlitex -p noko-archtest -- --check` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo audit --no-fetch` -> exit `0`.
7. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo deny --offline check advisories bans licenses sources` -> exit `0`.

## 7. Completion Criteria

- [ ] `turso = "=0.8.4"` pinned in `Cargo.toml`, `zeroize.workspace = true` added to `noko-sqlitex` and pre-added to `noko-store-sqlite`, `noko-sqlitex` promoted from `[dev-dependencies]` to `[dependencies]` in `crates/core/noko-specialist/Cargo.toml`, `Cargo.lock` updated, `cargo audit --no-fetch` and `cargo deny --offline check` exit `0`.
- [ ] `whole_file_lock_conflicts_across_processes` moved to `crates/foundation/noko-fsafe/tests/shared_wal_lock.rs` and `noko-archtest` passes with zero `EnvIsolation` failures.
- [ ] Complete `noko_sqlitex::turso::*` facade + lossless native-path `NoFollowIo` + pure-RAM `MemoryReadSnapshot` / `ReadOnlyMemorySnapshotIo` (`Database::do_open`, monotonic `snapshot_id`/`FileId`, checked `try_reserve_exact`, bounded-scratch Pass 2, `Zeroizing<Vec<u8>>`) + `Database::open_memory_readonly_snapshot` + `Database::finish_open` WAL `PRAGMA synchronous = NORMAL` (`enable_wal: true`) / `FULL` (`enable_wal: false`) + `SqlitexError::SchemaChanged` / `is_schema_changed(&self) -> bool` + `From<LimboError>` mapping `LimboError::SchemaUpdated => SqlitexError::SchemaChanged` + strict `get_auto_commit()` gating in both `Connection::prepare` and `Statement::step` (plus `!self.returned_row` in `Statement::step`) + `Statement::step()`/`run_with_row_callback` + idle-safe `CancelWatcher` implemented with `unsafe_code = "forbid"`, leaving legacy top-level `noko_sqlitex::*` untouched.
- [ ] All 30 `turso_compat` tests and all ported/new Turso regression, `nofollow`, pure-RAM read-only snapshot, Linux non-UTF-8, interrupted-open, cancellation, watcher, multi-process, typed/fail-closed `SchemaChanged` (mapping, explicit-transaction `prepare`/`step`, post-row `step`, autocommit pre-row bounded retry), and `wal_uses_synchronous_normal_and_other_modes_keep_the_default` (`tests/turso_cancellation_and_modes.rs`) tests pass.
- [ ] All verification commands above exit `0` and progress log is updated.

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

## Progress Log

- 2026-12-13: Plan authored and amended (round 1 `target/d41-01` artifact root, round 2 `env RUSTC_WRAPPER=`) during Run 1; WIP `7463889` landed Turso pin, manifest pre-wiring, `FoundationDeps`, `shared_wal`, and partial `src/turso/` before blocking on read-only uncheckpointed-WAL inspection.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`, 30-test `turso_compat` green): documented committed baseline, added `zeroize.workspace = true` for `noko-sqlitex` and `noko-store-sqlite`, assigned `noko-fsafe` `EnvIsolation` test move, specified pure-RAM `MemoryReadSnapshot` / `ReadOnlyMemorySnapshotIo` / `Database::open_memory_readonly_snapshot` (`Database::do_open`, monotonic `snapshot_id`/`FileId`, fallible `try_reserve_exact`, bounded-scratch Pass 2, 32-byte WAL magic guard), lossless native Unix path handling (`D41-NATIVE-PATH`), Row 19 statement stepping and idle-safe cancellation invariants, and `--offline` / `--no-fetch` verification commands.
- 2026-12-14 (Step 5 review fix `D41-PLAN-SPECIALIST-MANIFEST`): Added `crates/core/noko-specialist/Cargo.toml` to `writePaths`, instructed promoting `noko-sqlitex` from `[dev-dependencies]` to `[dependencies]`, and added `-p noko-specialist` to verification command 1 so Wave 2 `d41-03` compiles `noko-specialist --lib` cleanly under `--offline --locked`.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-01`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`[]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.

- 2026-12-14 (Step 6 in progress): Added workspace zeroize dependencies to `noko-sqlitex` and `noko-store-sqlite`, promoted `noko-specialist`'s `noko-sqlitex` dependency, updated `Cargo.lock`, and moved the subprocess lock test to `noko-fsafe/tests/shared_wal_lock.rs`. The offline multi-crate check and focused lock and architecture tests passed. The Turso facade, snapshot integration, regression coverage, and final plan gates remain incomplete.
- 2026-12-14 (Step 6 continued): Added native-path mapping with focused macOS tests and drafted unwired `cancel.rs`, `conn.rs`, `probe.rs`, `snapshot.rs`, and `stmt.rs`. These drafts are uncompiled and require integration and review; the full acceptance suite remains outstanding. Linux non-UTF-8 verification requires a Linux environment with the project Rust toolchain and offline dependencies; the current host is macOS and the checked local Linux container has no Rust toolchain.

- 2026-12-14 (Step 6 implementation): Wired the additive Turso facade and added snapshot, path, cancellation, recovery and multi-process tests. All seven plan gates passed: compatibility 30/30, aggregate 229/229, check, clippy, fmt, audit and deny. Linux cross-clippy passed with absolute wrapper paths and both non-UTF-8 tests passed. Completion remains blocked on the unqualified SchemaUpdated retry contract: Turso does not reparse within a transaction and replay after a returned row risks duplicate results. Accept fail-closed propagation in those cases or specify a verified safe equivalent. Evidence: tmp/d41-turso-storage-migration/d41-01-foundation-sqlitex-turso/.
- 2026-12-14 (architect): Resolved the wave-6 blocker by accepting fail-closed `SchemaUpdated` handling inside transactions and after returned rows (see deliverables). Architect check of the current tree: `cargo nextest run --offline -p noko-sqlitex -p noko-fsafe` 184/184 passed; `cargo clippy -p noko-sqlitex -p noko-fsafe --all-targets -D warnings` clean.
- 2026-12-14 (Step 4 revision after Step 5 review `D41-PLAN-01-SCHEMA-CHANGED-CONTRACT` & `D41-PLAN-01-WAL-SYNCHRONOUS-NORMAL`): Updated §1 resume baseline to HEAD `6c9ff2f`, added exact `SqlitexError::SchemaChanged` / `is_schema_changed(&self) -> bool` / `From<LimboError>` mapping contract in §3.4, required `get_auto_commit()` gating in both `Connection::prepare` (`src/turso/conn.rs:36-38`) and `Statement::step` (`src/turso/stmt.rs:89-96`) plus `PRAGMA synchronous = NORMAL` (`writable && opts.enable_wal`) / `FULL` (`writable && !opts.enable_wal`) in `Database::finish_open` (`src/turso/conn.rs:436-443`) in §§3.6 and 4, and added fail-closed `SchemaChanged` and `wal_uses_synchronous_normal_and_other_modes_keep_the_default` regression tests to §§5 and 7.
