# IMPL-04B Wave 3: Additive SQLite Journal, Transaction, and Snapshot Extensions in noko-store-sqlite

**Plan ID**: `p4b-03-noko-store-sqlite-extensions`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p4-runner-nested-fanout.md`, `impl-plans/active/p4-distributed-controller-worker.md`, `impl-plans/active/p4-specialist-surface-observe.md`
**Depends On**: `p4b-02-noko-session-contracts`, `p4b-06-noko-distributed` (ordered after `p4b-06` per Round 1 amendment to avoid concurrent `noko-session` compilation while `p4b-06` adds `PluginEventSink`)
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §5.2, §8.1, §9.2, §10.1–10.2); `design-docs/specs/decisions.md` (`D15`, `D19`, `D21`)

---

## 1. Intent, Context, and Ownership

Implement the backward-compatible additive SQLite extensions in `crates/core/noko-store-sqlite` required by Wave 4 `noko-specialist` and `noko-runner` E1 tests:

1. Expose `pub fn transaction` and `pub fn immediate_transaction` on `SqliteStore` so `noko-specialist` shares `<root>/runtime-message-log.sqlite` and caller-owned `Tx<'_>` atomically with `RuntimeTx::save_snapshot_tx` (zero nested `BEGIN`/`COMMIT`).
2. Implement all extended `NestedInvocationStore` methods on `SqliteStore` (backed by new `journal::list_by_parent`, `journal::require_recovery_with_reason`, `journal::record_child_terminal`, and atomic `journal::commit_nested_publication` over caller `Tx<'_>`, while preserving `journal::require_recovery` compatibility).
3. Implement `SnapshotLoader::list_child_snapshots` on `SqliteStore` (ordered by `(created_at, session_id)`).
4. Expose `schema::open_strict_read_only(root: &Path) -> Result<Database, StoreError>` (non-mutating strict read-only open with no schema lock) and `journal::list_child_session_ids(tx, parent)` to back `noko-distributed::SessionTreeReader` and read-only `noko-observe` callers.

### Write Ownership

- **writePaths**: `crates/core/noko-store-sqlite/src`, `crates/core/noko-store-sqlite/tests`, `crates/foundation/noko-sqlitex/src/options.rs`, `crates/foundation/noko-sqlitex/src/conn.rs`, `crates/foundation/noko-sqlitex/tests/regressions.rs`, `impl-plans/active/p4b-03-noko-store-sqlite-extensions.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/core/noko-session/`, or any file in `crates/foundation/noko-sqlitex/` outside the three exact Round 1 amendment files (`src/options.rs`, `src/conn.rs`, `tests/regressions.rs`).
- Do NOT alter existing `OpenMode::{ReadOnly, StrictReadOnly, StrictReadOnlyImmutableFallback, ReadWriteCreate}` behavior or break any existing `noko-sqlitex` regression test.
- Do NOT change `CURRENT_GENERATION` (stays `13`) or add breaking SQLite schema DDL; `recovery_reason` and `terminal_receipt_digest` serialize inside existing `workflow_nested_invocations.entry_json`.
- Do NOT break any existing `noko-store-sqlite` admission preflight, discard, migration, payload release, definition history, or terminal-write tests.
- Do NOT nest SQLite transactions inside `Tx<'_>` helpers.
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in diagnostics; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- `SqliteStore` and private `transaction`: `crates/core/noko-store-sqlite/src/session.rs:28-84`.
- Existing journal operations & schema: `crates/core/noko-store-sqlite/src/journal.rs:10-214`.
- Borrowed caller transaction wrapper: `crates/core/noko-store-sqlite/src/tx.rs:1-21`.
- Schema admission preflight & `open`: `crates/core/noko-store-sqlite/src/schema/mod.rs:26-286`.

---

## 3. Deliverables and Contracts

### 3.1 `crates/core/noko-store-sqlite/src/session.rs`

