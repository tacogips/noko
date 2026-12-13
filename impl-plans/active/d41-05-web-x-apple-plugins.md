# Implementation Plan: D41-05 Plugin Stores & Apple Readers (`web`, `x/read`, `apple/{mail,notifications}`)

- **Plan ID**: `d41-05-web-x-apple-plugins`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**: `["d41-01-foundation-sqlitex-turso"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 4, 8–9, 14; §5.5; §6.1 boundary #5; §6.2 Wave 4; §7)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-01-foundation-sqlitex-turso.md`
  - **Parallel Siblings (Wave 2)**: `d41-02-memory-turso.md`, `d41-03-session-core-cluster.md`, `d41-04-knowledge-search-stores.md`
  - **Sibling Plugin Plan (Wave 3)**: `d41-08-webhooky-plugin-and-harness.md`
  - **Next**: `d41-09-promote-facade-and-remove-sqlite.md`, `d41-10b-clean-imports-services-plugins.md`
- **Write Paths**:
  - `crates/plugins/web/store/src`
  - `crates/plugins/web/cli/src`
  - `crates/plugins/x/read/src`
  - `crates/plugins/x/read/tests`
  - `crates/plugins/apple/mail/src`
  - `crates/plugins/apple/mail/tests`
  - `crates/plugins/apple/notifications/src`
  - `crates/plugins/apple/notifications/tests`
  - `bins/noko-web/src`
  - `bins/noko-x-reader/src`
  - `bins/noko-x-reader/tests`
  - `bins/noko-apple/src`
  - `bins/noko-apple-reader/src`
  - `bins/noko-instagram-reader/src`
  - `target/d41-05`
  - `impl-plans/active/d41-05-web-x-apple-plugins.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-05"]`

## 1. Intent & Repository Context

