# Phase 4 Memory and History Implementation Plan

**Status**: Ready  
**Design Reference**: [workflow runner §§2, 4, 12–13](../../design-docs/specs/design-workflow-runner.md), [decisions D12, D19–D21](../../design-docs/specs/decisions.md)  
**Created / Last Updated**: 2026-11-28

## Scope and dependencies

Implement `noko-memory`: isolated per-ID records, reusable version history, KV and write intents, bounded retrieval cache, scheduled routines, retention and GC. Inject clocks and pinned filesystem roots. `noko-store-sqlite` consumes the history engine in stored-head mode; `noko-runner` has no normal dependency on this concrete crate (D19). No production code is implemented in this planning wave. Session-family deletion remains owned by `p4-session-store.md`; this plan produces safe retention candidates. Design §4 and read-only `vemna/impl-plans/completed/p4-memory-{store,history,evolution,kvcache}.md` and `p4-core-schedule-retention.md` are the parity references.

## Modules and contracts

Paths below are relative to `crates/noko-memory/src/`; group work into the six tasks below and split source files before 1,000 lines. API sketches specify boundaries; define supporting models, errors, transactions and concrete result types in their owning modules.

### TASK-001: Memory store and attachments

**Parallelizable**: Yes. **Status**: Not started. `store.rs`, `schema.rs`, `attachments.rs` implement validated IDs mapped to `<root>/<memory_id>.sqlite`, metadata, entries and references. Schema includes `memory_entry_references` and migrates versions 3 -> 4 -> 5 -> 6 -> 7 atomically; reject unsupported/newer versions. Open with `busy_timeout=5000`, foreign keys ON, non-WAL journal, and `auto_vacuum=INCREMENTAL` on creation. Read missing DBs as empty without creating files or directories. `load`, `load_all_workflows`, and `search` record references with one shared `referenced_at` per operation. Attachment paths are confined by injected `PinnedRoot`, private directories and no-follow/single-link checks; verify SHA-256 before accepting and reading bytes.

```rust
pub struct MemoryStore { /* pinned root, clock and database factory */ }
pub trait Clock: Send + Sync { fn now(&self) -> DateTime<Utc>; }
pub trait PinnedRoot: Send + Sync { fn open_regular(&self, relative: &Path) -> Result<File, FsError>; }
impl MemoryStore {
    pub fn register_metadata(&self, id: &MemoryId, metadata: &MemoryMetadata) -> Result<(), MemoryError>;
    pub fn save(&self, id: &MemoryId, entry: &MemoryEntry) -> Result<EntryId, MemoryError>;
    pub fn load(&self, id: &MemoryId, query: &MemoryQuery) -> Result<Vec<MemoryEntry>, MemoryError>;
    pub fn load_all_workflows(&self, id: &MemoryId) -> Result<Vec<MemoryEntry>, MemoryError>;
    pub fn search(&self, id: &MemoryId, query: &SearchQuery) -> Result<Vec<MemoryEntry>, MemoryError>;
}
```

### TASK-002: History and snapshots

**Depends on**: TASK-001 for external-head integration; reusable engine is independently testable. **Status**: Not started. `history.rs`, `snapshot.rs` define version chains, canonical sorted-key JSON and SHA-256. External head verifies live `memory_entries` bytes, digest and length; stored head persists content for definition store. Verify every reconstructed link and detect cycles; preserve compatible splice prefix/suffix encoding, optional zlib only when smaller and bounded decompression. Lazy conversion of legacy schema 4..6 reverse-delta chains must preserve version identities and fail atomically on corruption. Commit, undo, redo, reconstruction, structural JSON diff and chain import verify heads and transactionally update them. Retention reconstructs survivors before deletion, preserving pinned abandoned redo versions as detached full rows. Irreversible history retirement requires `BEGIN EXCLUSIVE`, `busy_timeout=0`, `locking_mode=EXCLUSIVE`; failure leaves history intact. Snapshots use canonical scope SHA-256 over standardized symlink-resolved roots, compare-and-swap and expiring retention pins.

