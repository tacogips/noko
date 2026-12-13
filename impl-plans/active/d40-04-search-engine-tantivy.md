# Implementation Plan: D40-04 Tantivy Generation Index, Crash-Safe Reindex, Status & Memory Search (`noko-search`)

- **Plan ID**: `d40-04-search-engine-tantivy`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**: `["d40-01-sqlitex-fts5-removal", "d40-02-memory-changefeed-port"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-search-tantivy.md` (§3, §4.1–§4.4, §7)
  - `design-docs/specs/architecture.md` (§3.6 `noko-search`)
  - `design-docs/specs/decisions.md` (`D40`)
- **Write Paths**:
  - `Cargo.lock`
  - `crates/core/noko-memory/src/store/changes.rs`
  - `crates/core/noko-memory/tests/memory_search_feed.rs`
  - `crates/services/noko-search/Cargo.toml`
  - `crates/services/noko-search/src/lib.rs`
  - `crates/services/noko-search/src/error.rs`
  - `crates/services/noko-search/src/schema.rs`
  - `crates/services/noko-search/src/analyzer.rs`
  - `crates/services/noko-search/src/watermark.rs`
  - `crates/services/noko-search/src/generation.rs`
  - `crates/services/noko-search/src/indexer.rs`
  - `crates/services/noko-search/src/reindex.rs`
  - `crates/services/noko-search/src/status.rs`
  - `crates/services/noko-search/src/retrieve.rs`
  - `crates/services/noko-search/src/memory.rs`
  - `crates/services/noko-search/src/indexer_tests.rs`
  - `crates/services/noko-search/tests/index_sync.rs`
  - `crates/services/noko-search/tests/reindex_and_crash.rs`
  - `crates/services/noko-search/tests/memory_source.rs`
  - `crates/services/noko-search/tests/index_reports.rs`
- **Shared Paths**: `[]`

## 1. Intent & Repository Context

`crates/services/noko-search` currently stores flat Tantivy files directly inside `<app_root>/search-index/`, performs destructive in-place deletion only implicitly inside `SearchIndex::open`, indexes only tasks and knowledge, and returns `()` from `sync`. Under `D40`, `noko-search` becomes the sole full-text search engine with:
1. Immutable-identity generation directories (`search-index/gen-<N>-<nonce>/`) pinned by per-generation `reader.lock` and serialized across all publishers/collectors via `sync.lock -> lifecycle.lock -> reader.lock`.
2. Full durability barriers (`writer.commit -> reader verify -> child sync_tree(fsync) -> parent search-index/ sync_dir(fsync) -> sync.sqlite IMMEDIATE cutover`) and direct `reindex_at` preserving healthy legacy v3 flat indexes on pre-cutover interruption.
3. Explicit `index`, `reindex` / `reindex_at`, and read-only `status` / `inspect_status` returning `IndexReport` (with `OpenState`/`RebuildReason` and deletion-aware ordered live-membership counts) and `SearchStatus`.
4. Schema v4 (`raw_trigrams` via `CharTrigramTokenizer`, `memory_source`, `memory_id`, `workflow_id`, `entry_id`), `MemoryTextSearcher` implementation for `noko-memory`, pre-commit durable first-time enrollment (`enrolled_memory_sources`), sticky `enrollment_unverified`, and `SearchScope::All` restricted to `item | note`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `crates/core/noko-memory` or `src/` CLI files (owned by Wave 1 `d40-02` and Wave 3 `d40-05`).
- Do NOT hold `lifecycle.lock` throughout `reindex` staging replay or weaken `reader.lock` pinning.
- Do NOT advance any `sync_state.applied_seq` before Tantivy `writer.commit()` succeeds (and for `reindex`, before child+parent fsync succeeds).
- Do NOT use raw `Searcher::doc_freq` to test live document membership (it counts deleted postings before segment merge).
- Keep existing `SearchIndex::open`, `open_with_analyzer`, `open_with_lock_timeout`, `was_rebuilt`, `path`, `applied_seq`, `sync`, `sync_from_stores`, `retrieve`, and `retrieve_from_stores` compatible with existing callers (`noko-orchestrator`, `src/commands/knowledge.rs`).
- Keep every touched Rust file strictly under `1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/core/noko-dirtxn/src/dirtxn/journal.rs:156,165` (`sync_tree` + parent `sync_dir`), `crates/services/noko-search/src/adapters.rs:StoreTaskChangeFeed` (coalesced seq-ordered feed paging), `crates/services/noko-search/src/indexer.rs:lock_with_deadline`.

