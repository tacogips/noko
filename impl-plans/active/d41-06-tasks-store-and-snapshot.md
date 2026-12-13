# Implementation Plan: D41-06 `noko-tasks` Store and Root `tui_snapshot` Atomic Cutover

- **Plan ID**: `d41-06-tasks-store-and-snapshot`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**: `["d41-03-session-core-cluster"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 1–2, 6, 8, 19–21; §6.1 boundary #3; §6.2 Wave 3; §6.3; §7)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-03-session-core-cluster.md`
  - **Parallel Siblings (Wave 3)**: `d41-07-bot-orchestrator-mesh.md`, `d41-08-webhooky-plugin-and-harness.md`
  - **Next**: `d41-09-promote-facade-and-remove-sqlite.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
- **Write Paths**:
  - `crates/services/noko-tasks/src`
  - `crates/services/noko-tasks/tests`
  - `src/composition/instances/tui_snapshot.rs`
  - `tests/serve_autonomy_e2e.rs`
  - `target/d41-06`
  - `impl-plans/active/d41-06-tasks-store-and-snapshot.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-06"]`

## 1. Intent & Repository Context

`crates/services/noko-tasks` implements `SqliteTaskStore` (`board.rs`, `tree.rs`, `autonomous.rs`, `comments.rs`, `links.rs`, `topics.rs`, `changes.rs`, `integration_state.rs`). Simultaneously, root package `noko` holds `SqliteTaskStore` open on `tasks.sqlite` and accesses THAT SAME LIVE FILE from two callers: `src/composition/instances/tui_snapshot.rs:51–56` (and unit test line `152`) read-only, and `tests/serve_autonomy_e2e.rs:373,465` read-write.

