# IMPL-00B Wave 2: noko-sqlitex Implementation Plan

**Plan ID**: `p0-09-noko-sqlitex`
**Status**: In Progress (implementation complete; review pending)
**Parent Umbrella**: `impl-plans/active/p0-foundation-sqlite-process.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`
**Design Reference**: `design-docs/specs/architecture.md` (§§3.1, 5.2, 7.1); `design-docs/specs/dependencies.md` (§2.2); `design-docs/specs/design-lean-verification.md` (§6.1); `design-docs/specs/design-verification-cutover.md` (`P2`, `P11`, `P15`)

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-sqlitex`, the sole bundled-SQLite access wrapper and `PRAGMA user_version` schema-generation admission/migrator for `noko`.

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`). This worker touches ONLY `crates/foundation/noko-sqlitex/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-sqlitex/src`, `crates/foundation/noko-sqlitex/tests`, `impl-plans/active/p0-09-noko-sqlitex.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, or any other crate.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`) or ambient `std::env` reads in `src/`.
- Do NOT implement Phase 4 domain store schemas (`noko-store`) or domain-level `storediff` SQL wrapping (Phase 4 owns query-site `json(...)` wrapping; Phase 0B verifies bundled-SQLite `P15` subtype behavior).
- Do NOT execute `PRAGMA journal_mode = WAL`, `PRAGMA auto_vacuum`, or any write transaction on an existing database before generation admission verifies `user_version <= target`.

---

## 2. Repository Patterns to Follow

- Module layout and re-exports: `crates/foundation/noko-fsafe/src/lib.rs`, `crates/foundation/noko-flock/src/lib.rs`.
- Typed `thiserror::Error` hierarchy: `crates/foundation/noko-httpx/src/error.rs`.
- `CancellationToken` polling/interrupt discipline: `crates/foundation/noko-flock/src/file_unix.rs`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

Files: `crates/foundation/noko-sqlitex/src/{lib.rs,error.rs,options.rs,value.rs,conn.rs,migrate.rs,probe.rs}` and integration tests under `crates/foundation/noko-sqlitex/tests/`.

1. **`error.rs`**:
   - `#[derive(Debug, thiserror::Error)] pub enum SqlitexError`: `CantOpen(String)`, `Busy`, `Cancelled`, `MissingFeature(&'static str)`, `FutureSchemaVersion { found: u32, max_supported: u32 }`, `UnmigratableSchemaVersion { found: u32, min_supported: u32 }`, `SymlinkRejected(PathBuf)`, `Sqlite(#[from] rusqlite::Error)`, `Io(#[from] std::io::Error)`.
2. **`options.rs`**:
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum OpenMode { ReadOnly, StrictReadOnly, StrictReadOnlyImmutableFallback, ReadWriteCreate }`.
   - `pub struct SqliteOptions`: `enable_wal: bool`, `enable_foreign_keys: bool`, `busy_timeout: Duration`, `wait_for_locks: bool`, `require_jsonb: bool`, `require_fts5: bool`, `incremental_auto_vacuum_for_new_file: bool`, `nofollow: bool` (default `true`), `max_supported_version: Option<u32>` (default `None`; when `Some(max)` on an existing file, enforces pre-PRAGMA generation admission!), `after_open: Option<Arc<dyn Fn(&rusqlite::Connection) -> Result<(), SqlitexError> + Send + Sync>>`.
   - Presets: `Default`, `writable_default()`, `writable_runtime_store_default()`, `read_only_default()`.
3. **`value.rs`**:
   - `#[derive(Debug, Clone, PartialEq)] pub enum SqlValue { Null, Int(i64), Real(f64), Text(String), Blob(Vec<u8>) }`.
   - `rusqlite::ToSql` implementation ensuring `SqlValue::Blob(v)` ALWAYS binds as `ValueRef::Blob(v.as_slice())` even when `v.is_empty()` (zero-length `BLOB`, NEVER SQL `NULL`).
4. **`probe.rs`**:
   - Bundled SQLite feature probes verifying: `jsonb()` (`SELECT jsonb('{"a":1}')`), `FTS5` including trigram tokenizer (`CREATE VIRTUAL TABLE temp._probe USING fts5(x, tokenize='trigram')`), generated columns (`CREATE TEMP TABLE _gen_probe(a INT, b INT GENERATED ALWAYS AS (a+1) STORED)`), and `WAL` support. Return `SqlitexError::MissingFeature(name)` on failure.