### 3.1 `crates/services/noko-search/Cargo.toml` & `Cargo.lock`
- Add `noko-memory = { path = "../../core/noko-memory" }` and ensure `serde = { workspace = true, features = ["derive"] }` is explicitly enabled under `[dependencies]` (do not rely implicitly on `noko-workspace-hack` for derive macros). Keep `Cargo.lock` in sync when Cargo resolves the workspace path edge.

### 3.2 `crates/services/noko-search/src/error.rs`
- Add `#[error("memory store error: {0}")] Memory(#[from] noko_memory::store::MemoryError)` to `SearchError`.

### 3.3 `crates/services/noko-search/src/schema.rs`
- Bump `pub const SCHEMA_VERSION: u32 = 4;`.
- Add fields to `SearchSchema`: `memory_source: Field` (`STRING | STORED`), `memory_id: Field` (`STRING | STORED`), `workflow_id: Field` (`STRING | STORED`), `entry_id: Field` (`i64` `STORED`), and `raw_trigrams: Field` (`TextOptions` with tokenizer `"noko_raw_trigram"`, `WithFreqsAndPositions`, NOT stored).

### 3.4 `crates/services/noko-search/src/analyzer.rs`
- Add pure-Rust `CharTrigramTokenizer` (`pub fn raw_trigram_analyzer() -> TextAnalyzer`, registered under `"noko_raw_trigram"`): iterates Unicode `char` boundaries emitting every contiguous 3-char slice at sequential positions `0, 1, 2, ...` with ZERO lowercasing and ZERO punctuation stripping.

### 3.5 `crates/services/noko-search/src/watermark.rs`
- Set `PRAGMA synchronous = FULL;` on `Watermark::open`.
- Maintain three tables in `sync.sqlite`:
  - `sync_state(source TEXT PRIMARY KEY, applied_seq INTEGER NOT NULL, schema_version INTEGER NOT NULL, analyzer_identity TEXT NOT NULL DEFAULT '', source_instance TEXT NOT NULL DEFAULT '')` (idempotent `ALTER TABLE` for `source_instance`).
  - `enrolled_memory_sources(source_id TEXT PRIMARY KEY)` (backfilled from any existing `memory:<source_id>:*` rows in `sync_state`).
  - `index_meta(id INTEGER PRIMARY KEY CHECK(id = 1), active_gen INTEGER NOT NULL, active_dir TEXT NOT NULL, enrollment_unverified INTEGER NOT NULL DEFAULT 0)`.
- Provide atomic `IMMEDIATE`-transaction helpers: `meta()`, `get(source)`, `all_states()`, `enrolled_sources()`, `enroll_memory_sources(&mut self, source_ids: &[String])`, `update_sync_state(...)` (monotonic guard + `delete_sources`), `publish_generation(gen, dir, unverified, enrolled_ids, entries, version, analyzer)` (for `reindex`), and `reset_for_recovery(gen, dir, preserve_unverified, version, analyzer)` (preserves `prior_unverified` and `enrolled_memory_sources`, resets ALL `sync_state` rows including enrolled memory rows to `applied_seq = 0, source_instance = ''`, ensures `"tasks"` and `"knowledge"` rows at `0`).

### 3.6 `crates/services/noko-search/src/generation.rs` (new)
- `validate_gen_dir_name(name: &str) -> Result<()>` (single relative component matching `^gen-[0-9]+(-[0-9a-f]+)?$`).
- `allocate_generation_dir(root: &noko_fsafe::Root, next_gen: u64) -> Result<String>` (`gen-<next_gen>-<uuid_simple>`, mode `0700`, creates `reader.lock` `0600`).
- `sync_generation_and_parent(root: &noko_fsafe::Root, dir_name: &str) -> Result<()>` (`root.sync_tree(dir_name, SyncMode::StandardFsync)?` then `root.sync_dir(SyncMode::StandardFsync)?`).
- `cleanup_retired_generations(root: &noko_fsafe::Root, path: &Path, active_dir: &str, in_progress_dir: Option<&str>, remove_legacy_flat: bool) -> Result<()>`: removes retired `gen-*` dirs ONLY if non-blocking exclusive `try_lock` on their `reader.lock` succeeds (`WouldBlock` skips safely); removes legacy flat Tantivy files ONLY when `remove_legacy_flat` is true (after durable v4 cutover).

