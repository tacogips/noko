# Implementation Plan: D40-01 SQLite FTS5 Removal (`noko-sqlitex` and Call Sites)

- **Plan ID**: `d40-01-sqlitex-fts5-removal`
- **Status**: `In Progress`
- **Wave**: `1`
- **Depends On**: `[]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-search-tantivy.md` (§1, §6, §7)
  - `design-docs/specs/architecture.md` (§3.1 `noko-sqlitex`)
  - `design-docs/specs/decisions.md` (`D40`)
- **Write Paths**:
  - `crates/foundation/noko-sqlitex/src/options.rs`
  - `crates/foundation/noko-sqlitex/src/probe.rs`
  - `crates/foundation/noko-sqlitex/src/conn.rs`
  - `crates/foundation/noko-sqlitex/src/cancel.rs`
  - `crates/foundation/noko-sqlitex/tests/cancellation_and_modes.rs`
  - `crates/foundation/noko-sqlitex/tests/regressions.rs`
  - `crates/core/noko-store-sqlite/src/schema/mod.rs`
  - `crates/services/noko-tasks/src/lib.rs`
  - `crates/plugins/web/store/src/lib.rs`
  - `crates/plugins/webhooky/verify/src/lib.rs`
  - `crates/plugins/x/read/src/digest/state.rs`
- **Shared Paths**: `[]`

## 1. Intent & Repository Context

Owner decision `D40` (2026-12-13) drops all SQLite FTS5 dependencies so a follow-up Turso storage migration is not blocked by FTS5. Currently `crates/foundation/noko-sqlitex` exposes `SqliteOptions::require_fts5` (default `true`), probes `CREATE VIRTUAL TABLE temp._noko_fts_probe USING fts5(x, tokenize='trigram')` in `probe.rs`, mentions FTS5 in a doc comment in `cancel.rs`, and has five workspace crates setting `require_fts5: false` or passing the `fts5` bool to `verify_features`.

This plan atomically removes FTS5 from `noko-sqlitex` and updates all five dependent call sites so the workspace compiles cleanly and `grep -ri fts5 crates/` returns zero matches.

## 2. Non-Goals & Forbidden Changes