- Make `SqliteStore::transaction` `pub` and add `pub fn immediate_transaction`:
  ```rust
  pub fn transaction<T>(&self, f: impl FnOnce(&mut Tx<'_>) -> Result<T, StoreError>) -> Result<T, StoreError>
  pub fn immediate_transaction<T>(&self, f: impl FnOnce(&mut Tx<'_>) -> Result<T, StoreError>) -> Result<T, StoreError>
  ```
  (`immediate_transaction` uses `conn.connection_mut().transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)`).
- Implement `SnapshotLoader::list_child_snapshots(&self, parent_id: &SessionId)`:
  - Query `SELECT session_id FROM workflow_runtime_snapshots WHERE parent_session_id = ?1`, load each verified snapshot via `session::load(tx, &id)`, and sort deterministically by `(snap.created_at, snap.session_id.clone())`.
- Implement all extended `NestedInvocationStore` methods on `SqliteStore` delegating inside `self.immediate_transaction(|tx| ...)`: `list_by_parent`, `ensure_child_allowed`, `attach`, `hydrate`, `require_recovery`, `record_child_terminal`, `commit_nested_publication`.

### 3.2 `crates/core/noko-store-sqlite/src/journal.rs`

- `pub fn list_by_parent(tx: &Tx<'_>, parent: &SessionId) -> Result<Vec<NestedInvocation>, StoreError>`: query `workflow_nested_invocations WHERE parent_session_id = ?1 ORDER BY invocation_key`.
- `pub fn list_child_session_ids(tx: &Tx<'_>, parent: &SessionId) -> Result<Vec<SessionId>, StoreError>`: deduplicated sorted child session IDs from `workflow_nested_invocations WHERE parent_session_id = ?1`.
- `pub fn require_recovery_with_reason(tx: &Tx<'_>, key: &InvocationKey, reason: &str) -> Result<NestedInvocation, StoreError>`:
  - Reject missing (`NotFound`) and `Delivered` (`InvocationConflict`).
  - If already `RecoveryRequired`: when `entry.recovery_reason.as_deref() == Some(reason)` return `Ok(entry)` (idempotent); otherwise return `Err(StoreError::InvocationConflict)` without mutation.
  - Otherwise set `phase = RecoveryRequired`, `recovery_reason = Some(reason.to_owned())`, update `entry_json`.
- Retain `pub fn require_recovery(tx: &Tx<'_>, key: &InvocationKey)` for Phase 4A compatibility (fencing `RecoveryRequired` while preserving existing behavior for legacy tests).
- Update `ensure_child_allowed(tx, key)` to reject whenever `entry.is_fenced()` (covering legacy rows with `phase == RecoveryRequired && recovery_reason == None` as well as reason-bearing fences).
- `pub fn record_child_terminal(tx: &Tx<'_>, key: &InvocationKey, root: &SessionId, terminal_receipt_bytes: &[u8]) -> Result<NestedInvocation, StoreError>`:
  - Reject missing (`NotFound`) and fenced (`entry.is_fenced()` -> `InvocationConflict`).
  - Compute `digest = sha256_hex(terminal_receipt_bytes)`.
  - Attach/verify `(key, root, "terminal", terminal_receipt_bytes)` in `workflow_runtime_payloads` + `workflow_nested_invocation_refs` (same root + digest is idempotent; divergent root or digest returns `InvocationConflict` with zero mutation).
  - Verify `entry.terminal_receipt_digest` agrees if already set (divergent returns `InvocationConflict`).
  - Set `entry.terminal_receipt_digest = Some(digest)`, advance `entry.phase` to `ChildTerminal` if `entry.phase < ChildTerminal` (preserving `Delivered` when already delivered with matching terminal digest), and update `entry_json` — all inside caller `tx`.