### 3.7 `crates/services/noko-search/src/{indexer.rs,reindex.rs,status.rs,lib.rs}`
Pin exact public contract types (exported from `lib.rs` and `indexer`):
```rust
pub struct SearchSources<'a> {
    pub tasks: &'a dyn TaskChangeFeed,
    pub knowledge: &'a dyn KnowledgeStore,
    pub memories: &'a [&'a noko_memory::store::MemoryStore<'a>],
}

#[derive(Debug, Clone, Copy, Default)]
pub struct ReindexOptions {
    pub allow_omitted_memory_sources: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OpenState {
    Existing,
    Initialized,
    Recovered,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RebuildReason {
    Initialized,
    Recovered,
    ExplicitReindex,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct IndexReport {
    pub documents_indexed: u64,
    pub documents_deleted: u64,
    pub applied_sequences: std::collections::BTreeMap<String, u64>,
    pub rebuilt: bool,
    pub rebuild_reason: Option<RebuildReason>,
    pub generation: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct SearchStatus {
    pub initialized: bool,
    pub path: std::path::PathBuf,
    pub generation: u64,
    pub schema_version: u32,
    pub analyzer_identity: String,
    pub document_count: u64,
    pub documents_by_kind: std::collections::BTreeMap<String, u64>,
    pub applied_sequences: std::collections::BTreeMap<String, u64>,
    pub enrollment_unverified: bool,
}
```
- Public methods on `SearchIndex`:
  - `open_state(&self) -> OpenState`, `was_rebuilt(&self) -> bool`, `active_generation_path(&self) -> PathBuf`
  - `index(&mut self, sources: &SearchSources<'_>) -> Result<IndexReport>`
  - `index_from_stores(&mut self, tasks: &dyn TaskStore, knowledge: &dyn KnowledgeStore, memories: &[&MemoryStore<'_>]) -> Result<IndexReport>`
  - `reindex(&mut self, sources: &SearchSources<'_>) -> Result<IndexReport>`
  - `reindex_with_options(&mut self, sources: &SearchSources<'_>, options: ReindexOptions) -> Result<IndexReport>`
  - `reindex_at(app_root: &Path, sources: &SearchSources<'_>, options: ReindexOptions) -> Result<(Self, IndexReport)>`
  - `reindex_at_with_analyzer(app_root: &Path, provider: &dyn AnalyzerProvider, sources: &SearchSources<'_>, options: ReindexOptions) -> Result<(Self, IndexReport)>`
  - `reindex_stores_at(app_root: &Path, tasks: &dyn TaskStore, knowledge: &dyn KnowledgeStore, memories: &[&MemoryStore<'_>], options: ReindexOptions) -> Result<(Self, IndexReport)>`
  - `status(&self) -> Result<SearchStatus>` and `inspect_status(app_root: &Path) -> Result<SearchStatus>` (read-only, never creates dirs/locks on missing root).
  - Keep `sync` / `sync_from_stores` delegating to `index` / `index_from_stores` with `memories: &[]`.
- Internal test hooks in `reindex.rs` / `indexer.rs` / `memory.rs` (strictly `pub(crate)`, never exported as `pub`):
  - `pub(crate) enum ReindexFault { BeforeTantivyCommit, AfterTantivyCommitBeforeParentSync, AfterParentSyncBeforeCutover, AfterCutoverBeforeCleanup }`
  - `pub(crate) fn reindex_with_fault(...)` and `pub(crate) fn reindex_at_with_fault(...)` (plus optional staging-pause callback for the `D40-01` paused-staging vs recovery regression).
  - `pub(crate) fn index_with_after_commit_fault(...)` (or `pub(crate) fn sync_memory_store_with_after_commit_fault(...)`) that injects a failure strictly AFTER Tantivy `writer.commit()` succeeds and BEFORE post-commit `sync_state` watermark persistence, used by the crate-internal pre-commit enrollment crash regression.

### 3.8 `crates/services/noko-search/src/{retrieve.rs,memory.rs}`
- `retrieve.rs`: change `SearchScope::All` from `kind = None` to explicit `BooleanQuery` (`Should(kind:item)`, `Should(kind:note)`) wrapped in `Must` so `kind = "memory"` is never returned by `SearchScope::All`.
- `memory.rs` (new):
  - `SearchIndex::sync_memory_store(&mut self, store: &MemoryStore<'_>) -> Result<IndexReport>` (syncs only the supplied memory store under `sync.lock`, with pre-commit durable enrollment of existing root).
  - `SearchIndex::search_memory(&mut self, store: &MemoryStore<'_>, id: &MemoryId, query: &SearchQuery) -> Result<Vec<MemoryEntry>>` (delegates to `store.search(id, query, self)`).
  - `impl noko_memory::store::MemoryTextSearcher for SearchIndex`:
    - Calls `self.sync_memory_store(store)`.
    - Queries Tantivy with mandatory `topic == owner:local`, `kind == "memory"`, `memory_source == store.source_id()?`, `memory_id == id.as_str()`, optional `workflow_id == wf`, plus `raw_trigrams` clause:
      - `L == 0..=2` Unicode chars -> `AllQuery`
      - `L == 3` -> `TermQuery` on `raw_trigrams`
      - `L >= 4` -> `PhraseQuery::new_with_offset` over the first `min(L - 2, 64)` consecutive trigrams
    - Collects all matching docs (unbounded `DocSet`/streaming collector, NOT capped at 50 or 4096), verifies `stored_body.contains(&query.text)`, extracts `entry_id`, sorts ascending, deduplicates, returns `Vec<EntryId>`.

