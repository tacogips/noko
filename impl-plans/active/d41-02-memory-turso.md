# Implementation Plan: D41-02 `noko-memory` Turso Migration (`MemoryStore`, `KvStore`, Safe-Rust `BoundIo` `CacheStore`)

- **Plan ID**: `d41-02-memory-turso`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**: `["d41-01-foundation-sqlitex-turso"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 4, 6–8, 10, 15, 20–21; §4.1–§4.2; §5.2; §6.2 Wave 1; §6.3; §7)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-01-foundation-sqlitex-turso.md`
  - **Parallel Siblings (Wave 2)**: `d41-03-session-core-cluster.md`, `d41-04-knowledge-search-stores.md`, `d41-05-web-x-apple-plugins.md`
  - **Next**: `d41-09-promote-facade-and-remove-sqlite.md`, `d41-10a-clean-imports-core.md`
- **Write Paths**:
  - `crates/core/noko-memory/src`
  - `crates/core/noko-memory/tests`
  - `crates/core/noko-memory/build.rs`
  - `target/d41-02`
  - `impl-plans/active/d41-02-memory-turso.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-02"]`

## 1. Intent & Repository Context

`crates/core/noko-memory` owns `MemoryStore` (v9 change-log feed + `MemoryTextSearcher` port per `D40`), `KvStore`, and `CacheStore` (`RetrievalCache` with descriptor-pinned VFS `bound_vfs.rs`, Unicode NFC lookup via `cache_nfc`, seed serialization via `rusqlite::Connection::serialize`, and `PRAGMA secure_delete = ON`).

This plan migrates all three stores onto `noko_sqlitex::turso::*`, replaces the `sqlite-plugin`/`bindgen` C VFS with pure safe-Rust `BoundIo` implementing `noko_sqlitex::turso::core::IO`, deletes `crates/core/noko-memory/build.rs`, replaces `cache_nfc` with indexed Rust-normalized `(scope_nfc, key_nfc)` plus fail-closed stored-vs-recomputed admission validation, replaces `serialize` with temp-file seed materialization, and implements two-stage crash-recoverable physical secure deletion (`cache_scrub_state` + admission WAL finalization).

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `crates/core/noko-memory/Cargo.toml`, root `Cargo.toml`, or `Cargo.lock` (Wave 2 runs in parallel with `--locked`; `d41-01` already added `noko-sqlitex`, and `d41-09` removes `rusqlite`/`sqlite-plugin`/`bindgen`).
- Do NOT break public `MemoryStore`, `KvStore`, `CacheStore`, or `MemoryTextSearcher` traits/APIs.
- Do NOT write plaintext cache scratch files to `/tmp` during `VACUUM`; `BoundIo` MUST route `etilqs_*` / `tursodb_temp_file` to `MemoryIO`.
- Do NOT silently skip physical scrubbing or clear `cache_scrub_state.pending` before Stage A `VACUUM` + verified `ckpt1` `TRUNCATE` succeed.
- **File-size guardrail**: `cache.rs` (923 lines), `cache/admission.rs` (913 lines), and `tests/cache.rs` (842 lines) are near the `1000`-line limit; split new scrub/NFC logic and new tests into dedicated submodules (e.g., `src/cache/scrub.rs`, `src/cache/admission/nfc.rs`, `tests/cache_turso_guarantees.rs`) so EVERY Rust file remains strictly `< 1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/core/noko-memory/src/cache/{bound_vfs.rs,admission.rs,admission/seed.rs}` and `crates/core/noko-memory/src/{store.rs,kv.rs,cache.rs}`.

### 3.1 `MemoryStore` (`src/store*.rs`, `src/schema.rs`) & `KvStore` (`src/kv*.rs`)
- Replace all `rusqlite::*` usage with `noko_sqlitex::turso::*` (`multiprocess_wal = true`, `nofollow = true`).
- `KvStore`: drop `PRAGMA journal_mode = DELETE` (operate natively in WAL mode with `PRAGMA wal_checkpoint(PASSIVE)`/`TRUNCATE` as needed).
- `MemoryStore`: retain `pragma_user_version` check, `memory_store_meta`, v9 `memory_change_log`, and `MemoryTextSearcher` integration unchanged.

