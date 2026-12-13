# Implementation Plan: D41-07 `noko-bot`, `noko-orchestrator`, `noko-mesh`, and Service `src/` Callers Turso Migration

- **Plan ID**: `d41-07-bot-orchestrator-mesh`
- **Status**: `Ready`
- **Wave**: `3`
- **Depends On**: `["d41-06-tasks-store-and-snapshot"]`
- **Created**: `2026-12-13`
- **Last Updated**: `2026-12-14`
- **Design References**:
  - `design-docs/specs/design-turso-storage.md` (§3 rows 1–2, 6, 11, 15, 17, 19; §4.1, §4.3; §5.5; §6.1 boundary #4; §6.2 Wave 3; §6.3; §7)
  - `design-docs/specs/decisions.md` (`D41`)
- **Related Plans**:
  - **Depends On**: `d41-03-session-core-cluster.md`, `d41-04-knowledge-search-stores.md`
  - **Parallel Siblings (Wave 3)**: `d41-06-tasks-store-and-snapshot.md`, `d41-08-webhooky-plugin-and-harness.md`
  - **Next**: `d41-09-promote-facade-and-remove-sqlite.md`, `d41-10b-clean-imports-services-plugins.md`, `d41-10c-clean-imports-root-and-harness.md`
- **Write Paths**:
  - `crates/services/noko-bot/src`
  - `crates/services/noko-bot/tests`
  - `crates/services/noko-orchestrator/src`
  - `crates/services/noko-orchestrator/tests`
  - `crates/services/noko-mesh/src`
  - `crates/services/noko-mesh/tests`
  - `src/commands/mesh.rs`
  - `src/commands/send.rs`
  - `src/commands/tui/busy_turn_test.rs`
  - `src/composition/bots.rs`
  - `src/composition/drones/readonly_host.rs`
  - `src/composition/mesh.rs`
  - `src/composition/mesh/helpers.rs`
  - `src/composition/serve.rs`
  - `src/composition/serve/acp_registry.rs`
  - `src/composition/serve/control.rs`
  - `src/composition/serve/control_tests.rs`
  - `src/composition/serve/control_transport_tests.rs`
  - `tests/bot_host.rs`
  - `tests/cli_drone.rs`
  - `tests/cli_mesh.rs`
  - `tests/cli_send.rs`
  - `tests/mesh_composition_wiring.rs`
  - `tests/mesh_e2e.rs`
  - `tests/send_escalation.rs`
  - `target`
  - `impl-plans/active/d41-07-bot-orchestrator-mesh.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `["target"]`

## 1. Intent & Repository Context

`noko-bot`, `noko-orchestrator`, and `noko-mesh` share `Database` handles across their public openers (`noko_bot::schema::open`, `noko_orchestrator::db::open`, `noko_mesh::db::open`, `noko_mesh::scheduler::MeshScheduler`), consumed by each other and by 11 root `noko` (`src/`) command/composition modules. In addition:
- `crates/services/noko-orchestrator/src/host.rs:95–113` (`BotHostLease::try_acquire`) uses `ATTACH DATABASE ?1 AS botdb` under `bot/host.lock` (`experimental_attach`, probe-verified by `turso_compat::scrub_and_attach::attach_host_lease_rollback_and_split_crash_recovery`).
- `crates/services/noko-orchestrator/tests/approval.rs:406` (`policy_insert_and_lookup_hold_one_write_transaction`) currently uses a SQLite-only `INSTEAD OF INSERT` view trigger + `pause_lookup` custom scalar function, which must move into a `#[cfg(test)]` unit test inside `crates/services/noko-orchestrator/src/approval.rs` sharing a private `#[cfg(test)]` synchronization barrier (`D41-APPROVAL-TEST`).
- Migration hash-pin tests exist in `noko-bot/src/schema.rs`, `noko-orchestrator/src/db.rs`, and `noko-mesh/src/db.rs`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any `Cargo.toml` or `Cargo.lock` (Wave 3 runs in parallel with `--locked`; `d41-09` removes `rusqlite`).
- Do NOT enable `enable_attach` anywhere outside `crates/services/noko-orchestrator/src/host.rs` (`BotHostLease::try_acquire` under `host.lock`).
- Do NOT use a `thread::sleep` in place of a deterministic barrier in `policy_insert_and_lookup_hold_one_write_transaction`, and do NOT weaken the competing writer `Busy` or `ApprovalDecision::AutoIssued` assertions.
- Do NOT touch `src/composition/instances/tui_snapshot.rs` or `tests/serve_autonomy_e2e.rs` (owned by `d41-06`).
- **File-size guardrail**: `delegate_main.rs` (998), `delegation.rs` (982), `src/composition/mesh.rs` (978), `monitor.rs` (976), `merge_git.rs` (974), `delegate_sub_support/mod.rs` (958), and `node_loopback.rs` (935) are near `1000` lines; split into submodules (using authorized `src/composition/mesh/helpers.rs` for `src/composition/mesh.rs`) if edits approach `1000` lines so `noko-archtest` Rule 7 (`>= 1000` lines) never trips.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `crates/services/noko-bot/src/schema.rs`, `crates/services/noko-orchestrator/src/{db.rs,host.rs,approval.rs}`, `crates/services/noko-mesh/src/{db.rs,scheduler.rs}`, and `crates/foundation/noko-sqlitex/tests/turso_compat/scrub_and_attach.rs:attach_host_lease_rollback_and_split_crash_recovery`.

### 3.1 `crates/services/noko-bot`
- Migrate `src/{activity,epochs,jobs,memory,requests,schema,store,suggestions}.rs` and `tests/*` onto `noko_sqlitex::turso::*` (`multiprocess_wal = true`, `nofollow = true`).
- `noko_bot::schema::open` returns `Result<noko_sqlitex::turso::Database, OpenError>`.
- Preserve `noko-bot/tests/cross_process.rs` multi-process contention assertions and migration hash pins.

### 3.2 `crates/services/noko-orchestrator`
- Migrate `src/{approval,control,db,distill,host,host/direct_task_dispatch,inbox,output_ref,research/thread,state}.rs` and `tests/*` onto `noko_sqlitex::turso::*`.
- `src/host.rs` (`BotHostLease::try_acquire`, `D41-ATTACH-RECOVERY`):
  - Open `orchestrator.sqlite` with `SqliteOptions { enable_attach: true, multiprocess_wal: true, nofollow: true, .. }` + `PRAGMA synchronous = FULL` strictly inside `try_acquire` while holding `bot/host.lock`; keep `ATTACH DATABASE ?1 AS botdb` + `BEGIN IMMEDIATE` (updating `botdb.bot_session_epochs`, `inbox`, `bot_host_lease`) + `DETACH DATABASE botdb`.
  - Keep `HostError` mapped from `SqlitexError` (removing `rusqlite::Error`).
- `src/db.rs`: update `migrate_approval_grants` error annotation (`rusqlite::Error` -> `SqlitexError`) and update its pinned FNV hash in `migration_history_has_pinned_hashes` while keeping all 15 migrations hash-pinned.
- `src/approval.rs` & `tests/approval.rs` (`D41-APPROVAL-TEST`):
  - Remove the SQLite-only `INSTEAD OF` view + `pause_lookup` test `policy_insert_and_lookup_hold_one_write_transaction` from `tests/approval.rs`.
  - Add a private `#[cfg(test)]` synchronization barrier hook in `src/approval.rs` strictly between `INSERT OR IGNORE INTO approval_tokens` (`src/approval.rs:190`) and `SELECT grant_id, revoked FROM approval_tokens` (`src/approval.rs:194`) inside the `BEGIN IMMEDIATE` transaction.
  - Add `#[cfg(test)] mod tests` in `src/approval.rs` containing `fn policy_insert_and_lookup_hold_one_write_transaction()` that pauses at the barrier, verifies an independent connection's `UPDATE approval_tokens` fails with `Busy`, releases the barrier, and verifies `ApprovalAuthority::evaluate` returns `ApprovalDecision::AutoIssued`.

### 3.3 `crates/services/noko-mesh`
- Migrate `src/{bundle,db,delegate_main,delegate_main_health,delegate_sub,delegate_sub/*,outbox,scheduler,telemetry}.rs` and `tests/*` onto `noko_sqlitex::turso::*` (`multiprocess_wal = true`, `nofollow = true`).
- `src/scheduler.rs`: migrate `MeshScheduler::{open,new,reserve,release}` from `rusqlite::Connection` / `rusqlite::Result` to `noko_sqlitex::turso::Database` / `SqlitexError`.

### 3.4 Root `noko` (`src/` & `tests/`) Callers
- Update the 11 owned `src/` files (`src/commands/{send,mesh}.rs`, `src/commands/tui/busy_turn_test.rs`, `src/composition/{bots,mesh,serve}.rs`, `src/composition/serve/{acp_registry,control,control_tests,control_transport_tests}.rs`, `src/composition/drones/readonly_host.rs`) and the 7 owned root integration tests (`tests/bot_host.rs`, `tests/cli_send.rs`, `tests/cli_mesh.rs`, `tests/cli_drone.rs`, `tests/send_escalation.rs`, `tests/mesh_composition_wiring.rs`, `tests/mesh_e2e.rs`) so all `noko_bot::schema::open`, `noko_orchestrator::db::open`, `noko_mesh::db::open`, `MeshScheduler`, and `.connection()` calls compile and pass cleanly on `noko_sqlitex::turso::*`.

## 4. Key Pitfalls & What Not To Do

- Do NOT leave `policy_insert_and_lookup_hold_one_write_transaction` in `tests/approval.rs` calling a `#[cfg(test)]` library hook — integration tests link the non-test library build! Put both the private barrier and the test inside `src/approval.rs`.
- Do NOT disable `migration_history_has_pinned_hashes` in `src/db.rs`; update ONLY the changed hash pin for `migrate_approval_grants`.
- Do NOT let `delegate_main.rs` (998), `delegation.rs` (982), `monitor.rs` (976), or `merge_git.rs` (974) reach `>= 1000` lines.

## 5. Test Cases

- `noko-orchestrator`:
  - `policy_insert_and_lookup_hold_one_write_transaction` (in `src/approval.rs` unit tests) -> competing `UPDATE approval_tokens` gets `Busy` inside the barrier window and `evaluate` returns `ApprovalDecision::AutoIssued`.
  - `tests/host.rs`: `failed_lease_insert_rolls_back_epoch_and_claim_recovery` (`RAISE(FAIL)` trigger rolls back both DBs), pre-commit `SIGABRT` rolls back both DBs, and WAL-order mid-commit crash restart recovery leaves single open epoch + `inbox = 'pending'` + new host lease + `integrity_check = ok` on both DBs.
- `noko-bot`: `cross_process` multi-process contention and all store/epoch/activity/memory tests pass on Turso.
- `noko-mesh`: all `delegate_main`, `delegate_sub`, `outbox`, `scheduler`, `telemetry`, and `node_loopback` tests pass on Turso.

## 6. Verification Commands

**Authoritative wrapper policy**: Execute every Cargo command below verbatim with `--offline --locked`, `env RUSTC_WRAPPER=` (`sccache` disabled); do NOT override `CARGO_TARGET_DIR`, `CARGO_HOME`, or Cargo's shared `build_directory` (Cargo and nextest may write anywhere under the authorized `target` directory, including `target/tmp`, in this serial wave).

Run in the foreground with symlink-free `REAL_TMP="$(cd -P -- "${TMPDIR:-/tmp}" && pwd -P)"`:

1. `sh -c 'rg -ni "rusqlite" crates/services/noko-bot/src crates/services/noko-bot/tests crates/services/noko-orchestrator/src crates/services/noko-orchestrator/tests crates/services/noko-mesh/src crates/services/noko-mesh/tests tests/bot_host.rs tests/cli_send.rs tests/cli_mesh.rs tests/cli_drone.rs tests/send_escalation.rs tests/mesh_composition_wiring.rs tests/mesh_e2e.rs; rc=$?; [ "$rc" -eq 1 ]'` -> exit `0` (zero matches).
2. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo check --offline --locked -p noko -p noko-bot -p noko-orchestrator -p noko-mesh -p noko-app-core -p noko-tui --all-targets` -> exit `0`.
3. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-orchestrator -E 'test(policy_insert_and_lookup_hold_one_write_transaction)'` -> exit `0`.
4. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko-bot -p noko-orchestrator -p noko-mesh` -> exit `0`.
5. `TMPDIR="$REAL_TMP" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline --locked -p noko -E 'test(bot_host) | test(cli_send) | test(cli_mesh) | test(cli_drone) | test(send_escalation) | test(mesh_composition_wiring) | test(mesh_e2e)'` -> exit `0`.
6. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo clippy --offline --locked -p noko -p noko-bot -p noko-orchestrator -p noko-mesh --all-targets -- -D warnings` -> exit `0`.
7. `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo fmt -p noko -p noko-bot -p noko-orchestrator -p noko-mesh -- --check` -> exit `0`.

## 7. Completion Criteria

- [ ] `noko-bot`, `noko-orchestrator`, `noko-mesh`, all 11 owned `src/` callers, and all 7 owned root `tests/` integration suites migrated onto `noko_sqlitex::turso::*`.
- [ ] `policy_insert_and_lookup_hold_one_write_transaction` runs in `src/approval.rs` with deterministic barrier, proving `Busy` and `AutoIssued`.
- [ ] `BotHostLease::try_acquire` trigger-rollback, pre-commit abort, and restart-recovery tests pass with `enable_attach` scoped strictly to `host.rs`.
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

- 2026-12-13: Plan authored and amended (round 1 `target/d41-07`, round 2 `env RUSTC_WRAPPER=`) during Run 1.
- 2026-12-14: Revised for Run 2 against accepted `design-docs/specs/design-turso-storage.md` (commit `543569e9457caa3c910bba7daec12768e380e5c3`): cited committed probe `turso_compat::scrub_and_attach::attach_host_lease_rollback_and_split_crash_recovery` and added `--offline` flags to all `--locked` Cargo verification commands.
- 2026-12-14 (blocked-wave-scope-or-contract, round 1): Removed `CARGO_TARGET_DIR=target/d41-07`, authorized default Cargo output artifactRoots (`target/debug`, `target/nextest`, `target/CACHEDIR.TAG`), and serialized `dependsOn` (`["d41-06-tasks-store-and-snapshot"]`) to resolve Step 6 build-output conflict.

- 2026-12-14 (architect, outside the workflow amendment budget): Every wave blocked because Cargo and nextest write outside the narrow artifact roots (for example `target/tmp` for integration tests). Replaced the `target/debug`, `target/nextest`, `target/CACHEDIR.TAG` artifact roots and write paths with the whole `target` directory for all D41 plans. Build output under `target/` is regenerable and is never committed. The 30-test compatibility probe suite (`cargo nextest run --offline -p noko-sqlitex --test turso_compat`) passed when the architect ran it.
