# IMPL-04A Wave 2: noko-memory Implementation Plan

**Plan ID**: `p4a-03-noko-memory`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p4-memory-history.md`
**Depends On**: `p4a-01-workspace-scaffolds-sqlitex`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 5, §4, §7.2); `design-docs/specs/decisions.md` (`D12`, `D15`, `D19`, `D20`, `D21`)

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-memory`: isolated per-ID SQLite memory record store with attachments, Phase 4A standalone declaration-merging & inbox/outbox helpers, reusable versioned `HistoryEngine` (external-head and stored-head modes, pure-Rust bounded RFC 1950/1951 zlib splice codec, lazy legacy reverse-delta conversion, exclusive retirement, CAS snapshots), `KvStore` + 2-slot `WriteIntentStore`, bounded `RetrievalCache` (under approved `IMPL-04A-DR-07` ordinary CLI authority and `IMPL-04A-DES-01` autocommit `PRAGMA journal_mode` separation), SQLite `RoutineStore`, and pure retention planners + confined `PinnedRoot` garbage collector.

`Cargo.toml` and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p4a-01-workspace-scaffolds-sqlitex`), which also applies the `noko-sqlitex` probe-skip fix. This worker edits ONLY `crates/core/noko-memory/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/core/noko-memory/src`, `crates/core/noko-memory/tests`, `impl-plans/active/p4a-03-noko-memory.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or any other crate.
- Do NOT depend on `noko-workflow`, `noko-session`, `noko-runner`, or uncached external crates (`flate2`, etc.).
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in any user-facing diagnostic (recognize legacy `x-gateway-` strictly as a wire-compatibility predicate per `D12`/`D20`).
- Do NOT block ordinary CLI `RetrievalCache` `put`/reopen on kernel-level `ExclusiveRootAuthority` (`IMPL-04A-DR-07` approves EUID-owned `0700`/`0600` private root + `.cache-open.lock` + pinned `main_db` `flock`).
- Do NOT execute `PRAGMA journal_mode = DELETE` inside an active SQLite transaction (`IMPL-04A-DES-01`).
- Keep every `.rs` file (including tests) strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Pinned no-follow I/O & `rename_exclusive`: `crates/foundation/noko-fsafe/src/{root.rs,private.rs}`.
- Advisory `flock`: `crates/foundation/noko-flock/src/{file_unix.rs,registry.rs}`.
- Injectable clock & redaction: `crates/foundation/noko-clock/src/lib.rs`, `crates/foundation/noko-redact/src/lib.rs`.
- Routine records/overlap: `crates/foundation/noko-routine/src/{record.rs,overlap.rs}`.
- SQLite connection & autocommit PRAGMA pattern: `crates/foundation/noko-sqlitex/src/{conn.rs,probe.rs}`.
- Umbrella contract: `impl-plans/active/p4-memory-history.md`.

---

## 3. Deliverables and Contracts

Split modules cleanly under `crates/core/noko-memory/src/` (every file `< 1000` lines):

### 3.1 Memory Store, Attachments, and Phase 4A Integration Helpers (`store.rs`, `schema.rs`, `attachments.rs`, `integration.rs`, `digest.rs`)

- `digest.rs`: canonical sorted-key JSON serialization + SHA-256 via `ring::digest::SHA256` with lowercase hex encoder.
- `store.rs`, `schema.rs`, `attachments.rs`:
  - Validated `MemoryId` mapped strictly to `<root>/<memory_id>.sqlite` (reject traversal, `/`, `..`, empty).
  - SQLite pragma profile: `busy_timeout = 5000`, `foreign_keys = ON`, non-WAL (`DELETE`) journal, `auto_vacuum = INCREMENTAL` on new DB creation, schema version `7` with atomic migrations `3 -> 4 -> 5 -> 6 -> 7`, rejecting unsupported or `> 7` versions without mutation.
  - Missing DB reads (`load`, `load_all_workflows`, `search`) return empty results without creating files or directories.
  - `load`, `load_all_workflows`, and `search` append `memory_entry_references` rows using ONE shared `referenced_at` from injected `noko_clock::Clock` per operation.
  - `MemoryStore` methods: `register_metadata`, `save`, `load`, `load_all_workflows`, `search` (taking injected `Clock` and `PinnedRoot` / `noko_fsafe::Root`).
  - `attachments.rs`: confine attachment paths under `PinnedRoot` (`0700` private dir, `0600` regular single-link `O_NOFOLLOW`), verify SHA-256 before accepting and before reading bytes.
