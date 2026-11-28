# P0 Foundation: noko-sqlitex, noko-procrun, and noko-kinko Implementation Plan

**Plan ID**: `p0-foundation-sqlite-process`
**Status**: Ready (IMPL-00B Owner-Authorized — Delegated to Child Plans `p0-08`, `p0-09`, `p0-10`, `p0-17`)
**Design Reference**: `design-docs/specs/architecture.md#31-layer-0-foundation-crates`, `#52-security-invariants`, `#71-binding-global-d17--d21-production-start-gate`; `design-docs/specs/dependencies.md#22-filesystem-locking-process-and-storage`; `design-docs/specs/design-lean-verification.md#61-relational-store-modeling-rules`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scoped IMPL-00B Authorization

This umbrella plan specifies `noko-sqlitex` (the sole bundled-SQLite access wrapper and `user_version` schema-generation migrator), `noko-procrun` (argv-only bounded subprocess runner with process-group isolation and kill barrier), and `noko-kinko` (kinko secret-store subprocess client over `noko-procrun`).

**Scoped Owner Authorization (`IMPL-00B`)**: Per `design-docs/specs/architecture.md` §7.1, the project owner's scoped `IMPL-00B` authorization **supersedes the Wave 1 Global D17/D21 gate wording** for the enumerated `IMPL-00B` deliverables while `GATE-0` and `W8-REC-06` remain open and tracked separately. Execution is decomposed into focused child plans: `p0-08-workspace-deps-scaffolds` (Wave 1), `p0-09-noko-sqlitex` (Wave 2), `p0-10-noko-procrun` (Wave 2), and `p0-17-noko-kinko` (Wave 3).

### Scope

- **Included**: `crates/foundation/noko-sqlitex` (`unsafe_code = "forbid"`), `crates/foundation/noko-procrun` (`unsafe_code = "deny"` audited bridge for Unix `pre_exec` process-group setup), and `crates/foundation/noko-kinko` (`unsafe_code = "forbid"`).
- **Excluded**: Domain SQLite table schemas and domain SQL `json(...)` query-site wrapping (`noko-store`, Phase 4); Seatbelt/Bubblewrap/container command rewriting (`noko-sandbox`, Phase 6); JSON-line ACP framing (`noko-acp`, Phase 1).

### Non-Goals and Pitfalls to Avoid

- NEVER execute commands through `/bin/sh -c` in `noko-procrun`; `CommandSpec::path` must be an absolute path with explicit `argv`, and child env setup MUST use `tokio::process::Command::{env_clear,env_remove,envs}` with zero ambient `std::env` calls.
- NEVER leave orphaned descendant processes alive or hang draining pipes after `noko-procrun` returns on timeout, output-limit truncation, or cancellation (`P5` bounded kill-deadline drain).
- NEVER apply persistent PRAGMAs (`PRAGMA journal_mode = WAL`, `PRAGMA auto_vacuum`) or schema writes to an existing database before checking `PRAGMA user_version` generation admission; refusing `found > target` with `FutureSchemaVersion` MUST preserve exact main DB bytes, journal mode, `user_version`, and sidecar state (no `-wal`/`-shm` created).
- NEVER bind empty `&[u8]` slices as SQL `NULL` in `noko-sqlitex`; empty byte slices MUST bind as zero-length `BLOB` (`typeof(?) == 'blob'`, `length(?) == 0`).
- NEVER spawn `kinko` on invalid keys or newline-containing secret values (`\n`/`\r`/`\0`) in `noko-kinko::set_key`/`set` (`P7`); stream valid secrets exclusively via `stdin`, scrub stderr via `noko-redact`, and assert source-backed `kinko 0.1.11` exit-code classifications.

---

## 2. Deliverables and Module Specifications

### Task 1: `noko-sqlitex` — Bundled SQLite Connection, Pragmas, Busy Wait, and Migrator