- `pub fn commit_nested_publication(tx: &Tx<'_>, commit: &NestedPublicationCommit) -> Result<bool, StoreError>`:
  - Inside caller `tx`:
    - `NestedJournalUpdate::Reserve(res)`: save `commit.parent_snapshot` via `session::save(tx, &commit.parent_snapshot)` and call `journal::reserve(tx, res)` -> returns `Ok(true)`.
    - `NestedJournalUpdate::Deliver { key, message }`: reject fenced entries; verify `message.communication_id == key.parent_communication_id()?`; verify idempotent vs divergent existing message in `commit.parent_snapshot` / stored parent; save updated parent snapshot with the delivered message + advance journal to `Delivered` atomically -> `Ok(true)` on first delivery, `Ok(false)` on identical replay, `Err(StoreError::InvocationConflict)` on divergence.
- Restrict `NestedInvocationStore::attach` on `SqliteStore` to roles `"reservation" | "callee"` (while keeping `journal::attach` internal/public compatibility for Phase 4A tests).

### 3.3 `crates/foundation/noko-sqlitex` & `crates/core/noko-store-sqlite/src/schema/mod.rs` (Updated in Round 1 Amendment)

- In `crates/foundation/noko-sqlitex/src/{options.rs,conn.rs}`:
  - Add additive `OpenMode::ImmutableReadOnly` variant (zero changes to existing `OpenMode` variants).
  - In `Database::open`, handle `OpenMode::ImmutableReadOnly` by verifying the target file exists and is not a symlink (when `opts.nofollow`), then opening directly via `file:<percent_encoded_canonical_path>?mode=ro&immutable=1` with `SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_URI | nofollow` (never calling `read_checked` first), installing the busy handler, validating readability (`SELECT count(*) FROM sqlite_schema`), enforcing `max_supported_version` if configured, and running `Database::initialize` with `writable = false` (skipping `_noko_gen_probe` when `require_jsonb == false && require_fts5 == false`). Share the URI percent-encoding helper with `StrictReadOnlyImmutableFallback`'s fallback path.
- In `crates/core/noko-store-sqlite/src/schema/mod.rs`:
  - Define `pub struct ReadOnlyDatabase { db: Database, _staged: Option<StagedCopy> }` implementing `std::ops::Deref<Target = Database>` (so callers retain direct access to `db.user_version()`, `db.connection()`, `db.journal_mode()`, `db.table_names()` while preserving any staged copy lifetime until drop).
  - Implement `pub fn open_strict_read_only(root: &Path) -> Result<ReadOnlyDatabase, StoreError>` with zero lock acquisition and zero file/sidecar creation in `root`:
    1. Inspect `root` via `PinnedInspection::open(root)` (rejects symlinks/non-regular entries with zero mutations). Fail closed (`StoreError::NotFound` if all entries absent; `StoreError::OrphanSidecarsPresent` if main DB absent with sidecars present).
    2. When `main_db` is present and `(!wal_present || wal_size == 0) && (!journal_present || journal_size == 0)` (cleanly closed WAL or DELETE-mode DB): open `&root.join("runtime-message-log.sqlite")` directly with `OpenMode::ImmutableReadOnly` (`nofollow: true`, `wait_for_locks: false`, `require_jsonb: false`, `require_fts5: false`), then call `pinned.verify_unchanged()?` (retrying up to 3 attempts on `StoreError::ConcurrentProbeMutation` before failing closed) and return `Ok(ReadOnlyDatabase { db, _staged: None })`.
    3. When `main_db` is present and `(wal_size > 0 || journal_size > 0)` (live uncheckpointed WAL or hot rollback journal): stage a two-pass SHA-256 coherence-verified `StagedCopy::create(&pinned)` in a private `0700` temp dir (retrying up to 3 attempts on `ConcurrentProbeMutation` before failing closed), recover/checkpoint committed WAL frames or roll back any hot journal solely inside `&staged.main` (switching the staged copy to `DELETE` mode and closing the temporary recovery handle), then open `&staged.main` with `OpenMode::ImmutableReadOnly` and return `Ok(ReadOnlyDatabase { db, _staged: Some(staged) })`. Thus live committed WAL rows are faithfully visible, the returned handle is strictly read-only, `root` remains bit-for-bit untouched with zero sidecars created, and the private temp directory is removed on `Drop`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - `record_child_terminal` MUST execute payload insert, ref insert, and `entry_json` update in ONE transaction so rollback/error leaves NEITHER `"terminal"` ref NOR `ChildTerminal` phase (`IMPL-04B-DR-02`).
  - `journal::reserve` already initializes `recovery_reason: None, terminal_receipt_digest: None` from Wave 2 `p4b-02`; keep those initializers intact when adding the Wave 3 journal extensions.
  - Keep `tests/` files strictly `< 1000` lines — place new Phase 4B tests in `crates/core/noko-store-sqlite/tests/nested_phase4b.rs`.