- `integration.rs` (Phase 4A standalone helpers cross-referenced by `design-workflow-runner.md` §4.1 & §7.2):
  - Crate-local types: `MemoryDeclarationInput`, `MemoryRecordContext`, `MemoryOutboxOutcome::{Succeeded { output, execution_id, status, published_messages, when, is_root_output }, Failed { failure_reason }}`.
  - `effective_node_memories(layers: [&[MemoryDeclarationInput]; 4]) -> Vec<MemoryDeclarationInput>`: 4-layer precedence (`node_registry` -> `workflow_nodes` -> `node_payload` -> `workflow_level`), deduplicating by `id` in first-seen order and filling only `None` optional fields (`description`, `purpose`, `data_schema`, `scope`, `default_limit`, `history_retention`) from lower layers.
  - `is_memory_plugin_excluded(plugin_id: &str) -> bool`: strips `noko/`, `vemna/`, or `riela/` prefix and returns `true` for the 6 built-in memory plugins (`chat-persona-memory-read`, `chat-persona-memory-write`, `memory-save`, `memory-update`, `memory-load`, `memory-search`).
  - `sanitize_memory_value(value: &serde_json::Value) -> serde_json::Value`: caps nesting depth at `6`, array length at `20`, and strings at `2,000` UTF-8 characters (truncating strictly on UTF-8 char boundaries).
  - `build_inbox_record`, `build_outbox_record`, `record_memory_inbox`, `record_memory_outbox`: no-op with zero file/DB creation when effective memories are empty or plugin is excluded; otherwise `register_metadata` + `save` with `source: "riela-node-manager"`, `direction: "inbox" | "outbox"`, linkage fields, and sanitized payloads (including `output: null, status: "failed", failureReason` on failure).

### 3.2 Reusable History Engine & Snapshots (`history/{mod,codec,engine,legacy}.rs`, `snapshot.rs`)

- Must be reusable by Wave 4 `noko-store-sqlite` in `HeadMode::Stored` as well as `noko-memory` in `HeadMode::External`!
- `HeadMode::{External, Stored}`, `HistoryKey`, `VersionId`, `HistoryChain`, `HistoryRetention`, `RetentionReport`, `JsonDiff`, `HistoryError`.
- `HistoryEngine`: `commit`, `undo`, `redo`, `reconstruct`, `diff`, `import`, `apply_retention`, `retain_versions`, `retire` (operating over a caller-supplied `&rusqlite::Transaction` or `&rusqlite::Connection` / `noko_sqlitex::Txn` so `noko-store-sqlite` shares its caller transaction without nested `BEGIN`/`COMMIT`!).
- External head mode verifies live `memory_entries` bytes, SHA-256 digest, and byte length; stored head mode persists head payload directly for definition store.
- `codec.rs`: canonical sorted-key JSON, compatible splice prefix/suffix delta encoding, pure-Rust bounded RFC 1950/1951 zlib compression/decompression (used only when compressed bytes are strictly smaller; strict max output byte cap defeating zip bombs; `unsafe_code = "forbid"`).
- Verify every reconstructed link digest and detect cycles; lazy conversion of legacy schema 4..6 reverse-delta chains preserving version IDs and failing atomically on corruption.
- Retention reconstructs survivors before deletion and preserves pinned abandoned redo versions as detached full rows.
- Irreversible `retire`: executes in `BEGIN EXCLUSIVE` with `busy_timeout = 0` and `PRAGMA locking_mode = EXCLUSIVE`; lock failure leaves history intact.
- `snapshot.rs`: `MemorySnapshot { scope_sha256, revision, versions, pin_expires_at }`, canonical scope SHA-256 over standardized symlink-resolved roots, `compare_exchange_snapshot`, expiring retention pins.

### 3.3 KV Store & Two-Slot Write-Intent Store (`kvstore.rs`, `write_intent.rs`)

- `KvStore`: one SQLite DB per validated `store_id`, `busy_timeout = 5000`, non-WAL (`DELETE`) journal, `user_version = 0`. UTF-8 byte limits: `scope <= 512`, `key <= 1024`. Correct prefix range scans (`scan_prefix`). `compare_exchange` uses `BEGIN IMMEDIATE` where `expected: None` means absent (distinct from `Some(Value::Null)`).
- `WriteIntentStore`: two alternating `write-intents-v1` slots over `KvStore`, payload `<= 16 MiB`, monotonic revision, verified `owner_sha256`, at most 8 CAS retries -> `IntentError::Contended`. Enforce absolute canonical root, directory mode `0700`, regular single-link file mode `0600` (refuse symlink/hardlink/owner mismatch with `IntentError::UnsafeRoot`).

### 3.4 Retrieval Cache with Coherent Non-Mutating Preflight & Autocommit Mode Separation (`cache/{mod,preflight,store}.rs`)

