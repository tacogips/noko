# Implementation Plan: D41-02 `noko-memory` Turso Migration (`MemoryStore`, `KvStore`, Safe-Rust `BoundIo` `CacheStore`)

- **Plan ID**: `d41-02-memory-turso`
- **Status**: `Ready`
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

- [ ] `BoundIo` implemented in pure safe Rust (`unsafe_code = "forbid"`, zero `sqlite_plugin` code in `src/` and `tests/`); `crates/core/noko-memory/build.rs` preserved untouched for atomic removal with `sqlite-plugin`/`bindgen` in `d41-09`.
- [ ] `MemoryStore`, `KvStore`, and `CacheStore` migrated completely to `noko_sqlitex::turso::*` with zero `rusqlite` references in `src/` and `tests/`.
- [ ] `cache_nfc_admission` and all 5 `cache_scrub_recovery` + crash/contention/read-only tests pass.
- [ ] Every touched file is `< 1000` lines; clippy, fmt, and nextest pass with `--offline --locked`; progress log updated.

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

## Progress Log

- 2026-12-13: Plan authored and amended (round 1 `target/d41-02`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): cited committed probe `turso_compat::scrub_and_attach::cache_scrub_two_stage_crash_recovery`, aligned non-mutating read-only test expectations with zero-disk-staging `MemoryReadSnapshot`, and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (Step 5 review fix `D41-PLAN-MEMORY-BUILD-RS-TIMING`): Moved ownership and deletion of `crates/core/noko-memory/build.rs` to Wave 4 `d41-09` so `bindgen` feature `"runtime"` stays unified for `sqlite-plugin`'s host build on fresh macOS `target/d41-*` builds until `sqlite-plugin`, `bindgen`, and `build.rs` are removed atomically.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-02`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-01-foundation-sqlitex-turso"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
