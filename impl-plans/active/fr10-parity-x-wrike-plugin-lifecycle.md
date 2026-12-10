# Final Review 1.0: Parity, X, Wrike, Plugin Lifecycle, and Standalone CLI Parity Implementation Plan

**Status**: Ready
**Plan ID**: `fr10-parity-x-wrike-plugin-lifecycle`
**Wave**: 1
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§2.1 `CR-02`, `CR-04`, `CR-06`, `CR-09`; §3.4 `FR-23(b)(c)`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Fix four carried residual items (`CR-02`, `CR-04`, `CR-06` service side, `CR-09`) and standalone plugin CLI help/`-V` parity (`FR-23(b)(c)`):
1. **`CR-02` (`noko-parity`)**: Separate `EgressRecorder` initial request-line deadline (`2s` looped on `200ms` socket polls so `Drop` stays `<= 200ms`) from single-shot `200ms` timeout, add `start_with_read_ready` readiness synchronization, and update `egress_accepted_stream_blocks_for_a_late_request` to sleep `400ms` after server-side read readiness (deterministic red at `200ms`, green at `2s`) plus `< 1s` idle-drop test.
2. **`CR-04` (`noko-plugin-x-read`)**: Add `MAX_CONSECUTIVE_FAILURES = 5` consecutive reconnect failure cap after initial `2xx` (reset on `2xx`) and add a 5s wall-clock guard on `silent_server_hits_header_timeout`.
3. **`CR-06` service side (`noko-plugin`)**: Return `UninstallOutcome { record, suppression_warning }` from `uninstall_with_outcome` / `uninstall_and_purge_with_outcome` while preserving `uninstall` / `uninstall_and_purge`, and assert `suppression_warning` in `catalog_install_contract.rs`.
4. **`CR-09` (`noko-plugin-wrike-core`)**: Fix release-build `unused_mut` warning at `executor.rs:201` without `#[allow(...)]` while preserving debug `test_origin` route rewriting; capture red (`EXIT_STATUS=101`) and green (`EXIT_STATUS=0`) logs from `cargo rustc --release --locked --offline -p noko-plugin-wrike-core -- -D unused-mut`.
5. **`FR-23(b)(c)`**: Fix `bins/noko-x-reader` shadowed subcommand help (`stream --help`) and add `-V` flag parity across `x/cli`, `webhooky/cli`, `noko-instagram-writer`, and `noko-tiktok-business-reader`.

### Non-Goals & Guardrails
- Do NOT edit `src/commands/plugin.rs` or `tests/cli_plugin_acquire.rs` (owned by Wave 3 `fr10-cli-commands-specialist-tui`), `crates/plugins/wrike/core/src/auth/file_store.rs` (Wave 2 `fr10-plugins-network-and-bounds`), `crates/plugins/resend/**` (Wave 2), or `crates/plugins/apple/**` (Wave 1 `fr10-plugins-apple`).
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `testdata/parity/**`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, or `impl-plans/records/p7-decisions.md`.
- Keep every touched `.rs` file `< 1000` lines (`executor.rs` is 912 lines — keep edit minimal). Zero `std::env` in library crates.

## 2. Ownership and Dependencies

- **Depends On**: None (Wave 1)
- **Dependents**: `fr10-plugins-network-and-bounds`, `fr10-cli-commands-specialist-tui`
- **Write Paths**:
  - `impl-plans/active/fr10-parity-x-wrike-plugin-lifecycle.md`
  - `crates/tooling/noko-parity/src/mocks/egress_recorder.rs`
  - `crates/tooling/noko-parity/tests/mocks.rs`
  - `crates/plugins/x/read/src/stream.rs`
  - `crates/plugins/x/read/tests/stream.rs`
  - `crates/plugins/wrike/core/src/executor.rs`
  - `crates/services/noko-plugin/src/lifecycle.rs`
  - `crates/services/noko-plugin/src/lifecycle/installed.rs`
  - `crates/services/noko-plugin/tests/catalog_install_contract.rs`
  - `bins/noko-x-reader/src/main.rs`
  - `crates/plugins/x/cli/src/lib.rs`
  - `crates/plugins/webhooky/cli/src/lib.rs`
  - `bins/noko-instagram-writer/src/main.rs`
  - `bins/noko-tiktok-business-reader/src/main.rs`
  - `target/parity-mock-tests`
