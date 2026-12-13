# Implementation Plan: D41-04 `noko-knowledge` and `noko-search` Turso Migration

- **Plan ID**: `d41-04-knowledge-search-stores`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**: `["d41-01-foundation-sqlitex-turso"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 1–2, 6, 19–21; §4.1; §6.2 Wave 3; §7)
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
  - `target/d41-04`
  - `impl-plans/active/d41-04-knowledge-search-stores.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-04"]`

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
- Preserve `OpenMode::StrictReadOnly` for `noko search status` (zero mutation to live `sync.sqlite` and zero `-tshm` creation).

## 4. Key Pitfalls & What Not To Do

- Do NOT drop explicit `PRAGMA synchronous = FULL` on `noko-search`'s `sync.sqlite`; `noko-sqlitex` sets `NORMAL` when `enable_wal == true`, so `noko-search` MUST explicitly keep `synchronous = FULL`.
- Do NOT leave any `rusqlite` imports in `crates/services/noko-knowledge/{src,tests}` or `crates/services/noko-search/{src,tests}`.
- Remember `noko-search/tests/{cross_store,memory_source,store_adapters}.rs` also open `noko-tasks` and `noko-memory` through their public domain traits (zero raw `rusqlite` coupling).

## 5. Test Cases

- `noko-knowledge`: all existing `notes`, `attachments`, `chatlog_distill`, and change-log tests pass on Turso, plus read-only open check.
- `noko-search`: all existing `index_sync`, `reindex_and_crash`, `retrieve`, `cross_store`, `memory_source`, and `store_adapters` tests pass on Turso, verifying `PRAGMA synchronous == 2` (`FULL`) on `sync.sqlite` and non-mutating `status` read-only inspection.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP`:

1. `rg -ni 'rusqlite' crates/services/noko-knowledge/src crates/services/noko-knowledge/tests crates/services/noko-search/src crates/services/noko-search/tests` -> exit `1` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-04 cargo nextest run --locked -p noko-knowledge -p noko-search` -> exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-04 cargo clippy --locked -p noko-knowledge -p noko-search --all-targets -- -D warnings` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-04 cargo fmt -p noko-knowledge -p noko-search -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-knowledge` and `noko-search` migrated completely onto `noko_sqlitex::turso::*` with zero `rusqlite` references in `src/` and `tests/`.
- [ ] `noko-search` `sync.sqlite` retains `synchronous = FULL` and non-mutating read-only `status` inspection.
- [ ] All verification commands exit `0` and progress log is updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-04` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-04"]`), and pass `CARGO_TARGET_DIR=target/d41-04` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-04`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-04` and pass `CARGO_TARGET_DIR=target/d41-04` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-04`, superseding the generic Fast Verification `sccache` default.
