# Tantivy-Only Search Engine, Explicit Index/Reindex, Memory Migration, and FTS5 Removal

This specification defines the architecture, concurrency and crash-safety invariants, storage boundaries, CLI behavior, and verification contract for making `crates/services/noko-search` (Tantivy `0.27.0`) the sole full-text search engine in `noko` (`D40`, owner decision 2026-12-13).

## 1. Overview and Scope

To prepare for a future Turso storage backend migration (where SQLite FTS5 is unavailable), `noko` drops all SQLite FTS5 dependencies and consolidates full-text search onto `crates/services/noko-search`:

1. **`crates/services/noko-search`**: Expose explicit incremental `index`, crash-safe and concurrency-safe full `reindex` (including direct `reindex_at` without destructive open-time recovery), and read-only `status` operations with structured reports while upholding the `watermark_never_exceeds_durable_index_commit` invariant.
2. **CLI (`noko search`)**: Expose `noko search index`, `noko search reindex`, and `noko search status` alongside `noko search <query>`, documented in [command.md](command.md).
3. **`crates/core/noko-memory` migration**: Replace SQL-backed substring scanning in `MemoryStore::search` with Tantivy-backed retrieval via a per-memory change feed (`memory_change_log`), source-qualified root identity, and a dependency-inverted search port (`MemoryTextSearcher`), preserving exact literal substring semantics, `(memory_source, memory_id, workflow_id)` scoping, `id ASC` ordering, and transactional reference recording bound to the live hydrated payload.
4. **SQLite FTS5 removal (`crates/foundation/noko-sqlitex` and call sites)**: Remove `SqliteOptions::require_fts5`, the FTS5 trigram probe in `probe.rs`, FTS5 test coverage, and all `require_fts5` references across `crates/`.

**Out of scope**: Do not start the Turso storage migration in this work. Keep `rusqlite` as the storage driver, and do not introduce any new SQLite-only features (FTS5, virtual tables, custom SQL functions, or hooks).

---

## 2. Workspace Audit of SQL-Based Text Search

An exhaustive audit across `crates/` and `src/` establishes the exact migration boundary:

| Crate / Location | Current Mechanism | Classification | Action |
|------------------|-------------------|----------------|--------|
| `crates/core/noko-memory/src/store.rs` (`MemoryStore::search`) | Scans `SELECT id, workflow_id, data FROM memory_entries ORDER BY id` and filters in Rust with `data.contains(filter)` | SQL-backed literal text search | **Migrate to Tantivy** (`noko-search` via `MemoryChangeFeed` + `MemoryTextSearcher`) |
| `crates/core/noko-memory/src/store/records.rs` (`MemoryStore::query_records`) | Indexed `(workflow_id, node_id, registered_at DESC, entry_id DESC)` lookup with bounded byte/row scan + `noko-regexpx` lookaround/backreference regex matching | Bounded regex record query (not SQL FTS; formally modeled in `noko-formal-harness`) | **Keep unchanged** (regex lookaround/backreferences cannot be served by tokenized full-text search) |
| `crates/core/noko-memory/src/kvstore.rs` (`scan_prefix`) | B-tree key-prefix range query (`WHERE scope=?1 AND key>=?2`) | Exact key-prefix lookup | **Keep unchanged** |
| `crates/services/noko-knowledge/src/` | Exact ID/slug/sha256 lookups only; `noko knowledge search` already uses `noko-search` | Already on Tantivy | **No SQL search to migrate** |
| `crates/services/noko-tasks/src/` | Exact ID/status/topic/edge lookups only; task search already uses `noko-search` | Already on Tantivy | **No SQL search to migrate** |
| `crates/services/noko-bot/src/memory.rs` | Exact `WHERE partition=?1` lookups only | Key-value lookup | **No SQL search to migrate** |
| `crates/plugins/{web,webhooky,x,apple}/*` | Exact key lookups (`name`, `(source_id, replay_id)`, `(scope, key)`) or raw macOS snapshot reads; `noko-plugin-apple-schema` searches an in-memory static catalog | No SQL text search | **No SQL search to migrate** (remove `require_fts5` only) |
| `crates/core/noko-work/src/workstore/report/suspension.rs` | Internal synthetic ID prefix check (`id LIKE 'evidence-suspension-candidate-%'`) | Internal ID filter | **Keep unchanged** |
| `crates/core/noko-store-sqlite/` | Schema introspection (`name NOT LIKE 'sqlite_%'`) and `CHECK (... GLOB ...)` constraints | DDL/metadata only | **Keep unchanged** (remove `require_fts5` / `fts5` arg only) |
| `crates/core/noko-pkg`, `crates/core/noko-registry` | Zero-SQL in-memory JSON catalog filters (SQLite forbidden by `noko-archtest`) | Non-SQL catalog search | **Keep unchanged** |

---

## 3. `noko-search` Generation-Directory Architecture and Concurrency

### 3.1 On-Disk Layout (`<app_root>/search-index/`, mode `0700`)

To guarantee that a full `reindex` leaves either the complete old index or the complete new index after any crash and never corrupts or blocks live concurrent readers, Tantivy index files move from the flat root into immutable-identity generation subdirectories:

```text
<app_root>/search-index/           (0700, pinned via noko_fsafe::Root)
├── lifecycle.lock                 (0600, short-held open/cutover lock)
├── sync.lock                      (0600, exclusive cross-process writer/publisher/collector lock)
├── sync.sqlite                    (0600, durable SQLite watermarks + active generation pointer)
└── gen-<generation>-<nonce>/      (0700, active Tantivy MmapDirectory)
    ├── reader.lock                (0600, per-generation shared reader pin)
    ├── meta.json                  (Tantivy index metadata)
    └── <tantivy segment files>
```

### 3.2 Durable Metadata (`sync.sqlite`)

`sync.sqlite` (`PRAGMA synchronous = FULL`) remains the single durable metadata store under `search-index/` with three tables updated atomically inside `TransactionBehavior::Immediate` transactions:

- `sync_state(source TEXT PRIMARY KEY, applied_seq INTEGER NOT NULL, schema_version INTEGER NOT NULL, analyzer_identity TEXT NOT NULL DEFAULT '', source_instance TEXT NOT NULL DEFAULT '')`
  - Source keys:
    - `"tasks"` (`source_instance = ""`)
    - `"knowledge"` (`source_instance = ""`)
    - `"memory:<source_id>:<memory_id>"` (`source_instance = <db_instance_id>` UUID from `memory_store_meta`), where `<source_id>` is the 64-character lowercase SHA-256 hex digest of the canonical `MemoryStore` root path.
- `enrolled_memory_sources(source_id TEXT PRIMARY KEY)`
  - Durable inventory of every memory root `source_id` that has been enrolled via incremental `index` or `reindex` (populated automatically from any `memory:<source_id>:*` rows present in `sync_state`, and pruned only when `reindex` runs with `allow_omitted_memory_sources: true`).