- **Files**: `crates/foundation/noko-sqlitex/Cargo.toml`, `crates/foundation/noko-sqlitex/src/{lib.rs,error.rs,options.rs,value.rs,conn.rs,migrate.rs,probe.rs}`
- **Lint Boundary**: Inherits `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Public API**:
  - Enum `OpenMode`: `ReadOnly` (falls back to read-write on `SQLITE_CANTOPEN` only when file exists & writable), `StrictReadOnly` (never falls back), `StrictReadOnlyImmutableFallback` (`file:<abs>?mode=ro&immutable=1` when file exists and no `-wal` sidecar exists), `ReadWriteCreate` (creates parent dirs).
  - Struct `SqliteOptions`: `enable_wal: bool`, `enable_foreign_keys: bool`, `busy_timeout: Duration`, `wait_for_locks: bool`, `require_jsonb: bool`, `require_fts5: bool`, `incremental_auto_vacuum_for_new_file: bool`, `nofollow: bool` (`SQLITE_OPEN_NOFOLLOW`, default `true`), `after_open: Option<Arc<dyn Fn(&Connection) -> Result<(), SqlitexError> + Send + Sync>>`.
  - Presets: `SqliteOptions::default()`, `writable_default()`, `writable_runtime_store_default()`, `read_only_default()`.
  - Enum `SqlValue`: `Null`, `Int(i64)`, `Real(f64)`, `Text(String)`, `Blob(Vec<u8>)` (empty `Vec` binds as zero-length `BLOB`, never `NULL`).
  - Enum `SqlitexError` (`thiserror::Error`): `CantOpen`, `Busy`, `Cancelled`, `MissingFeature(&'static str)`, `FutureSchemaVersion { found: u32, max_supported: u32 }`, `UnmigratableSchemaVersion { found: u32, min_supported: u32 }`, `Sqlite(#[from] rusqlite::Error)`, `Io(#[from] std::io::Error)`.
  - Struct `Database` (one owned `rusqlite::Connection` per logical operation):
    - `open(path: &Path, mode: OpenMode, opts: &SqliteOptions, cancel: CancellationToken) -> Result<Self, SqlitexError>` (enforces deterministic pragma order: `foreign_keys`, optional `auto_vacuum = INCREMENTAL` on new file, `journal_mode = WAL` with 10 ms retry on `SQLITE_BUSY`, `busy_timeout` or cancellation-aware 25 ms busy handler, feature probes for JSONB/FTS5/generated columns, `after_open` hook).
    - `with_transaction<T>(&mut self, behavior: TransactionBehavior, f: impl FnOnce(&mut Txn<'_>) -> Result<T, E>) -> Result<T, E>` (shared transaction handle usable across multiple Phase 4/5 stores atomically).
    - `user_version(&self) -> Result<u32, SqlitexError>`, `table_names(&self) -> Result<Vec<String>, SqlitexError>`.
  - Struct `Migration { pub from_version: u32, pub to_version: u32, pub apply: fn(&mut Txn<'_>) -> Result<(), SqlitexError> }` and `Migrator::migrate(db: &mut Database, target: u32, migrations: &[Migration]) -> Result<MigrationReport, SqlitexError>` (runs each step inside `IMMEDIATE` transaction, stamps `PRAGMA user_version = to_version`, refuses `found > target` with `FutureSchemaVersion` without writing).

### Task 2: `noko-procrun` — Bounded Argv-Only Subprocess Runner

- **Files**: `crates/foundation/noko-procrun/Cargo.toml`, `crates/foundation/noko-procrun/src/{lib.rs,error.rs,command.rs,runner_unix.rs,runner_other.rs,proctree.rs,interactive.rs}`
- **Lint Boundary**: Crate manifest sets `[lints.rust] unsafe_code = "deny"`; narrow item-scoped `#[allow(unsafe_code)]` with `// SAFETY:` permitted ONLY for `tokio::process::Command::pre_exec` calling async-signal-safe `setpgid(0, 0)` (and `dup2` for `ExtraFiles` if needed).
- **Public API**:
  - Enum `StreamKind { Stdout, Stderr }`
  - Enum `TerminationProfile`: `TerminateGroup` (`SIGTERM` group + tracked descendants -> rescan -> `SIGKILL` survivors; `SIGKILL` stragglers on normal exit after drain), `AwaitOwner` (signal leader only), `KillGroupAlways` (always `SIGKILL` group on exit/timeout/cancel/limit, wait quiescent, drain EOF, reap leader).
  - Struct `CommandSpec`: `path: PathBuf` (must be absolute, no NUL), `args: Vec<String>`, `env: Vec<(String, String)>`, `inherit_env: bool`, `unset_env: Vec<String>` (explicit `env` overrides win over `unset_env`), `dir: Option<PathBuf>`, `stdin: Option<Vec<u8>>` (streamed in 16 KiB chunks, then closed), `extra_files: Vec<OwnedFd>` (mapped deterministically to child descriptors `fd 3 + i`), `termination: TerminationProfile`, `deadline: Option<InstantUtc>`, `stdout_limit: Option<u64>`, `stderr_limit: Option<u64>`, `output_limit: Option<u64>`, `on_line: Option<Arc<dyn Fn(StreamKind, &[u8]) + Send + Sync>>`, `on_chunk: Option<Arc<dyn Fn(StreamKind, &[u8]) + Send + Sync>>`.
  - Methods `CommandSpec::validate(&self) -> Result<(), ProcrunError>` and `CommandSpec::resolve_env(&self, parent: &[(String, String)]) -> Vec<(String, String)>`.
  - Struct `RunResult`: `stdout: Vec<u8>`, `stderr: Vec<u8>`, `exit_code: i32` (`128 + sig` for signaled exits), `signaled: bool`, `stdout_retained_bytes: u64`, `stdout_invalid_utf8: bool`, `truncated: bool`, `survivors: usize`.
  - Enum `ProcrunError` (`thiserror::Error`): `InvalidCommand(String)`, `Timeout`, `Cancelled`, `OwnershipLost`, `Launch(std::io::Error)`, `Io(std::io::Error)`, `Cleanup(String)`, `Unsupported`.
  - Trait `ProcessRunner: Send + Sync` (`async fn run(&self, spec: CommandSpec, cancel: CancellationToken) -> Result<RunResult, ProcrunError>`) plus `SystemProcessRunner` and `InteractiveChild` (streaming stdin/stdout JSON-line child handle with the same group-kill cleanup on drop/shutdown).

### Task 3: `noko-kinko` — Secret Store Subprocess Client

- **Files**: `crates/foundation/noko-kinko/Cargo.toml`, `crates/foundation/noko-kinko/src/{lib.rs,error.rs}`
- **Lint Boundary**: Inherits `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Public API**:
  - Enum `KinkoError` (`thiserror::Error`): `NotFound`, `NotInstalled`, `Locked`, `PermissionDenied`, `CommandFailed { exit_code: i32, stderr: String }`, `Process(#[from] ProcrunError)`.
  - Struct `KinkoClient` (holds `executable: PathBuf`, `runner: Arc<dyn ProcessRunner>`, `default_timeout: Duration`):
    - `get(&self, key: &str, cancel: CancellationToken) -> Result<String, KinkoError>`
    - `set_key(&self, key: &str, value: &str, cancel: CancellationToken) -> Result<(), KinkoError>` (passes secret via `stdin`, NEVER via argv!)
    - `set(&self, scope: &str, key: &str, value: &str, cancel: CancellationToken) -> Result<(), KinkoError>` (value via `stdin`)
    - `delete(&self, key: &str, cancel: CancellationToken) -> Result<(), KinkoError>`
- **Pitfalls**: Never pass secret values on the CLI argument vector (visible in `ps`); always stream secret values over `stdin` and scrub stderr diagnostics via `noko-redact` when surfacing errors.

---

## 3. Invariants and Required Test Cases

- **`noko-sqlitex` tests**:
  - Feature probes confirm bundled SQLite supports `jsonb()`, `FTS5` (including trigram), generated columns, and `WAL`.
  - `P15` bundled-SQLite JSON subtype subquery-boundary regression: `SELECT json_array(d), json_array(json(d)) FROM (SELECT json('{"k":1}') AS d)` distinguishes unwrapped `["{\"k\":1}"]` from explicit `json(d)` retagged `[{"k":1}]`.
  - Empty `SqlValue::Blob(vec![])` -> `SELECT typeof(?), length(?)` returns `("blob", 0)`.
  - Two connections contending on `BEGIN IMMEDIATE` -> busy wait retries cleanly and aborts promptly when `CancellationToken` fires (`SqlitexError::Cancelled`), and active long query cancels via `sqlite3_interrupt` (`P11`).
  - `StrictReadOnly` never creates or mutates file; pre-PRAGMA generation admission on existing `DELETE`-mode DB (`user_version = 2`) opened for target `1` with WAL requested returns `FutureSchemaVersion` leaving exact main DB file bytes, `journal_mode = DELETE`, `user_version = 2`, and sidecar state (no `-wal`/`-shm`) untouched while a supported-generation DB enables WAL; symlinked DB path refused when `nofollow = true`.
  - Shared `Txn` across two logical table operations rolls back both tables completely when the second returns an error.
- **`noko-procrun` tests**:
  - `CommandSpec::validate`: relative path, NUL in path/args/env/dir, empty env key, env key containing `=` -> `InvalidCommand`.
  - `resolve_env`: `unset_env` removes parent var, explicit `env` override of the same name survives.
  - Process-group kill barrier: child spawns grandchild sleeping 60s -> on cancel or deadline, BOTH child and grandchild are dead before `run` returns (`survivors == 0`), with `P5` bounded kill-deadline pipe drain.
  - `stdout_limit` retains at most cap bytes while draining pipe (child never blocks on SIGPIPE); `output_limit` terminates early with `truncated == true`.
  - `ExtraFiles` descriptor inheritance verifies child reads expected payload from `fd 3`.
- **`noko-kinko` tests** (using counting mock `ProcessRunner`):
  - Pre-spawn `P7` validation: invalid keys (empty, leading `-`, `=`, whitespace/control) AND newline-containing secret values (`\n`/`\r`/`\0`) on BOTH `set_key` and `set` fail pre-spawn with zero runner calls.
  - `set_key` / `set` verify valid secret appears ONLY in `CommandSpec.stdin` and NEVER in `CommandSpec.args`, and stderr errors are scrubbed via `noko-redact`.
  - Source-backed `kinko 0.1.11` exit-code/stderr classifications (traced to `vemna/internal/kinko/{kinko.go,kinko_test.go}`) map deterministically to `NotFound`, `Locked`, `Unavailable`, `PermissionDenied`, `NotInstalled`, or `CommandFailed`.

---

## 4. Module Status and Dependencies

| Task / Module | Target Path | Depends On | Status |
|---------------|-------------|------------|--------|
| `noko-sqlitex` | `crates/foundation/noko-sqlitex/` | `p0-foundation-workspace` | NOT_STARTED |
| `noko-procrun` | `crates/foundation/noko-procrun/` | `p0-foundation-workspace` | NOT_STARTED |
| `noko-kinko` | `crates/foundation/noko-kinko/` | `noko-procrun` | NOT_STARTED |

---

## 5. Verification Commands and Completion Criteria

Executed only after the global D17 gate is satisfied:

- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-sqlitex -p noko-procrun -p noko-kinko` -> all tests pass on macOS and Linux.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-sqlitex -p noko-procrun -p noko-kinko --all-targets -- -D warnings` -> exits `0`.
- `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest` -> verifies `noko-kinko -> noko-procrun` allowed intra-foundation edge and `unsafe_code` lint compliance.

### Completion Criteria

- [ ] Global D17 cross-domain gate satisfied before execution
- [ ] `noko-sqlitex` passes bundled JSONB/FTS5/WAL/busy-wait/migrator/zero-length-blob tests
- [ ] `noko-procrun` enforces argv-only spawning, process-group kill barrier (`survivors == 0`), output caps, and `fd 3+` inheritance
- [ ] `noko-kinko` streams secrets exclusively via stdin and passes mock-runner classification tests
- [ ] All files under 1000 lines; clippy and archtest pass

---

## 6. Progress Log

### Session: 2026-11-28 (Wave 1 Planning)
**Tasks Completed**: Plan authored against accepted design docs (`architecture.md`, `dependencies.md`).
**Blockers**: Execution gated by Global D17 Prerequisite.

## Related Plans

- **Depends On**: `p0-foundation-workspace.md`, Global D17 gate
- **Next**: `p0-foundation-cron-cliargs.md`, `p0-release-supply-chain.md`