Four plugin groups depend on `noko-sqlitex`/`rusqlite` independently of `noko-store-sqlite` and `noko-formal-harness`:
1. `crates/plugins/web/{store,cli}` + `bins/noko-web`: `StrategyStore` currently returns `rusqlite::Result<T>` consumed by `web/cli`.
2. `crates/plugins/x/read` + `bins/noko-x-reader`: digest `StateStorage::Kv` (`src/digest/state.rs:259–368`) uses `jsonb(?3)`, bounded `length(value_json) <= ?3`, and `PRAGMA journal_mode = DELETE` before reading single-file scratch bytes for atomic publication.
3. `crates/plugins/apple/{mail,notifications}` + `bins/noko-apple*`: read macOS SQLite 3 snapshots (`DELETE` and uncheckpointed `WAL`) via `noko-sqlitex` `OpenMode::StrictReadOnly`.
4. `bins/noko-instagram-reader`: links `noko-sqlitex` without direct `rusqlite` code; verified compatible.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml` or `Cargo.lock` (Wave 2 runs in parallel with `--locked`; `d41-09` removes `rusqlite`).
- Do NOT touch `crates/plugins/webhooky/` (owned by `d41-08-webhooky-plugin-and-harness` in Wave 3 to synchronize with `noko-formal-harness`).
- Do NOT remove either size guard in `crates/plugins/x/read/src/digest/state.rs` (`length(value_json) <= ?3` SQL guard and `payload.len() <= STATE_BYTES` Rust guard); probe `digest-jsonb-size` proved 100% binary JSONB BLOB parity between SQLite and Turso `0.8.4`.
- Keep every touched Rust file strictly `< 1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/plugins/web/store/src/lib.rs`, `crates/plugins/x/read/src/digest/state.rs:259–368`, `crates/plugins/apple/mail/src/lib.rs`, `crates/plugins/apple/notifications/src/usernoted.rs`.

### 3.1 `crates/plugins/web/{store,cli}` & `bins/noko-web`
- `crates/plugins/web/store/src/lib.rs`: migrate `StrategyStore` onto `noko_sqlitex::turso::*` (`multiprocess_wal = true`, `nofollow = true`). Change return types of `save`, `get`, `list`, `revision`, `record_result`, `delete` from `rusqlite::Result<T>` to `Result<T, noko_sqlitex::turso::SqlitexError>`.
- `crates/plugins/web/cli/src/{lib.rs,learn_feed_fallback.rs}`: update `StrategyStore` error handling (`map_err(|e| e.to_string())` stays compatible; drop any `rusqlite::*` imports).

### 3.2 `crates/plugins/x/read/src/digest/state.rs` (`D41-DIGEST-JSONB`)
- Migrate `open_db` and `StateStorage::Kv::{read,write}` onto `noko_sqlitex::turso::*` (`require_jsonb = true`, `nofollow = true`, `multiprocess_wal = false` for private scratch DB).
- Retain `INSERT ... VALUES (?1,?2,jsonb(?3),?4,?4) ...` and `SELECT (SELECT CASE WHEN length(value_json) <= ?3 THEN json(value_json) END ...)` and Rust `payload.len() <= STATE_BYTES` unchanged (proven byte-for-byte identical binary JSONB BLOBs on Turso `0.8.4`).
- In `StateStorage::Kv::write`: replace `db.connection().pragma_update(None, "journal_mode", "DELETE")` with a verified `PRAGMA wal_checkpoint(TRUNCATE)` query asserting `busy == 0 && log == checkpointed` and scratch WAL size `== 0` before dropping `db`, reading `state.sqlite` bytes, and calling `directory.write_atomic(&leaf, &data, 0o600)`.

### 3.3 `crates/plugins/apple/{mail,notifications}`
- Migrate `crates/plugins/apple/mail/src/lib.rs` and `crates/plugins/apple/notifications/src/usernoted.rs` onto `noko_sqlitex::turso::*` (`OpenMode::StrictReadOnly`, `multiprocess_wal = false`, `nofollow = true`).
- Add small committed binary SQLite 3 fixture files under `crates/plugins/apple/mail/tests/` and `crates/plugins/apple/notifications/tests/` (covering standard SQLite 3 `DELETE` and uncheckpointed `WAL` layouts created by SQLite 3, not `rusqlite` at runtime) so ongoing read-only compatibility is verified without `rusqlite`.

## 4. Key Pitfalls & What Not To Do

- Do NOT run `execute("PRAGMA wal_checkpoint(TRUNCATE)")` in `x/read` — query the row and assert `(busy == 0 && log == checkpointed)` and `wal_len == 0` so single-file atomic publication never publishes stale main-file bytes.
- Do NOT open Apple Mail / `usernoted` fixtures writable; always enforce `OpenMode::StrictReadOnly` and assert source bytes are untouched and zero `-tshm` sidecars are created.
- Do NOT leave any `rusqlite` imports in `crates/plugins/{web,x,apple}` or `bins/noko-{web,x-reader,apple,apple-reader,instagram-reader}`.

## 5. Test Cases

- `noko-plugin-web-store` & `noko-plugin-web-cli`: existing strategy save/get/list/revision/record_result/delete tests pass on Turso.
- `noko-plugin-x-read`:
  - Round-trip KV digest write + `StrictReadOnly` read on published single file (zero `-wal`/`-tshm` sidecars left in target dir).
  - Multibyte UTF-8 (`"あ"`) boundary tests: JSONB bytes `<= 1_048_576` -> `Ok(Object)`; UTF-8 text `<= 1_048_576` with JSONB bytes `> 1_048_576` -> `Ok(empty)`; SQL char count `< 1_048_576` with UTF-8 bytes `> 1_048_576` -> `Ok(empty)` (never `Err(storage_error)`).
- `noko-plugin-apple-mail` & `noko-plugin-apple-notifications`: existing suites pass plus committed SQLite 3 `DELETE` and uncheckpointed `WAL` read-only snapshot tests asserting zero byte mutation.

## 6. Verification Commands

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP`:

1. `rg -ni 'rusqlite' crates/plugins/web/store/src crates/plugins/web/cli/src crates/plugins/x/read/src crates/plugins/x/read/tests crates/plugins/apple/mail/src crates/plugins/apple/mail/tests crates/plugins/apple/notifications/src crates/plugins/apple/notifications/tests` -> exit `1` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-05 cargo nextest run --locked -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-05 cargo check --locked -p noko-web -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-05 cargo clippy --locked -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets -- -D warnings` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-05 cargo fmt -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-plugin-web-{store,cli}`, `noko-plugin-x-read`, and `noko-plugin-apple-{mail,notifications}` migrated to `noko_sqlitex::turso::*` with zero `rusqlite` references in `src/` and `tests/`.
- [ ] `x/read` multibyte JSONB boundary + single-file publication tests and Apple SQLite 3 snapshot tests pass.
- [ ] All verification commands exit `0` and progress log is updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-05` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-05"]`), and pass `CARGO_TARGET_DIR=target/d41-05` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-05`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Synchronized §6 verification commands (including bin crates in `clippy`/`fmt` and explicit test dirs in `rg`) with the Step 4 dispatch manifest per `D41-PLAN-07`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-05` and pass `CARGO_TARGET_DIR=target/d41-05` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-05`, superseding the generic Fast Verification `sccache` default.