### 3.2 `CacheStore` Safe-Rust `BoundIo` (`src/cache/bound_vfs.rs` -> `BoundIo`, delete `build.rs`)
- Delete `crates/core/noko-memory/build.rs`.
- Replace `sqlite-plugin` C VFS in `src/cache/bound_vfs.rs` (keeping `#![forbid(unsafe_code)]`) with `BoundIo` implementing `noko_sqlitex::turso::core::IO` + `File`:
  - Preserve existing `Reservation` (process-wide `(dev, ino)` quarantine), `checked_open` (`O_NOFOLLOW`, rejecting symlinks, `nlink != 1` hardlinks, FIFOs, TOCTOU swaps), EUID `0700`/`0600` checks on every I/O op, and advisory exclusive `fcntl` lock (`0x40000000`, 512 bytes) on the main cache inode.
  - Route main path -> pre-opened main `File`, `<main>-wal` -> pre-opened `0600` WAL `File`, `etilqs_*` / `tursodb_temp_file` -> `MemoryIO`, and fail closed on any other path.
  - Open `CacheStore` via `Database::open_with_io` with `multiprocess_wal = false`, `enable_vacuum = true`, and `PRAGMA temp_store = MEMORY`.
- Update admission `Inspection` (`src/cache/admission.rs`) to track `<name>-tshm` alongside `-wal`/`-shm`/`-journal`.

### 3.3 Seed Materialization (`src/cache/admission/seed.rs`)
- Replace `rusqlite::Connection::serialize` with Turso temp-file seed materialization: initialize temp DB (`PRAGMA application_id = 1380533064; PRAGMA user_version = 2;`, create greenfield `cache_entries` + `cache_scrub_state`), run verified `PRAGMA wal_checkpoint(TRUNCATE)` (`busy == 0 && log == checkpointed && wal_len == 0`), close, read exact bytes, and call `pinned.publish_seed(leaf, &data)`.

### 3.4 Unicode NFC Canonicalization & Admission (`D41-CACHE-NFC`, `src/cache.rs`, `src/cache/admission.rs`)
- Greenfield `cache_entries` schema adds `scope_nfc TEXT NOT NULL`, `key_nfc TEXT NOT NULL`, `UNIQUE(scope_nfc, key_nfc)`, and index on `(scope_nfc, key_nfc)` alongside original `(scope, key)`.
- Every write atomically computes `(nfc(scope), nfc(key))` using `icu_normalizer` and persists all four columns together; lookups/deletes query `WHERE scope_nfc = ?1 AND key_nfc = ?2`.
- During admission, scan `SELECT scope, key, scope_nfc, key_nfc FROM cache_entries` and fail closed with zero DB mutation on:
  1. **Stored-vs-recomputed mismatch**: `stored_scope_nfc != nfc(scope) || stored_key_nfc != nfc(key)` -> `CacheError::Invalid("mismatched canonical cache keys")`.
  2. **Canonical duplicate**: duplicate `(nfc(scope), nfc(key))` -> `CacheError::Invalid("ambiguous canonical cache keys")`.

### 3.5 Two-Stage Crash-Recoverable Physical Scrubbing (`D41-CACHE-SCRUB`, `src/cache/scrub.rs`)
- Schema includes `CREATE TABLE IF NOT EXISTS cache_scrub_state (id INTEGER PRIMARY KEY CHECK (id = 1), pending INTEGER NOT NULL CHECK (pending IN (0, 1)))` seeded to `(1, 0)`.
- Every mutating tx that deletes, expires, evicts, clears, purges, or replaces existing payload rows atomically runs `UPDATE cache_scrub_state SET pending = 1 WHERE id = 1` inside the same `BEGIN IMMEDIATE` tx before `COMMIT`.
- Post-commit (under `.cache-open.lock` + `BoundIo`):
  - **Stage A (`pending == 1`)**: (1) `VACUUM`; (2) `PRAGMA wal_checkpoint(TRUNCATE)` verifying BOTH `Ok` AND `busy == 0 && log == checkpointed && wal_len == 0`. Failure leaves `pending = 1` and returns `Err`.
  - **Stage B (after Stage A proves erasure)**: (3) `BEGIN IMMEDIATE; UPDATE cache_scrub_state SET pending = 0 WHERE id = 1; COMMIT;`; (4) final `PRAGMA wal_checkpoint(TRUNCATE)` verifying `busy == 0 && log == checkpointed && wal_len == 0`. Failure returns `Err` (on disk `pending == 0`, `wal_len > 0`, zero deleted payload bytes).