- `index_meta(id INTEGER PRIMARY KEY CHECK(id = 1), active_gen INTEGER NOT NULL, active_dir TEXT NOT NULL, enrollment_unverified INTEGER NOT NULL DEFAULT 0)`
  - Stores the active generation number (`active_gen >= 1`), the single-component relative directory name (`active_dir`, validated against `^gen-[0-9]+(-[0-9a-f]+)?$` with no separators or traversal), and `enrollment_unverified` (`1` when `sync.sqlite` itself was corrupt/unreadable and had to be recreated from scratch during recovery; sticky across subsequent open-time recoveries until an explicitly authorized `reindex` adopts the supplied source set and clears it to `0`).

Legacy v3 flat indexes (where `meta.json` sits directly under `search-index/` and `index_meta` is absent) are handled distinctly by operation:
- On `SearchIndex::open`: because `SCHEMA_VERSION` advances from `3` to `4`, open-time recovery stages an empty v4 generation, publishes it durably, cleans legacy flat Tantivy files (retaining `lifecycle.lock`, `sync.lock`, `sync.sqlite*`), and records `OpenState::Recovered`.
- On explicit `SearchIndex::reindex_at` / `noko search reindex`: **bypasses open-time empty publication and legacy deletion**. The complete legacy v3 flat index and its v3 watermarks remain untouched on disk until the full v4 replacement generation has finished replaying all sources, synced its tree and parent directory, and committed cutover in `sync.sqlite`.

### 3.3 Lock Hierarchy, Generation Publication, and Cleanup Protocol

All operations obey a strict acyclic lock order to eliminate deadlocks and serialize every generation publication and cleanup:

```text
sync.lock (exclusive)  -->  lifecycle.lock (shared | exclusive)  -->  gen-<N>/reader.lock (shared | non-blocking try_lock exclusive)
```

**Core serialization invariant**: Every operation that allocates, publishes, or garbage-collects a generation — including **open-time recovery**, **incremental `index`**, and **full `reindex`** — MUST enter through `sync.lock` (exclusive) before taking `lifecycle.lock`. No operation may ever acquire `sync.lock` while holding `lifecycle.lock`.

- **`SearchIndex::open` (and `open_with_analyzer`)**:
  1. **Fast path**: Acquire `lifecycle.lock` (shared, bounded timeout).
  2. Read `index_meta` and `sync_state` (`tasks` and `knowledge` baseline rows) and validate `SCHEMA_VERSION == 4`, `analyzer_identity == provider.identity()`, and that `active_dir` opens cleanly with matching schema and readable segments.
  3. **Atomic pointer-to-pin handoff**: While STILL holding `lifecycle.lock` (shared), acquire a shared lock on `<active_dir>/reader.lock` and store it on `SearchIndex`. Only then release `lifecycle.lock` (shared) and return with `OpenState::Existing`. Because the reader pins `<active_dir>/reader.lock` before releasing `lifecycle.lock`, no concurrent cutover+cleanup can delete `<active_dir>` between pointer read and pin acquisition; once `lifecycle.lock` is released, long-lived readers never block a subsequent `reindex` cutover.
  4. **Recovery path** (when root is fresh/empty, corrupt, legacy flat, or schema/analyzer mismatched):
     a. **Drop `lifecycle.lock` (shared) first** (preserving the strict `sync.lock -> lifecycle.lock` order).
     b. Acquire `sync.lock` (exclusive, bounded timeout).
     c. Re-read `index_meta` and `sync_state` to check whether another publisher already completed recovery or published a compatible generation while this opener waited. If valid and compatible, acquire `lifecycle.lock` (shared), pin `<active_dir>/reader.lock` (shared), release `lifecycle.lock` and `sync.lock`, and return with `OpenState::Existing`.
     d. Otherwise, distinguish `OpenState::Initialized` (fresh root with no prior `meta.json` or `index_meta` or `sync_state`) from `OpenState::Recovered` (corrupt, legacy flat, or schema/analyzer mismatched).
     e. Allocate `dir_name = gen-<next_gen>-<nonce>` (`0700`) with `reader.lock` (`0600`), create the empty v4 Tantivy index, commit it, verify `reader()`, and execute the **full durability barrier** (Section 3.4: fsync child tree + fsync `search-index/` parent directory).
     f. Acquire `lifecycle.lock` (exclusive, bounded timeout) and execute one `IMMEDIATE` transaction on `sync.sqlite`:
        - **When prior `sync.sqlite` metadata is readable**: read `prior_unverified = index_meta.enrollment_unverified` (default `0` if upgrading from legacy v3 with no `index_meta`), upsert `index_meta(1, next_gen, dir_name, prior_unverified)` (**preserving `enrollment_unverified = 1` across any subsequent open-time recovery — never clearing it during recovery**), preserve every row in `enrolled_memory_sources` (adding any `source_id` extracted from existing `memory:<source_id>:*` rows in `sync_state`), reset **all** existing `sync_state` rows (tasks, knowledge, and every enrolled `memory:<source_id>:<memory_id>`) to `applied_seq = 0, schema_version = SCHEMA_VERSION, analyzer_identity = provider.identity(), source_instance = ''`, and ensure `"tasks"` and `"knowledge"` baseline rows exist at `0`. This guarantees every previously enrolled memory database replays from sequence `0` on next sync while default `reindex` still rejects omission of any enrolled source or unverified coverage.
        - **When `sync.sqlite` itself was corrupt/unreadable and recreated from scratch**: upsert `index_meta(1, next_gen, dir_name, 1)` (`enrollment_unverified = 1`) with fresh baseline `sync_state` (`tasks=0`, `knowledge=0`), signaling in `SearchStatus` that prior enrollment metadata was lost. Default `reindex` fails closed while `enrollment_unverified == 1`; only an explicitly authorized `reindex` (`ReindexOptions { allow_omitted_memory_sources: true }`, CLI `--allow-omitted-sources`) adopts the supplied source set and clears `enrollment_unverified = 0`.
        - Pin `dir_name/reader.lock` (shared) and release `lifecycle.lock`.
     g. Run **best-effort cleanup** (excluding `active_dir`, excluding the current staging dir, skipping any retired `gen-*` whose `reader.lock` returns `WouldBlock`, and removing legacy flat Tantivy files).
     h. Release `sync.lock` and return with `OpenState::Initialized` or `OpenState::Recovered`.

