# Implementation Plan: D40-02 Memory Change Feed, Admission, and Search Port (`noko-memory`)

- **Plan ID**: `d40-02-memory-changefeed-port`
- **Status**: `In Progress`
- **Wave**: `1`
- **Depends On**: `[]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-search-tantivy.md` (§2, §4.1, §4.2, §4.3, §4.4, §7)
  - `design-docs/specs/architecture.md` (§3.5 `noko-memory`)
  - `design-docs/specs/decisions.md` (`D40`)
- **Write Paths**:
  - `crates/core/noko-memory/src/schema.rs`
  - `crates/core/noko-memory/src/store.rs`
  - `crates/core/noko-memory/src/store/changes.rs`
  - `crates/core/noko-memory/src/store/records.rs`
  - `crates/core/noko-memory/src/store/history.rs`
  - `crates/core/noko-memory/src/store/snapshot.rs`
  - `crates/core/noko-memory/tests/memory_records.rs`
  - `crates/core/noko-memory/tests/history.rs`
  - `crates/core/noko-memory/tests/memory_search_feed.rs`
- **Shared Paths**: `[]`

## 1. Intent & Repository Context

`crates/core/noko-memory` currently implements `MemoryStore::search` by scanning `SELECT id, workflow_id, data FROM memory_entries ORDER BY id` and filtering with `!data.contains(filter)` in `crates/core/noko-memory/src/store.rs:168-232`. Under `D40`, literal memory search moves onto `crates/services/noko-search` (Tantivy) while keeping `noko-memory` strictly in Layer 4 with zero dependency on `noko-search` or `tantivy`.

This plan implements the Layer-4 side of the contract: schema v9 (`memory_change_log` + `memory_store_meta.instance_id`), transactional change-log writes across all five `memory_entries` mutation sites, non-creating root/source-ID helpers, mixed-root read-only SQLite admission in `list_memory_ids`, the `MemoryTextSearcher` port trait, and hydration-bound `load_entries_and_record_references` that re-verifies `workflow_id` and `data.contains(required_substring)` inside the single `IMMEDIATE` reference-recording transaction.

## 2. Non-Goals & Forbidden Changes

- Do NOT add `noko-search`, `tantivy`, or `uuid` to `crates/core/noko-memory/Cargo.toml` (generate 128-bit random hex `instance_id` using existing `ring::rand::SystemRandom` + `SecureRandom::fill`).
- Do NOT introduce any SQLite triggers, virtual tables, custom SQL functions, or hooks.
- Do NOT change `MemoryStore::query_records` or `KvStore::scan_prefix` (bounded regex record queries and KV prefix scans stay unchanged).
- Do NOT retain any SQL substring scan fallback in `MemoryStore::read_matching`.
- Keep every touched Rust file strictly under `1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/core/noko-memory/src/store/history.rs:migrate` (atomic `IMMEDIATE` migration), `crates/core/noko-memory/src/store/records.rs:canonical_payload` (sorted-key JSON), `crates/core/noko-memory/src/digest.rs:sha256_hex`.

### 3.1 `crates/core/noko-memory/src/schema.rs`
- Update `pub(crate) fn create(conn: &Connection) -> rusqlite::Result<()>` to create:
  - `memory_change_log (seq INTEGER PRIMARY KEY AUTOINCREMENT, entry_id INTEGER NOT NULL, op TEXT NOT NULL, at TEXT NOT NULL)`
  - `memory_store_meta (id INTEGER PRIMARY KEY CHECK(id = 1), instance_id TEXT NOT NULL)`
  - Insert a freshly generated random 32-char lowercase hex `instance_id` into `memory_store_meta`.
  - Set `PRAGMA user_version = 9;`.

