# IMPL-04A-CONT Wave 2: noko-store-sqlite Implementation Plan

**Plan ID**: `p4a-05-noko-store-sqlite`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p4-session-store.md` (Tasks S3, S4, SQLite S5)
**Depends On**: `p4a-04-noko-session` (consumes frozen `crates/core/noko-workflow` and `crates/core/noko-memory` at HEAD `048f8cf`, plus Wave 1 `crates/core/noko-session`)
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 5, §4.1, §5.2); `design-docs/specs/architecture.md` (§3.5, §7.1); `design-docs/specs/decisions.md` (`D12`, `D15`, `D19`, `D20`, `D21`); `formal/NokoSpec/Core/SessionStore.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-store-sqlite`, the unified SQLite runtime persistence layer over `<root>/runtime-message-log.sqlite` (schema generation `13`) implementing `noko-session` traits (`SessionStore`, `RuntimeTx`, `NestedInvocationStore`, `SnapshotLoader`) and a shared caller-transaction handle (`Tx<'_>`), coherent non-mutating admission preflight, `IMPL-04A-DR-07` ordinary CLI writable opens/migrations with `IMPL-04A-DES-01` autocommit `PRAGMA journal_mode` separation, `IMPL-04A-DES-02` separate `ExclusiveRootAuthority`-gated present-main legacy discard and absent-main orphan-sidecar cleanup, work-attempt terminal-write guard, content-addressed execution rows & reference-counted payload release, nested invocation journal, family deletion, SQLite-local stored-head definition version-history store (`IMPL-04A-CONT-DES-01`, reusing `noko_memory::digest::{canonical_json, sha256_hex}` over `Tx<'_>`), startup identities, and bounded web summaries.

`Cargo.toml`, `Cargo.lock`, `crates/core/noko-workflow`, `crates/core/noko-memory` (which exports `digest::{canonical_json, sha256_hex}` without a `history` module), and the `noko-sqlitex` probe-skip fix are already landed and frozen at HEAD `048f8cf`. This worker edits ONLY `crates/core/noko-store-sqlite/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/core/noko-store-sqlite/src`, `crates/core/noko-store-sqlite/tests`, `impl-plans/active/p4a-05-noko-store-sqlite.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, `crates/core/noko-workflow`, `crates/core/noko-memory`, or any other crate.
- Do NOT try to import a nonexistent `noko_memory::HistoryEngine` (frozen `crates/core/noko-memory/src/lib.rs` exports `digest::{canonical_json, sha256_hex}` only; implement the SQLite-local stored-head definition history directly inside `crates/core/noko-store-sqlite` per `IMPL-04A-CONT-DES-01`). Do NOT pull memory-specific legacy schema 4..6 migration or `BEGIN EXCLUSIVE` history retirement into this crate.
- Do NOT nest `BEGIN`, `COMMIT`, or `ROLLBACK` inside a caller-supplied `Tx<'_>`.
- Do NOT block ordinary CLI writable opens or `gen 9..=12 -> 13` migrations on kernel-level `ExclusiveRootAuthority` (`IMPL-04A-DR-07`).
- Do NOT weaken `ExclusiveRootAuthority` on present-main automatic legacy discard (`gen 0..=8`) or absent-main orphan-sidecar cleanup (`IMPL-04A-DES-02`, `SessionStore.lean:37-57`).
- Do NOT execute `PRAGMA journal_mode = WAL` inside an active `BEGIN IMMEDIATE` transaction (`IMPL-04A-DES-01`).
- Do NOT use `NOT LIKE 'sqlite_%'` to filter SQLite internal tables — use literal `lower(substr(name, 1, 7)) <> 'sqlite_'` so tables like `sqliteX_records` are preserved and never treated as empty!
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in user-facing diagnostics.
- Keep every `.rs` file (including tests) strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- SQLite connection, neutral open, and autocommit WAL setup: `crates/foundation/noko-sqlitex/src/{conn.rs,probe.rs,migrate.rs}`.
- Pinned no-follow I/O & fault hooks: `crates/foundation/noko-fsafe/src/{root.rs,hooks.rs}`.
- Advisory `flock` & lock registry: `crates/foundation/noko-flock/src/{file_unix.rs,registry.rs}`.
- Pure session traits/models: `crates/core/noko-session/src/{model.rs,store.rs}`.
- Canonical JSON & SHA-256 helpers: `crates/core/noko-memory/src/digest.rs:{canonical_json, sha256_hex}`.
- Formal proofs: `formal/NokoSpec/Core/SessionStore.lean`.

