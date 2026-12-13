# Implementation Plan: D41-05 Plugin Stores & Apple Readers (`web`, `x/read`, `apple/{mail,notifications}`)

- **Plan ID**: `d41-05-web-x-apple-plugins`
- **Status**: `Ready`
- **Wave**: `2`
- **Depends On**: `["d41-04-knowledge-search-stores"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 4, 8–9, 14; §5.1, §5.5; §6.1 boundary #5; §6.2 Wave 4; §7)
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
  - `target`
  - `impl-plans/active/d41-05-web-x-apple-plugins.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

Four plugin groups depend on `noko-sqlitex`/`rusqlite` independently of `noko-store-sqlite` and `noko-formal-harness`:
1. `crates/plugins/web/{store,cli}` + `bins/noko-web`: `StrategyStore` currently returns `rusqlite::Result<T>` consumed by `web/cli`.
2. `crates/plugins/x/read` + `bins/noko-x-reader`: digest `StateStorage::Kv` (`src/digest/state.rs:259–368`) uses `jsonb(?3)`, bounded `length(value_json) <= ?3`, and `PRAGMA journal_mode = DELETE` before reading single-file scratch bytes for atomic publication.
3. `crates/plugins/apple/{mail,notifications}` + `bins/noko-apple*`: read macOS SQLite 3 snapshots (`DELETE` and uncheckpointed `WAL`) via `noko-sqlitex` `OpenMode::StrictReadOnly` (pure-RAM `MemoryReadSnapshot`, zero mutation).
4. `bins/noko-instagram-reader`: links `noko-sqlitex` without direct `rusqlite` code; verified compatible.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml` or `Cargo.lock` (Wave 2 runs in parallel with `--locked`; `d41-09` removes `rusqlite`).
- Do NOT touch `crates/plugins/webhooky/` (owned by `d41-08-webhooky-plugin-and-harness` in Wave 3 to synchronize with `noko-formal-harness`).
- Do NOT remove either size guard in `crates/plugins/x/read/src/digest/state.rs` (`length(value_json) <= ?3` SQL guard and `payload.len() <= STATE_BYTES` Rust guard); committed probe `turso_compat::features_and_gaps::json_jsonb_functions_and_digest_byte_length_boundaries` verified binary JSONB `BLOB` storage class, exact byte lengths, and `STATE_BYTES` selection outcomes on Turso `0.8.4`.
- Keep every touched Rust file strictly `< 1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/plugins/web/store/src/lib.rs`, `crates/plugins/x/read/src/digest/state.rs:259–368`, `crates/plugins/apple/mail/src/lib.rs`, `crates/plugins/apple/notifications/src/usernoted.rs`.

### 3.1 `crates/plugins/web/{store,cli}` & `bins/noko-web`
- `crates/plugins/web/store/src/lib.rs`: migrate `StrategyStore` onto `noko_sqlitex::turso::*` (`multiprocess_wal = true`, `nofollow = true`). Change return types of `save`, `get`, `list`, `revision`, `record_result`, `delete` from `rusqlite::Result<T>` to `Result<T, noko_sqlitex::turso::SqlitexError>`.
- `crates/plugins/web/cli/src/{lib.rs,learn_feed_fallback.rs}`: update `StrategyStore` error handling (`map_err(|e| e.to_string())` stays compatible; drop any `rusqlite::*` imports).

### 3.2 `crates/plugins/x/read/src/digest/state.rs` (`D41-DIGEST-JSONB`)
- Migrate `open_db` and `StateStorage::Kv::{read,write}` onto `noko_sqlitex::turso::*` (`require_jsonb = true`, `nofollow = true`, `multiprocess_wal = false` for private scratch DB).
- Retain `INSERT ... VALUES (?1,?2,jsonb(?3),?4,?4) ...` and `SELECT (SELECT CASE WHEN length(value_json) <= ?3 THEN json(value_json) END ...)` and Rust `payload.len() <= STATE_BYTES` unchanged (verified binary JSONB `BLOB` storage class, exact byte lengths, and `STATE_BYTES` selection outcomes on Turso `0.8.4`).
- In `StateStorage::Kv::write`: replace `db.connection().pragma_update(None, "journal_mode", "DELETE")` with a verified `PRAGMA wal_checkpoint(TRUNCATE)` query asserting `busy == 0 && log == checkpointed` and scratch WAL size `== 0` before dropping `db`, reading `state.sqlite` bytes, and calling `directory.write_atomic(&leaf, &data, 0o600)`.

### 3.3 `crates/plugins/apple/{mail,notifications}`
- Migrate `crates/plugins/apple/mail/src/lib.rs` and `crates/plugins/apple/notifications/src/usernoted.rs` onto `noko_sqlitex::turso::*` (`OpenMode::StrictReadOnly`, `multiprocess_wal = false`, `nofollow = true`).
- Add regression tests in `crates/plugins/apple/mail/tests/` and `crates/plugins/apple/notifications/tests/` reading the committed SQLite 3 fixtures already in `testdata/turso_compat/` (`sqlite3_wal_apple_mail.sqlite` + `sqlite3_wal_apple_mail.sqlite-wal` and `sqlite3_delete_usernoted.sqlite`, copied into a read-only tempdir for SHA-256 non-mutation checks without using `rusqlite` at runtime) to verify ongoing SQLite 3 `DELETE` and uncheckpointed `WAL` read-only compatibility.

## 4. Key Pitfalls & What Not To Do

- Do NOT run `execute("PRAGMA wal_checkpoint(TRUNCATE)")` in `x/read` — query the row and assert `(busy == 0 && log == checkpointed)` and `wal_len == 0` so single-file atomic publication never publishes stale main-file bytes.
- Do NOT open Apple Mail / `usernoted` fixtures writable; always enforce `OpenMode::StrictReadOnly` and assert source bytes are untouched and zero `-tshm` sidecars are created.
- Do NOT leave any `rusqlite` imports in `crates/plugins/{web,x,apple}` or `bins/noko-{web,x-reader,apple,apple-reader,instagram-reader}`.

## 5. Test Cases

- `noko-plugin-web-store` & `noko-plugin-web-cli`: existing strategy save/get/list/revision/record_result/delete tests pass on Turso.
- `noko-plugin-x-read`:
  - Round-trip KV digest write + `StrictReadOnly` read on published single file (zero `-wal`/`-tshm` sidecars left in target dir).
  - Multibyte UTF-8 (`"あ"`) boundary tests: JSONB bytes `<= 1_048_576` -> `Ok(Object)`; UTF-8 text `<= 1_048_576` with JSONB bytes `> 1_048_576` -> `Ok(empty)`; SQL char count `< 1_048_576` with UTF-8 bytes `> 1_048_576` -> `Ok(empty)` (never `Err(storage_error)`).
- `noko-plugin-apple-mail` & `noko-plugin-apple-notifications`: existing suites pass plus read-only snapshot tests against `testdata/turso_compat/` SQLite 3 `DELETE` and uncheckpointed `WAL` fixtures asserting exact rows and zero byte mutation.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/plugins/web/store/src crates/plugins/web/cli/src crates/plugins/x/read/src crates/plugins/x/read/tests crates/plugins/apple/mail/src crates/plugins/apple/mail/tests crates/plugins/apple/notifications/src crates/plugins/apple/notifications/tests; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked -p noko-web -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets` -> exit `0`.
4. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader --all-targets -- -D warnings` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-plugin-web-store -p noko-plugin-web-cli -p noko-plugin-x-read -p noko-plugin-apple-mail -p noko-plugin-apple-notifications -p noko-web -p noko-x-reader -p noko-apple -p noko-apple-reader -p noko-instagram-reader -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-plugin-web-{store,cli}`, `noko-plugin-x-read`, and `noko-plugin-apple-{mail,notifications}` migrated to `noko_sqlitex::turso::*` with zero `rusqlite` references in `src/` and `tests/`.
- [ ] `x/read` multibyte JSONB boundary + single-file publication tests and Apple SQLite 3 snapshot tests pass.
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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-05`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): cited committed `turso_compat::features_and_gaps::json_jsonb_functions_and_digest_byte_length_boundaries` probe and committed `testdata/turso_compat/` Apple fixtures, and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-05`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-04-knowledge-search-stores"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