In Wave 2 (`d41-03`), both `tui_snapshot.rs` and `tests/serve_autonomy_e2e.rs` were temporarily kept on legacy SQLite `noko_sqlitex::Database` so `tasks.sqlite` remained SQLite-on-SQLite. This plan cuts over `noko-tasks`, `src/composition/instances/tui_snapshot.rs`, AND `tests/serve_autonomy_e2e.rs` atomically onto `noko_sqlitex::turso::*` so live `tasks.sqlite` transitions directly from SQLite-on-SQLite to Turso-on-Turso with zero mixed-engine concurrency.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml` or `Cargo.lock` (Wave 3 runs in parallel with `--locked`; `d41-01` already added `noko-sqlitex` to root `Cargo.toml`, and `d41-09` removes `rusqlite`).
- Do NOT touch `noko-bot`, `noko-orchestrator`, `noko-mesh`, or any root `src/`/`tests/` file other than `src/composition/instances/tui_snapshot.rs` and `tests/serve_autonomy_e2e.rs`.
- Do NOT open `tasks.sqlite` writable inside `tui_snapshot::tasks()`'s read-only snapshot connection; use explicit `OpenMode::ReadOnly`.
- **File-size guardrail**: `crates/services/noko-tasks/tests/autonomous.rs` is `991` lines; split into a submodule if edits approach `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/services/noko-tasks/src/{lib.rs,board.rs,tree.rs,schema.rs,error.rs}` and `src/composition/instances/tui_snapshot.rs:tasks`.

### 3.1 `crates/services/noko-tasks`
- Migrate all 13 `src/*.rs` modules and 5 `tests/*.rs` suites from `rusqlite::*` and legacy `noko_sqlitex::*` onto `noko_sqlitex::turso::*` (`multiprocess_wal: true`, `nofollow: true`).
- Update internal `&rusqlite::Connection` signatures (such as `board.rs` -> `tree::fetch(conn: &noko_sqlitex::turso::Connection, ...)`) to `&noko_sqlitex::turso::Connection`.
- Preserve `SqliteTaskStore::open`, `SqliteTaskStore::open_read_only`, autonomous pull-queue `BEGIN IMMEDIATE` `claim_next_task`, conflict-zone checks, and all domain traits unchanged.

### 3.2 `src/composition/instances/tui_snapshot.rs` & `tests/serve_autonomy_e2e.rs`
- In `src/composition/instances/tui_snapshot.rs` (`pub(crate) fn tasks(app_root: &Path) -> Result<Value, String>`, lines 51–56): replace the temporary legacy SQLite `noko_sqlitex::Database::open` with `noko_sqlitex::turso::Database::open(&path, OpenMode::ReadOnly, &SqliteOptions { multiprocess_wal: true, nofollow: true, require_jsonb: false, ..Default::default() }, CancellationToken::new())`, querying through `db.connection().prepare(...)` so the live snapshot is read-only Turso-on-Turso alongside `_store`.
- Update the `tui_snapshot.rs` unit test at line `152` to use `noko_sqlitex::turso::Database::open` with `OpenMode::ReadWriteCreate` (or `SqliteTaskStore`) so the fixture and `tasks()` share Turso on the same file.
- In `tests/serve_autonomy_e2e.rs` (lines `373` and `465`): replace the temporary legacy SQLite `noko_sqlitex::Database::open` on `root.join("tasks.sqlite")` with `noko_sqlitex::turso::Database::open(&root.join("tasks.sqlite"), OpenMode::ReadWriteExisting, &SqliteOptions { multiprocess_wal: true, nofollow: true, require_jsonb: false, ..Default::default() }, CancellationToken::new())` so the integration test reads/mutates live `tasks.sqlite` Turso-on-Turso alongside `noko-tasks`.

## 4. Key Pitfalls & What Not To Do

- Do NOT construct a `file:...?mode=ro` SQLite URI string for Turso — pass the canonical `&Path` directly with `OpenMode::ReadOnly`!
- Do NOT drop `_store` before verifying concurrent read-only snapshot visibility (keep the exact baseline live-writer + read-only snapshot semantics).
- Do NOT let `crates/services/noko-tasks/tests/autonomous.rs` reach `>= 1000` lines.

## 5. Test Cases

- All existing `noko-tasks` tests (`autonomous`, `board`, `comments`, `schema`, `topic_config`) pass on Turso.
- `noko` `tui_snapshot` unit tests and `tests/serve_autonomy_e2e.rs` pass accessing live `tasks.sqlite` Turso-on-Turso while `SqliteTaskStore` is open (consistent primary edge, origin, and lease snapshot; zero writes from `tui_snapshot` read-only connection).

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP`:

1. `rg -ni 'rusqlite' crates/services/noko-tasks/src crates/services/noko-tasks/tests src/composition/instances/tui_snapshot.rs tests/serve_autonomy_e2e.rs` -> exit `1` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-06 cargo check --locked -p noko -p noko-tasks --all-targets` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-06 cargo nextest run --locked -p noko-tasks` -> exit `0`.
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-06 cargo nextest run --locked -p noko -E 'test(tui_snapshot) | test(serve_autonomy_e2e)'` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-06 cargo clippy --locked -p noko -p noko-tasks --all-targets -- -D warnings` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-06 cargo fmt -p noko -p noko-tasks -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `crates/services/noko-tasks`, `src/composition/instances/tui_snapshot.rs`, and `tests/serve_autonomy_e2e.rs` migrated atomically onto `noko_sqlitex::turso::*`.
- [ ] `tui_snapshot::tasks()` opens `tasks.sqlite` explicitly read-only via `OpenMode::ReadOnly` with Turso-on-Turso consistency, and `tests/serve_autonomy_e2e.rs` passes on Turso-on-Turso `tasks.sqlite`.
- [ ] Every touched file is `< 1000` lines; all verification commands exit `0`; progress log updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-06` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-06"]`), and pass `CARGO_TARGET_DIR=target/d41-06` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-06`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Revised per `D41-PLAN-01` and `D41-PLAN-03` to include atomic cutover of `tests/serve_autonomy_e2e.rs` alongside `noko-tasks` and `tui_snapshot.rs`, plus `-p noko` `nextest`/`clippy`/`fmt` gates.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-06` and pass `CARGO_TARGET_DIR=target/d41-06` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-06`, superseding the generic Fast Verification `sccache` default.