- **Artifact Roots**: `target/parity-mock-tests`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `CR-02` | `noko-parity/src/mocks/egress_recorder.rs`, `tests/mocks.rs` | NOT_STARTED |
| T2 | `CR-04` | `x/read/src/stream.rs`, `tests/stream.rs` | NOT_STARTED |
| T3 | `CR-06` (service) | `noko-plugin/src/lifecycle.rs`, `lifecycle/installed.rs`, `tests/catalog_install_contract.rs` | NOT_STARTED |
| T4 | `CR-09` | `wrike/core/src/executor.rs` | NOT_STARTED |
| T5 | `FR-23(b)(c)` | `bins/noko-x-reader/src/main.rs`, `x/cli/src/lib.rs`, `webhooky/cli/src/lib.rs`, `bins/noko-instagram-writer/src/main.rs`, `bins/noko-tiktok-business-reader/src/main.rs` | NOT_STARTED |

### T1: `EgressRecorder` Readiness-Synchronized Header Deadline (`CR-02`)
- **Target**: `crates/tooling/noko-parity/src/mocks/egress_recorder.rs:28-100`, `tests/mocks.rs:64-88`
- **Contract**:
```rust
impl EgressRecorder {
    pub fn start_with_read_ready(
        log_path: impl AsRef<Path>,
        on_read_ready: std::sync::mpsc::SyncSender<()>,
    ) -> io::Result<Self>;
}
```
- **Key points & pitfalls**:
  - Preserve `stream.set_nonblocking(false)` immediately after `listener.accept()` (`egress_recorder.rs:49`).
  - Keep `EgressRecorder::start(log_path)` unchanged (`on_read_ready = None`, `HEADER_READ_DEADLINE = Duration::from_secs(2)`).
  - Factor handler via `handle_with_deadline(client, log, stopping, header_deadline, on_read_ready)`: set `read_timeout = 200ms`, construct `BufReader`, fire `if let Some(tx) = on_read_ready { let _ = tx.try_send(()); }`, then loop `read_line` on `WouldBlock | TimedOut` while `!stopping.load(Ordering::Acquire)` and `Instant::now() < deadline`.
  - In `tests/mocks.rs::egress_accepted_stream_blocks_for_a_late_request`, use `start_with_read_ready`, wait on `ready_rx.recv_timeout(Duration::from_secs(2))`, sleep `400ms`, write `CONNECT`, and assert `HTTP/1.1 403`.
- **Tests**:
  - In-crate unit test in `egress_recorder.rs` calling `handle_with_deadline` at `200ms` (baseline deadline -> deterministically expires/fails) vs `2s` (repaired -> returns `HTTP/1.1 403`) using the same `ready_rx` + `400ms` post-readiness write.
  - `tests/mocks.rs::egress_accepted_stream_blocks_for_a_late_request` passes with `HTTP/1.1 403`.
  - Dedicated idle-drop test in `tests/mocks.rs`: open silent loopback connection, drop `EgressRecorder`, assert drop completes in `< 1s`.