```rust
pub enum HeadMode { External, Stored }
pub struct HistoryEngine { /* transaction and head provider */ }
impl HistoryEngine {
    pub fn commit(&self, key: &HistoryKey, expected: Option<VersionId>, value: &serde_json::Value) -> Result<VersionId, HistoryError>;
    pub fn undo(&self, key: &HistoryKey, expected: VersionId) -> Result<VersionId, HistoryError>;
    pub fn redo(&self, key: &HistoryKey, expected: VersionId) -> Result<VersionId, HistoryError>;
    pub fn reconstruct(&self, version: VersionId) -> Result<serde_json::Value, HistoryError>;
    pub fn diff(&self, from: VersionId, to: VersionId) -> Result<JsonDiff, HistoryError>;
    pub fn import(&self, chain: &HistoryChain) -> Result<(), HistoryError>;
    pub fn apply_retention(&self, policy: &HistoryRetention) -> Result<RetentionReport, HistoryError>;
    pub fn retain_versions(&self, versions: &BTreeSet<VersionId>) -> Result<RetentionReport, HistoryError>;
    pub fn retire(&self, key: &HistoryKey) -> Result<(), HistoryError>;
}
pub struct MemorySnapshot { pub scope_sha256: String, pub revision: u64, pub versions: Vec<VersionId>, pub pin_expires_at: DateTime<Utc> }
pub fn compare_exchange_snapshot(expected: Option<&MemorySnapshot>, next: &MemorySnapshot) -> Result<bool, SnapshotError>;
```

### TASK-003: KV and write intents

**Parallelizable**: Yes. **Status**: Not started. `kvstore.rs`, `write_intent.rs`: one SQLite DB per validated `store_id`, `busy_timeout=5000`, non-WAL journal and `user_version=0`. Key `(scope,key)` UTF-8 byte limits are 512 and 1024 respectively; range scans use correct prefix boundaries. CAS uses `BEGIN IMMEDIATE`; `None` means absent and differs from JSON null. Two alternating `write-intents-v1` slots carry payload <= 16 MiB, monotonic revision and verified `owner_sha256`; retry CAS at most eight times, then return `IntentError::Contended`. Require absolute canonical root, directory mode 0700 and regular single-link file mode 0600; refuse symlink/hardlink and owner mismatch.

```rust
pub struct KvStore { /* confined store and connection factory */ }
impl KvStore {
    pub fn get(&self, scope: &str, key: &str) -> Result<Option<serde_json::Value>, KvError>;
    pub fn scan_prefix(&self, scope: &str, prefix: &str) -> Result<Vec<KvEntry>, KvError>;
    pub fn compare_exchange(&self, scope: &str, key: &str, expected: Option<&serde_json::Value>, next: Option<&serde_json::Value>) -> Result<bool, KvError>;
}
pub struct WriteIntentStore { /* two slots over KvStore */ }
impl WriteIntentStore {
    pub fn load(&self, owner_sha256: &str) -> Result<Option<WriteIntent>, IntentError>;
    pub fn update(&self, owner_sha256: &str, intent: &WriteIntent) -> Result<(), IntentError>;
}
pub enum IntentError { Contended, InvalidOwner, InvalidPayload, UnsafeRoot, Storage(KvError) }
```

### TASK-004: Retrieval cache

**Parallelizable**: Yes. **Status**: Not started. `cache.rs`: identify owned DB by `RICH` application_id; accept user_version 0..=2, reject foreign/newer DB with `ForeignDatabase` without mutation. Use DELETE journal, FULL auto-vacuum, secure_delete ON, 0700/0600 private root/files. Fixed TTL range 1..=31,536,000 seconds (default 86,400), shared byte cap 1..=68,719,476,736 (default 256 MiB). Enforce LRU eviction across entries and fail protected-capacity overflow rather than evict protected entries. Revision-check delete and protection changes. Reserve `x-plugin-` IDs; recognize legacy `x-gateway-` only for wire compatibility, never expose the legacy term in user-facing diagnostics (D12/D20).

Cache reference snapshot and reconciliation use revision checks, protect exactly referenced keys and report missing references without deleting payloads. Exchange batches verify readback, revisions and hashes; mismatch is missing, while legacy absent hash format remains readable. Bounded maintenance never creates absent stores, uses no-follow access, skips unsafe/foreign files and defers busy stores.

```rust
pub struct RetrievalCache { /* root, clock, TTL and shared capacity */ }
impl RetrievalCache {
    pub fn get(&self, key: &CacheKey) -> Result<Option<CacheEntry>, CacheError>;
    pub fn put(&self, key: &CacheKey, value: &[u8]) -> Result<CacheRevision, CacheError>;
    pub fn delete_if_revision(&self, key: &CacheKey, revision: CacheRevision) -> Result<bool, CacheError>;
    pub fn protect_if_revision(&self, key: &CacheKey, revision: CacheRevision, protect: bool) -> Result<bool, CacheError>;
    pub fn reconcile(&self, references: &ReferenceSnapshot) -> Result<ReconcileReport, CacheError>;
    pub fn maintain(&self, budget: MaintenanceBudget) -> Result<MaintenanceReport, CacheError>;
}
```

### TASK-005: Routines, retention and GC

