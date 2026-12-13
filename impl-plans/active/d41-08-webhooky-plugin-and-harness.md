# Implementation Plan: D41-08 Webhooky Plugin Verifier and Formal-Harness Replay Fixture Atomic Cutover

- **Plan ID**: `d41-08-webhooky-plugin-and-harness`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**: `["d41-03-session-core-cluster"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-13`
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
  - `target/d41-08`
  - `impl-plans/active/d41-08-webhooky-plugin-and-harness.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target/d41-08"]`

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

**Authoritative wrapper policy (Round 2)**: Execute every Cargo command below verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled); this explicit `workflowInput` and repository (`mise.toml:31-33`) requirement supersedes any generic Step 6 Fast Verification `sccache` default.

Run in the foreground with symlink-free `REAL_TMP`:

1. `rg -ni 'rusqlite' crates/plugins/webhooky/verify/src crates/plugins/webhooky/cli/src crates/tooling/noko-formal-harness/src/adapters/plugins_swa/webhooky_security.rs` -> exit `1` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-08 cargo check --locked -p noko-formal-harness -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky --all-targets` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-08 cargo nextest run --locked -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli` -> exit `0`.
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-08 cargo nextest run --locked -p noko-formal-harness -E 'test(webhooky)'` -> exit `0`.
5. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-08 cargo clippy --locked -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky -p noko-formal-harness --all-targets -- -D warnings` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= CARGO_TARGET_DIR=target/d41-08 cargo fmt -p noko-plugin-webhooky-verify -p noko-plugin-webhooky-cli -p noko-webhooky -p noko-formal-harness -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-plugin-webhooky-{verify,cli}`, `bins/noko-webhooky`, and `noko-formal-harness` `webhooky_security.rs` migrated atomically onto `noko_sqlitex::turso::*` (`multiprocess_wal: true`).
- [ ] All verification commands exit `0` and progress log is updated.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 1)

- **Blocker**: Wave 1 (`d41-01-foundation-sqlitex-turso`) stopped before generating Cargo verification outputs in repo-root `target/` because `artifactRoots` was empty while `cargo metadata` resolved `target_directory` to `<repo>/target` and `build_directory` to `/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`.
- **Decision**: Authorize the plan-disjoint directory `target/d41-08` in both `writePaths` and `artifactRoots` (`artifactRoots: ["target/d41-08"]`), and pass `CARGO_TARGET_DIR=target/d41-08` on every Cargo verification command in §6.
- **Invariants Preserved**: Verified via `mise exec -- env CARGO_TARGET_DIR=target/test-probe cargo metadata --no-deps --format-version 1` that setting `CARGO_TARGET_DIR` to a plan-local subdirectory under gitignored `target/` retains the configured shared `build_directory` (`/Users/taco/.builds/rust-targets/cb/20d80106f0f9f8`) and `CARGO_HOME` untouched, avoids Riela's live `target/TURSO/` logs, and preserves 100% disjoint `writePaths`/`artifactRoots` across parallel waves.

## Amendment 2026-12-13 (blocked-wave-scope-or-contract, round 2)

- **Blocker**: Wave 1 attempt 2 (`d41-01-foundation-sqlitex-turso`) stopped on a conflict between §6 (`env RUSTC_WRAPPER=`) and the generic Step 6 Fast Verification `sccache` default.
- **Decision**: Run all committed Cargo verification commands verbatim with **`env RUSTC_WRAPPER=`** (`sccache` disabled) and **`CARGO_TARGET_DIR=target/d41-08`** (do NOT enable `sccache`).
- **Rationale & Precedence**: Authoritative `workflowInput.constraints` and `workflowInput.verificationHint` explicitly require `mise exec -- env RUSTC_WRAPPER= cargo ...`, and `mise exec -- sccache --show-stats` resolves `Cache location` to `/Users/taco/gits/tacogips/noko/.mise/cache/sccache` outside this linked worktree. Per `mise.toml:31-33`, empty `RUSTC_WRAPPER=` is the sanctioned mechanism for sandboxed builds and explicitly supersedes the generic Fast Verification `sccache` default.

## Progress Log

- 2026-12-13: Plan authored from accepted `design-docs/specs/design-turso-storage.md` (`D41`).
- 2026-12-13: Revised per `D41-PLAN-03` to add `clippy` and `fmt --check` coverage for `-p noko-webhooky -p noko-formal-harness`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 1) to authorize plan-disjoint Cargo target artifact root `target/d41-08` and pass `CARGO_TARGET_DIR=target/d41-08` in §6 while preserving shared `build_directory` and `CARGO_HOME`.
- 2026-12-13: Amended (blocked-wave-scope-or-contract, round 2) to confirm all §6 Cargo commands run verbatim with `env RUSTC_WRAPPER=` (`sccache` disabled) and `CARGO_TARGET_DIR=target/d41-08`, superseding the generic Fast Verification `sccache` default.
