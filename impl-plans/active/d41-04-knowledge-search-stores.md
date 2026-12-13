# Implementation Plan: D41-04 `noko-knowledge` and `noko-search` Turso Migration

- **Plan ID**: `d41-04-knowledge-search-stores`
- **Status**: `Ready`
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

- [ ] `noko-knowledge` and `noko-search` migrated completely onto `noko_sqlitex::turso::*` with zero `rusqlite` references in `src/` and `tests/`.
- [ ] `noko-search` `sync.sqlite` retains `synchronous = FULL` and non-mutating read-only `status` inspection.
- [ ] All verification commands exit `0` and progress log is updated.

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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-04`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): aligned `StrictReadOnly` inspection with pure-RAM `MemoryReadSnapshot` and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-04`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-03-session-core-cluster"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