- **Ownership & profile**: `application_id = 0x52494348` (`RICH`), `user_version` in `0..=2`, `journal_mode = DELETE`, `auto_vacuum = FULL`, `secure_delete = ON`, `0700` dir / `0600` file, fixed TTL `1..=31_536_000s` (default `86_400s`), shared byte cap `1..=68_719_476_736` (default `256 MiB`).
- **Coherent non-mutating preflight & ordinary CLI reopen (`design-workflow-runner.md` §2 Rule 5 + `IMPL-04A-DR-07` + `IMPL-04A-DES-01`)**:
  1. Acquire `<cache_dir>/.cache-open.lock` (plus `flock(LOCK_EX | LOCK_NB)` on pinned `O_NOFOLLOW` `main_db` fd when existing file is present) inside EUID-owned `0700` `PinnedRoot`; `statat(SYMLINK_NOFOLLOW)` all 4 entries (`main_db`, `-wal`, `-shm`, `-journal`); reject symlinks/dirs/special files immediately; if `!main_db_present` and any sidecar exists, fail closed without creating a cache.
  2. **Clean first-creation path ONLY when all 4 entries are absent**: stage `0600` temp file in the same pinned `0700` dir, configure `DELETE` / `auto_vacuum = FULL` / `secure_delete = ON`, stamp `RICH` (`0x52494348`) and `user_version = 2`, create schema, `COMMIT`, close, `fsync`, publish via `noko_fsafe::Root::rename_exclusive`, `fsync` parent; unlink temp on failure. Any existing file (including 0-byte or `application_id == 0`) is strictly prohibited from taking this path!
  3. **Existing file admission (zero live SQLite opens before admission)**:
     - Quiescent (`main_size > 0`, no non-empty `-wal`/`-journal`): pre-hash -> direct URI `mode=ro&immutable=1` query -> post-read 4-entry exact equality check (bounded retry 3, else `ConcurrentProbeMutation`).
     - Non-empty `-wal` or `-journal`: bounded copy into isolated `0700` temp dir with Pass-1 / Pass-2 full-content SHA-256 coherence check across all 4 entries -> replay/rollback solely inside temp dir -> query `application_id` & `user_version`. Reject `application_id != RICH` (including `0`) or `user_version > 2` with `CacheError::ForeignDatabase` leaving live files bit-for-bit untouched.
  4. **Ordinary CLI writable reopen sequence (`IMPL-04A-DR-07` + `IMPL-04A-DES-01`)** — under held `.cache-open.lock` + pinned `main_db` `flock` (NO `ExclusiveRootAuthority` required):
     - (a) Pre-live-open 4-entry drift gate against `admitted_fp` (zero SQLite ops).
     - (b) Pre-writable-open `SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NOFOLLOW` hot-journal & header check on non-WAL files (`header[18..20] == [1, 1]`).
     - (c) Neutral `noko_sqlitex::Database::open` (`enable_wal: false`, `max_supported_version: None`, `incremental_auto_vacuum_for_new_file: false`, `require_jsonb: false`, `require_fts5: false`, `enable_foreign_keys: true`, `nofollow: true`, `after_open: None`).
     - (d) Post-open read-only `BEGIN IMMEDIATE` admission check verifying `PRAGMA application_id == 0x52494348` and `PRAGMA user_version <= 2`; on mismatch `ROLLBACK` and close without persistent PRAGMAs; on match `ROLLBACK` with zero writes to return to autocommit while keeping locks held.
     - (e) In **autocommit mode**, configure `PRAGMA journal_mode = DELETE` and `PRAGMA secure_delete = ON` (and verify returned `journal_mode` equals `"delete"`).
     - (f) Open a **separate `BEGIN IMMEDIATE` write transaction** for cache mutations, re-verifying `application_id == 0x52494348` and `user_version <= 2` before writing.
- Operations: `get`, `put` (LRU eviction; fail protected-capacity overflow rather than evicting protected entries), `delete_if_revision`, `protect_if_revision`, `reconcile` (protect referenced keys, report missing references without deleting payloads, exchange hash/readback checks supporting legacy absent hash), `maintain` (never creates absent stores, no-follow, skips unsafe/foreign, defers busy stores). Reserve `x-plugin-` IDs; recognize legacy `x-gateway-` strictly for wire compatibility with zero `"gateway"` in diagnostics.

### 3.5 Routines, Retention Planners, and Confined GC (`routine.rs`, `retention.rs`, `gc.rs`)