- **Incremental `index` (and `sync` / `sync_from_stores`)**:
  1. Acquire `sync.lock` (exclusive, bounded timeout).
  2. Acquire `lifecycle.lock` (shared, bounded timeout) to inspect `index_meta` and `sync_state` in `sync.sqlite`.
  3. **Stale-writer rebind and analyzer validation**: If `index_meta.active_gen != self.active_gen` (another process ran `reindex` or recovery while this handle was open):
     - Validate that the active generation's `sync_state` baseline rows match `SCHEMA_VERSION == 4` and `self.analyzer_identity`, and that `active_dir` opens with matching schema.
     - If `analyzer_identity` or `schema_version` differs from `self.analyzer_identity`, **fail closed** with `SearchError::Invalid("active search index analyzer or schema changed; reopen index")` without writing or advancing watermarks.
     - Otherwise, re-open `self.index`, register tokenizers (`"noko_text"` from `self`'s analyzer provider and `"noko_raw_trigram"`), open `self.reader`, pin `<active_dir>/reader.lock` (shared), and swap `self.active_gen` / `self.active_dir` / `self._gen_reader_lock` before reading watermarks.
  4. **Refresh committed reader under `sync.lock`**: Even when `active_gen` did not change, call `self.reader.reload()?` before reading watermarks or inspecting live membership so keys committed by a peer handle in the same generation since this handle's last load are visible to `pre_commit_searcher`.
  5. Validate every supplied `MemoryStore` in `SearchSources.memories` (`root_exists`, `source_id`, `list_memory_ids`, `db_instance_id`) and read current `applied_seq` (and `source_instance` for memory sources) from `sync.sqlite` for `"tasks"`, `"knowledge"`, and every admitted memory database.
  6. **Pre-commit durable first-time enrollment**: For any validated supplied `MemoryStore` whose root exists (`root_exists == true`) and whose `source_id` is not yet in `enrolled_memory_sources` (never enrolling absent never-enrolled roots), execute `INSERT OR IGNORE INTO enrolled_memory_sources(source_id) VALUES (?1)` in an `IMMEDIATE` transaction on `sync.sqlite` **before** calling `writer.commit()`, while leaving all `sync_state.applied_seq` rows strictly untouched. If the process crashes after `writer.commit()` publishes that source's first visible documents and before step 7 updates `sync_state`, the source is already durable in `enrolled_memory_sources` (so default `reindex` cannot drop it) while its `applied_seq` stays at its last durable value (`0`), upholding `watermark_never_exceeds_durable_index_commit`.
  7. Apply ordered delta changes to Tantivy using deletion-aware live-membership tracking (Section 3.6), commit Tantivy (`writer.commit()`), reload `self.reader`, and ONLY THEN advance `sync_state` in `sync.sqlite` inside an `IMMEDIATE` transaction (upholding `watermark_never_exceeds_durable_index_commit`).
  8. Consume any pending open-time `OpenState` rebuild marker on `self` into the returned `IndexReport` (Section 3.6).
  9. Release `lifecycle.lock` (shared) and `sync.lock` (exclusive).

- **Full `reindex` (`SearchIndex::reindex_at` / `SearchIndex::reindex`)**:
  1. Acquire `sync.lock` (exclusive, bounded timeout) to serialize against any concurrent `index`, `reindex`, or open-time recovery across processes.
  2. Read current `index_meta` and `sync_state` passively (without triggering open-time recovery or modifying any existing healthy v3 flat or v4 generation layout). Validate omitted-source policy (Section 4.4). Choose `next_gen = active_gen.unwrap_or(0) + 1` and allocate `dir_name = gen-<next_gen>-<nonce>` (`0700`) with `reader.lock` (`0600`).
  3. **Staging phase (without holding `lifecycle.lock`)**: Create a new v4 Tantivy `Index` in `dir_name`, register `"noko_text"` and `"noko_raw_trigram"`, replay every supplied source from sequence `0` in deterministic order (`tasks` by `seq ASC`, `knowledge` by `seq ASC`, `memories` by sorted `source_id` then sorted `MemoryId` then `seq ASC`), call `writer.commit()`, drop `writer`, and verify `new_index.reader()`. Concurrent readers continue serving the complete old generation unblocked.
  4. **Durability barrier before publication** (Section 3.4):
     a. Fsync all committed files inside `gen-<next_gen>-<nonce>/` and the `gen-<next_gen>-<nonce>/` directory fd (`noko_fsafe::Root::sync_tree("", SyncMode::StandardFsync)`).
     b. Fsync the parent `<app_root>/search-index/` directory fd (`parent_root.sync_dir(SyncMode::StandardFsync)`) so the directory entry for `gen-<next_gen>-<nonce>` is durable before metadata references it.
  5. **Atomic publish phase**: Acquire `lifecycle.lock` (exclusive, bounded timeout). Inside ONE `IMMEDIATE` SQLite transaction on `sync.sqlite`, upsert `index_meta` to `(next_gen, dir_name, 0)` (only reached when enrollment was verified OR the caller explicitly reauthorized with `allow_omitted_memory_sources: true`), update `enrolled_memory_sources` to the exact set of supplied existing memory roots (excluding absent never-enrolled roots; pruning omitted sources or adopting the supplied set from unverified state only when `allow_omitted_memory_sources: true`), AND replace `sync_state` with the exact committed `(source, applied_seq, SCHEMA_VERSION, analyzer_identity, source_instance)` rows for `"tasks"`, `"knowledge"`, and all synced memory databases. Pin `dir_name/reader.lock` (shared), bind/swap the `SearchIndex` handle to the new generation, and release `lifecycle.lock`.
  6. **Best-effort cleanup** (still under `sync.lock` exclusive): Exclude `active_dir` (and any in-progress staging dir); for every retired `gen-*` directory, attempt non-blocking exclusive `try_lock` on its `reader.lock` and remove recursively only when acquired (`WouldBlock` leaves the directory intact for live readers to finish safely). Remove any legacy flat v3 Tantivy files at top level of `search-index/` ONLY after cutover has committed.
  7. Release `sync.lock` and return `IndexReport { rebuilt: true, rebuild_reason: Some(RebuildReason::ExplicitReindex), generation: next_gen, ... }`.

### 3.4 Durability Barrier and Crash-Safety Matrix

Modeled after `crates/core/noko-dirtxn/src/dirtxn/journal.rs` (`sync_tree` followed by parent `sync_dir`), durable publication strictly orders:

```text
writer.commit() -> reader() verify -> child sync_tree(fsync) -> parent search-index/ sync_dir(fsync) -> sync.sqlite IMMEDIATE cutover -> cleanup
```

| Crash / Failure Point | On-Disk State After Restart | Reader / Recovery Outcome |
|-----------------------|-----------------------------|---------------------------|
| During staging writes or before `writer.commit()` | `sync.sqlite` still points to prior `gen-<old>` (or healthy legacy v3 flat index) with prior watermarks; prior files untouched | Serves complete prior index; orphan `gen-<next>-<nonce>/` ignored and GC'd by next publisher under `sync.lock` |
| After `writer.commit()`, during child `sync_tree` or parent `sync_dir` failure | `sync.sqlite` still points to prior `gen-<old>` (or healthy legacy v3 flat index) with prior watermarks | Serves complete prior index; watermark never exceeds durable publication |
| After parent `sync_dir`, before `sync.sqlite` cutover commit | `sync.sqlite` still points to prior `gen-<old>` (or healthy legacy v3 flat index) with prior watermarks | Serves complete prior index; watermark never exceeds durable publication |
| After `sync.sqlite` cutover commit, before old-generation / legacy cleanup | `sync.sqlite` durably points to `gen-<next>` whose tree and parent entry are already fsynced, at exact committed sequences | Serves complete new v4 generation; retired `gen-<old>/` or legacy flat files cleaned on next `reindex` or recovery |
| Interruption during first explicit `noko search reindex` on a populated, healthy v3 flat index | `reindex_at` did not call open-time recovery or delete legacy flat files; v3 `meta.json`, segments, and v3 `sync_state` remain untouched | Complete v3 index survives until replacement v4 cutover commits |

Internal test hooks (`reindex_with_fault`) expose deterministic fault-injection boundaries at `BeforeTantivyCommit`, `AfterTantivyCommitBeforeParentSync`, `AfterParentSyncBeforeCutover`, and `AfterCutoverBeforeCleanup`.

### 3.5 Public API and Reports (`crates/services/noko-search`)

```rust
pub struct SearchSources<'a> {
    pub tasks: &'a dyn TaskChangeFeed,
    pub knowledge: &'a dyn KnowledgeStore,
    pub memories: &'a [&'a noko_memory::store::MemoryStore<'a>],
}

#[derive(Debug, Clone, Copy, Default)]
pub struct ReindexOptions {
    /// When false (default), reindex fails closed if sync_state / enrolled_memory_sources
    /// contains previously enrolled memory sources not present in SearchSources.memories,
    /// or if index_meta.enrollment_unverified is set after metadata recreation.
    /// When true, explicitly authorizes adopting the supplied SearchSources as the new
    /// authoritative enrolled set and clearing enrollment_unverified.
    pub allow_omitted_memory_sources: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OpenState {
    Existing,
    Initialized,
    Recovered,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RebuildReason {
    Initialized,
    Recovered,
    ExplicitReindex,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct IndexReport {
    pub documents_indexed: u64,
    pub documents_deleted: u64,
    pub applied_sequences: BTreeMap<String, u64>,
    pub rebuilt: bool,
    pub rebuild_reason: Option<RebuildReason>,
    pub generation: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchStatus {
    pub initialized: bool,
    pub path: PathBuf,
    pub generation: u64,
    pub schema_version: u32,
    pub analyzer_identity: String,
    pub document_count: u64,
    pub documents_by_kind: BTreeMap<String, u64>,
    pub applied_sequences: BTreeMap<String, u64>,
    pub enrollment_unverified: bool,
}
```

- `SearchIndex::open(app_root: &Path) -> Result<Self>` (exposes `open_state(&self) -> OpenState` and `was_rebuilt(&self) -> bool` returning `open_state != OpenState::Existing`)
- `SearchIndex::index(&mut self, sources: &SearchSources<'_>) -> Result<IndexReport>`
- `SearchIndex::index_from_stores(&mut self, tasks: &dyn TaskStore, knowledge: &dyn KnowledgeStore, memories: &[&MemoryStore<'_>]) -> Result<IndexReport>`
- `SearchIndex::reindex(&mut self, sources: &SearchSources<'_>) -> Result<IndexReport>`
- `SearchIndex::reindex_with_options(&mut self, sources: &SearchSources<'_>, options: ReindexOptions) -> Result<IndexReport>`
- `SearchIndex::reindex_at(app_root: &Path, sources: &SearchSources<'_>, options: ReindexOptions) -> Result<(Self, IndexReport)>`
- `SearchIndex::reindex_stores_at(app_root: &Path, tasks: &dyn TaskStore, knowledge: &dyn KnowledgeStore, memories: &[&MemoryStore<'_>], options: ReindexOptions) -> Result<(Self, IndexReport)>`
- `SearchIndex::status(&self) -> Result<SearchStatus>` (refreshes status from `sync.sqlite` and active generation without mutating disk)
- `SearchIndex::inspect_status(app_root: &Path) -> Result<SearchStatus>` (read-only; returns `initialized: false` with zero counts if `<app_root>/search-index` is absent, without creating directories or lock files)
- `SearchIndex::active_generation_path(&self) -> PathBuf` (returns `<app_root>/search-index/<active_dir>`)
- Existing `sync` and `sync_from_stores` delegate to `index` / `index_from_stores` with `memories: &[]` for backward compatibility.

### 3.6 Ordered Live-Membership Counting and Rebuild Propagation Rules

Both incremental `index` and full `reindex` compute `documents_indexed` and `documents_deleted` from **ordered, deletion-aware live membership** at each change in the batch:

- Under `sync.lock`, incremental `index` first calls `self.reader.reload()?` and captures `pre_commit_searcher = self.reader.searcher()` so documents committed by peer handles in the same generation are visible before counting.
- Maintain a per-batch map `batch_live: HashMap<String, bool>` tracking buffered state for keys touched in the current batch.
- For any `doc_key`, `is_live(doc_key)` returns:
  - `batch_live[doc_key]` when `doc_key` has already been touched in the current buffered batch,
  - `false` during full `reindex` (fresh empty generation), or
  - for untouched keys during incremental `index`, a **deletion-aware exact-key lookup** on `pre_commit_searcher`:
    `pre_commit_searcher.search(&TermQuery::new(Term::from_field_text(fields.doc_key, doc_key), IndexRecordOption::Basic), &tantivy::collector::Count)? > 0`
    (MUST NOT use raw `Searcher::doc_freq`, because Tantivy's term dictionary frequency includes deleted postings until segment merge and would miscount a second tombstone in a later commit before merge!).
- **Upsert (document present)** for `doc_key`: issue `delete_term(doc_key)` + `add_document`, increment `documents_indexed += 1`, set `batch_live[doc_key] = true`. Repeated upserts of the same key within one batch (when not pre-coalesced by an adapter) each count as an indexed write and keep `batch_live[doc_key] = true`.
- **Tombstone (document absent)** for `doc_key`: check `was_live = is_live(doc_key)`, issue `delete_term(doc_key)`, increment `documents_deleted += 1` **only if `was_live` is `true`**, and set `batch_live[doc_key] = false`. Thus:
  - Absent key + upsert then tombstone in one batch -> `documents_indexed = 1, documents_deleted = 1`, zero live documents.
  - First committed deletion reports `1`; a duplicate tombstone in the same batch OR in a later commit before segment merge reports `0`.
  - A peer handle committing a key in the same generation followed by another handle deleting that key reports `1` after the `self.reader.reload()?` refresh under `sync.lock`.
- **Confirmed removed or replaced memory database** (`memory:<source_id>:<memory_id>`): enumerate currently live `doc_key`s for `(source_id, memory_id)` (respecting `batch_live`), delete them, set each `batch_live[doc_key] = false`, and increment `documents_deleted` by the exact number of live documents removed.
- **Rebuild propagation (`rebuilt` and `rebuild_reason`)**:
  - `SearchIndex` retains `pending_open_rebuild: Option<RebuildReason>` initialized to `Some(Initialized)` for `OpenState::Initialized`, `Some(Recovered)` for `OpenState::Recovered`, and `None` for `OpenState::Existing`.
  - The first incremental `index()` call on a handle consumes `pending_open_rebuild`: if `Some(reason)`, `IndexReport` reports `rebuilt: true, rebuild_reason: Some(reason)` (so `noko search index` accurately reports corruption recovery or initial creation and distinguishes them); subsequent `index()` calls on the same handle report `rebuilt: false, rebuild_reason: None`.
  - `reindex` / `reindex_at` always clears `pending_open_rebuild` and reports `rebuilt: true, rebuild_reason: Some(RebuildReason::ExplicitReindex)`.

---

## 4. Schema Version 4 and `noko-memory` Migration

### 4.1 Crate Layering Boundary (Zero Cycles)

`crates/core/noko-memory` sits in Layer 4 (`crates/core/*`) and MUST NOT depend on Layer 5 `crates/services/noko-search` or on `tantivy`. Conversely, `crates/services/noko-search` (Layer 5) depends downward on `crates/core/noko-memory` (Layer 4), satisfying all `noko-archtest` rules.

```mermaid
flowchart TB
    CLI["noko CLI / Composition Root"]
    SEARCH["crates/services/noko-search (Layer 5)\nImplements MemoryTextSearcher\nOwns Tantivy Index"]
    MEM["crates/core/noko-memory (Layer 4)\nDefines MemoryChangeFeed + MemoryTextSearcher port\nOwns memory_entries + memory_change_log + memory_store_meta + memory_entry_references"]
    CLI --> SEARCH
    CLI --> MEM
    SEARCH --> MEM
```

### 4.2 Exact Literal Substring Contract Decision (`noko-memory`)

**Decision**: Preserve exact, case-sensitive, punctuation-preserving literal substring semantics for `MemoryStore::search` over canonical sorted-key JSON (`data.sort_all_objects()`), rather than replacing it with tokenized full-text matching.

**Rationale**: `crates/core/noko-memory/src/store.rs` documents `SearchQuery` as a literal substring query over serialized JSON, and existing contract test `search_text_uses_sorted_keys` (`crates/core/noko-memory/tests/memory_records.rs`) queries verbatim JSON syntax (`{"a":{"b":3,"y":2},"z":1}`). The existing `"noko_text"` analyzer (`SimpleTokenizer` + `LowerCaser` + `CjkBigramFilter`) strips punctuation and folds case, which would break that contract.

**Tantivy Schema (`SCHEMA_VERSION = 4`)**:
- Retains existing fields (`doc_key`, `kind`, `topic`, `class`, `library`, `title`, `body`, `updated_at`).
- Adds source-qualified memory-scoping and exact-substring fields:
  - `memory_source`: `STRING | STORED` (64-char SHA-256 hex digest of canonical `MemoryStore` root path; populated for `kind = "memory"`)
  - `memory_id`: `STRING | STORED` (populated for `kind = "memory"`)
  - `workflow_id`: `STRING | STORED` (populated for `kind = "memory"`)
  - `entry_id`: `i64` (`STORED`, populated for `kind = "memory"`)
  - `raw_trigrams`: `Text("noko_raw_trigram", WithFreqsAndPositions)` (not stored; indexed from exact canonical serialized JSON for `kind = "memory"` documents)
- `"noko_raw_trigram"` is a pure-Rust `CharTrigramTokenizer` that emits every contiguous 3-Unicode-char window at consecutive positions `0, 1, 2, ...` with zero lowercasing and zero punctuation stripping.
- Memory documents are indexed with:
  - `doc_key = format!("memory:{source_id}:{}:{}", memory_id.as_str(), entry_id)`
  - `kind = "memory"`
  - `topic = owner:local` (`LOCAL_OWNER_SCOPE`)
  - `memory_source = source_id`, `memory_id`, `workflow_id`, `entry_id`
  - `body` = canonical sorted-key JSON string (stored and indexed under `"noko_text"`)
  - `raw_trigrams` = canonical sorted-key JSON string (indexed under `"noko_raw_trigram"`)

**Authorization and Scope Isolation**:
- `SearchScope::All` in `SearchIndex::retrieve` explicitly restricts `kind` to `item OR note`, ensuring memory JSON records never pollute task/knowledge search results or exhaust `MAX_CANDIDATES` / `MAX_HITS`, and preserving `ResearchEngine` isolation.
- `SearchIndex::search_memory` (and its `MemoryTextSearcher` implementation) constructs a Tantivy `BooleanQuery` with mandatory filters:
  - `topic == owner:local` (facet filter inside Tantivy)
  - `kind == "memory"`
  - `memory_source == store.source_id()?` (mandatory cross-root isolation inside Tantivy)
  - `memory_id == id.as_str()`
  - `workflow_id == wf` (when `query.workflow_id` is `Some(wf)`)
  - Text clause based on Unicode char length `L` of `query.text`:
    - `L == 0..=2`: `AllQuery` within the scoped `(memory_source, memory_id, optional workflow_id)` Tantivy posting set (no SQL scan).
    - `L == 3`: `TermQuery` on `raw_trigrams` (avoids Tantivy's `PhraseQuery` >= 2 terms requirement).
    - `L >= 4`: `PhraseQuery::new_with_offset` over the consecutive trigrams of `query.text`, capped to a bounded prefix window (first 64 trigrams) so arbitrarily long queries remain bounded.
- Every candidate returned by Tantivy is verified with `stored_body.contains(&query.text)` (zero false positives, exact literal equivalence for all lengths including 0, 1, 2, and >66 chars), mapped to `entry_id`, deduplicated, and sorted ascending by `entry_id`.

### 4.3 `noko-memory` Change Feed (Schema v9), Database Admission, and Bound Hydration

Each per-memory SQLite file `<memory_root>/<memory_id>.sqlite` upgrades atomically from schema v7/v8 to **schema v9** inside `MemoryStore::open`'s `TransactionBehavior::Immediate` block (no SQLite triggers or virtual tables):

- Adds tables:
  ```sql
  CREATE TABLE memory_change_log (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      entry_id INTEGER NOT NULL,
      op TEXT NOT NULL,
      at TEXT NOT NULL
  );
  CREATE TABLE memory_store_meta (
      id INTEGER PRIMARY KEY CHECK(id = 1),
      instance_id TEXT NOT NULL
  );
  ```
- On `v8 -> v9` migration (and `v7 -> v8 -> v9`), generates a fresh UUIDv4 `instance_id` in `memory_store_meta`, backfills all existing rows:
  ```sql
  INSERT INTO memory_change_log(entry_id, op, at)
  SELECT id, 'upsert', '' FROM memory_entries ORDER BY id;
  ```
  and sets `PRAGMA user_version = 9`. Future versions `> 9` continue failing closed with `MemoryError::UnsupportedSchema`.
- Every mutation to `memory_entries` appends a row to `memory_change_log` in the **same `IMMEDIATE` transaction**:
  - `MemoryStore::save` (wrapped in an `IMMEDIATE` transaction)
  - `MemoryStore::save_record`
  - `MemoryStore::update_record`
  - `store::history` (`restore_version`, `undo`, `redo`)
  - `store::snapshot` (`SnapshotAction::Commit` insert/update paths)
- **Mixed-root database admission (`MemoryStore::list_memory_ids`)**:
  - Host `OwnerRoot` directories (`<root>/.noko/host-state/owners/<hash>`) colocate `KvStore` (`state.sqlite`, `user_version = 0`, `kv_entries`), `CacheStore` (`application_id = 1380533064`, `user_version = 2`), and `MemoryStore` (`<memory_id>.sqlite`, `user_version IN (7, 8, 9)`, `memory_entries`).
  - `list_memory_ids(&self)` returns `Ok(Vec::new())` if `self.root` does not exist; otherwise iterates regular non-symlink `<stem>.sqlite` entries where `MemoryId::new(stem)` succeeds, opens each read-only (`SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NOFOLLOW`, zero writes), and inspects `PRAGMA application_id`, `PRAGMA user_version`, and `sqlite_schema`:
    - **Admit**: `application_id == 0`, `user_version IN (7, 8, 9)`, and table `memory_entries` exists. (Legacy v7/v8 DBs are admitted and migrated atomically to v9 on write/sync open.)
    - **Skip cleanly**: non-memory SQLite files such as `KvStore` (`user_version == 0` with `kv_entries`), `CacheStore` (`application_id == 1380533064`), or any other SQLite file with `application_id != 0` or `user_version == 0` lacking `memory_entries`.
    - **Fail closed**: unreadable/corrupt candidate files or a `memory_entries` DB with `user_version > 9` return an error (never misclassified as removed).
- `MemoryStore` exposes:
  - `root(&self) -> &Path` and `root_exists(&self) -> Result<bool, MemoryError>` (inspects `symlink_metadata(&self.root)` without creating directories: returns `Ok(true)` for a real directory, `Ok(false)` on `NotFound`, and `Err` on symlink, non-directory, or permission/I/O error).
  - `source_id(&self) -> Result<String, MemoryError>`: computes the deterministic 64-char lowercase SHA-256 hex digest of the canonicalized root path **without creating directories or databases**. If `self.root` exists (real directory, non-symlink), canonicalizes `self.root` directly. If `self.root` does not exist (`NotFound`), walks up to the nearest existing ancestor directory (rejecting symlinks on existing components and rejecting `..` in remaining components), canonicalizes that existing ancestor, appends the remaining normal components, and hashes the resulting canonical path. Returns `Err` on symlinks, non-directories, or unreadable ancestors.
  - `list_memory_ids(&self) -> Result<Vec<MemoryId>, MemoryError>` (sorted validated admitted `MemoryId`s; returns `Ok(Vec::new())` when `root_exists() == Ok(false)`)
  - `db_instance_id(&self, id: &MemoryId) -> Result<Option<String>, MemoryError>` (returns `memory_store_meta.instance_id` after opening/migrating existing DB, `Ok(None)` if absent)
  - `changes_since(&self, id: &MemoryId, seq: u64, limit: usize) -> Result<Vec<MemoryChange>, MemoryError>`
  - `get_entry(&self, id: &MemoryId, entry_id: EntryId) -> Result<Option<MemoryEntryRecord>, MemoryError>` (read-only lookup without recording references)
  - `load_entries_and_record_references(&self, id: &MemoryId, entry_ids: &[EntryId], workflow_id: Option<&str>, required_substring: &str) -> Result<Vec<MemoryEntry>, MemoryError>`:
    - Returns `Ok(Vec::new())` immediately if `entry_ids` is empty (without creating the DB).
    - Opens `<memory_id>.sqlite` in a single `TransactionBehavior::Immediate` transaction and prepares a primary-key lookup `SELECT id, workflow_id, data FROM memory_entries WHERE id = ?1` over deduplicated `id ASC`-sorted `entry_ids` (strictly bounded to Tantivy's candidate set; no dynamic SQL parameter limits and no SQL table scan).
    - **Bound payload verification**: For each hydrated live row, verifies BOTH optional `workflow_id` AND `data.contains(required_substring)` against the exact live canonical `data` string loaded in this transaction. If a concurrent update mutated the row to a non-matching payload (or changed workflow / deleted the row) between Tantivy query and hydration, that row is **dropped** and receives **no reference**.
    - Inserts `memory_entry_references(entry_id, referenced_at)` **only for rows actually returned**, in the same `IMMEDIATE` transaction, preserving `id ASC` order.
- `SearchQuery` carries `pub text: String` and `pub workflow_id: Option<String>` (with `SearchQuery::new(text)` and `with_workflow(workflow_id)` helpers).
- `MemoryTextSearcher` trait in `noko_memory::store`:
  ```rust
  pub trait MemoryTextSearcher {
      fn search_memory_entries(
          &mut self,
          store: &MemoryStore<'_>,
          id: &MemoryId,
          query: &SearchQuery,
      ) -> Result<Vec<EntryId>, MemoryError>;
  }
  ```
- `MemoryStore::search(&self, id: &MemoryId, query: &SearchQuery, searcher: &mut dyn MemoryTextSearcher) -> Result<Vec<MemoryEntry>, MemoryError>`:
  - Calls `searcher.search_memory_entries(self, id, query)?` (where `SearchIndex`'s implementation incrementally syncs that `store`'s changes under `source_id`, then queries Tantivy with mandatory `memory_source`, `memory_id`, optional `workflow_id`, and `topic == owner:local`).
  - Calls `self.load_entries_and_record_references(id, &entry_ids, query.workflow_id.as_deref(), &query.text)`.
  - Removes the legacy SQL substring scan (`text.is_some_and(|filter| !data.contains(filter))`) completely from `read_matching`.

### 4.4 Authorized Memory Source Coverage, Absent Roots, Replacement, and Omitted-Source Policy

- **CLI (`LocalOwner` scope)**:
  - `noko search index` and `noko search reindex` cover the composition root's authoritative local stores: `<app_root>/tasks/tasks.sqlite`, `<app_root>/knowledge/knowledge.sqlite`, and `<app_root>/memory` (matching `src/commands/maintenance/memory.rs`). The CLI NEVER scans `<app_root>/.noko/host-state/owners/*` or arbitrary caller paths (owner-isolated roots remain governed by authenticated host grants).
  - **Ordinary task and knowledge queries (`noko search <query>` and `noko knowledge search <query>`)** synchronize **only `tasks` and `knowledge`** (`memories: &[]`), remaining completely independent of local memory-store health because `SearchScope::{All, Knowledge, Tasks}` never returns `kind = "memory"` documents. Authorized memory ingestion runs on management commands (`noko search index`, `noko search reindex`) and literal memory search (`MemoryStore::search`).
- **Host / library callers**: Pass one or more explicitly authorized `MemoryStore` roots in `SearchSources.memories` (or bind a dedicated owner-scoped `SearchIndex` per `OwnerRoot`). Because every memory document and cursor is qualified by `source_id`, multiple authorized roots sharing one index remain strictly isolated.
- **Missing, never-enrolled root vs previously enrolled root vs inaccessible root**:
  - **Missing, never-enrolled root**: When `store.root_exists()?` is `false` AND `store.source_id()?` is **not** present in `enrolled_memory_sources` (e.g., a fresh `<app_root>` before `<app_root>/memory` has ever been created), `index` and `reindex` treat that root as an empty input (zero memory databases) **without creating `<app_root>/memory` or any SQLite database** and without enrolling it in `enrolled_memory_sources`.
  - **Previously enrolled root whose directory has disappeared**: When `store.root_exists()?` is `false` AND `store.source_id()?` **is** present in `enrolled_memory_sources`, `index` and `reindex` **fail closed** (unless `reindex` is explicitly invoked with `allow_omitted_memory_sources: true`), preventing silent loss of a previously enrolled root whose directory was accidentally moved or unmounted.
  - **Inaccessible root or DB error**: When `root_exists`, `list_memory_ids`, or `db_instance_id` returns an I/O, permission, symlink, or `user_version > 9` error, `index` and `reindex` fail closed without deleting existing documents or watermarks.
- **Confirmed removal vs replacement vs omission**:
  - **Confirmed single-DB removal**: When a supplied `MemoryStore` root directory exists and is readable (`list_memory_ids` succeeds) and a previously tracked `"memory:<source_id>:<id>"` no longer appears in `list_memory_ids`, incremental `index` deletes all Tantivy documents matching `(memory_source == source_id, memory_id == id)` (counting actual live deletions) and removes its `sync_state` row.
  - **Confirmed replacement**: When `db_instance_id` for `"memory:<source_id>:<id>"` differs from `sync_state.source_instance`, incremental `index` deletes all prior Tantivy documents for `(source_id, id)` and replays the replacement database from sequence `0`, updating `source_instance` and `applied_seq` after `writer.commit()`.
  - **Omitted memory source**:
    - During incremental `index`: previously indexed `"memory:<other_source_id>:*"` entries and `enrolled_memory_sources` rows not present in `SearchSources.memories` are left completely untouched.
    - During full `reindex`: by default (`ReindexOptions { allow_omitted_memory_sources: false }`):
      - If `index_meta.enrollment_unverified == 1` (prior `sync.sqlite` was corrupt and recreated, and coverage has not yet been reauthorized), `reindex` **fails closed** (`SearchError::Invalid("memory source enrollment is unverified; reindex requires explicit source-set reauthorization")`), leaving the active generation and `enrollment_unverified = 1` intact.
      - If `enrolled_memory_sources` (or `sync_state`) contains any `source_id` not supplied in `SearchSources.memories`, `reindex` **fails closed** (`SearchError::Invalid("omitted previously enrolled memory source during reindex")`) — including after an open-time recovery on a readable `sync.sqlite` or after an interrupted first `index` of a newly enrolled source — so a partial source list cannot silently drop indexed memory.
      - Only when the caller explicitly passes `ReindexOptions { allow_omitted_memory_sources: true }` (CLI `--allow-omitted-sources`) does `reindex` adopt the supplied `SearchSources.memories` (excluding absent never-enrolled roots) as the new authoritative `enrolled_memory_sources` set and clear `enrollment_unverified = 0`.

---

## 5. CLI Interface (`noko search`)

### 5.1 Subcommands and Dispatch Rules

`noko search` retains its query form and adds three management subcommands:

- `noko search <query> [--scope all|knowledge|tasks] [--topic <slug>] [--class <tag-class>]... [--limit <1..=50>] [--jev-filter] [--jev-threshold <0..=1>] [--jev-mode noul|score] [--output text|json]`
- `noko search index [--output text|json]`
- `noko search reindex [--allow-omitted-sources] [--output text|json]`
- `noko search status [--output text|json]`

Dispatch rules (consistent with `noko research` and `noko-cliargs`):
- If the first argument after `search` (before `--`) is literally `"index"`, `"reindex"`, or `"status"`, dispatch to that management subcommand.
- `noko search index` and `noko search status` accept only `--output text|json` (default `text`); `noko search reindex` accepts `--allow-omitted-sources` and `--output text|json` (default `text`). Any unexpected flag or extra positional argument exits `2` (usage error).
- To query for literal words starting with `index`, `reindex`, `status`, or `-`, pass `--` before the query (e.g., `noko search -- index`, `noko search -- status report`).
- `noko search index` opens `tasks`, `knowledge`, local `memory` (`<app_root>/memory`), and `search` (`<app_root>/search-index`), executes `index_from_stores(&tasks, &knowledge, &[&memory])`, and prints the resulting `IndexReport` (`documents_indexed`, `documents_deleted`, `applied_sequences`, `rebuilt`, `rebuild_reason`, `generation` in sorted-key JSON or concise text). If opening the index required initial creation or corruption recovery, `rebuilt: true` and `rebuild_reason: "initialized" | "recovered"` are propagated into the report.
- `noko search reindex` opens `tasks`, `knowledge`, and local `memory` (`<app_root>/memory`), and executes **`SearchIndex::reindex_stores_at(&app_root, &tasks, &knowledge, &[&memory], ReindexOptions { allow_omitted_memory_sources })`** directly (without calling `SearchIndex::open` first, so a populated healthy v3 flat index survives any pre-cutover interruption), printing `IndexReport` with `rebuilt: true, rebuild_reason: "explicit_reindex"`. Without `--allow-omitted-sources`, `noko search reindex` fails closed if `enrollment_unverified == 1` or if previously enrolled non-local memory sources are omitted.
- `noko search status` executes `SearchIndex::inspect_status(&ctx.app_root)` strictly read-only without creating stores or index files, printing `SearchStatus` (`text` summary or sorted-key `json`).
- `noko search <query>` synchronizes `tasks` and `knowledge` (`memories: &[]`) via `stores::sync_index` before retrieving, keeping ordinary task and knowledge queries independent of local memory-store health.
- Register `search.index`, `search.reindex`, and `search.status` in `crates/core/noko-surface/src/catalog_rows.rs`, add operand help in `src/cli/positional_help.rs`, and update `skills/noko-search/SKILL.md` (preserving frontmatter and wording constraints).

---

## 6. SQLite FTS5 Removal (`noko-sqlitex` and Call Sites)

1. **`crates/foundation/noko-sqlitex`**:
   - `src/options.rs`: Remove `pub require_fts5: bool` from `SqliteOptions` and its default.
   - `src/probe.rs`: Remove `const FTS5`, the FTS5 trigram `CREATE VIRTUAL TABLE` probe, and the `fts5: bool` parameter from `verify_features(conn: &Connection, jsonb: bool)` and `probe_features(conn: &Connection, jsonb: bool)`. Preserve the neutral-open invariant: when `!jsonb`, return `Ok(())` with zero `TEMP` DDL so hot journals and immutable read-only opens remain untouched.
   - `src/conn.rs`: Call `verify_features(&self.conn, opts.require_jsonb)?`.
   - `src/cancel.rs`: Replace the doc-comment mention of an FTS5 flush with neutral commit-time flush wording.
   - `tests/cancellation_and_modes.rs` & `tests/regressions.rs`: Remove `require_fts5` fields and FTS5 probe test cases; preserve `jsonb` and neutral-open probe-skip regression tests.
2. **Workspace call sites** (remove `require_fts5: false` and update `verify_features` arity):
   - `crates/core/noko-store-sqlite/src/schema/mod.rs`
   - `crates/services/noko-tasks/src/lib.rs`
   - `crates/plugins/web/store/src/lib.rs`
   - `crates/plugins/webhooky/verify/src/lib.rs`
   - `crates/plugins/x/read/src/digest/state.rs`
3. **Acceptance check**: `grep -ri fts5 crates/` returns zero matches across production code, tests, and comments.

---

## 7. Verification Strategy

1. **`noko-search` tests**:
   - **Ordered report accuracy (`index_report` / `reindex_report`)**:
     - Same-batch absent key upsert-then-tombstone (`documents_indexed = 1, documents_deleted = 1`, zero live hits) and same-batch duplicate tombstone (`documents_deleted` stays `0`).
     - **Separate-commit duplicate tombstone before segment merge**: commit keys A and B into the same segment, delete A and commit (`documents_deleted = 1`), then index a second tombstone for A in a new batch before segment merge (`documents_deleted = 0`).
     - **Same-generation two-handle reporting**: Handle A commits a new key into generation N while Handle B remains open; Handle B then indexes a tombstone for that key and reports `documents_deleted = 1` via the `self.reader.reload()?` refresh under `sync.lock`.
     - Repeated upserts, confirmed memory DB deletion/replacement counts, and `rebuilt` / `rebuild_reason` propagation on `Initialized`, `Recovered`, `Existing`, and `ExplicitReindex`.
   - **Durability and crash safety**: fault-injection tests at `BeforeTantivyCommit`, `AfterTantivyCommitBeforeParentSync`, `AfterParentSyncBeforeCutover`, and `AfterCutoverBeforeCleanup` — plus interruption during the **first explicit v3-to-v4 `reindex_at`** on a populated healthy legacy v3 flat index — verifying the prior complete index and watermarks survive every pre-cutover failure and post-cutover restart opens the complete new generation at exact committed sequences.
   - **Concurrency and recovery serialization**:
     - Paused-staging regression: pause `reindex` after allocating `gen-<next>-<nonce>/` and concurrently call `SearchIndex::open_with_analyzer(&path, &Alternate)`; verify recovery serializes on `sync.lock`, cannot collect or supersede live staging, and leaves staging intact.
     - Live concurrent reader pinned to `gen-<old>/reader.lock` during `reindex` (stays readable without error/blocking; `gen-<old>` retained until reader drops and reclaimed later).
     - Concurrent `index` during `reindex` (serializes on `sync.lock`, stale writer validates `analyzer_identity` compatibility before rebinding — rejecting incompatible analyzer changes fail-closed and cleanly rebinding compatible handles with zero lost updates or watermark regressions).
     - Determinism: rebuilt index matches incrementally indexed index identically in hits, scores, ordering, counts, and applied sequences.
   - **Memory source isolation and admission (`memory_source`)**:
     - Two independent `MemoryStore` roots with identical `memory_id`, `workflow_id`, and `entry_id` yield completely isolated cursors, `doc_key`s, and Tantivy hits.
     - Mixed `OwnerRoot` containing `KvStore` (`state.sqlite`), `CacheStore`, and legacy v7/v8 `MemoryStore` DBs skips KV/cache cleanly while admitting and indexing memory DBs.
     - Omitted previously indexed memory source fails closed on `reindex` unless `allow_omitted_memory_sources: true`; **recovery-with-omitted-B regression**: populate index from roots A and B, trigger open-time recovery with readable `sync.sqlite`, confirm B's cursor is reset to `0` (so indexing A+B replays B) while default `reindex` supplying only A still fails closed rejecting B's omission.
     - **Interrupted first-time enrollment regression**: with A enrolled, index B for the first time and inject a failure after B's `writer.commit()` and before B's post-commit `sync_state` update; verify B is already durable in `enrolled_memory_sources`, B's `applied_seq` remains `0`, and a subsequent default `reindex` supplying only A fails closed without dropping B.
     - **Unverified-enrollment fail-closed and sticky-recovery regressions**: with A and B enrolled, corrupt `sync.sqlite` so open-time recovery recreates metadata with `enrollment_unverified = 1`; verify (a) default `reindex` supplying only A fails closed leaving generation and `enrollment_unverified = 1` intact, (b) a second open-time recovery while the replacement `sync.sqlite` is readable preserves `enrollment_unverified = 1`, and (c) explicit `reindex` with `allow_omitted_memory_sources: true` adopts the supplied set and clears `enrollment_unverified = 0`.
     - **Fresh missing-root handling**: `index` and `reindex` succeed on an app root where `<app_root>/memory` does not exist without creating `<app_root>/memory`; previously enrolled root whose directory disappears fails closed.
     - Replaced memory DB (`db_instance_id` change) triggers full per-DB replay; confirmed single-DB deletion removes its docs and watermark.
     - Exact sorted-key JSON substring matching, case/punctuation sensitivity, 0/1/2/3/long-char (>66 char) queries, `memory_id` and `workflow_id` isolation, `id ASC` ordering, `memory_entry_references` recording, updates via `update_record`/`history`/`snapshot`, and `SearchScope::All` exclusion of memory docs.
   - **Status and legacy tests**: `status` / `inspect_status` read-only checks on uninitialized and populated roots; update existing `corrupt_index_triggers_rebuild` (`crates/services/noko-search/tests/index_sync.rs`) to corrupt `index.active_generation_path().join("meta.json")`.
2. **`noko-memory` tests**:
   - Schema v7 -> v9 and v8 -> v9 migration with `memory_change_log` backfill, `memory_store_meta.instance_id` initialization, and concurrent migration idempotency.
   - Change log atomicity across `save`, `save_record`, `update_record`, `restore_version`/`undo`/`redo`, and `snapshot`.
   - `list_memory_ids` admission over mixed roots (admits v7/v8/v9 memory DBs, skips `KvStore` and `CacheStore`, fails closed on `user_version > 9`).
   - `MemoryStore::search` scoping (`memory_id`, `workflow_id`), `id ASC` ordering, reference recording, and **deterministic update-between-Tantivy-and-hydration regression** confirming a candidate mutated to a non-match before hydration is neither returned nor referenced while unchanged matches record exactly one reference each.
3. **CLI tests (`noko`)**:
   - `noko search index` (including fresh app root without `<app_root>/memory`, corruption recovery reporting `rebuilt: true, rebuild_reason: "recovered"`, initial creation `rebuild_reason: "initialized"`, and clean incremental `rebuilt: false`).
   - `noko search reindex` (including fresh app root without `<app_root>/memory`, explicit v3-to-v4 reindex, and `rebuilt: true, rebuild_reason: "explicit_reindex"`).
   - `noko search <query>` (`search_query` regression confirming task/knowledge queries still return expected hits even when `<app_root>/memory` contains an unreadable or corrupt file).
   - `noko search status` (`text` and `json` output, read-only on fresh root, exit codes `0`/`2`, `--` escape for literal `"index"` / `"reindex"` / `"status"` queries, `--help`, `--skill`, `cli_inventory`).
4. **`noko-sqlitex` and dependents**:
   - Targeted `noko-sqlitex` tests, `cargo check` for every crate calling `SqliteOptions`/`verify_features`, `noko-archtest` boundary verification, `grep -ri fts5 crates/` empty check, crate-level `clippy --all-targets`, and `rustfmt --check`.
