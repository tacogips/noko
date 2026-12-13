# Implementation Plan: D41-04 `noko-knowledge` and `noko-search` Turso Migration

- **Plan ID**: `d41-04-knowledge-search-stores`
- **Status**: `Completed`
- **Wave**: `2`
- **Depends On**: `["d41-03-session-core-cluster"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 1–2, 6, 8, 19–21; §4.1; §5.1; §6.2 Wave 3; §7)
  - `design-docs/specs/decisions.md` (`D40`, `D41`)
- **Related Plans**:
  - **Depends On**: `d41-01-foundation-sqlitex-turso.md`
  - **Parallel Siblings (Wave 2)**: `d41-02-memory-turso.md`, `d41-03-session-core-cluster.md`, `d41-05-web-x-apple-plugins.md`
  - **Unblocks (Wave 3)**: `d41-07-bot-orchestrator-mesh.md`
  - **Next**: `d41-09-promote-facade-and-remove-sqlite.md`, `d41-10b-clean-imports-services-plugins.md`
- **Write Paths**:
  - `crates/services/noko-knowledge/src`
  - `crates/services/noko-knowledge/tests`
  - `crates/services/noko-search/src`
  - `crates/services/noko-search/tests`
  - `target`
  - `impl-plans/active/d41-04-knowledge-search-stores.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

`crates/services/noko-knowledge` stores structured notes, attachments, chatlogs, and distillation records behind `noko-sqlitex`, while `crates/services/noko-search` (`D40` Tantivy engine) persists `sync.sqlite` generation/watermark/source-enrollment metadata with `PRAGMA synchronous = FULL` and `watermark_never_exceeds_durable_index_commit`. Neither crate exposes raw `rusqlite` types across crate boundaries, so both migrate cleanly in parallel with Wave 2.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `Cargo.toml` or `Cargo.lock` (Wave 2 runs in parallel with `--locked`; `d41-09` removes `rusqlite`).
- Do NOT weaken `noko-search`'s `PRAGMA synchronous = FULL` durability or `sync.lock -> lifecycle.lock -> reader.lock` cutover ordering (`D40`).
- Do NOT change public `KnowledgeStore` or `SearchEngine` / `MemoryTextSearcher` traits or Tantivy indexing behavior.
- Keep every touched Rust file strictly `< 1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/services/noko-knowledge/src/{lib.rs,schema.rs,error.rs}` and `crates/services/noko-search/src/{lib.rs,watermark.rs,error.rs}`.

### 3.1 `crates/services/noko-knowledge`
- Replace all `rusqlite::*` and legacy `noko_sqlitex::*` imports across `src/{attachments,changes,chatlog,distill,error,lib,notes,schema}.rs` and `tests/{attachments,chatlog_distill,notes}.rs` with `noko_sqlitex::turso::*`.
- Open databases with `multiprocess_wal: true`, `nofollow: true`, `require_jsonb: false` (or default per existing schema).
- Map `SqlitexError` cleanly into `KnowledgeError` (preserving existing error variants and constraint/not-found semantics).

### 3.2 `crates/services/noko-search`
- Replace all `rusqlite::*` and legacy `noko_sqlitex::*` imports across `src/{adapters,error,indexer,indexer_tests,lib,reindex,retrieve,status,watermark}.rs` and `tests/*` with `noko_sqlitex::turso::*`.
- Preserve `PRAGMA synchronous = FULL` on `sync.sqlite` (`enable_wal: true` + explicit `PRAGMA synchronous = FULL` after open, or `enable_wal: false` which retains Turso WAL with `synchronous = FULL` per `design-turso-storage.md` §5.1).
- Preserve `OpenMode::StrictReadOnly` for `noko search status` (pure-RAM `MemoryReadSnapshot`: zero mutation to live `sync.sqlite`, zero `-tshm` creation, zero disk staging files).

## 4. Key Pitfalls & What Not To Do

- Do NOT drop explicit `PRAGMA synchronous = FULL` on `noko-search`'s `sync.sqlite`; `noko-sqlitex` sets `NORMAL` when `enable_wal == true`, so `noko-search` MUST explicitly keep `synchronous = FULL`.
- Do NOT leave any `rusqlite` imports in `crates/services/noko-knowledge/{src,tests}` or `crates/services/noko-search/{src,tests}`.
- Remember `noko-search/tests/{cross_store,memory_source,store_adapters}.rs` also open `noko-tasks` and `noko-memory` through their public domain traits (zero raw `rusqlite` coupling).

## 5. Test Cases

- `noko-knowledge`: all existing `notes`, `attachments`, `chatlog_distill`, and change-log tests pass on Turso, plus non-mutating read-only open check.
- `noko-search`: all existing `index_sync`, `reindex_and_crash`, `retrieve`, `cross_store`, `memory_source`, and `store_adapters` tests pass on Turso, verifying `PRAGMA synchronous == 2` (`FULL`) on `sync.sqlite` and non-mutating `status` read-only inspection.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/services/noko-knowledge/src crates/services/noko-knowledge/tests crates/services/noko-search/src crates/services/noko-search/tests; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-knowledge -p noko-search` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko-knowledge -p noko-search --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-knowledge -p noko-search -- --check` -> exit `0`.