5. **`conn.rs`**:
   - `pub struct Database` owning `rusqlite::Connection` + `rusqlite::InterruptHandle`.
   - `pub struct Txn<'conn>` wrapping `rusqlite::Transaction<'conn>` (exposing `connection(&self)`, `execute`, `query_row`, `prepare`, `as_raw` so multiple Phase 4/5 stores share one atomic transaction).
   - `Database::open(path: &Path, mode: OpenMode, opts: &SqliteOptions, cancel: CancellationToken) -> Result<Self, SqlitexError>`:
     - Reject immediately with `SqlitexError::Cancelled` if `cancel.is_cancelled()`.
     - When `opts.nofollow == true`: set `OpenFlags::SQLITE_OPEN_NOFOLLOW` AND pre-check `symlink_metadata(path)` when the path exists so symlinks fail closed with `SymlinkRejected`/`CantOpen` without mutating or following targets.
     - Handle `OpenMode` accurately:
       - `ReadWriteCreate`: create parent directories (`create_dir_all`), track `is_new_file = !path.exists()`.
       - `StrictReadOnly`: `SQLITE_OPEN_READ_ONLY` only; never creates or mutates file; never falls back to read-write.
       - `ReadOnly`: try `SQLITE_OPEN_READ_ONLY`; fall back to read-write ONLY on `SQLITE_CANTOPEN` when file already exists and is writable.
       - `StrictReadOnlyImmutableFallback`: try `SQLITE_OPEN_READ_ONLY`; if it fails while file exists and `<path>-wal` sidecar does not exist, open URI `file:<abs>?mode=ro&immutable=1` with `SQLITE_OPEN_URI | SQLITE_OPEN_READ_ONLY`.
     - **CRITICAL GENERATION-ADMISSION ORDERING (`IMPL-00B-DESIGN-05`)**: When `opts.max_supported_version = Some(max)` and `!is_new_file` (an existing file on disk), inspect `PRAGMA user_version` using a non-mutating read-only check (or before any writable PRAGMA/statement) **BEFORE** executing `PRAGMA journal_mode = WAL`, `PRAGMA auto_vacuum = INCREMENTAL`, or any write transaction! If `found > max`, close cleanly and return `Err(SqlitexError::FutureSchemaVersion { found, max_supported: max })` with zero mutations to DB bytes, journal mode, or sidecar files.
     - Wire `CancellationToken` to `rusqlite::InterruptHandle::interrupt()` (`P11`): spawn/attach a lightweight cancellation watcher (cleaned up on `Database::drop` or completion) or guard around busy waits AND active query execution so firing `cancel` interrupts both `busy_handler` (25 ms polling checks `cancel.is_cancelled()`) and long-running statements via `sqlite3_interrupt`, returning `SqlitexError::Cancelled`.
     - Deterministic PRAGMA ordering (for supported/new DBs):
       1. `PRAGMA foreign_keys = ON` (when `opts.enable_foreign_keys`)
       2. `PRAGMA auto_vacuum = INCREMENTAL` (only when `is_new_file && opts.incremental_auto_vacuum_for_new_file` and writable)
       3. `PRAGMA journal_mode = WAL` (when `opts.enable_wal` and writable; retry every 10 ms on `SQLITE_BUSY` respecting `busy_timeout` and `cancel`)
       4. `busy_timeout` or cancellation-aware 25 ms busy handler (when `opts.wait_for_locks`)
       5. Feature probes (`require_jsonb`, `require_fts5`, generated columns)
       6. `after_open` hook
     - Methods: `with_transaction<T, E>(&mut self, behavior: TransactionBehavior, f: impl FnOnce(&mut Txn<'_>) -> Result<T, E>) -> Result<T, E>`, `user_version(&self) -> Result<u32, SqlitexError>`, `journal_mode(&self) -> Result<String, SqlitexError>`, `table_names(&self) -> Result<Vec<String>, SqlitexError>`, `connection(&self) -> &rusqlite::Connection`, `connection_mut(&mut self) -> &mut rusqlite::Connection`, `interrupt_handle(&self) -> rusqlite::InterruptHandle`.
6. **`migrate.rs`**:
   - `pub struct Migration { pub from_version: u32, pub to_version: u32, pub apply: fn(&mut Txn<'_>) -> Result<(), SqlitexError> }`.
   - `#[derive(Debug, Clone, PartialEq, Eq)] pub struct MigrationReport { pub initial_version: u32, pub final_version: u32, pub applied_steps: usize }`.
   - `Migrator::open_and_migrate(path: &Path, opts: &SqliteOptions, target: u32, migrations: &[Migration], cancel: CancellationToken) -> Result<(Database, MigrationReport), SqlitexError>`: sets `max_supported_version = Some(target)` BEFORE opening writable so existing future-generation DBs are rejected BEFORE `PRAGMA journal_mode = WAL` or any persistent PRAGMA runs, then runs `Migrator::migrate(&mut db, target, migrations)`!
   - `Migrator::migrate(db: &mut Database, target: u32, migrations: &[Migration]) -> Result<MigrationReport, SqlitexError>`: checks `found = db.user_version()?`; if `found > target` returns `Err(FutureSchemaVersion { found, max_supported: target })` without writing; if `found == target` returns no-op report; otherwise steps sequentially from `current` to `target`, executing each migration inside `TransactionBehavior::Immediate` and stamping `PRAGMA user_version = to_version` atomically inside that transaction; missing step returns `Err(UnmigratableSchemaVersion { found: current, min_supported })`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT run `PRAGMA journal_mode = WAL` before checking `user_version <= target` on existing DBs (`IMPL-00B-DESIGN-05`) — SQLite immediately mutates header bytes 18–19 and creates `-wal`/`-shm` sidecars!
  - Ensure `CancellationToken` interrupts BOTH busy waits AND long-running recursive CTE queries via `sqlite3_interrupt` (`P11`), and ensure any cancellation watcher thread/task terminates cleanly on `Database::drop` (no leaked threads).
  - Do NOT accidentally bind `SqlValue::Blob(vec![])` as `NULL`.
  - When converting `rusqlite::Error::SqliteFailure` with `SQLITE_INTERRUPT` (or `cancel.is_cancelled()`), map cleanly to `SqlitexError::Cancelled`.