### 3.2 `crates/core/noko-memory/src/store/changes.rs` (new module)
```rust
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum MemoryChangeOp {
    Upsert,
    Delete,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct MemoryChange {
    pub seq: u64,
    pub memory_id: MemoryId,
    pub entry_id: EntryId,
    pub op: MemoryChangeOp,
    pub at: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct MemoryEntryRecord {
    pub entry_id: EntryId,
    pub workflow_id: String,
    pub canonical_data: String,
    pub data: Value,
}
```
- Internal helpers:
  - `pub(super) fn generate_instance_id() -> Result<String, MemoryError>` (16 random bytes via `ring::rand::SystemRandom` formatted as 32 lowercase hex chars).
  - `pub(super) fn migrate_v8_to_v9(tx: &Transaction<'_>) -> Result<(), MemoryError>`: creates `memory_change_log` and `memory_store_meta`, inserts `instance_id` if absent, backfills `INSERT INTO memory_change_log(entry_id, op, at) SELECT id, 'upsert', '' FROM memory_entries ORDER BY id`, and sets `PRAGMA user_version = 9;`.
  - `pub(super) fn append(tx: &Transaction<'_>, entry_id: EntryId, op: MemoryChangeOp, at: &str) -> Result<(), MemoryError>`.
  - `pub(super) fn admit_memory_db(path: &Path) -> Result<bool, MemoryError>`: opens read-only (`SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NOFOLLOW`); inspects `PRAGMA application_id`, `PRAGMA user_version`, and `SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE type='table' AND name='memory_entries')`. Returns:
    - `Ok(true)` if `application_id == 0`, `user_version` in `7..=9`, and `memory_entries` exists;
    - `Ok(false)` for non-memory SQLite files (`application_id != 0` such as `CacheStore` `1380533064`, or `user_version == 0` without `memory_entries` such as `KvStore` `state.sqlite`);
    - `Err(MemoryError::UnsupportedSchema(v))` if `memory_entries` exists with `user_version > 9`;
    - `Err(...)` on unreadable/corrupt candidate files (never silently skipped).

### 3.3 `crates/core/noko-memory/src/store.rs`
- Update `SearchQuery` and add `MemoryTextSearcher`:
```rust
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SearchQuery {
    pub text: String,
    pub workflow_id: Option<String>,
}
impl SearchQuery {
    #[must_use]
    pub fn new(text: impl Into<String>) -> Self;
    #[must_use]
    pub fn with_workflow(self, workflow_id: impl Into<String>) -> Self;
}

pub trait MemoryTextSearcher {
    fn search_memory_entries(
        &mut self,
        store: &MemoryStore<'_>,
        id: &MemoryId,
        query: &SearchQuery,
    ) -> Result<Vec<EntryId>, MemoryError>;
}
```
- Re-export `MemoryChange`, `MemoryChangeOp`, `MemoryEntryRecord` from `store` (and `pub mod changes;` or `mod changes;` with `pub use`).
- In `MemoryStore::open`: handle `user_version` match arms: `9 => {}`, `8 => changes::migrate_v8_to_v9(&tx)?`, `7 => { records::schema(&tx)?; history::migrate(&tx, id.as_str())?; changes::migrate_v8_to_v9(&tx)?; }`, `0 if is_empty_database(&tx)? => ...`, `other => Err(MemoryError::UnsupportedSchema(other))`.
- Wrap `MemoryStore::save` in `TransactionBehavior::Immediate`, inserting into `memory_entries` and calling `changes::append(&tx, entry_id, MemoryChangeOp::Upsert, &now)?`.
- Remove the `text: Option<&str>` filter from `read_matching` so `read_matching` serves ONLY `load` and `load_all_workflows`.
- Add public methods on `MemoryStore`:
```rust
pub fn root(&self) -> &Path;
pub fn root_exists(&self) -> Result<bool, MemoryError>;
pub fn source_id(&self) -> Result<String, MemoryError>;
pub fn list_memory_ids(&self) -> Result<Vec<MemoryId>, MemoryError>;
pub fn db_instance_id(&self, id: &MemoryId) -> Result<Option<String>, MemoryError>;
pub fn changes_since(&self, id: &MemoryId, seq: u64, limit: usize) -> Result<Vec<MemoryChange>, MemoryError>;
pub fn get_entry(&self, id: &MemoryId, entry_id: EntryId) -> Result<Option<MemoryEntryRecord>, MemoryError>;
pub fn load_entries_and_record_references(
    &self,
    id: &MemoryId,
    entry_ids: &[EntryId],
    workflow_id: Option<&str>,
    required_substring: &str,
) -> Result<Vec<MemoryEntry>, MemoryError>;
pub fn search(
    &self,
    id: &MemoryId,
    query: &SearchQuery,
    searcher: &mut dyn MemoryTextSearcher,
) -> Result<Vec<MemoryEntry>, MemoryError>;
```