## 7. Completion Criteria

- [x] `noko-knowledge` and `noko-search` migrated completely onto `noko_sqlitex::turso::*` with zero `rusqlite` references in `src/` and `tests/` (one deliberate legacy-engine fixture remains; see implementer note 6).
- [x] `noko-search` `sync.sqlite` retains `synchronous = FULL` and non-mutating read-only `status` inspection.
- [x] All verification commands exit `0` and progress log is updated.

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

Where the plan met real facade or Turso behaviour, these fail-closed decisions were taken:

1. **No `tokio-util` dependency, so tokens come from `Default::default()`.** Neither crate depends on `tokio-util`, and Cargo manifests are frozen. The facade `CancellationToken` is built through type inference (`Default::default()`), so no manifest change was needed.
2. **`KnowledgeError` variant change.** The legacy `Sqlitex(noko_sqlitex::SqlitexError)` and `Database(rusqlite::Error)` variants were collapsed into `Database(#[from] noko_sqlitex::turso::SqlitexError)`. No code outside the crate matched on either variant. `SearchError::Sqlite` keeps its name and now wraps the facade error.
3. **Every write runs through a schema-probing transaction helper.**
   - `noko-knowledge` `schema::write` and `noko-search` `Watermark::write` run `BEGIN`, then probe `sqlite_schema`.
   - On `SchemaChanged` they roll back the empty transaction, reparse in autocommit, and retry, at most 3 times. A schema change while the closure runs still fails closed.
   - Opens retry the whole open and initialize step on `SchemaChanged`, at most 3 times.
   - A process-wide mutex serializes in-process creation and schema setup. This avoids the Turso page-1 allocation race (d41-02 note 3).
4. **Knowledge schema version gate.**
   - `max_supported_version = Some(1)` makes the facade preflight refuse a future file before any WAL switch. The refusal maps to the existing `Invalid("unsupported schema version")`, and new test `future_schema_version_is_refused_without_mutation` checks that the files are byte-identical afterwards.
   - The DDL runs only when `user_version == 0`, rechecked under `BEGIN IMMEDIATE`. Reopening a store therefore never writes schema.
5. **Upserts are UPDATE then INSERT** in `watermark.rs`: `sync_state` monotonic cursors and the `index_meta` singleton. The guarded `ON CONFLICT ... DO UPDATE ... WHERE` semantics are kept exactly: the UPDATE carries the guard, and `INSERT OR IGNORE` runs only when no row was updated. The knowledge `notes` upsert stays `ON CONFLICT(id) DO UPDATE`, which passed the full trigger suite on Turso.
6. **The `store_adapters` task fixture uses the legacy `noko_sqlitex::Database`.**
   - noko-tasks still creates auto-vacuum files with the legacy engine. Turso opens auto-vacuum databases read-only (`ReadOnly` on DELETE).
   - Following the d41-03 precedent (one engine per live file), the raw task-row deletes go through the legacy engine, not rusqlite. Verification 1 (`rg rusqlite`) still passes.
   - **Handoff to d41-06**: repoint `crates/services/noko-search/tests/store_adapters.rs` (the `real_store_tasks_follow_primary_topic_and_paging_and_graph` fixture) to `noko_sqlitex::turso` when noko-tasks migrates.
7. **Corrupt `sync.sqlite` detection.** The facade has no typed corruption error. `watermark::is_corrupt` matches `Driver` messages starting with `Corrupt database` or `File is not a database`; these are Turso's `LimboError::Corrupt` and `LimboError::NotADB`. The existing explicit-adoption recovery tests pass. The recovery delete list now also removes `sync.sqlite-tshm`.
8. **Zero-length `sync.sqlite` during status.** Turso cannot open a 0-byte file read-only. `inspect_status` treats it as an unpublished database: it returns `Invalid("index metadata missing")` when prior generation artifacts exist, otherwise the empty status. The unit test now writes a 0-byte file instead of using a rusqlite lazy-create.
9. **`status` uses `OpenMode::StrictReadOnly`.** This is a pure-RAM snapshot, or the live in-process database through `query_only`. The `BEGIN`/`COMMIT` read bracket is kept. New knowledge test `strict_read_only_inspection_does_not_mutate_store_files` checks that a strict read-only open rejects writes and leaves every file byte-identical (`-tshm` bytes excluded).
10. **`sync.sqlite` keeps `synchronous = FULL`.** It is set explicitly after open, because the facade sets `NORMAL` for WAL, and read back. Open fails closed if the level is not 2. New test `sync_database_keeps_synchronous_full` covers file-backed open, reopen, and in-memory open.
11. **A recreated `sync.sqlite` with a live stale handle fails closed.** Turso keys same-process WAL coordination by the sidecar path. A database recreated at `sync.sqlite` therefore cannot coexist with a live handle on the renamed inode, whose `-wal`/`-tshm` keep the same names. The engine refuses this as a duplicate shared-WAL coordination open.
    - The old test `stale_writer_reopens_recreated_sync_database` became `stale_writer_blocks_recreated_sync_database_until_closed`. It checks three things: recreation fails while the stale handle lives, the stale handle's `index()` fails, and once the handle closes, recovery succeeds with `enrollment_unverified` set.
    - Related hardening: `watermark::remove_orphan_sidecars` runs under the exclusive `sync.lock` in `SearchIndex::open` and `reindex_at`. When `sync.sqlite` is absent or zero-length, it removes leftover `-wal`/`-shm`/`-tshm` before creation, so a removed database's frames are never replayed into the new file. Covered by `orphan_sidecars_are_not_replayed_into_a_recreated_sync_database`.