---

## 3. Deliverables and Contracts

Split modules cleanly under `crates/core/noko-store-sqlite/src/` (every file `< 1000` lines):

### 3.1 Pure Decision Functions & Types (`policy.rs`)

Match `formal/NokoSpec/Core/SessionStore.lean` 1:1:
- `CURRENT_GENERATION: u32 = 13`, `REGISTERED_SOURCES: &[u32] = &[2, 3, 9, 10, 11, 12]`.
- `pub fn has_complete_path(stamped: u32, target: u32, sources: &[u32]) -> bool`: true iff `stamped == target` or every `g` in `stamped..target` is in `sources` (`9..=13` true; `0..=8` including `2` and `3` false).
- `pub fn decide_discard(probe: &SchemaProbe) -> bool`: true iff `writable && stamped < 13 && !has_complete_path(stamped, 13, sources) && !has_definition_heads && has_qualifying_legacy_table`.
- `pub fn decide_terminal_write(input: &TerminalWriteInput) -> Result<(), StoreError>`: applies ONLY when `has_attempt == true`; enforces pending-cancellation gate with exact cancellation-settlement and pending-handover `Failed(Stalled)` exceptions; rejects non-terminal, different `(status, failure_kind)`, or stale `updated_at < stored.updated_at` overwrites of a stored terminal snapshot.
- `pub fn decide_family_deletion(input: &FamilyDeletionInput) -> Result<(), StoreError>`: blocks running, pinned, or externally referenced families.
- `pub struct ExclusiveRootAuthority`: attested OS-enforced exclusive directory mutation boundary (never synthesized from `0700` mode bits or advisory locks; required ONLY for present-main legacy discard and absent-main orphan-sidecar cleanup).
- `pub enum DiscardOutcome { NoOp, Discarded }`.

### 3.2 Coherent Non-Mutating Admission Preflight, Destructive Branches, and Ordinary CLI Open (`schema/{mod,preflight,discard,migrate}.rs`)

Follow `design-workflow-runner.md` §2 Rule 5 and §5.2 verbatim:
- **Coordination lock**: writable opens acquire `<root>/.noko/runtime-schema.lock` (falling back to `.vemna`/`.riela` if present); read-only opens lock only when DB is absent/empty; strict read-only never locks.
- **Prepared-schema cache**: keyed by `(dev, ino, schema_version, user_version)` plus JSONB availability.
- **4-entry pinned inspection**: inspect `runtime-message-log.sqlite`, `-wal`, `-shm`, `-journal` via `statat(SYMLINK_NOFOLLOW)` inside `PinnedRoot`; reject symlinks/dirs/special files immediately.
- **Mutually exclusive admission (`!main_db_present`, `stamped == 0`, `1..=8`, `9..=12`, `13`, `> 13`)**:
  - `!main_db_present`: all 3 sidecars absent -> `GenerationFresh`; any sidecar present -> absent-main orphan-sidecar branch (NEVER `GenerationFresh` until cleaned).
  - Existing DB: quiescent direct URI `mode=ro&immutable=1` with pre/post 4-entry SHA-256 quiescence proof, OR isolated `0700` temp-dir copy with Pass-1/Pass-2 full-content SHA-256 coherence check when `-wal` or `-journal` is non-empty.
  - `stamped == 0`: inspect user tables using literal `SELECT name FROM sqlite_master WHERE type = 'table' AND lower(substr(name, 1, 7)) <> 'sqlite_'`. Zero user tables + all sidecars absent -> `GenerationFresh`; zero user tables + any sidecar present -> blocked (`OrphanSidecarsPresent`); `>= 1` user tables -> `GenerationNoPath`.
  - `GenerationNoPath` (`IMPL-04A-DES-02`): open **zero** live SQLite connections; pass staged probe directly into `decide_discard`. If `decide_discard == true`, route directly to the present-main legacy discard branch; otherwise (ineligible `GenerationNoPath`, populated `definition_heads`, non-legacy tables like `sqliteX_records`, or `GenerationNewer` `> 13`), return immediately with zero live SQLite opens and live files bit-for-bit untouched.