**Depends on**: TASK-001 for persisted models; planners independently testable. **Status**: Not started. `routine.rs`, `retention.rs`, `gc.rs`: SQLite routines persist schedule, status Active/Disabled/Completed, run counts, completion criteria/notes, overlap, event source and binding. Validate changes before commit; rejected update leaves the transaction unchanged. Parse retention configuration purely. Plan aged logs and terminal session families while retaining pinned, active and externally referenced families; include file kind/device/inode and projected bytes/cap achieved. GC revalidates identity under `PinnedRoot` immediately before deleting aged logs, handover artifacts, git refs or scratch directories, using injected `Clock`; never follow links or escape roots.

```rust
pub enum RoutineStatus { Active, Disabled, Completed }
pub struct RoutineStore { /* SQLite connection factory and clock */ }
impl RoutineStore {
    pub fn save(&self, routine: &Routine) -> Result<(), RoutineError>;
    pub fn list(&self) -> Result<Vec<Routine>, RoutineError>;
    pub fn record_run(&self, id: RoutineId, result: &RoutineRun) -> Result<(), RoutineError>;
}
pub fn parse_retention(input: &str) -> Result<RetentionConfig, RetentionError>;
pub fn plan_log_retention(entries: &[LogEntry], config: &RetentionConfig, now: DateTime<Utc>) -> RetentionPlan;
pub fn plan_terminal_families(families: &[SessionFamily], pins: &PinSet, now: DateTime<Utc>) -> RetentionPlan;
pub fn collect_garbage(root: &dyn PinnedRoot, clock: &dyn Clock, plan: &RetentionPlan) -> Result<GcReport, GcError>;
```

## Test matrix and completion criteria

| Area | Required cases |
|---|---|
| Records | fresh pragmas, 3->7 migrations, newer schema rejection, missing read creates nothing, shared reference timestamp, attachment digest mismatch and symlink/hardlink rejection |
| History | canonical key ordering, external live-head hash/length mismatch, stored head, commit/undo/redo CAS, import/diff, corrupted/cyclic chain and decompression limits, lazy legacy conversion, retention and pinned detached redo, exclusive retirement lock failure |
| Snapshots | canonical equivalent roots, CAS stale revision and expiring pins protecting retention |
| KV / intent | UTF-8 byte boundaries, prefix edges, absent vs JSON null, atomic concurrent CAS, 16 MiB boundary, owner mismatch, alternating slots, eight collisions, unsafe root and permissions |
| Cache | owner/version rejection without writes, TTL and cap limits, LRU and all-protected capacity, stale revision, reconciliation missing references, exchange hash/readback, no-create bounded maintenance, busy and unsafe/foreign files, legacy ID without user-facing legacy terminology |
| Routines / GC | atomic invalid routine update, schedule/overlap/binding roundtrip, active/pinned/external family protection, cap accounting, changed inode and symlink swap at deletion, fake clock boundaries |

- [ ] Implement six work units and preserve crate isolation, migration and transaction invariants.
- [ ] Pass behavioral tests including corruption, contention and filesystem race boundaries above.
- [ ] Verify SQLite profiles, formatting and lints in the Phase 4 workspace.

## Verification commands (Phase 4 implementation)

```sh
CARGO_TERM_QUIET=true cargo test -p noko-memory
CARGO_TERM_QUIET=true cargo clippy -p noko-memory --all-targets -- -D warnings
CARGO_TERM_QUIET=true cargo fmt --all -- --check
```

These require Phase 4 crate and workspace wiring and are deferred during this planning-only wave.

## Progress Log

### 2026-11-28
Plan authored; implementation and its behavioral verification remain Phase 4 work.

### Deferred follow-up — embedded Turso compatibility

Priority: low. Evaluate after Phase 10 cutover verification; not an exit criterion for Phases 7-11. Confirmed 2026-12-02.

Evaluate Turso after the current Phase 6 and CLI release work stabilizes. The migration is conditional on equivalent behavior for session-store recovery and memory-cache admission. Treat Turso as a greenfield backend. Existing database files, historical schema versions, and rollback journals are outside the migration contract. Use disposable databases created by the new backend and synthetic data to exercise interrupted opens and committed WAL recovery, read-only inspection without live-file mutation, cache seed publication, secure deletion, and process contention. The current SQLite path uses DELETE mode on a private copy to materialize committed WAL state before immutable inspection. Preserve the recovery outcome through WAL handling, with no requirement for Turso to implement that SQLite-specific transition. Keep SQLite for any store whose durability or data-handling contract fails the experiment. [Turso SQLite compatibility](https://github.com/tursodatabase/turso/blob/main/COMPAT.md)