12. **d41-02 handoff tests were ported, not deleted.**
    - `memory_source::streaming_candidates_include_more_than_4096_matches`: the 4100 bulk rows are written in one facade transaction followed by a verified `wal_checkpoint(TRUNCATE)`. 4100 `save` calls would each reopen and checkpoint the store.
    - `memory_source::mixed_root_indexes_memory_databases_only`: the pre-migration legacy file is now built as a real rollback-journal file. It is Turso-written and checkpointed, header bytes 18/19 are set to `1`, and it has no sidecars. The test asserts three things:
      - noko-memory refuses it.
      - `sync_memory_store` fails the whole memory sync closed instead of silently skipping an enrolled database. Fail closed was chosen over skip because skipping would drop documents from an enrolled source without any signal.
      - After the operator removes the file, only memory databases are indexed: KV, cache, and the symlinked alias stay excluded.
    - **Residual defect, handed to the noko-memory owner (d41-02 follow-up, or d41-09 facade)**: noko-memory's writable `ReadWriteExisting` open lets Turso flip header bytes 18/19 from `1` to `2` (WAL) and create `legacy.sqlite-tshm` before the open fails with `I/O error (open): entity not found`. Page content is untouched. The test masks bytes 18..20 so that it stays valid once this is fixed.

## Progress Log

- 2026-12-13: Plan authored and amended (round 1 `target/d41-04`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): aligned `StrictReadOnly` inspection with pure-RAM `MemoryReadSnapshot` and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-04`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-03-session-core-cluster"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.

- 2026-12-14 (implementation, d41-04): Migrated `noko-knowledge` and `noko-search` storage to `noko_sqlitex::turso`. Deviations and residual risks are in "Implementer notes 2026-12-14" above.
  - Knowledge: `schema.rs` now has `open` (version-gated preflight, schema-change retry, in-process open guard) and the `write` transaction helper. All write paths in `lib.rs`, `attachments.rs`, `chatlog.rs` and `distill.rs` run through `write`. Two new tests: strict read-only non-mutation and future-schema refusal.
  - Search: `watermark.rs` (facade `Database`, explicit `synchronous = FULL`, `write` helper, UPDATE-then-INSERT upserts, `is_corrupt`, `remove_orphan_sidecars`), `status.rs` (`StrictReadOnly`, zero-length handling), and the `indexer.rs`/`reindex.rs` corruption classification and sidecar lists. Tests: the shared `tests/common` facade helpers `open_rw`, `open_ro` and `checkpoint_and_close`, plus every fixture ported.
  - Verification (macOS):
    - §6.1 `rg -ni rusqlite` over both crates' `src` and `tests`: no matches (rc 1).
    - §6.2 `cargo nextest run --offline --locked -p noko-knowledge -p noko-search`: 108 passed (knowledge 29, search 79).
    - §6.3 clippy `--all-targets -D warnings`: clean.
    - §6.4 `cargo fmt -- --check`: clean.
    - `cargo check --offline -p noko --all-targets`: clean.
    - Root `cli_search`, `cli_knowledge`, `cli_research` and `jev_relevance`: 40 passed, 1 skipped.
    - Dependents: `cargo check --all-targets` passes for noko-formal-harness and noko-orchestrator. noko-orchestrator `distill`, `research` and `send_pipeline` pass (47). noko-formal-harness `knowledge|services_platform` passes (4).
    - Every touched file is under 1000 lines (largest: `tests/memory_source.rs`, 771). No Cargo manifests changed.
  - Linux:
    - aarch64 cross-clippy `-D warnings` is clean for both crates.
    - `target/zig-cross/run-linux-tests.sh` (now runs the container with `--tmpfs /tmp:exec`): `-p noko-knowledge --test notes --test chatlog_distill` passed 12 + 10. `-p noko-search --lib --test memory_source --test index_sync` passed 24 + 13 + 14.
  - Handoffs:
    - d41-06: the `store_adapters` task fixture still uses the legacy engine.
    - noko-memory owner: the header flip on a refused rollback-journal file.

**Architect ruling 2026-12-14**:
- Accepted implementer notes 1-12.
- Deviation 3 (noko-memory mutates legacy header bytes 18/19 and creates `-tshm` before refusing) is a fail-closed defect. It is being fixed now as a d41-02 follow-up with a non-mutating header preflight, not deferred.
- Deviation 1: the `store_adapters.rs` legacy-engine fixture is handed to d41-06.
- Deviation 2: an enrolled legacy memory file fails the sync rather than being silently skipped. This is accepted.