## 4. Key Pitfalls & What Not To Do

- **Lock hierarchy (D40-01)**: ALWAYS `sync.lock (exclusive) -> lifecycle.lock (shared | exclusive) -> gen-<N>/reader.lock (shared | non-blocking try_lock)`. Fast-path `open` MUST pin `reader.lock` WHILE holding shared `lifecycle.lock` BEFORE releasing `lifecycle.lock`. Recovery `open` MUST drop shared `lifecycle.lock` BEFORE acquiring `sync.lock`, then revalidate. Stale-writer rebind MUST verify `SCHEMA_VERSION` and `analyzer_identity` compatibility and fail closed on mismatch.
- **Durability & legacy v3 preservation (D40-02)**: `reindex_at` MUST NOT call `SearchIndex::open` or delete legacy v3 flat files before `writer.commit() -> reader() -> sync_tree -> parent sync_dir -> sync.sqlite IMMEDIATE cutover` succeeds.
- **Enrollment & unverified recovery (D40-03)**:
  - Pre-commit `INSERT OR IGNORE INTO enrolled_memory_sources(source_id)` for validated existing memory roots BEFORE `writer.commit()` (leaving `applied_seq` untouched until post-commit).
  - Never enroll an absent, never-enrolled root (`root_exists == false` and not in `enrolled_memory_sources`).
  - Fail closed if an enrolled root disappears (`root_exists == false` and in `enrolled_memory_sources`) or is unreadable/corrupt.
  - Open-time recovery on readable `sync.sqlite` MUST preserve `prior_unverified` (never clearing `enrollment_unverified = 1`) and `enrolled_memory_sources` while resetting ALL `sync_state` cursors to `0`.
  - Default `reindex` (`allow_omitted_memory_sources: false`) MUST fail closed if `enrollment_unverified == 1` OR any enrolled `source_id` is omitted.
- **Deletion-aware live counting (D40-05)**: In `index`, ALWAYS call `self.reader.reload()?` under `sync.lock` BEFORE seeding `batch_live`. Seed untouched keys with `pre_commit_searcher.search(&TermQuery::new(term, IndexRecordOption::Basic), &tantivy::collector::Count)? > 0` — NEVER `doc_freq`.
- **Tantivy `PhraseQuery` panic**: NEVER pass fewer than 2 terms to `PhraseQuery::new_with_offset` (`L == 3` has 1 trigram -> MUST use `TermQuery`).
- **Read-only `inspect_status` on pre-created empty `search-index/`**: `StorePaths::ensure_dirs()` creates `<app_root>/search-index/` before search initialization when other commands run (`noko knowledge list`, `noko board list`). `inspect_status` MUST open `sync.sqlite` with `SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NOFOLLOW` and return `initialized: false` both when `search-index/` is absent AND when `search-index/` exists as an empty directory without `sync.sqlite` or `meta.json` (never creating files or locks).
- **Update existing `tests/index_sync.rs` tests for generation directories**:
  - In `corrupt_index_triggers_rebuild`, corrupt `index.active_generation_path().join("meta.json")` instead of `index.path().join("meta.json")`.
  - In `v1_uuid_topic_facets_are_removed_on_v2_rebuild`, when clearing `search-index/` to stage the historical v1 flat fixture, skip `sync.sqlite*`, `lifecycle.lock`, and `sync.lock`, call `std::fs::remove_dir_all` when `entry.file_type()?.is_dir()` (for `gen-*` subdirectories, avoiding `EISDIR` from `remove_file`), and execute `DELETE FROM index_meta` in `sync.sqlite` so the fixture genuinely represents a pre-generation flat v1 index.

## 5. Test Cases