### T2: X Stream Consecutive Failure Cap & Wall-Clock Guard (`CR-04`)
- **Target**: `crates/plugins/x/read/src/stream.rs:218-281`, `tests/stream.rs:237-304`
- **Contract**:
```rust
pub const MAX_CONSECUTIVE_FAILURES: u32 = 5;
// Builder method on stream config/client:
pub fn with_max_consecutive_failures(mut self, max: u32) -> Self; // clamped >= 1
```
- **Key points & pitfalls**:
  - Increment `consecutive_failures` on header timeout (`None`) or transport error (`Some(Err(_))`) after `received_response == true`; when `consecutive_failures >= self.max_consecutive_failures`, return `Err(StreamError::Transport)`.
  - Reset both `consecutive_failures = 0` and `attempt = 0` on receiving a `2xx` response (preserving `successful_responses_reset_the_reconnect_attempt_counter`).
  - Wrap `silent_server_hits_header_timeout` (`tests/stream.rs:238`) in `tokio::time::timeout(Duration::from_secs(5), ...)`.
- **Tests (`tests/stream.rs`)**:
  - Initial `200 OK` followed by `MAX_CONSECUTIVE_FAILURES` failed reconnects (refused/header timeout) -> returns `Err(StreamError::Transport)` rather than looping to `duration`.
  - Transient failure streak followed by `200 OK` -> resets `consecutive_failures` and `attempt`.
  - `silent_server_hits_header_timeout` completes under 5s wall-clock guard.

### T3: `PluginLifecycle` `UninstallOutcome` (`CR-06` Service Side)
- **Target**: `crates/services/noko-plugin/src/lifecycle.rs`, `lifecycle/installed.rs:164-210`, `tests/catalog_install_contract.rs:149-157`
- **Contract** (pinned for Wave 3 `fr10-cli-commands-specialist-tui`):
```rust
#[derive(Debug, Clone)]
pub struct UninstallOutcome {
    pub record: PluginRecord,
    pub suppression_warning: Option<String>,
}

impl PluginLifecycle {
    pub fn uninstall_with_outcome(&self, id: &PluginId) -> Result<UninstallOutcome, LifecycleError>;
    pub fn uninstall_and_purge_with_outcome(&self, id: &PluginId) -> Result<UninstallOutcome, LifecycleError>;
}
```
- **Key points & pitfalls**:
  - Re-export `UninstallOutcome` from `crates/services/noko-plugin/src/lifecycle.rs` (and `lib.rs` if `lifecycle::*` is re-exported).
  - Keep `uninstall` / `uninstall_and_purge` returning `Result<PluginRecord, LifecycleError>` by delegating to `*_with_outcome` and emitting `eprintln!("{warning}")` if `Some`.
  - In `remove_installed`, format the warning string (containing the plugin ID and `"auto-install suppression could not be recorded"`) and return it in `UninstallOutcome::suppression_warning` instead of printing directly inside `remove_installed`.
- **Tests (`tests/catalog_install_contract.rs`)**:
  - Update `suppression_failure_after_committed_uninstall_still_reports_success` to call `uninstall_with_outcome` and assert `outcome.suppression_warning` contains the plugin ID and `"auto-install suppression could not be recorded"`.

### T4: Wrike Executor Release `unused_mut` Fix (`CR-09`)
- **Target**: `crates/plugins/wrike/core/src/executor.rs:201-215`
- **Key points & pitfalls**:
  - Change closure parameter `|mut request|` to `|request|` and rebind `#[cfg(debug_assertions)] let mut request = request;` inside the closure. Do NOT use `#[allow(unused_mut)]`. Preserve `test_origin` route override in debug builds.
- **Red/green verification**:
  - Run `CARGO_TERM_QUIET=true mise exec -- cargo rustc --release --locked --offline -p noko-plugin-wrike-core -- -D unused-mut` BEFORE edit (save baseline `EXIT_STATUS=101` to `target/IMPL-07/evidence/FINAL-REVIEW/cr-09-baseline.log`) and AFTER edit (save `EXIT_STATUS=0` to `target/IMPL-07/evidence/FINAL-REVIEW/cr-09-repaired.log`), plus run debug unit tests covering `test_origin`.