### 3.4 Remaining `memory_entries` Write Sites
- `crates/core/noko-memory/src/store/records.rs`:
  - `save_record`: call `super::changes::append(&tx, record_id, MemoryChangeOp::Upsert, &timestamp)?` inside the existing `IMMEDIATE` transaction.
  - `update_record`: call `super::changes::append(&tx, record_id, MemoryChangeOp::Upsert, &self.clock.now().to_rfc3339())?` inside the existing `IMMEDIATE` transaction.
- `crates/core/noko-memory/src/store/history.rs`:
  - `apply` (used by `restore_version`, `undo`, `redo`): pass `at: &str` (`self.clock.now().to_rfc3339()`) and call `super::changes::append(tx, record.record_id, MemoryChangeOp::Upsert, at)?` inside the existing `IMMEDIATE` transaction.
- `crates/core/noko-memory/src/store/snapshot.rs`:
  - `SnapshotAction::Commit`: in BOTH the `UPDATE memory_entries` and `INSERT INTO memory_entries` branches, call `super::changes::append(&tx, rid, MemoryChangeOp::Upsert, &timestamp)?` inside the existing `IMMEDIATE` transaction.

### 3.5 Tests
- `crates/core/noko-memory/tests/history.rs`: update `version_seven_migrates_existing_records` expected `user_version` from `8` to `9` and assert `memory_change_log` backfill + `memory_store_meta.instance_id` presence.
- `crates/core/noko-memory/tests/memory_records.rs`: update `search_text_uses_sorted_keys` to invoke `store.search(&id, &SearchQuery::new(text), &mut test_searcher)` using a lightweight `MemoryTextSearcher` test double and verify sorted-key canonical serialization + reference recording.
- `crates/core/noko-memory/tests/memory_search_feed.rs` (new): comprehensive unit/integration tests for schema migrations, change log atomicity, mixed-root admission, absent-root `root_exists`/`source_id`, and hydration-bound concurrent-update verification.

## 4. Key Pitfalls & What Not To Do

- **`source_id()` on absent root**: MUST NOT call `create_dir_all` or fail with `NotFound` when `self.root` does not exist yet! Walk up to the nearest existing ancestor directory (checking `symlink_metadata` on each existing component to reject symlinks), canonicalize that existing ancestor, reject any `ParentDir` (`..`) component in the non-existent tail, append the remaining normal components, and hash the canonical path bytes via `crate::digest::sha256_hex`.
- **`list_memory_ids()` on mixed `OwnerRoot`**: MUST skip symlinks and non-`.sqlite` files, skip `KvStore` (`state.sqlite`, `user_version == 0`, `kv_entries`) and `CacheStore` (`application_id == 1380533064`), admit v7/v8/v9 `memory_entries` DBs without modifying them during discovery, and fail closed on unreadable/corrupt `.sqlite` files or `memory_entries` DBs with `user_version > 9`.
- **Hydration-bound verification**: `load_entries_and_record_references` MUST return `Ok(Vec::new())` immediately if `entry_ids.is_empty()` without opening/creating the DB. Otherwise, inside ONE `IMMEDIATE` transaction, sort+dedup `entry_ids` ascending, run primary-key `SELECT id, workflow_id, data FROM memory_entries WHERE id = ?1`, verify BOTH `workflow_id` (when `Some`) AND `data.contains(required_substring)` against the exact loaded `data`, skip any row that fails either check (without recording a reference!), and insert `memory_entry_references(entry_id, referenced_at)` ONLY for returned rows.
- **`get_entry`**: MUST NOT record any row in `memory_entry_references`.
- **Concurrent v7/v8 -> v9 migration**: Because migration executes inside `TransactionBehavior::Immediate`, concurrent openers serialize cleanly and backfill `memory_change_log` exactly once.