- `routine.rs`: `RoutineStore` persisting `noko_routine::RoutineRecord`, `RoutineStatus`, run counts, completion criteria/notes, overlap, event source/binding; invalid updates fail atomically leaving prior state unchanged.
- `retention.rs`: pure `parse_retention`, `plan_log_retention`, `plan_terminal_families` (retaining active, pinned, and externally referenced families; tracking file kind/device/inode and projected bytes/cap achieved).
- `gc.rs`: `collect_garbage(root, clock, plan)` revalidating `(kind, dev, ino)` under `PinnedRoot` immediately before deleting aged logs, handover artifacts, git refs, or scratch dirs; never follow symlinks or escape root.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT run `PRAGMA journal_mode = DELETE` inside `BEGIN IMMEDIATE` (`IMPL-04A-DES-01`) — SQLite rejects journal-mode transitions inside active transactions!
  - Do NOT treat an existing `0`-byte file or `application_id == 0` DB as clean first creation in `RetrievalCache` -> MUST return `ForeignDatabase` with zero live mutations!
  - Ensure `HistoryEngine` works on a caller-borrowed transaction so Wave 4 `noko-store-sqlite` definition store can share `Tx<'_>` cleanly.
  - Ensure bounded zlib decompression rejects oversized payloads before allocating unbounded memory.
- **Test cases (input -> expected)**:
  - Records: fresh pragmas, atomic `3 -> 7` migration, `user_version = 8` rejected without mutation, missing DB read creates zero files/dirs, shared `referenced_at` across multi-row `load`/`search`, attachment SHA-256 mismatch and symlink/hardlink rejected.
  - Phase 4A helpers: 4-layer `effective_node_memories` deduplication & `None`-only filling; all 6 excluded plugins under `noko/`/`vemna/`/`riela/`; `sanitize_memory_value` depth 6, array 20, multi-byte UTF-8 2000-char boundary; `record_memory_inbox` & `record_memory_outbox` (success + failure + excluded no-op).
  - History & snapshots: canonical sorted-key JSON, external-head digest/length mismatch rejected, stored-head commit/undo/redo/reconstruct/diff/import, cyclic/corrupt chain & decompression cap rejection, lazy schema 4..6 reverse-delta conversion, retention with pinned detached redo row, `retire` exclusive lock contention leaves history intact, canonical symlink-resolved snapshot scope SHA-256 + CAS + expiring pins.
  - KV / write intents: UTF-8 512/1024 byte bounds, prefix scan edges, `None` vs `Some(Value::Null)` CAS, 16 MiB payload boundary, `owner_sha256` mismatch, alternating slots, 8 collisions -> `IntentError::Contended`, unsafe root/mode/symlink rejected.
  - Retrieval cache (`IMPL-04A-DR-07` & `IMPL-04A-DES-01` matrix): clean absent EUID-owned `0700` root first-create -> close -> ordinary CLI writable reopen (`put`) succeeds without `ExclusiveRootAuthority`; admitted owned `RICH` gen-2 WAL-mode cache reopens and transitions to verified `DELETE` mode in autocommit; existing `application_id == 0`, foreign `application_id`, `user_version == 3`, and hot-journal foreign DB all return `ForeignDatabase` with bit-for-bit identical bytes and zero new sidecars; TTL/byte-cap bounds, LRU & all-protected capacity error, stale revision returns `false`, reconciliation missing refs, bounded `maintain` creates nothing and skips foreign/busy stores, `x-plugin-` / legacy `x-gateway-` with zero `"gateway"` in diagnostics.
  - Routines / retention / GC: atomic invalid routine update rollback, active/pinned/external family protection, inode-swap and symlink-swap at deletion time rejected under `PinnedRoot`, fake clock boundaries.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-memory --lib --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-memory -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-memory --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-memory --locked`

### Completion Criteria

- [ ] All `noko-memory` modules (`store`, `schema`, `attachments`, `integration`, `history`, `snapshot`, `kvstore`, `write_intent`, `cache`, `routine`, `retention`, `gc`) implemented
- [ ] `HistoryEngine` supports both `HeadMode::External` and `HeadMode::Stored` over caller-supplied transactions for Wave 4 `noko-store-sqlite`
- [ ] `RetrievalCache` implements coherent non-mutating preflight, `IMPL-04A-DR-07` ordinary CLI reopen, and `IMPL-04A-DES-01` autocommit `WAL -> DELETE` transition
- [ ] Every `.rs` file is strictly `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env`, zero `"gateway"` in diagnostics
- [ ] All scoped verification commands pass with exit code `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-workflow-runner.md` (§2 Rule 5, §4, §7.2), `p4-memory-history.md`, `IMPL-04A-DR-07`, and `IMPL-04A-DES-01`.
- Pending Wave 2 execution in parallel with `p4a-02-noko-workflow`.

### Session: 2026-11-29 (Step 6 Partial Implementation)
- Added initial memory record, integration helper, digest, KV, routine, retention and confined GC implementations, with focused integration and retention/GC tests.
- Implementation remains incomplete: legacy schema 3–6 layouts and reverse-delta wire format are not specified in the repository; safe compatibility migration requires authoritative layouts and encoding. The current store rejects legacy versions.
- Pinned-root store and attachments, history and snapshots, write intents, retrieval cache, and required behavioral coverage remain outstanding. Completion criteria remain unchecked; scoped verification results are recorded in plan-local evidence.