### T5: `noko-x-reader` Help Precedence & Plugin `-V` Flag Parity (`FR-23(b)(c)`)
- **Target**: `bins/noko-x-reader/src/main.rs:33-62`, `crates/plugins/x/cli/src/lib.rs:48`, `crates/plugins/webhooky/cli/src/lib.rs:39`, `bins/noko-instagram-writer/src/main.rs:10`, `bins/noko-tiktok-business-reader/src/main.rs:29`
- **Key points & pitfalls**:
  - In `bins/noko-x-reader/src/main.rs`, handle `stream --help` / `stream -h` via `STREAM_HELP` before generic usage fallback, and do NOT treat arbitrary trailing `help` arguments as global help.
  - Accept `"-V"` alongside `"--version"` in all listed binaries/CLIs (returning the exact same version output and exit code `0`).
- **Tests**: Unit tests verifying `noko-x-reader stream --help` prints `STREAM_HELP`, trailing `help` is not misclassified, and `-V` matches `--version` across all updated CLIs.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-parity-x-wrike-plugin-lifecycle.log` (plus `cr-09-baseline.log` and `cr-09-repaired.log`):
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-parity -p noko-plugin-wrike-core --lib` -> must exit `0` (single `--lib` flag; excludes `wrike_live`).
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-parity --test mocks -p noko-plugin-x-read --test stream -p noko-plugin --test catalog_install_contract` -> must exit `0` (excludes `x/read` live targets).
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-plugin-x-cli -p noko-plugin-webhooky-cli -p noko-x-reader -p noko-instagram-writer -p noko-tiktok-business-reader` -> must exit `0` (executes all lib, bin, and offline integration tests including `webhooky-cli --test cli` and binary-only crates).
- `CARGO_TERM_QUIET=true mise exec -- cargo rustc --release --locked --offline -p noko-plugin-wrike-core -- -D unused-mut` -> baseline exits `101`, repaired exits `0`.
- `mise exec -- rustfmt --edition 2024 --check crates/tooling/noko-parity/src/mocks/egress_recorder.rs crates/tooling/noko-parity/tests/mocks.rs crates/plugins/x/read/src/stream.rs crates/plugins/x/read/tests/stream.rs crates/plugins/wrike/core/src/executor.rs crates/services/noko-plugin/src/lifecycle.rs crates/services/noko-plugin/src/lifecycle/installed.rs crates/services/noko-plugin/tests/catalog_install_contract.rs bins/noko-x-reader/src/main.rs crates/plugins/x/cli/src/lib.rs crates/plugins/webhooky/cli/src/lib.rs bins/noko-instagram-writer/src/main.rs bins/noko-tiktok-business-reader/src/main.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**:
  1. Authorized `target/parity-mock-tests` in both `writePaths` and `artifactRoots` so `crates/tooling/noko-parity/tests/mocks.rs` (`TestDir`) is explicitly covered for its ephemeral mock executables without tracking `target/` globally.
  2. Standard Cargo compiler outputs in gitignored `target/` (with `CARGO_TARGET_DIR` and `CARGO_BUILD_BUILD_DIR` left unset) and evidence/tmp files under `target/IMPL-07/` are shared runtime build/log outputs outside plan-tracked `writePaths`/`artifactRoots` and are explicitly authorized for all required `cargo nextest` and `cargo rustc` invocations.
  3. Split repeated `--lib` in verification into separate `--lib` and `--test` commands and added `--edition 2024` to standalone `rustfmt --check`.
- **Resume**: Implement T1–T5 with red/green regression tests (recording `cr-09-baseline.log` and `cr-09-repaired.log`) and execute all amended verification commands.

## 5. Completion Criteria

- [ ] `T1`..`T5` implemented with red-before/green-after regression tests (including recorded `cr-09-baseline.log` and `cr-09-repaired.log`).
- [ ] All touched `.rs` files `< 1000` lines; zero `std::env` in library crates.
- [ ] Focused `nextest`, release `-D unused-mut`, and `rustfmt --check` exit `0`.
- [ ] Progress log updated below.

## 6. Progress Log

- _Pending implementation._
