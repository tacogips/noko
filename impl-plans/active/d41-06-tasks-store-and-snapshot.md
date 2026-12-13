# Implementation Plan: D41-06 `noko-tasks` Store and Root `tui_snapshot` Atomic Cutover

- **Plan ID**: `d41-06-tasks-store-and-snapshot`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**: `["d41-05-web-x-apple-plugins"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 1–2, 6, 8, 19–21; §5.1; §6.1 boundary #3; §6.2 Wave 3; §6.3; §7)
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
  - `target`
  - `impl-plans/active/d41-06-tasks-store-and-snapshot.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

`crates/services/noko-tasks` implements `SqliteTaskStore` (`board.rs`, `tree.rs`, `autonomous.rs`, `comments.rs`, `links.rs`, `topics.rs`, `changes.rs`, `integration_state.rs`). Simultaneously, root package `noko` holds `SqliteTaskStore` open on `tasks.sqlite` and accesses THAT SAME LIVE FILE from two callers: `src/composition/instances/tui_snapshot.rs:51–56` (and unit test line `152`) read-only, and `tests/serve_autonomy_e2e.rs:373,465` read-write.

In Wave 2 (`d41-03`), both `tui_snapshot.rs` and `tests/serve_autonomy_e2e.rs` were temporarily kept on legacy SQLite `noko_sqlitex::Database` so `tasks.sqlite` remained SQLite-on-SQLite. This plan cuts over `noko-tasks`, `src/composition/instances/tui_snapshot.rs`, AND `tests/serve_autonomy_e2e.rs` atomically onto `noko_sqlitex::turso::*` so live `tasks.sqlite` transitions directly from SQLite-on-SQLite to Turso-on-Turso with zero mixed-engine concurrency.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml` or `Cargo.lock` (Wave 3 runs in parallel with `--locked`; `d41-01` already added `noko-sqlitex` to root `Cargo.toml`, and `d41-09` removes `rusqlite`).
- Do NOT touch `noko-bot`, `noko-orchestrator`, `noko-mesh`, or any root `src/`/`tests/` file other than `src/composition/instances/tui_snapshot.rs` and `tests/serve_autonomy_e2e.rs`.
- Do NOT open `tasks.sqlite` writable inside `tui_snapshot::tasks()`'s read-only snapshot connection; use explicit `OpenMode::ReadOnly` (which captures a non-mutating pure-RAM `MemoryReadSnapshot` without writing live files or creating disk staging files).
- **File-size guardrail**: `crates/services/noko-tasks/tests/autonomous.rs` is `991` lines; split into a submodule if edits approach `1000` lines.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/services/noko-tasks/src/{lib.rs,board.rs,tree.rs,schema.rs,error.rs}` and `src/composition/instances/tui_snapshot.rs:tasks`.

### 3.1 `crates/services/noko-tasks`
- Migrate all 13 `src/*.rs` modules and 5 `tests/*.rs` suites from `rusqlite::*` and legacy `noko_sqlitex::*` onto `noko_sqlitex::turso::*` (`multiprocess_wal: true`, `nofollow: true`).
- Update internal `&rusqlite::Connection` signatures (such as `board.rs` -> `tree::fetch(conn: &noko_sqlitex::turso::Connection, ...)`) to `&noko_sqlitex::turso::Connection`.
- Preserve `SqliteTaskStore::open`, `SqliteTaskStore::open_read_only`, autonomous pull-queue `BEGIN IMMEDIATE` `claim_next_task`, conflict-zone checks, and all domain traits unchanged.

### 3.2 `src/composition/instances/tui_snapshot.rs` & `tests/serve_autonomy_e2e.rs`
- In `src/composition/instances/tui_snapshot.rs` (`pub(crate) fn tasks(app_root: &Path) -> Result<Value, String>`, lines 51–56): replace the temporary legacy SQLite `noko_sqlitex::Database::open` with `noko_sqlitex::turso::Database::open(&path, OpenMode::ReadOnly, &SqliteOptions { multiprocess_wal: true, nofollow: true, require_jsonb: false, ..Default::default() }, CancellationToken::new())`, querying through `db.connection().prepare(...)` so the live snapshot is read-only Turso-on-Turso alongside `_store` via pure-RAM `MemoryReadSnapshot`.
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

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/services/noko-tasks/src crates/services/noko-tasks/tests src/composition/instances/tui_snapshot.rs tests/serve_autonomy_e2e.rs; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked -p noko -p noko-tasks --all-targets` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-tasks` -> exit `0`.
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko -E 'test(tui_snapshot) | test(serve_autonomy_e2e)'` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko -p noko-tasks --all-targets -- -D warnings` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko -p noko-tasks -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `crates/services/noko-tasks`, `src/composition/instances/tui_snapshot.rs`, and `tests/serve_autonomy_e2e.rs` migrated atomically onto `noko_sqlitex::turso::*`.
- [ ] `tui_snapshot::tasks()` opens `tasks.sqlite` explicitly read-only via `OpenMode::ReadOnly` with Turso-on-Turso consistency, and `tests/serve_autonomy_e2e.rs` passes on Turso-on-Turso `tasks.sqlite`.
- [ ] Every touched file is `< 1000` lines; all verification commands exit `0`; progress log updated.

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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-06`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): aligned `tui_snapshot::tasks()` `OpenMode::ReadOnly` expectation with pure-RAM `MemoryReadSnapshot` and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-06`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-05-web-x-apple-plugins"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