- **Separate `ExclusiveRootAuthority`-gated destructive branches (`IMPL-04A-DES-02`, `SessionStore.lean:37-57`)**:
  1. **Present-main legacy discard (`main_db_present && GenerationNoPath && decide_discard == true`)**: requires attested `ExclusiveRootAuthority` + held `runtime-schema.lock` + private single-owner `PinnedRoot` + pinned `O_NOFOLLOW` regular single-link EUID-owned `main_db` with `flock(LOCK_EX | LOCK_NB)` + verified regular single-link EUID-owned non-symlink sidecars across `{-wal, -shm, -journal}` + pre-unlink identity re-check -> unlink `main_db` FIRST, then each verified sidecar, checking every `unlinkat` (`partial: false` if main unlink fails keeping DB + recovery state intact; `partial: true` if a sidecar unlink fails, invalidating cache & refusing `GenerationFresh`; `Discarded` + `GenerationFresh` ONLY after all 4 entries verified absent). Without authority -> `IncompatibleSchemaRequiresManualDiscard` with zero removals.
  2. **Absent-main orphan-sidecar cleanup (`!main_db_present` with any of `-wal`, `-shm`, `-journal` present)**: requires attested `ExclusiveRootAuthority` + held `runtime-schema.lock` + private single-owner `PinnedRoot` + **verified `main_db` absence** (NO `main_db` `flock`) + verified regular single-link EUID-owned non-symlink orphan sidecars across `{-wal, -shm, -journal}` -> checked `unlinkat` of every verified orphan sidecar; permit `GenerationFresh` ONLY after all 4 entries verified absent. Without authority -> `OrphanSidecarsPresent` with zero removals.
- **Ordinary CLI writable opens & migrations (`IMPL-04A-DR-07` + `IMPL-04A-DES-01`)** — under EUID-owned `0700`/`0600` private root + continuously held `runtime-schema.lock` (NO `ExclusiveRootAuthority` required):
  1. Pre-live-open 4-entry drift gate against `admitted_fp` (zero SQLite ops).
  2. Pre-writable-open `SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NOFOLLOW` hot-journal & version gate on non-WAL DBs (`header[18..20] == [1, 1]`).
  3. Neutral `noko_sqlitex::Database::open` (`enable_wal: false`, `max_supported_version: None`, `incremental_auto_vacuum_for_new_file: is_fresh`, `require_jsonb: false`, `require_fts5: false`, `enable_foreign_keys: true`, `nofollow: true`, `after_open: None`).
  4. Post-open read-only `BEGIN IMMEDIATE` admission check verifying `PRAGMA user_version == admitted_generation`; on mismatch `ROLLBACK` and close without persistent PRAGMAs; on match `ROLLBACK` with zero writes to return to autocommit while keeping `runtime-schema.lock` held continuously.
  5. In **autocommit mode**, configure `PRAGMA journal_mode = WAL`, verify returned mode equals `"wal"`, and run post-admission `probe_features(conn, true, false)` / JSONB check.
  6. Open a **separate `BEGIN IMMEDIATE` write transaction** for atomic schema migration (`9..=12 -> 13` or fresh gen-13 initialization), re-verifying exact `PRAGMA user_version == admitted_generation` before executing DDL; roll back completely on error.

### 3.3 Session Store, Payload Release, and Family Deletion (`session.rs`, `payload.rs`, `tx.rs`)

- `SqliteStore`, `Tx<'a>` (borrows caller transaction; never nests `BEGIN`/`COMMIT`/`ROLLBACK`), implementing `SessionStore`, `RuntimeTx`, `NestedInvocationStore`, `SnapshotLoader`.
- Header `_rielaExecutionStorage: "rows"`, canonical witness & count, ordinal execution rows, `(root_session_id, sha256)` content-addressed payloads and fragment edges; delta save requires cached IDs as prefix and matching witness (fallback to safe save on mismatch).
- Recursive payload release (`release_unreferenced_payloads`): preserve all payloads referenced by any execution, nested invocation, or surviving fragment edge; recursively sweep orphan edges and newly unreferenced payloads to bounded termination (`SessionStore.lean:138-186`).
- `delete_family_tx`: invoke `decide_family_deletion`; refuse running, pinned, or externally referenced families; atomically delete approved family rows and sweep payloads while preserving external families bit-for-bit.
- Apply explicit `json(...)` wrapping at any SQLite subquery boundary feeding `json_array`/`json_object` (`P15`).

### 3.4 Nested Invocation Journal & Auxiliary Stores (`journal.rs`, `auxiliary.rs`, `definition_history.rs`)