- **Test cases (`crates/core/noko-store-sqlite/tests/nested_phase4b.rs`, input -> expected, all verified across real SQLite close + reopen)**:
  - Reopen after `require_recovery(key, "ambiguous_running_child")` -> reloads `phase == RecoveryRequired` and exact `recovery_reason == Some("ambiguous_running_child")`; `ensure_child_allowed` returns `InvocationConflict`; identical re-fence returns `Ok`; divergent reason returns `InvocationConflict` leaving original reason intact.
  - Legacy fenced row inserted directly in SQLite `entry_json` with `"phase":"recoveryRequired"` and no `recoveryReason` -> reloads cleanly, `is_fenced() == true`, `ensure_child_allowed` returns `InvocationConflict`, `deliver` returns `InvocationConflict`.
  - `record_child_terminal` committed -> reopen reloads `phase == ChildTerminal`, matching `terminal_receipt_digest`, and `hydrate(key, "terminal")` returns exact verified bytes; identical replay is idempotent; divergent bytes return `InvocationConflict` leaving original receipt intact.
  - `record_child_terminal` inside a rolled-back `Tx` (or failing after payload insert via simulated error/rollback) -> reopen observes `phase == Prepared`, `terminal_receipt_digest == None`, and `hydrate(key, "terminal")` returns `NotFound` (neither phase nor receipt persisted).
  - `commit_nested_publication` for both `Reserve` and `Deliver`: rollback leaves neither parent snapshot update nor reservation/delivery; committed `Deliver` emits 1 parent message on first call (`Ok(true)`), 0 duplicates on identical replay (`Ok(false)`), and `InvocationConflict` on divergent delivery payload.
  - `SqliteStore::immediate_transaction` rollback leaves custom table + `RuntimeTx::save_snapshot_tx` changes both rolled back atomically (shared-DB guarantee for `noko-specialist`).
  - `SnapshotLoader::list_child_snapshots` returns children ordered by `(created_at, session_id)` across reopen; `schema::open_strict_read_only` reads without creating `-wal`/`-shm` or lock files.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-sqlitex -p noko-store-sqlite --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-sqlitex -p noko-store-sqlite -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-sqlitex -p noko-store-sqlite --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-sqlitex -p noko-store-sqlite --locked`

### Completion Criteria

- [ ] `noko-sqlitex` exposes additive `OpenMode::ImmutableReadOnly` with regression coverage and zero regressions to existing `OpenMode` behavior
- [ ] `SqliteStore::transaction` / `immediate_transaction`, all extended `NestedInvocationStore` methods, `SnapshotLoader::list_child_snapshots`, and `schema::open_strict_read_only` (`ReadOnlyDatabase` with cleanly-closed-WAL no-sidecar path and live-WAL coherent staged path) implemented
- [ ] All existing Phase 4A tests (`noko-sqlitex` + `noko-store-sqlite`) and all new `nested_phase4b.rs` SQLite reopen/rollback/read-only live-WAL + cleanly-closed-WAL tests pass
- [ ] Every touched `.rs` file is `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env` in `src/`; Progress Log updated

---

## Amendment 2026-11-29 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: `p4b-03-noko-store-sqlite-extensions` failed `strict_read_only_does_not_create_sidecars` (`tmp/impl-04b-p4b-core-crates/p4b-03-noko-store-sqlite-extensions/redispatch-nextest.log`) because `noko_sqlitex::OpenMode::StrictReadOnly` (and `StrictReadOnlyImmutableFallback`'s initial `read_checked`) performs a normal SQLite read on a cleanly closed WAL-mode database in a writable directory, which creates `-wal`/`-shm` sidecars, while unconditional `immutable=1` would miss live uncheckpointed WAL frames.
- **Authorized Extra `writePaths`**: Added exact repository-relative files `crates/foundation/noko-sqlitex/src/options.rs`, `crates/foundation/noko-sqlitex/src/conn.rs`, and `crates/foundation/noko-sqlitex/tests/regressions.rs` to `p4b-03-noko-store-sqlite-extensions` (strictly disjoint from all other pending plans; zero `Cargo.toml`/`Cargo.lock` edits).
- **Additive Contract & Readback Rule**:
  - Add `OpenMode::ImmutableReadOnly` in `noko-sqlitex` (never calling `read_checked` first; rejecting missing/symlinked files; preserving all existing `OpenMode` variants verbatim).
  - Return `schema::ReadOnlyDatabase` (implementing `Deref<Target = Database>` and holding `Option<StagedCopy>`) from `schema::open_strict_read_only(root)`: use direct `OpenMode::ImmutableReadOnly` + `PinnedInspection::verify_unchanged` (up to 3 retries on `ConcurrentProbeMutation`) when `-wal` and `-journal` are absent/empty, and use two-pass SHA-256 coherence-verified `StagedCopy` recovery + `OpenMode::ImmutableReadOnly` reopen inside the private `0700` temp dir when a non-empty `-wal` or hot `-journal` exists.
- **Wave Ordering**: Added `p4b-06-noko-distributed` to `dependsOn` so `p4b-03` compiles against a stable `noko-session` after `p4b-06` adds `PluginEventSink` in `crates/core/noko-session/src/contracts.rs`.
- **Required Additional Regression Tests**:
  - `crates/foundation/noko-sqlitex/tests/regressions.rs`: cleanly closed WAL DB opened with `OpenMode::ImmutableReadOnly` in a writable directory reads `user_version`/rows with zero `-wal`/`-shm` creation; missing file and symlink fail closed.
  - `crates/core/noko-store-sqlite/tests/nested_phase4b.rs`: (a) `strict_read_only_does_not_create_sidecars` passes on cleanly closed WAL DB with zero sidecar/lock creation; (b) live uncheckpointed WAL DB (open writer connection with committed row in non-empty `-wal`) opened via `schema::open_strict_read_only` observes the committed WAL row, enforces read-only (`INSERT` fails), creates zero extra files/locks in `root`, and cleans up its temp directory on drop.

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §8.1, `IMPL-04B-DR-02`).
- Pending Wave 3 execution after `p4b-02-noko-session-contracts`.

### Session: 2026-11-29 (Step 6 Implementation)
- Implemented transactional journal operations, snapshot listing, and a strict read-only entry point; added SQLite reopen and rollback tests.
- Scoped check, formatting, and clippy passed. The nextest gate remains failing: strict read-only opening of a cleanly closed WAL database creates WAL/SHM sidecars.
- Blocker: `noko-sqlitex` performs a normal read-only schema query; safe non-mutating access with coherent live WAL handling requires an approved foundation API or coherent snapshot lifecycle outside this plan’s write scope. Resume after an ownership and design amendment; the sidecar test remains enabled. Formal review and integration remain downstream.
