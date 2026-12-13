# Implementation Plan: D41-02 `noko-memory` Turso Migration (`MemoryStore`, `KvStore`, Safe-Rust `BoundIo` `CacheStore`)

- **Plan ID**: `d41-02-memory-turso`
- **Status**: `Completed`
- **Wave**: `2`
- **Depends On**: `["d41-01-foundation-sqlitex-turso"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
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
  - `target`
  - `impl-plans/active/d41-02-memory-turso.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

`crates/core/noko-memory` owns `MemoryStore` (v9 change-log feed + `MemoryTextSearcher` port per `D40`), `KvStore`, and `CacheStore` (`RetrievalCache` with descriptor-pinned VFS `bound_vfs.rs`, Unicode NFC lookup via `cache_nfc`, seed serialization via `rusqlite::Connection::serialize`, and `PRAGMA secure_delete = ON`).

This plan migrates all three stores onto `noko_sqlitex::turso::*`, replaces the `sqlite-plugin`/`bindgen` C VFS with pure safe-Rust `BoundIo` implementing `noko_sqlitex::turso::core::IO` (leaving `crates/core/noko-memory/build.rs` untouched until Wave 4 `d41-09` atomically removes `sqlite-plugin`, `bindgen`, and `build.rs` together so `bindgen/runtime` feature unification remains intact for `sqlite-plugin` on fresh macOS builds during Waves 2–3), replaces `cache_nfc` with indexed Rust-normalized `(scope_nfc, key_nfc)` plus fail-closed stored-vs-recomputed admission validation, replaces `serialize` with temp-file seed materialization, and implements two-stage crash-recoverable physical secure deletion (`cache_scrub_state` + admission WAL finalization, probe-verified by `turso_compat::scrub_and_attach::cache_scrub_two_stage_crash_recovery`).

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `crates/core/noko-memory/Cargo.toml`, `crates/core/noko-memory/build.rs`, root `Cargo.toml`, or `Cargo.lock` (Wave 2 runs in parallel with `--offline --locked`; `d41-01` already added `noko-sqlitex`, and `d41-09` atomically removes `rusqlite`/`sqlite-plugin`/`bindgen` AND deletes `crates/core/noko-memory/build.rs` together so `bindgen` feature `"runtime"` stays unified for `sqlite-plugin`'s host build on fresh `target/d41-*` dirs during Waves 2–3).
- Do NOT break public `MemoryStore`, `KvStore`, `CacheStore`, or `MemoryTextSearcher` traits/APIs.
- Do NOT write plaintext cache scratch files to `/tmp` during `VACUUM`; `BoundIo` MUST route `etilqs_*` / `tursodb_temp_file` to `MemoryIO`.
- Do NOT silently skip physical scrubbing or clear `cache_scrub_state.pending` before Stage A `VACUUM` + verified `ckpt1` `TRUNCATE` succeed.
- **File-size guardrail**: `cache.rs` (923 lines), `cache/admission.rs` (913 lines), and `tests/cache.rs` (842 lines) are near the `1000`-line limit; split new scrub/NFC logic and new tests into dedicated submodules (e.g., `src/cache/scrub.rs`, `src/cache/admission/nfc.rs`, `tests/cache_turso_guarantees.rs`) so EVERY Rust file remains strictly `< 1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/core/noko-memory/src/cache/{bound_vfs.rs,admission.rs,admission/seed.rs}`, `crates/core/noko-memory/src/{store.rs,kv.rs,cache.rs}`, and `crates/foundation/noko-sqlitex/tests/turso_compat/scrub_and_attach.rs:cache_scrub_two_stage_crash_recovery`.

### 3.1 `MemoryStore` (`src/store*.rs`, `src/schema.rs`) & `KvStore` (`src/kv*.rs`)
- Replace all `rusqlite::*` usage with `noko_sqlitex::turso::*` (`multiprocess_wal = true`, `nofollow = true`).
- `KvStore`: drop `PRAGMA journal_mode = DELETE` (operate natively in WAL mode with `PRAGMA wal_checkpoint(PASSIVE)`/`TRUNCATE` as needed).
- `MemoryStore`: retain `pragma_user_version` check, `memory_store_meta`, v9 `memory_change_log`, and `MemoryTextSearcher` integration unchanged.

### 3.2 `CacheStore` Safe-Rust `BoundIo` (`src/cache/bound_vfs.rs` -> `BoundIo`)
- Keep `crates/core/noko-memory/build.rs` untouched in Wave 2 (deleted atomically in `d41-09` when `sqlite-plugin` and `bindgen` are removed from `crates/core/noko-memory/Cargo.toml`).
- Replace `sqlite-plugin` C VFS in `src/cache/bound_vfs.rs` (keeping `#![forbid(unsafe_code)]`, zero `sqlite_plugin` imports in `src/` and `tests/`) with `BoundIo` implementing `noko_sqlitex::turso::core::IO` + `File`:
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
- `memory_store_crash_and_mp_contention`: multi-process `BEGIN IMMEDIATE` contention, child `abort()` uncommitted rollback + uncheckpointed WAL recovery, and non-mutating `StrictReadOnly` inspection (SHA-256 unchanged on main + `-wal`, zero `-tshm` created, zero disk staging files in `TMPDIR`).

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/core/noko-memory/src crates/core/noko-memory/tests; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-memory` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-memory -E 'test(cache_nfc_admission)'` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko-memory --all-targets -- -D warnings` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-memory -- --check` -> exit `0`.

## 7. Completion Criteria

- [x] `BoundIo` implemented in pure safe Rust (`unsafe_code = "forbid"`, zero `sqlite_plugin` code in `src/` and `tests/`); `crates/core/noko-memory/build.rs` preserved untouched for atomic removal with `sqlite-plugin`/`bindgen` in `d41-09`.
- [x] `MemoryStore`, `KvStore`, and `CacheStore` migrated completely to `noko_sqlitex::turso::*` with zero `rusqlite` references in `src/` and `tests/`.
- [x] `cache_nfc_admission` and all 5 `cache_scrub_recovery` + crash/contention/read-only tests pass.
- [x] Every touched file is `< 1000` lines; clippy, fmt, and nextest pass with `--offline --locked`; progress log updated.

## Amendment 2026-12-14 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) blocked in Step 6 because §6 required `CARGO_TARGET_DIR=target/d41-01`, whereas Step 6 fanout instructions prohibit overriding `CARGO_TARGET_DIR` and defer shared build-output mutations to serial verification.
- **Decision**:
  1. Remove `CARGO_TARGET_DIR=target/d41-*` from every Cargo verification command across all 13 pending D41 plans. NEVER override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`).
  2. Replace `target/d41-*` in `writePaths` and `artifactRoots` with Cargo's exact default output paths inside `target/`: `["target"]` (excluding live Riela logs under `target/TURSO`).
  3. Order all 13 pending D41 plans serially via `dependsOn` (`d41-01` -> `d41-02` -> `d41-03` -> `d41-04` -> `d41-05` -> `d41-06` -> `d41-07` -> `d41-08` -> `d41-09` -> `d41-10a` -> `d41-10b` -> `d41-10c` -> `d41-11`) so every plan executes in a single-plan serial wave with exclusive ownership of Cargo's default output paths and zero same-level write clashes.
- **Verification**: Run every §6 Cargo command verbatim with `--offline` (and `--locked` where specified), `env RUSTC_WRAPPER=` (`sccache` disabled), symlink-free `REAL_TMP`, and NO `CARGO_TARGET_DIR` override.


### Linux-only verification (architect amendment 2026-12-14)

The host is macOS (APFS rejects non-UTF-8 file names), so Linux-only regressions such as the non-UTF-8 file name test cannot run natively. Use this path instead; it does not need cargo inside a container:

1. Cross-lint: `mise exec -- env RUSTC_WRAPPER= CC_aarch64_unknown_linux_gnu=target/zig-cross/cc-aarch64-linux AR_aarch64_unknown_linux_gnu=target/zig-cross/ar-aarch64-linux cargo clippy --offline --target aarch64-unknown-linux-gnu -p <crate> --all-targets -- -D warnings`
2. Run on Linux: `target/zig-cross/run-linux-tests.sh -p <crate> --test <test-target> [-- <test filter>]`. It cross-builds the test binary with zig and runs it in an `ubuntu:24.04` container on the local colima VM (no network).
3. If the container runtime is unreachable from the implementation sandbox, do not block. Complete step 1 plus `cargo test --no-run` for the Linux target, record the exact `run-linux-tests.sh` command in the progress log as pending, and finish the plan. The architect runs it after the wave and records the result.

Both wrapper scripts live in the regenerable `target/zig-cross/` directory and are not committed. The architect verified this path on 2026-12-14 with `run-linux-tests.sh -p noko-fsafe --test shared_wal_lock` (1 passed).

## Implementer notes 2026-12-14

Each item below is a place where the plan or design text met actual facade or engine
behaviour; the fail-closed option consistent with the design was chosen.

1. **Incremental auto-vacuum dropped.** Turso rejects `auto_vacuum` INCREMENTAL/FULL, so
   `MemoryStore`/`KvStore` no longer set it and stores run natively in WAL mode
   (`multiprocess_wal = true`, `nofollow = true`). The old `auto_vacuum == 2` assertion in
   `tests/store_concurrent_create.rs` now asserts `journal_mode == "wal"`.
2. **Zero-length store files read as absent.** Turso cannot open a 0-byte file read-only
   ("entity not found"); a zero-length `MemoryStore` file is treated as an unpublished
   database (reads return empty, the first write initializes it), matching the pre-migration
   contract of `unpublished_file_reads_as_absent_and_can_be_initialized`.
3. **First-use mutex for the Turso page-1 race.** Two in-process connections initializing a
   fresh file hit `turso_assert!(!self.db_initialized())` in `allocate_page1` (panic).
   `src/sql.rs::first_use_guard` serializes opens only while the file is missing or empty.
4. **Schema-changed retry.** Facade `SchemaChanged` inside a transaction fails closed;
   `MemoryStore::open` and `KvStore::open_with_timeout` retry the whole open (bounded, 3x)
   instead of continuing on a stale schema.
5. **Seed materialized in `MemoryIO`, not a temp file.** §3.3 says "temp-file seed"; the seed
   is built through `Database::open_with_io(MemoryIO, ...)`, checkpointed with a verified
   `TRUNCATE` (busy==0, log==checkpointed, wal size 0) and read back from RAM, then published
   with `publish_seed`. This is strictly stronger for the "no plaintext scratch files" goal.
6. **Greenfield caches only.** Version-1 (`user_version = 1`) caches and every
   `-journal`/`-shm`/`-tshm` sidecar are rejected as `ForeignDatabase` with zero mutation
   (design §1.3: pre-migration files and rollback journals are out of contract). Legacy
   migration and "empty rollback journal reopens" tests were rewritten as refusal tests.
   Header bytes 18..20 must be `[2, 2]` (WAL).
7. **In-memory identity probe replaces `/tmp` staging.** Before the engine opens an existing
   cache, `application_id`/`user_version` are read from the verified main header when the
   WAL is empty, or from `Database::open_memory_readonly_snapshot(main, wal)` built from
   digest-verified bytes (<= 256 MiB) otherwise. No cache bytes ever leave the owner root.
8. **WAL always bound.** Admission binds (creating `0600` + fsync when absent) the `-wal`
   sidecar before the engine opens, so `BoundIo` never has to create a file; `remove_file`
   on the WAL truncates the pinned descriptor instead of unlinking. `BoundIo` makes engine
   `lock_file` calls no-ops because admission already holds `.cache-open.lock`, the
   exclusive main-inode lock, and the `0x40000000` `fcntl` lock for the whole lifetime;
   a registry hit (engine reusing another instance) is detected via `main_opened()` and
   fails closed as `Busy`.
9. **NFC validated inside the locked revalidation transaction, before recovery.** The
   canonical-key scan runs under `BEGIN IMMEDIATE ... ROLLBACK` together with the identity,
   scrub-state, and policy checks, so a mismatched or ambiguous cache is rejected with zero
   mutation (no scrub/checkpoint runs on it). Non-busy schema errors map to
   `ForeignDatabase`.
10. **Every successful operation leaves an empty WAL.** After the operation commits, the same
    recovery routine runs (Stage A + Stage B when pending, else a verified `TRUNCATE`
    checkpoint when the WAL is non-empty). Without this, external observers saw committed
    frames in the WAL and external writable opens could fold them back unexpectedly. A failed
    post-commit checkpoint returns `Err` (fail closed) and is finalized by the next admission.
11. **Upsert split into UPDATE-then-INSERT.** Replacing an existing row must mark
    `cache_scrub_state.pending = 1` in the same transaction; the `ON CONFLICT DO UPDATE`
    form could not tell replacement from insertion, so replacement is an explicit `UPDATE`
    keyed by `(scope_nfc, key_nfc)` that marks pending, and new rows are inserted with all
    four key columns.
12. **Non-unix `CacheStore`.** The rusqlite fallback was removed; non-unix builds return
    `CacheError::Invalid("cache admission unsupported")` (the bound IO is unix-only).
13. **Cargo `unused_dependencies` warning.** `sqlite-plugin` is now unused by noko-memory code;
    Cargo warns, but the dependency stays because Cargo.toml/build.rs are owned by `d41-09`.

14. **Unique in-memory seed paths.** `MemoryIO` identifies files by path hash and the
    engine keeps a process-wide database registry, so a fixed seed path made a later seed
    reuse an earlier in-process database ("table cache_policy already exists", seen on
    Linux). Each seed now uses `/noko-cache-seed/<pid>/<n>/seed.cache.sqlite`.

## Progress Log

- 2026-12-13: Plan authored and amended (round 1 `target/d41-02`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): cited committed probe `turso_compat::scrub_and_attach::cache_scrub_two_stage_crash_recovery`, aligned non-mutating read-only test expectations with zero-disk-staging `MemoryReadSnapshot`, and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (Step 5 review fix `D41-PLAN-MEMORY-BUILD-RS-TIMING`): Moved ownership and deletion of `crates/core/noko-memory/build.rs` to Wave 4 `d41-09` so `bindgen` feature `"runtime"` stays unified for `sqlite-plugin`'s host build on fresh macOS `target/d41-*` builds until `sqlite-plugin`, `bindgen`, and `build.rs` are removed atomically.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-02`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-01-foundation-sqlitex-turso"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.

- 2026-12-14 (implementation): Migrated `MemoryStore`, `KvStore`, `RoutineStore`, and `CacheStore` to `noko_sqlitex::turso`; replaced the `sqlite-plugin` VFS with safe-Rust `BoundIo` (`src/cache/bound_vfs.rs`); added `src/sql.rs`, `src/cache/scrub.rs` (+ `scrub/tests.rs`), `src/cache/admission/nfc.rs`, `src/cache/admission/tests.rs`, `tests/support/mod.rs`, `tests/cache_turso_guarantees.rs`, and `tests/memory_turso_guarantees.rs`; rewrote the rusqlite fixtures in `tests/*.rs`. See "Implementer notes 2026-12-14" for the decisions where the plan met real facade behaviour.
  - `rg -ni rusqlite crates/core/noko-memory/src crates/core/noko-memory/tests` -> no matches (rc 1).
  - `cargo nextest run --offline --locked -p noko-memory` -> 110 passed, 0 failed.
  - `cargo nextest run --offline --locked -p noko-memory -E 'test(cache_nfc_admission)'` -> 3 passed.
  - `cargo clippy --offline --locked -p noko-memory --all-targets -- -D warnings` -> clean (Cargo prints the `unused_dependencies` warning for `sqlite-plugin`; not a rustc lint).
  - `cargo fmt -p noko-memory -- --check` -> clean; `cargo check --offline -p noko` -> clean; `cargo check --all-targets` for noko-formal-harness, noko-store-sqlite, noko-runner, noko-adapter, noko-server, noko-search, noko-graphql -> clean.
  - Linux: aarch64 cross-clippy `-D warnings` clean. `run-linux-tests.sh` fails the cache tests with EOPNOTSUPP because the container's overlayfs `/tmp` lacks `O_TMPFILE`, which `noko_fsafe::publish_seed` needs (this predates the migration). With the same binaries run under `docker run --tmpfs /tmp`: lib 35 passed, `cache` 27 passed, `cache_turso_guarantees` 5 passed, `memory_turso_guarantees` 4 passed.
  - Dependents: 72 of 75 targeted store tests passed. Three fail because their fixtures still write with rusqlite into Turso stores, and those test files are outside this plan's write paths:
    - `noko-search::memory_source::{mixed_root_indexes_memory_databases_only, streaming_candidates_include_more_than_4096_matches}`: a rollback-journal legacy file is out of contract, and rusqlite writes are not visible through the Turso multiprocess WAL.
    - `noko-adapter::builtin_kv::adapter_cancels_set_while_sqlite_write_lock_is_held`: a rusqlite `BEGIN IMMEDIATE` does not block a Turso writer.
    - These belong to the owning crate plans (d41-03/d41-04) or d41-10.

- 2026-12-14 (follow-up, fail-closed fix found during d41-04): A writable Turso open of a legacy rollback-journal memory file rewrote header bytes 18/19 to WAL (`2`) and created `-tshm` before `MemoryStore` refused the file. `src/sql.rs::open_writable` now preflights every existing non-empty store file before the writable open (`preflight_existing`), so `MemoryStore::open`, the pinned feed (`read_changes_in_pinned_root`), and `KvStore` all inherit it:
  - Absent and zero-length files are skipped (nothing to preserve; implementer note 2 still applies).
  - A non-empty or non-regular `-journal` sidecar is refused (path-only `lstat`).
  - The header is read through a facade `OpenMode::StrictReadOnly` open. That open takes the facade inode gate and either attaches to a live in-process database (the inode is already admitted; no descriptor is opened or closed on it) or captures a pure-RAM snapshot through no-follow read-only descriptors. The facade gate and registry are `pub(crate)` in noko-sqlitex, so this is the public path with the same semantics. Invalid magic, read/write version mismatch, or `PRAGMA journal_mode` other than `wal` (header bytes 18/19 both `2`) is refused as `SqlitexError::CantOpen("refused out-of-contract store file: ...")`, surfaced as `MemoryError::Sqlite` / `KvError::Sqlite`. Before this fix the legacy refusal also surfaced through these `Sqlite` variants.
  - `user_version` and the empty-schema state, WAL frames included, are checked against each opener's range: memory `7..=9` or empty `0`; feed `7..=9`; KV `0`. An out-of-range file maps to the existing `MemoryError::UnsupportedSchema(v)` / `KvError::UnsupportedSchema` and creates no sidecar.
  - `RoutineStore` has no opener; it wraps a caller-admitted `Connection`, so the caller's open is responsible. `CacheStore` admission already refuses headers other than `[2, 2]` before the engine opens; the new regression confirms it leaves the file unmutated.
  - Residual: a file swapped in between the preflight and the writable open is not re-preflighted, though the facade still verifies the inode it opened. Cost: when the inode is not live, the preflight captures the whole main file and WAL into RAM (twice, for verification) on each store operation. A facade-level header preflight inside `open_writable`, under the same gate, would remove both and is recommended for d41-01 or d41-10.
  - Regressions (full-file compare with no masking; no `-wal`/`-shm`/`-tshm` created): `memory_turso_guarantees::{memory_store_refuses_rollback_journal_legacy_file_without_mutation, memory_feed_refuses_rollback_journal_legacy_file_without_mutation, memory_store_refuses_nonempty_rollback_journal_sidecar_without_mutation, memory_store_refuses_future_schema_without_creating_sidecars}`, `kvstore::{refuses_rollback_journal_legacy_file_without_mutation, refuses_unsupported_version_without_creating_sidecars}`, `cache::rollback_journal_legacy_cache_is_refused_without_mutation`. With the preflight disabled, all six store regressions fail and the cache regression still passes.
  - `cargo nextest run --offline -p noko-memory` -> 117 passed. `cargo nextest run --offline -p noko-search -E 'binary(memory_source)'` -> 13 passed (test file unmodified). `cargo clippy --offline -p noko-memory --all-targets -- -D warnings` -> clean. `cargo fmt -p noko-memory --check` -> clean.
  - The d41-04 mask of bytes 18..20 in `noko-search` `memory_source::mixed_root_indexes_memory_databases_only` is now unnecessary. The owner of that file can replace it with a plain full-file compare.
- 2026-12-14 (follow-up refined per d41-01 Architect Decision 2026-12-14b, header admission inside the gate): Removed `preflight_existing` and its `StrictReadOnly` open. `src/sql.rs::open_writable(path, create, busy_timeout, SupportedVersions)` now passes `SqliteOptions::header_admission`, which the facade runs inside its per-inode gate before Turso opens the file. When the inode is not live, the cost is one 108-byte header read plus `lstat` of `-journal`/`-wal`. When the inode is live, nothing is read. A file swapped in after the gate identity is taken is caught as `FileReplaced`. The admission applies `StoreHeader::check_wal_format()` (format and hot journal -> `CantOpen("refused out-of-contract store file: ...")` -> `MemoryError::Sqlite`/`KvError::Sqlite`). When no `-wal` frames exist, it also checks `SupportedVersions` (memory `7..=9` plus empty `0`; feed `7..=9`; KV `0..=0`), returning `FutureSchemaVersion`/`UnmigratableSchemaVersion`. `OpenError::from` maps those to `UnsupportedVersion` -> `MemoryError::UnsupportedSchema(v)`/`KvError::UnsupportedSchema`. With `-wal` frames present, the existing post-open `PRAGMA user_version` checks decide, and that open may create `-tshm` beside the existing `-wal` (the file is already WAL-format). The residual and the cost noted in the previous entry are resolved.
  - `cargo nextest run --offline -p noko-memory` -> 117/117. With the admission disabled, the six store regressions fail (mutation check), and the cache regression is unaffected. `nextest -p noko-search -E 'binary(memory_source)'` -> 13/13. `clippy -p noko-sqlitex -p noko-memory --all-targets -D warnings` clean; `fmt --check` clean; `cargo check -p noko --all-targets` clean.
  - Pre-existing, out of scope: the feed path opens `ReadWriteExisting`, which cannot create missing WAL sidecars (see the d41-01 residual).

**Architect ruling 2026-12-14**:
- Accepted implementer deviations 1-14.
- Deviation 8: a successful commit can return `Err` from the post-commit checkpoint. I accept this because cache and KV writes are idempotent and the next open completes recovery. Callers must not treat the `Err` as proof that nothing was written.
- Refusing version-1, `-journal`, `-shm` and `-tshm` cache files is accepted, because the cache is regenerable.
- Handoff of three dependent tests whose fixtures still write with rusqlite:
  - `noko-search` `memory_source::mixed_root_indexes_memory_databases_only` and `memory_source::streaming_candidates_include_more_than_4096_matches`, owned by d41-04.
  - `noko-adapter` `builtin_kv::adapter_cancels_set_while_sqlite_write_lock_is_held`, owned by d41-03.
  - Each must be ported to the Turso facade, not deleted.