- `journal.rs`: deterministic SHA-256 key over big-endian `u64` length-prefixed `(parent_session_id, source_step_execution_id, branch_id)`; fanout receipt uses `"fanout-join"`, communication ID is `nested-<first 32 hex>`. Phase precedence: `RecoveryRequired > Delivered > ChildTerminal > Prepared`. Idempotent identical replay, conflict on divergent reservation, at-most-once parent message delivery, child fence after recovery, refuse fence after delivery, hydrate immutable refs only after SHA-256 digest verification.
- `auxiliary.rs` & `definition_history.rs`:
  - **SQLite-local stored-head definition bundle store (`IMPL-04A-CONT-DES-01`, `IMPL-04A-CONT-DREV-02`, `design-workflow-runner.md` §4.1 & §5.2 item 6)**:
    - Implements stored-head versioned definition history (`commit`, `undo`, `redo`, `reconstruct`, `diff`, `pin_version`, `unpin_version`, `apply_retention`, `retain_versions`) directly inside `crates/core/noko-store-sqlite` reusing `noko_memory::digest::{canonical_json, sha256_hex}` behind an internal stored-head boundary (ready for future `noko_memory::HistoryEngine` delegation without breaking callers or schema).
    - **Verified reconstruction & fail-closed integrity**: every stored version and reconstructed link verifies its canonical sorted-key JSON SHA-256 digest and checks for cycles or missing/corrupt chain links; corruption or cycles fail closed (`StoreError::DigestMismatch` / `StoreError::InvalidHistory`) without mutating head, history, or pins.
    - **Pinned-version retention (including abandoned redo versions)**: retention reconstructs surviving versions before deleting pruned rows and MUST preserve reconstructability and original `VersionId` for every session-pinned version — explicitly retaining pinned abandoned redo versions (materialized as detached full rows when their branch is pruned).
    - **Caller-transaction atomicity (`Tx<'_>`)**: all head, history, pin, and retention mutations participate exclusively in the caller-supplied `Tx<'_>` (never nesting `BEGIN`/`COMMIT`/`ROLLBACK`); any failure or caller rollback leaves prior head, history chain, and session pins completely intact.
  - Startup identity triggers providing O(1) cold reads.
  - Bounded web query summaries (`1..=200`) and messages (`1..=500`), rejecting out-of-range limits.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT execute `PRAGMA journal_mode = WAL` inside `BEGIN IMMEDIATE` (`IMPL-04A-DES-01`).
  - Do NOT short-circuit `GenerationNoPath` before `decide_discard`, and do NOT require a `main_db` `flock` for absent-main orphan cleanup (`IMPL-04A-DES-02`).
  - Do NOT use `NOT LIKE 'sqlite_%'` (SQL `_` wildcard matches any char, hiding `sqliteX_records`!).
  - Do NOT remove sidecars before `main_db` during present-main discard, and NEVER silently ignore `unlinkat` errors.