## 5. Test Cases

- `v7 -> v9` and `v8 -> v9` migration -> backfills existing `memory_entries` rows into `memory_change_log` in `id ASC` order, creates non-empty 32-hex `memory_store_meta.instance_id`, sets `user_version == 9`; concurrent openers migrate once.
- `save`, `save_record`, `update_record`, `restore_version`/`undo`/`redo`, `snapshot(Commit)` -> each appends a strictly increasing `seq` row to `memory_change_log` visible via `changes_since(id, prev_seq, limit)`.
- `list_memory_ids` on a mixed directory containing `KvStore` (`state.sqlite`), `CacheStore` (`cache.sqlite`), a legacy v8 memory DB, a v9 memory DB, and a symlink -> returns only the sorted v8 + v9 memory IDs; corrupt or v10 memory DB returns `Err`.
- `root_exists` / `source_id` on missing `<temp>/nested/memory` -> returns `Ok(false)` and deterministic `source_id` without creating `<temp>/nested/memory`; matches `source_id` after directory creation.
- `MemoryStore::search` with a test `MemoryTextSearcher` that mutates entry 1 from `"Alpha"` to `"Beta"` before returning `vec![1, 2]` (where entry 2 still matches `"Alpha"`) -> returns ONLY entry 2 and inserts exactly one row in `memory_entry_references` (for entry 2, zero for entry 1).
- `MemoryStore::search` with `workflow_id: Some("wf1")` when candidate list includes an entry from `"wf2"` -> returns only `"wf1"` entries in `id ASC` order and records references only for returned rows.

## 6. Verification Commands

Run in the foreground with `CARGO_TERM_QUIET=true` and `mise exec --`:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-memory --test history --test memory_records --test memory_search_feed --test snapshot` -> all four affected test targets (including `version_seven_migrates_existing_records`, `concurrent_version_seven_opens_migrate_only_once`, `memory_records`, `memory_search_feed`, and `snapshot`) pass, exit `0`.
2. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p noko-memory --all-targets -- -D warnings` -> exit `0`.
3. `mise exec -- cargo fmt -p noko-memory -- --check` -> exit `0`.

## 7. Completion Criteria

- [x] Schema v9 (`memory_change_log` + `memory_store_meta`) created and migrated atomically from v7 and v8.
- [x] All five `memory_entries` mutation paths append to `memory_change_log` in the same `IMMEDIATE` transaction.
- [x] `MemoryTextSearcher`, updated `SearchQuery`, `root_exists`, `source_id`, `list_memory_ids` (mixed-root admission), `db_instance_id`, `changes_since`, `get_entry`, and hydration-bound `load_entries_and_record_references` implemented; legacy SQL substring scan removed.
- [x] Targeted `noko-memory` tests, clippy, and fmt pass.

## Progress Log

- 2026-12-13: Plan authored from accepted design `design-docs/specs/design-search-tantivy.md` (D40).
- 2026-12-13: Addressed Step 5 review `PLAN-D40-03`: updated verification command to run `--test history --test memory_records --test memory_search_feed --test snapshot` explicitly so modified v7->v9 migration and snapshot commit tests execute.

- 2026-12-13: Implemented schema v9 creation/migration, transactional memory mutation feed, mixed-root discovery, search port, and live hydration/reference verification. Targeted nextest passed 14/14; crate clippy and fmt checks passed. Evidence is under `tmp/d40-tantivy-only-search/d40-02-memory-changefeed-port/`. Formal review and workflow finalization remain downstream.

- 2026-12-13: Addressed adversarial findings ADV-D40-02-01 and ADV-D40-02-02: reject non-directory/symlink roots, validate discovery filenames before database admission, and set a read-only busy timeout. Regression tests and all four targeted test binaries passed (15/15); clippy and fmt passed using the sccache error fallback. Independent re-review remains downstream.