- `src/indexer_tests.rs` (crate-internal `#[cfg(test)]` unit tests included by `src/lib.rs` — owns ALL tests calling `pub(crate)` hooks; keep existing `watermark_advances_only_after_commit` intact and file strictly under `1000` lines):
  - Fault injection at all 4 `ReindexFault` boundaries (`BeforeTantivyCommit`, `AfterTantivyCommitBeforeParentSync`, `AfterParentSyncBeforeCutover`, `AfterCutoverBeforeCleanup`) -> old complete index survives pre-cutover; new complete index survives post-cutover; watermarks never exceed commit.
  - First explicit v3-to-v4 `reindex_at_with_fault` interrupted during replay on a populated healthy legacy v3 flat index -> complete v3 flat index and v3 watermarks preserved; succeeding retry produces complete v4 generation and cleans flat files.
  - Paused staging vs concurrent `open_with_analyzer(&path, &Alternate)` -> recovery serializes on `sync.lock`, staging survives.
  - Pre-commit enrollment crash (`index_with_after_commit_fault` / `sync_memory_store_with_after_commit_fault` injecting failure after B's first `writer.commit()` before post-commit `sync_state`) -> B is enrolled in `enrolled_memory_sources`, B's `applied_seq == 0`, and default `reindex` with only A fails closed.
- `tests/index_reports.rs` (public API):
  - Absent key upsert+tombstone in one batch -> `documents_indexed == 1, documents_deleted == 1`, 0 live docs.
  - Separate-commit duplicate tombstone before segment merge (keys A+B in one segment, delete A + commit -> `1`, delete A again + commit -> `0`).
  - Same-generation two-handle commit-then-delete (Handle A commits C, Handle B reloads under `sync.lock` and deletes C -> `documents_deleted == 1`).
  - `OpenState` / `RebuildReason` propagation (`Initialized`, `Recovered`, `Existing`, `ExplicitReindex`) and consumption on first `index()`.
- `tests/reindex_and_crash.rs` (public API only — no `pub(crate)` hooks):
  - Live concurrent reader pinned to old generation during `reindex` -> stays readable without error; old generation retained until reader drops and GC'd on next reindex.
  - Concurrent `index` during `reindex` -> serializes cleanly; stale writer with compatible analyzer rebinds cleanly; stale writer with incompatible analyzer fails closed.
  - Determinism: rebuilt index matches incrementally synced index identically across tasks, knowledge, and memory.
- `tests/memory_source.rs` (public API only — no `pub(crate)` hooks):
  - Two roots with identical `memory_id`, `workflow_id`, `entry_id` -> isolated cursors, `doc_key`s, and Tantivy hits.
  - Mixed `OwnerRoot` with `KvStore` (`state.sqlite`), `CacheStore`, legacy v8 memory DB, and v9 memory DB -> KV/cache skipped, memory indexed.
  - Exact literal substring matching: sorted-key JSON (`{"a":{"b":3,"y":2},"z":1}`), case sensitivity, punctuation, CJK, 0/1/2/3/>66 char queries, `workflow_id` scoping, `id ASC` ordering, `memory_entry_references` recording, updates via `update_record`/`history`/`snapshot`, `SearchScope::All` excludes memory.
  - Readable recovery on A+B resets B's cursor to `0` while default `reindex` omitting B fails closed.
  - Corrupt `sync.sqlite` recovery sets `enrollment_unverified == 1`; second open recovery preserves `1`; default `reindex` with only A fails closed leaving gen and flag intact; `allow_omitted_memory_sources: true` adopts A and clears `enrollment_unverified == 0`.
  - Fresh missing memory root succeeds without creating dir; disappeared enrolled root fails closed; confirmed single-DB deletion deletes docs+watermark; replaced DB (`db_instance_id` change) replays from `0`.
  - `inspect_status` on uninitialized root (both missing `search-index/` and pre-created empty `search-index/`) returns `initialized: false` without creating files or locks.

## 6. Verification Commands

Run in the foreground with `CARGO_TERM_QUIET=true` and `mise exec --` (whole-crate test run for `noko-search` is justified as a crate-wide change to `Cargo.toml`, `lib.rs`, `schema.rs`, `indexer.rs`, `retrieve.rs`, and `watermark.rs` per `AGENTS.md`):

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-search` -> entire `noko-search` unit (`indexer_tests.rs`) and integration (`index_sync`, `retrieve`, `cross_store`, `store_adapters`, `relevance`, `reindex_and_crash`, `memory_source`, `index_reports`) suites pass, exit `0`.
2. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-archtest -E 'test(live_workspace)'` -> confirms `noko-search -> noko-memory` passes all workspace boundary rules, exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- cargo check -p noko-orchestrator -p noko-formal-harness --tests` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p noko-search --all-targets -- -D warnings` -> exit `0`.
5. `mise exec -- cargo fmt -p noko-search -- --check` -> exit `0`.
6. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-memory --test memory_search_feed` -> pinned-root discovery and existing feed tests pass, exit `0`.
7. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p noko-memory --all-targets -- -D warnings` -> exit `0`.
8. `mise exec -- cargo fmt -p noko-memory -- --check` -> exit `0`.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

### Blocker Decision
- **Blocker**: Path-based `MemoryStore::list_memory_ids` cannot pin the memory root directory descriptor across enumeration, allowing a concurrent replace-and-restore of the memory root between identity checks to produce an incomplete ID list and delete live indexed documents.
- **Authorized Extra Write Paths (disjoint from pending `d40-05-cli-search-commands`)**:
  - `crates/core/noko-memory/src/store/changes.rs` (additive pinned-root discovery methods on `impl MemoryStore<'_>`; requires zero edits to `store.rs` or `noko-memory/Cargo.toml`, which already depends on `noko-fsafe`).
  - `crates/core/noko-memory/tests/memory_search_feed.rs` (pinned-root replace-and-restore regression test).
- **Non-Goals**: Do NOT redesign `noko-memory` schemas, do NOT touch `crates/core/noko-memory/src/store.rs` or `Cargo.toml`, and do NOT weaken any existing Wave 1 symlink/non-directory/mixed-root admission behavior.

### Additive Pinned-Root Discovery Contract
- In `crates/core/noko-memory/src/store/changes.rs` on `impl MemoryStore<'_>`:
  ```rust
  pub fn list_memory_ids_pinned(
      &self,
  ) -> Result<Option<(noko_fsafe::Root, Vec<MemoryId>)>, MemoryError>;
  pub fn list_memory_ids_in_pinned_root(
      &self,
      pinned: &noko_fsafe::Root,
  ) -> Result<Vec<MemoryId>, MemoryError>;
  ```
- `list_memory_ids_pinned(&self)`:
  1. Open `&self.root` via `noko_fsafe::Root::open(&self.root, true, None)` (strict no-symlink walk; never creates directories). Map `FsafeError::NotFound { .. }` to `Ok(None)`; map `Symlink`, `NotDirectory`, `InvalidPath`, and all other errors to `Err(MemoryError::Io(...))`.
  2. Call `let ids = self.list_memory_ids_in_pinned_root(&pinned)?;`.
  3. Re-verify that `&self.root` still resolves via `noko_fsafe::Root::open(&self.root, true, None)` to `pinned.identity()` (fail closed on swap). Return `Ok(Some((pinned, ids)))`.
- `list_memory_ids_in_pinned_root(&self, pinned: &noko_fsafe::Root)`:
  1. Verify `pinned.require_identity()`.
  2. Enumerate child names strictly from the pinned directory FD via `pinned.names_at("")` (never `std::fs::read_dir(&self.root)`).
  3. For each `.sqlite` entry whose stem passes `MemoryId::new(stem)`: inspect via `pinned.stat_at(&name)` (`NotFound` continues; non-`FileKind::Regular` such as symlink/dir skips); resolve `pinned.stable_path()?.join(&name)` and verify child `(dev, ino)` equals `stat.info.identity` before and after read-only SQLite admission (`SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NOFOLLOW`, 5-second `busy_timeout`, same v7..=9 / skip-KV-and-CacheStore / fail-closed-on-corrupt-or->v9 rules).
- Keep `list_memory_ids(&self) -> Result<Vec<MemoryId>, MemoryError>` unchanged in signature, delegating to `Ok(self.list_memory_ids_pinned()?.map_or_else(Vec::new, |(_, ids)| ids))`.
- In `crates/services/noko-search/src/memory.rs`:
  - `prepare_memory_sources` calls `store.list_memory_ids_pinned()?`, returns the pinned `noko_fsafe::Root` per existing memory source, and fails closed if an enrolled root is `None`.
  - `replay_memory_sources` enumerates via `store.list_memory_ids_in_pinned_root(&pinned)?` on that pinned FD and verifies `noko_fsafe::Root::open(store.root(), true, None)?.identity() == pinned.identity()` before deleting any missing `memory:<source>:<id>` and before committing.
- **Required Regressions**:
  - `crates/core/noko-memory/tests/memory_search_feed.rs`: pin root `D1` containing `a.sqlite`, rename `D1 -> D1.bak`, place empty `D2` at `memory_root`, assert `list_memory_ids_in_pinned_root(&pinned)` still returns `["a"]` (never empty `D2`), then restore `D1.bak -> memory_root` and assert `list_memory_ids_pinned()` returns `["a"]`.
  - `crates/services/noko-search/src/memory.rs` / `tests/memory_source.rs`: prove (a) pinned discovery during a simulated swap-to-empty-and-restore retains indexed docs with zero false deletions, and (b) an un-restored root swap fails closed without deleting documents or advancing watermarks.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

### Blocker Decisions (Zero New Write Paths Required)
All four files cited by Round 2 blockers (`crates/core/noko-memory/src/store/changes.rs`, `crates/services/noko-search/src/memory.rs`, `crates/services/noko-search/src/indexer.rs`, `crates/services/noko-search/src/reindex.rs`) are already authorized in `d40-04-search-engine-tantivy` `Write Paths`.

1. **Blocker 1 — Approved Pinned SQLite Feed Replay Strategy & Threat-Model Boundary**:
   - **Forbidden**: Do NOT add a custom SQLite VFS, C-FFI `sqlite-plugin`, SQLite hooks, or `unsafe` code (prohibited by D40's Turso-readiness constraint and `#![forbid(unsafe_code)]`).
   - **Threat-model boundary (explicitly out of scope)**: Memory roots are private `0700` owner directories; a same-UID attacker able to rename-swap-and-restore the owner's `0700` directory during the window of `rusqlite::Connection::open_with_flags` already has direct write access to the database files. Do NOT re-block on transient same-UID rename-swap-and-restore inside `Connection::open_with_flags`.
   - **Required additive contract in `crates/core/noko-memory/src/store/changes.rs`** on `impl MemoryStore<'_>`:
     ```rust
     pub fn read_changes_in_pinned_root(
         &self,
         pinned: &noko_fsafe::Root,
         id: &MemoryId,
         after_seq: u64,
         limit: usize,
     ) -> Result<Option<(String, Vec<(MemoryChange, Option<MemoryEntryRecord>)>)>, MemoryError>;
     ```
     - Verify `pinned.require_identity()`. Stat `filename = format!("{}.sqlite", id.as_str())` via `pinned.stat_at(&filename)` (`NotFound` -> `Ok(None)`; non-`FileKind::Regular` -> `Err`).
     - Pin the child file inode on Unix via `pinned.open_readonly_descriptor_at_identity(&filename, stat.info.identity)` for the duration of the read, resolve `db_path = pinned.stable_path()?.join(&filename)` (never re-resolving `&self.root`), verify child `(dev, ino)` matches `stat.info.identity`, open ONE `rusqlite::Connection` with `SQLITE_OPEN_READ_WRITE | SQLITE_OPEN_NOFOLLOW` and `busy_timeout(5_000ms)`, apply v7/v8->v9 migration if needed inside `TransactionBehavior::Immediate` (`super::records::schema`, `super::history::migrate`, `migrate_v8_to_v9` are all accessible from `store::changes`), and in that single transaction read `memory_store_meta.instance_id`, up to `limit` rows from `memory_change_log WHERE seq > ?1 ORDER BY seq LIMIT ?2`, and each `Upsert`'s live `(workflow_id, data)` from `memory_entries WHERE id = ?1`.
     - Re-verify `pinned.stat_at(&filename)?.info.identity == stat.info.identity` and `pinned.require_identity()` before returning `Ok(Some((instance_id, batch)))`.
   - In `crates/services/noko-search/src/memory.rs`: replace the per-entry pathname calls (`db_instance_id`, `changes_since`, `get_entry`) during replay with `store.read_changes_in_pinned_root(&pinned, &id, seq, 512)?`.

2. **Blocker 2 — Retain Exact Replay Pins Through Both Reindex Publication Paths**:
   - In `crates/services/noko-search/src/indexer.rs`: expose `pub(crate) fn index_locked_with_pins(...)` returning the exact `(PathBuf, noko_fsafe::Root)` pins acquired during memory preparation/replay alongside `IndexReport` (existing `index_locked` delegates and discards pins after watermark update).
   - In `crates/services/noko-search/src/reindex.rs`: in BOTH `reindex_at_internal` AND `reindex_internal`, retain those exact replay pins across Tantivy commit, `reader()`, `sync_generation_and_parent`, and exclusive `lifecycle.lock` acquisition; **immediately before** `publish_generation(...)`, verify every retained pin (`pinned.require_identity()?` AND `noko_fsafe::Root::open(&root_path, true, None)?.identity() == pinned.identity()`), failing closed without publishing if any root was removed or replaced.
   - **Required Regressions**:
     - `crates/core/noko-memory/tests/memory_search_feed.rs`: verify `read_changes_in_pinned_root` reads `(instance_id, changes, entries)` through a pinned `Root` even after renaming `D1 -> D1.bak` and placing an empty `D2` at the original path.
     - `crates/services/noko-search/src/indexer_tests.rs`: inject a memory-root replacement immediately before cutover in BOTH `reindex` and `reindex_at` and assert both fail closed without publishing the new generation or advancing watermarks.

## 7. Completion Criteria

- [x] Schema v4, `CharTrigramTokenizer`, generation-directory lifecycle, full durability barrier, and `sync.lock -> lifecycle.lock -> reader.lock` implemented.
- [x] `index`, `reindex`, `reindex_at`, `status`, `inspect_status`, and `MemoryTextSearcher` implemented and exported.
- [x] All crash, concurrency, enrollment, reporting, determinism, and memory-source tests pass.
- [x] `noko-archtest`, dependent checks, clippy, and fmt pass.

## Progress Log

- 2026-12-13: Addressed ADV-D40-04-01 and ADV-D40-04-02: authorized reindex prunes missing enrolled roots while invalid roots fail closed; read-only status detects missing generation metadata and reports enrollment markers. Regression tests and all eight required gates passed (search 77, memory feed 7, architecture 3). Independent review remains pending.

- 2026-12-13: Implemented pinned single-connection memory feed replay and retained exact replay roots through both reindex publication checks. Root replacement regressions pass for pinned feeds and both cutover paths. Final verification: noko-search 75 tests, memory feed 7 tests, architecture 3 tests, dependent checks, and both crates' clippy and fmt passed. Formal reviews and workflow finalization remain downstream.

- 2026-12-13: Amendment round 2 (`blocked-wave-scope-or-contract`): resolved both Wave 3 blockers with zero new writePaths by specifying `MemoryStore::read_changes_in_pinned_root` (single-connection, pinned-`stable_path()`, child-FD-pinned replay without custom SQLite VFS per D40 Turso constraint), documenting the same-UID `0700` rename-swap boundary during `Connection::open_with_flags`, and requiring `indexer.rs`/`reindex.rs` to retain and re-verify exact replay pins immediately before `publish_generation` in both `reindex` and `reindex_at`.
- 2026-12-13: Added pinned-root discovery and focused replacement regressions. Focused tests passed, but replay still opens SQLite feeds by pathname and can read a transient replacement; reindex also releases replay pins before generation publication. A safe pinned SQLite/WAL strategy and publication-bound pin retention remain necessary. Completion criteria and final verification remain open.
- 2026-12-13: Amendment round 1 (`blocked-wave-scope-or-contract`): authorized `crates/core/noko-memory/src/store/changes.rs` and `crates/core/noko-memory/tests/memory_search_feed.rs` in `d40-04-search-engine-tantivy` with additive pinned-root discovery contract (`list_memory_ids_pinned`, `list_memory_ids_in_pinned_root`) and `noko-memory` verification commands.
- 2026-12-13: Added healthy fast-open, stale-handle rebinding, durable corrupt-metadata recovery marker, streaming memory candidates, root identity checks, and concurrency, recovery, mixed-root, replacement, deletion, and memory mutation regressions. Path-based root discovery still has a replace-and-restore race; final verification and review remain pending.
- 2026-12-13: Continued with schema v4, generation recovery and staged reindex, index and status APIs, memory integration, and initial crash, enrollment, reporting and determinism tests. Concurrent indexing during staging and memory replacement/deletion and mixed-root coverage remain outstanding; direct reindex on corrupt metadata also remains incomplete. Completion criteria remain open pending those changes and final verification.
- 2026-12-13: Implementation started: raw trigram tokenizer, All-scope filtering, watermark metadata foundations, and unregistered generation helpers added. Schema v4, lifecycle cutover, memory integration, public operations, required tests, and final verification remain incomplete; all completion criteria remain open.
- 2026-12-13: Plan authored from accepted design `design-docs/specs/design-search-tantivy.md` (D40).
- 2026-12-13: Addressed Step 5 review findings `PLAN-D40-01`, `PLAN-D40-02`, `PLAN-D40-04`, and `PLAN-D40-05`: declared `pub(crate)` post-commit/pre-watermark fault hook, moved all `pub(crate)` fault/pause tests into crate-internal `src/indexer_tests.rs`, added `v1_uuid_topic_facets_are_removed_on_v2_rebuild` generation/index_meta cleanup instructions, upgraded verification to whole-crate `cargo nextest run -p noko-search`, added explicit `serde` derive feature note, and noted empty pre-created `search-index/` handling in `inspect_status`.