- Do NOT start the Turso migration or change `rusqlite` feature flags in `Cargo.toml` / `Cargo.lock`.
- Do NOT remove `require_jsonb`, the `jsonb` probe, or the generated-column probe when `jsonb == true`.
- Do NOT break the neutral-open probe-skip invariant: when `require_jsonb == false`, `verify_features` / `probe_features` MUST return `Ok(())` without running any `TEMP` DDL so hot rollback journals and `ImmutableReadOnly` opens stay untouched.
- Do NOT touch files outside `Write Paths` or historical design docs.
- Keep every touched Rust source file strictly under `1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Pattern to imitate: `crates/foundation/noko-sqlitex/src/probe.rs:verify_features` and `crates/foundation/noko-sqlitex/tests/regressions.rs:neutral_probe_preserves_existing_temp_table_and_enabled_probes_run`.

### 3.1 `crates/foundation/noko-sqlitex/src/options.rs`
- Remove `pub require_fts5: bool` from `SqliteOptions` and remove `require_fts5: true` from `SqliteOptions::default()`.

### 3.2 `crates/foundation/noko-sqlitex/src/probe.rs`
- Remove `const FTS5: u8 = 2;` and the `CREATE VIRTUAL TABLE temp._noko_fts_probe USING fts5(...)` block.
- Narrow the two public signatures:
```rust
pub fn verify_features(conn: &Connection, jsonb: bool) -> Result<(), SqlitexError>;
pub fn probe_features(conn: &Connection, jsonb: bool) -> Result<(), SqlitexError>;
```
- When `!jsonb`: return `Ok(())` immediately (zero `TEMP` DDL).
- When `jsonb`: probe `SELECT jsonb('{"a":1}')` and `CREATE TEMP TABLE _noko_gen_probe(...)`; cache `JSONB | GENERATED` in `VERIFIED` for `verify_features` (never caching inside `probe_features`).

### 3.3 `crates/foundation/noko-sqlitex/src/conn.rs`
- In `Database::initialize`, change `verify_features(&self.conn, opts.require_jsonb, opts.require_fts5)?;` to `verify_features(&self.conn, opts.require_jsonb)?;`.

### 3.4 `crates/foundation/noko-sqlitex/src/cancel.rs`
- Update the doc comment on `PROGRESS_OPS` to replace `(such as an FTS5 flush)` with neutral commit-time wording (for example, `(such as deferred commit-time page flushes)`).

### 3.5 `crates/foundation/noko-sqlitex/tests/{cancellation_and_modes.rs,regressions.rs}`
- `tests/cancellation_and_modes.rs`: remove `require_fts5: false` in the `SqliteOptions` literal.
- `tests/regressions.rs`:
  - Update `probe_features` and `verify_features` calls to 2 arguments (`(conn, true)` or `(conn, false)`).
  - Remove `require_fts5: false` in `neutral_open_preserves_main_and_hot_journal_before_queries`.
  - Preserve full assertions for `jsonb = false` (neutral open leaves existing `temp._noko_gen_probe`, hot journal, and immutable read-only DB untouched) and `jsonb = true` (runs `jsonb` + generated-column probes, caching only in `verify_features`).

### 3.6 Dependent Call Sites
- `crates/core/noko-store-sqlite/src/schema/mod.rs`: remove `require_fts5: false` in all three `SqliteOptions` literals and update `noko_sqlitex::verify_features(connection, true, false)` to `noko_sqlitex::verify_features(connection, true)`.
- `crates/services/noko-tasks/src/lib.rs`: remove `require_fts5: false` in both `open` and `open_read_only`.
- `crates/plugins/web/store/src/lib.rs`: remove `require_fts5: false` in `StrategyStore::open`.
- `crates/plugins/webhooky/verify/src/lib.rs`: remove `require_fts5: false` in `verify_and_record`.
- `crates/plugins/x/read/src/digest/state.rs`: remove `require_fts5: false` in `open_db`.

## 4. Key Pitfalls & What Not To Do

- Do NOT leave `fts5` in any comment, variable name, or test tuple inside `crates/` — `grep -ri fts5 crates/` must return zero matches (exit code `1`).
- Do NOT run the generated-column `CREATE TEMP TABLE` probe when `jsonb == false`; `neutral_open_preserves_main_and_hot_journal_before_queries` and `neutral_probe_succeeds_on_immutable_read_only_connection` depend on zero `TEMP` DDL for neutral opens.
- Check both `probe_features` (uncached) and `verify_features` (cached) in `tests/regressions.rs:verify_features_caches_success_but_probe_features_does_not`.

## 5. Test Cases

- `probe_features(&conn, false)` on a DB with a pre-existing `temp._noko_gen_probe` -> returns `Ok(())` without dropping or touching it.
- `probe_features(&conn, true)` on a DB with a pre-existing `temp._noko_gen_probe` -> returns `Err(SqlitexError::MissingFeature("generated columns"))`; succeeds after dropping it.
- `Database::open` with `require_jsonb: false` over a DELETE-mode DB with a hot rollback journal -> leaves main DB and `-journal` bytes bit-for-bit identical.
- `verify_features(&conn, true)` caches success across calls while `probe_features(&conn, true)` does not.

## 6. Verification Commands

Run in the foreground with `CARGO_TERM_QUIET=true` and `mise exec --` (do not override `CARGO_HOME` or shared build directory):

1. `grep -ri fts5 crates/` -> exits `1` with zero matches.
2. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run -p noko-sqlitex` -> all tests pass, exit `0`.
3. `CARGO_TERM_QUIET=true mise exec -- cargo check -p noko-store-sqlite -p noko-tasks -p noko-plugin-web-store -p noko-plugin-webhooky-verify -p noko-plugin-x-read --tests` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- cargo clippy -p noko-sqlitex -p noko-store-sqlite -p noko-tasks -p noko-plugin-web-store -p noko-plugin-webhooky-verify -p noko-plugin-x-read --all-targets -- -D warnings` -> exit `0`.
5. `mise exec -- cargo fmt -p noko-sqlitex -p noko-store-sqlite -p noko-tasks -p noko-plugin-web-store -p noko-plugin-webhooky-verify -p noko-plugin-x-read -- --check` -> exit `0`.

## 7. Completion Criteria

- [x] `SqliteOptions::require_fts5`, `probe.rs` FTS5 trigram probe, and `cancel.rs` FTS5 comment removed.
- [x] All five workspace call sites updated and compiling cleanly.
- [x] `grep -ri fts5 crates/` returns zero matches.
- [x] All `noko-sqlitex` tests, dependent `cargo check`, crate-level clippy, and fmt pass.

## Progress Log

- 2026-12-13: Plan authored from accepted design `design-docs/specs/design-search-tantivy.md` (D40).

- 2026-12-13: Removed the SQLite full-text option and probe, updated dependent call sites, and retained JSONB, neutral-open, and cache regressions. The grep check found no matches; 44 SQLite tests passed with a canonical macOS temporary directory; dependent check, clippy, and fmt passed. Formal reviews and workflow finalization remain pending.