- **Admission recovery**: on EVERY open/admission before servicing reads/writes: if `pending == 1` -> run Stage A + Stage B; else if bound `-wal` has `size > 0` -> run verified `PRAGMA wal_checkpoint(TRUNCATE)` (`busy == 0 && log == checkpointed && wal_len == 0`); else proceed directly.

## 4. Key Pitfalls & What Not To Do

- Do NOT check only `Result::is_ok()` on `PRAGMA wal_checkpoint(TRUNCATE)` — Turso `0.8.4` signals WAL truncate I/O failures as `Ok((busy=1, log=-1, ckpt=-1))`; always assert `busy == 0 && log == checkpointed && wal_len == 0`.
- Do NOT leave `rusqlite` imports or `sqlite_plugin` references in `crates/core/noko-memory/src` or `tests` (`rg -ni 'rusqlite' crates/core/noko-memory/src crates/core/noko-memory/tests` must return 0 matches).
- Do NOT let `cache.rs`, `cache/admission.rs`, or `tests/cache.rs` hit `>= 1000` lines.

## 5. Test Cases

- `cache_nfc_admission`:
  - Fixture row with `scope="alpha", key="item", scope_nfc="beta", key_nfc="item"` -> rejected with `CacheError::Invalid`, zero DB mutation.
  - Ambiguous composed (`"caf\u{00e9}"`) + decomposed (`"cafe\u{0301}"`) rows -> rejected with `CacheError::Invalid`.
  - Valid composed/decomposed Unicode spellings -> write, read, overwrite, delete match identically.
- `cache_scrub_recovery` (inline + 12 KiB overflow sentinels + unrelated live row):
  - Child `SIGABRT` after commit (`pending=1`) before `VACUUM` -> reopen completes Stage A + Stage B -> `leaked=false, wal_len=0, live_preserved=true`.
  - Injected `VACUUM` `pwrite` failure -> fails closed, `pending=1` survives -> retry clears all sentinels.
  - Injected Stage A `ckpt1` WAL `truncate` failure -> fails closed, `pending=1` survives -> retry clears all sentinels.
  - Injected Stage B `ckpt2` WAL `truncate` failure after `pending=0` commit -> fails closed (`pending=0, wal_len>0, leaked=false`) -> next admission finalizes WAL to `wal_len=0`.
  - Child `SIGABRT` after `pending=0` commit before `ckpt2` -> next admission finalizes WAL to `wal_len=0, integrity=ok, live_preserved=true`.
- `memory_store_crash_and_mp_contention`: multi-process `BEGIN IMMEDIATE` contention, child `abort()` uncommitted rollback + uncheckpointed WAL recovery, and non-mutating `StrictReadOnly` inspection (SHA-256 unchanged on main + `-wal`, zero `-tshm` created).

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP`:

1. `rg -ni 'rusqlite' crates/core/noko-memory/src crates/core/noko-memory/tests` -> exit `1` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-02 cargo nextest run --locked -p noko-memory` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-02 cargo nextest run --locked -p noko-memory -E 'test(cache_nfc_admission)'` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-02 cargo clippy --locked -p noko-memory --all-targets -- -D warnings` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-02 cargo fmt -p noko-memory -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `crates/core/noko-memory/build.rs` deleted and `BoundIo` implemented in pure safe Rust (`unsafe_code = "forbid"`).
- [ ] `MemoryStore`, `KvStore`, and `CacheStore` migrated completely to `noko_sqlitex::turso::*` with zero `rusqlite` references in `src/` and `tests/`.
- [ ] `cache_nfc_admission` and all 5 `cache_scrub_recovery` + crash/contention/read-only tests pass.
- [ ] Every touched file is `< 1000` lines; clippy, fmt, and nextest pass with `--locked`; progress log updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-02` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-02"]`), and pass `CARGO_TARGET_DIR=target/d41-02` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-02`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-02` and pass `CARGO_TARGET_DIR=target/d41-02` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-02`, superseding the generic Fast Verification `sccache` default.