- **Test cases (input -> expected)**:
  - Every generation `0..=14`: `9..=12` migrate atomically to `13` (including DELETE-to-WAL transition in autocommit under ordinary CLI `runtime-schema.lock` without `ExclusiveRootAuthority`); `13` opens cleanly; `14` rejected with zero byte/sidecar mutation; `0..=8` (including `2`, `3`) have no complete path.
  - Gen-0 matrix: clean empty DB -> `GenerationFresh`; 0-byte `main_db` + leftover `-wal`/`-shm`/`-journal` -> `OrphanSidecarsPresent` with zero mutation; `user_version == 0` with `sqliteX_records` -> preserved & rejected (stamp stays `0`); `user_version == 0` with `workflow_messages`-only + retained non-empty `-journal` -> without authority `IncompatibleSchemaRequiresManualDiscard`, with `ExclusiveRootAuthority` -> ordered discard (`main_db` first, then `-journal`, plus injected `-journal` unlink failure -> `partial: true` blocking `GenerationFresh`); populated `definition_heads` -> preserved & rejected.
  - Absent-main orphan cleanup: `-journal`-only (and `-wal`/`-shm`) orphan with absent `main_db` -> without authority `OrphanSidecarsPresent` (zero removals); with `ExclusiveRootAuthority` + `runtime-schema.lock` (no `main_db` `flock`) -> verified unlink -> `GenerationFresh`.
  - Concurrency / drift matrix: checkpoint-and-truncate interleaving (`gen 9 -> gen 14` during staged copy) detected and never admits stale `9`; supported-to-supported drift (`gen 9 -> gen 10`) on DELETE DB rejected BEFORE `Database::open` keeping `DELETE` mode and zero `-wal`/`-shm`; post-fingerprint hot-journal caught by `SQLITE_OPEN_READ_ONLY` gate leaving `main_db` & `-journal` untouched.
  - Terminal-write guard: no-attempt bypass; pending cancellation allows non-terminal, blocks ordinary terminal, permits cancellation settlement and pending-handover `Failed(Stalled)`; terminal-to-running, changed `(status, failure_kind)`, and stale timestamp rejected; identical non-stale rewrite accepted.
  - Payload & family deletion: prefix/witness mismatch forces safe save; shared fragments & nested refs survive recursive sweep; unreferenced chains terminate; running/pinned/external-ref veto; external families bit-for-bit identical; transaction rollback.
  - Journal & auxiliary: deterministic keys, idempotent replay vs conflict, phase precedence, single delivery, fence ordering, digest corruption rejection, startup identity trigger O(1) read, web limits `1..=200` and `1..=500` inclusive + out-of-range rejection.
  - **Mandatory `IMPL-04A-CONT-DREV-02` definition store stored-head traces**:
    - *Pinned abandoned redo retention*: commit `A -> B`, pin `B` for a session, undo to `A`, commit `C`, and prune the abandoned redo branch -> `B` remains reconstructable under its original `VersionId` and exact canonical content/digest (while unpinned abandoned rows are pruned).
    - *Corrupt link / cycle detection*: tamper with a stored version digest or parent link (or introduce a cycle) -> `reconstruct` fails closed with an integrity error without mutating head, history, or pins.
    - *Caller-transaction rollback*: execute definition commit, pin, and retention inside caller-supplied `Tx<'_>` and roll back -> prior head, history chain, and session pins remain bit-for-bit intact.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-store-sqlite --lib --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-store-sqlite -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-store-sqlite --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-store-sqlite --locked`

### Completion Criteria

- [ ] All `noko-store-sqlite` modules (`policy`, `schema`, `session`, `payload`, `tx`, `journal`, `auxiliary`, `definition_history`) implemented matching `SessionStore.lean`
- [ ] Ordinary CLI opens/migrations succeed under `runtime-schema.lock` with autocommit `DELETE -> WAL` transition (`IMPL-04A-DR-07`, `IMPL-04A-DES-01`)
- [ ] Separate `ExclusiveRootAuthority`-gated present-main discard (including retained `-journal`) and absent-main orphan cleanup (no `main_db` `flock`) pass all failure-injection tests (`IMPL-04A-DES-02`)
- [ ] SQLite-local stored-head definition store passes pinned-abandoned-redo retention, corrupt-link/cycle fail-closed reconstruction, and caller `Tx<'_>` rollback tests (`IMPL-04A-CONT-DES-01`, `IMPL-04A-CONT-DREV-02`)
- [ ] Every `.rs` file is strictly `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env`, zero `"gateway"` in diagnostics
- [ ] All scoped verification commands pass with exit code `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-workflow-runner.md` (§2 Rule 5, §5.2), `architecture.md` (§3.5, §7.1), `p4-session-store.md` (S3–S5), `SessionStore.lean`, `IMPL-04A-DR-07`, `IMPL-04A-DES-01`, and `IMPL-04A-DES-02`.
- Pending Wave 4 execution after `p4a-02-noko-workflow`, `p4a-03-noko-memory`, and `p4a-04-noko-session`.

### Session: 2026-11-29 (IMPL-04A-CONT Step 4 Plan Alignment)
- Aligned plan as `IMPL-04A-CONT` Wave 2 (`dependsOn: ["p4a-04-noko-session"]`) consuming frozen `noko-workflow` and `noko-memory` at HEAD `048f8cf`.
- Applied `IMPL-04A-CONT-DES-01` and Step 3 `IMPL-04A-CONT-DREV-02`: replaced nonexistent `noko_memory::HistoryEngine` dependency with SQLite-local stored-head definition history reusing `noko_memory::digest::{canonical_json, sha256_hex}` over caller `Tx<'_>`, binding verified link/cycle integrity, pinned abandoned redo version retention, caller-transaction rollback safety, and all three mandatory regression traces.

### Session: 2026-11-29 (IMPL-04A-CONT Step 6 Partial Implementation)
- Added policy, admission, persistence, journal, auxiliary, and stored-head history modules and focused tests. Completion criteria remain open pending full contract verification.
- Populated generation 9–12 databases fail closed: the assigned artifacts do not specify their historical layouts or data-preserving migration steps. Obtain authoritative layouts and migration rules before enabling those migrations.
- Authority attestation integration, read-only admission, prepared-schema cache, lock-directory fallback, and the full WAL, fault-injection, and interleaving matrix remain incomplete. Formal review and commit remain downstream.
