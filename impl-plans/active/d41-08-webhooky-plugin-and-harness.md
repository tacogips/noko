# Implementation Plan: D41-08 Webhooky Plugin Verifier and Formal-Harness Replay Fixture Atomic Cutover

- **Plan ID**: `d41-08-webhooky-plugin-and-harness`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**: `["d41-07-bot-orchestrator-mesh"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 1–2, 6, 8; §6.1 boundary #3; §6.2 Wave 4; §7)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-03-session-core-cluster.md`
  - **Parallel Siblings (Wave 3)**: `d41-06-tasks-store-and-snapshot.md`, `d41-07-bot-orchestrator-mesh.md`
  - **Next**: `d41-09-promote-facade-and-remove-sqlite.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
- **Write Paths**:
  - `crates/plugins/webhooky/verify/src`
  - `crates/plugins/webhooky/cli/src`
  - `bins/noko-webhooky/src`
  - `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs`
  - `target`
  - `impl-plans/active/d41-08-webhooky-plugin-and-harness.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

`crates/plugins/webhooky/verify` persists inbound webhook replay protection in `replay.sqlite` via `noko-sqlitex`, while `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs` (lines `340`, `461`, `477`, `527`) seeds, invokes `noko_plugin_webhooky_verify::verify_and_record`, and rereads THAT SAME LIVE `replay.sqlite` file to verify replay decisions and pruning against the Lean 4 oracle.

In Wave 2 (`d41-03`), `webhooky_security.rs` was temporarily kept on legacy SQLite `noko_sqlitex::Database` so `replay.sqlite` remained SQLite-on-SQLite. This plan cuts over `noko-plugin-webhooky-verify`, `noko-plugin-webhooky-cli`, `bins/noko-webhooky`, AND `webhooky_security.rs` atomically onto `noko_sqlitex::turso::*` (`multiprocess_wal = true`) so `replay.sqlite` transitions directly from SQLite-on-SQLite to Turso-on-Turso.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml` or `Cargo.lock` (Wave 3 runs in parallel with `--locked`; `d41-01` already added `noko-sqlitex` to `noko-formal-harness/Cargo.toml`, and `d41-09` removes `rusqlite`).
- Do NOT remove or weaken replay detection, expiry pruning, or capacity-saturation checks in `verify_and_record` or `webhooky_security.rs`.
- Do NOT touch any file in `noko-formal-harness` other than `src/adapters/plugins_swa/webhooky_security.rs`.
- Keep every touched Rust file strictly `< 1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/plugins/webhooky/verify/src/lib.rs`, `crates/plugins/webhooky/cli/src/lib.rs`, `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs:replay_store`.

### 3.1 `crates/plugins/webhooky/{verify,cli}` & `bins/noko-webhooky`
- `crates/plugins/webhooky/verify/src/lib.rs`: migrate `verify_and_record` and replay table transactions from `rusqlite::*` and legacy `noko_sqlitex::*` onto `noko_sqlitex::turso::*` (`multiprocess_wal: true`, `nofollow: true`, `require_jsonb: false`). Preserve all `VerifyError` variants (`InvalidMessageFraming`, `TimestampOutOfSkew`, `InvalidSignature`, `InvalidRetention`, `ReplayDetected`, `ReplayCacheSaturated`).
- `crates/plugins/webhooky/cli/src/lib.rs` and `bins/noko-webhooky/src/*`: drop any `rusqlite::*` imports and verify compatibility with `verify_and_record`.

### 3.2 `crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs`
- Replace the temporary legacy SQLite `noko_sqlitex::Database::open` in `replay_store` (line `340`) and helper signature `prune_probe(v, &db, ...)` (line `527`) with `noko_sqlitex::turso::Database::open(&path, OpenMode::ReadWriteCreate, &SqliteOptions { multiprocess_wal: true, nofollow: true, require_jsonb: false, ..Default::default() }, CancellationToken::new())`.
- Keep exact seeding (`CREATE TABLE replay ...`, `INSERT INTO replay ...`), `UPDATE replay SET replay_id = ?1 WHERE replay_id = ?2`, `verify_and_record(...)`, and post-verify readback (`SELECT source_id, replay_id, expires_at FROM replay ORDER BY source_id, replay_id`) so both `replay_store` and `prune_probe` observe Turso-on-Turso state through the production verifier.

## 4. Key Pitfalls & What Not To Do

- Do NOT open `replay.sqlite` in `webhooky_security.rs` with `multiprocess_wal: false` — both `db` (held open across `verify_and_record` in `replay_store`) and `verify_and_record` open the same file concurrently, so BOTH MUST use `multiprocess_wal: true`!
- Do NOT leave any `rusqlite` imports in `crates/plugins/webhooky/{verify,cli}/src` or `webhooky_security.rs`.

## 5. Test Cases

- `noko-plugin-webhooky-verify` & `noko-plugin-webhooky-cli`: all existing signature, replay detection, expiry pruning, and saturation tests pass on Turso.
- `noko-formal-harness`: Webhooky security adapter tests (`webhooky_security`) pass verifying replay decisions, pruning, and post-call table readback on the same live Turso file.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/plugins/webhooky/verify/src crates/plugins/webhooky/cli/src crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked -p noko-formal-harness -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky --all-targets` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli` -> exit `0`.
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-formal-harness -E 'test(webhooky)'` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky -p noko-formal-harness --all-targets -- -D warnings` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky -p noko-formal-harness -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-plugin-webhooky-{verify,cli}`, `bins/noko-webhooky`, and `noko-formal-harness` `webhooky_security.rs` migrated atomically onto `noko_sqlitex::turso::*` (`multiprocess_wal: true`).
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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-08`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-08`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-07-bot-orchestrator-mesh"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