- **Test cases (input -> expected)**:
  - Feature probes on bundled SQLite -> `jsonb()`, `FTS5` (including trigram), generated columns, and `WAL` all succeed.
  - **P15 JSON subtype subquery-boundary regression (`IMPL-00B-DESIGN-06`)**: on bundled SQLite, execute `SELECT json_array(d), json_array(json(d)) FROM (SELECT json('{"k":1}') AS d)` -> column 0 parses as JSON array containing a quoted string `["{\"k\":1}"]`, whereas column 1 parses as JSON array containing a nested object `[{"k":1}]` (distinguishing nested object from quoted string).
  - Empty `SqlValue::Blob(vec![])` bound to `SELECT typeof(?1), length(?1)` -> `("blob", 0)`.
  - **Future-generation non-mutation (`IMPL-00B-DESIGN-05`)**: create an existing SQLite DB in `DELETE` journal mode with `PRAGMA user_version = 2`, snapshot exact file bytes + sidecar presence (`-wal`, `-shm` absent); call `Migrator::open_and_migrate(path, &SqliteOptions::writable_default(), 1, &[], cancel)` -> returns `Err(SqlitexError::FutureSchemaVersion { found: 2, max_supported: 1 })`, exact main DB bytes are byte-for-byte identical, `journal_mode` remains `"delete"`, `user_version` remains `2`, and neither `-wal` nor `-shm` exists.
  - **Supported-generation WAL activation (`IMPL-00B-DESIGN-05`)**: create an existing `DELETE`-mode DB with `user_version = 0`, call `Migrator::open_and_migrate(..., target = 1, ...)` with WAL enabled -> migrates cleanly (`final_version == 1`, `applied_steps == 1`) and `db.journal_mode()? == "wal"`.
  - Contention + cancellation (`P11`): connection A holds `BEGIN IMMEDIATE`; connection B attempts `BEGIN IMMEDIATE` with `CancellationToken` fired after 50 ms -> B aborts promptly with `SqlitexError::Cancelled`; separate test cancels an active long recursive CTE query via `CancellationToken` -> returns `SqlitexError::Cancelled` via `sqlite3_interrupt`.
  - `StrictReadOnly`: opening absent path fails without creating file; opening existing file never mutates it.
  - `nofollow = true`: symlinked DB path -> rejected without opening or mutating symlink target.
  - Shared `Txn` rollback: two table inserts in one `with_transaction` where the second returns `Err` -> both tables rolled back completely.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-sqlitex --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-sqlitex -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-sqlitex --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-sqlitex --locked` -> all feature probe, `P15`, zero-length blob, future-generation non-mutation, WAL, symlink, `P11` cancellation, and shared-txn tests pass.

### Completion Criteria

- [x] All modules (`lib`, `error`, `options`, `value`, `conn`, `migrate`, `probe`) implemented with `unsafe_code = "forbid"` and zero `std::env` in `src/`
- [x] Pre-PRAGMA generation admission verified (future-generation preserves bytes/DELETE/sidecars; supported-generation enables WAL)
- [x] `P15` bundled-SQLite JSON subtype subquery-boundary regression and `P11` `sqlite3_interrupt` tests pass
- [x] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md` §3.1 (`IMPL-00B-DESIGN-05`, `IMPL-00B-DESIGN-06`), `dependencies.md`, and `p0-foundation-sqlite-process.md`.
- Pending Wave 2 execution after `p0-08-workspace-deps-scaffolds`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented SQLite connection options, generation admission, migrations, probes, transaction sharing, value binding, and cancellation watcher.
- Added 10 regression tests including P11, P15, lock timeout, read-only and symlink behavior.
- Scoped check, fmt, clippy, and nextest passed; nextest ran 10 tests. Evidence is under `tmp/impl-00b-p0-foundation-part-b/p0-09-noko-sqlitex/`.
- Formal integrity and adversarial review remain downstream. Raw rusqlite APIs retain rusqlite error types; typed transaction methods map cancellation.

### Session: 2026-11-28 (Adversarial Review Repairs)
- Corrected lazy read-only fallback and feature error propagation (F1), repeated cancellation interrupts and synchronized rollback (F2), and migration generation checks under the immediate transaction (F3).
- Added regression coverage for immutable WAL reads, sidecar rejection, cancellation rollback, concurrent migration and future-generation races.
- Final scoped check, fmt, clippy and nextest passed; nextest ran 15 tests. Evidence: `tmp/impl-00b-p0-foundation-part-b/p0-09-noko-sqlitex/*-final-4.log`. Independent review of repairs remains pending.
