# Final Review 1.0: CLI Commands, Specialist, Plugin CLI, and TUI Implementation Plan

**Status**: In Progress
**Plan ID**: `fr10-cli-commands-specialist-tui`
**Wave**: 3
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§2.1 `CR-03`, `CR-05`, `CR-06`, `CR-08`; §3.2 `FR-07`, `FR-09`; §3.3 `FR-20`; §3.4 `FR-23(a)`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Fix all remaining CLI, specialist, plugin-command, and TUI defects in the root `noko` binary and `noko-tui` (serialized cleanly after Wave 2 `fr10-cli-serve-and-auth` so root `src/` has a single writer per wave):
1. **`CR-03` & `FR-07` (`src/commands/work/specialist/*`)**: Classify `ShutdownProof::NeverStarted` spawn/config failures as `RemoteError::Permanent` and pre-spawn `Cancelled` as `RemoteError::Retryable(None)` in `tracker.rs`; change `serve.rs:371` from `INNER JOIN` to `LEFT JOIN` so cancelled queued tasks finalize; select `cancel.cancelled()` only on `tick.tick()` in `serve.rs:444-458` and thread `CancellationToken` through `execution.rs` and `transport/http.rs`.
2. **`CR-05` (`src/commands/maintenance/gc.rs`)**: Format `noko gc --output text` `results`, `messages`, and `logs` as human-readable plain text with `state=...` and zero `{...}` JSON syntax (leaving `--output json` unchanged).
3. **`CR-06` CLI & `FR-09` (`src/commands/plugin*.rs`)**: Call `uninstall_with_outcome` in `src/commands/plugin.rs:716-718` and emit suppression warnings to stderr; skip project-config/project-store checks in `plugin/config.rs` when canonical `work == canonical ctx.home`; resolve official trust root in `plugin/action.rs:69-73` via the shared helper used by `exec.rs`/`acquire.rs`.
4. **`CR-08` & `FR-20(e)` (`src/cli/mod.rs`)**: Handle `noko --version` and `noko -V` (exit `0` matching `noko version`; exit `2` on extra args) and route `mesh serve` through `signals::run_serve` so graceful SIGINT/SIGTERM returns exit `0`.
5. **`FR-20(a)(b)(c)(d)(f)` & `FR-23(a)`**:
   - Derive `operator.token` dir from `socket.parent()` in `tui.rs` and propagate `CancellationToken` into `noko_tui::app::run_terminal` / `App::run` so SIGTERM restores terminal state.
   - Honor `args.timeout_ms` (or `None` governed by `cancel`) and reject remaining local-only flags in `src/commands/run/remote.rs`.
   - Make `instances::client::request` async using `tokio::net::UnixStream` + `tokio::select!` on `cancel.cancelled()`.
   - Align `src/commands/sandbox/run.rs` USAGE to `[--env NAME]...` and reject `--env` values containing `=` with exit `2`.
   - Ensure `ctx.app_root` exists via `ensure_private_dir(..., &PrivateDirOptions::platform_defaults())` before `canonicalize()` in `src/composition/apple.rs:122-125`.

### Non-Goals & Guardrails
- HOME safety: EVERY test invoking `noko` MUST use temporary `HOME` and `NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/`.
- Keep `noko version` behavior unchanged (preserve recorded parity dispositions without touching `testdata/parity/**`).
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- Keep every touched `.rs` file strictly `< 1000` lines (`src/commands/plugin.rs` is 803 lines, `src/commands/tui.rs` is 754 lines — keep edits minimal). Comply with D12 user-facing terminology rules (`noko-archtest`).

## 2. Ownership and Dependencies

- **Depends On**: `fr10-cli-serve-and-auth`, `fr10-foundation-procrun-acp-gitexec`, `fr10-parity-x-wrike-plugin-lifecycle`
- **Dependents**: `fr10-final-review-evidence`
- **Write Paths**:
  - `impl-plans/active/fr10-cli-commands-specialist-tui.md`
  - `src/commands/work/specialist/tracker.rs`
  - `src/commands/work/specialist/serve.rs`
  - `src/commands/work/specialist/serve/tests.rs`
  - `src/commands/work/specialist/execution.rs`
  - `src/commands/work/specialist/transport/http.rs`
  - `src/commands/work/specialist/transport/loopback_tests.rs`
  - `src/commands/maintenance/gc.rs`
  - `src/commands/plugin.rs`
  - `src/commands/plugin/config.rs`
  - `src/commands/plugin/action.rs`
  - `src/cli/mod.rs`
  - `src/commands/tui.rs`
  - `crates/tui/noko-tui/src/app.rs`
  - `crates/tui/noko-tui/tests/busy_turn_control.rs`
  - `src/commands/run/remote.rs`
  - `src/commands/services/instance.rs`
  - `src/composition/instances/client.rs`
  - `src/commands/sandbox/run.rs`
  - `src/composition/apple.rs`
  - `tests/cli_specialist_serve.rs`
  - `tests/cli_specialist_tracker.rs`
  - `tests/cli_maintenance.rs`
  - `tests/cli_plugin_acquire.rs`
  - `tests/cli_plugin.rs`
  - `tests/cli_help.rs`
  - `tests/cli_mesh.rs`
  - `tests/cli_run_remote.rs`
  - `tests/cli_instance.rs`
  - `tests/cli_sandbox_run.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `CR-03`, `FR-07` | `src/commands/work/specialist/{tracker,serve,execution,transport/http}.rs`, `tests/cli_specialist_*.rs` | IMPLEMENTED; VERIFIED |
| T2 | `CR-05` | `src/commands/maintenance/gc.rs`, `tests/cli_maintenance.rs` | IMPLEMENTED; VERIFIED |
| T3 | `CR-06` CLI, `FR-09` | `src/commands/plugin.rs`, `plugin/{config,action}.rs`, `tests/cli_plugin*.rs` | IMPLEMENTED; VERIFIED |
| T4 | `CR-08`, `FR-20(e)` | `src/cli/mod.rs`, `tests/cli_help.rs`, `tests/cli_mesh.rs` | IMPLEMENTED; VERIFIED |
| T5 | `FR-20(a)(b)` | `src/commands/tui.rs`, `crates/tui/noko-tui/src/app.rs`, `tests/busy_turn_control.rs` | IMPLEMENTED; VERIFIED |
| T6 | `FR-20(c)(d)(f)` | `src/commands/run/remote.rs`, `src/commands/services/instance.rs`, `src/composition/instances/client.rs`, `src/commands/sandbox/run.rs`, `tests/cli_{run_remote,instance,sandbox_run}.rs` | IMPLEMENTED; VERIFIED |
| T7 | `FR-23(a)` | `src/composition/apple.rs` | IMPLEMENTED; VERIFIED |

### T1: Specialist Spawn-Before-Start Classification & Graceful Shutdown/Cancel (`CR-03`, `FR-07`)
- **Target**: `src/commands/work/specialist/{tracker,serve,execution,transport/http}.rs`, `serve/tests.rs`, `transport/loopback_tests.rs`, `tests/cli_specialist_{serve,tracker}.rs`
- **Key points & pitfalls**:
  - In `Tracker::query` (`tracker.rs:64-67`), call `SystemProcessRunner.run_with_shutdown(spec, self.cancel.clone()).await`. When `report.shutdown == ShutdownProof::NeverStarted`: map `InvalidCommand | Launch | Unsupported` -> `RemoteError::Permanent`, and `Cancelled` -> `RemoteError::Retryable(None)`. Every post-start failure (`ConfirmedStopped | Unverified`), nonzero exit, signal, truncation, invalid JSON, or GraphQL `errors` stays `RemoteError::Uncertain`.
  - In `serve.rs:371`, change `INNER JOIN specialist_dispatches d ON d.task_id=t.task_id` to `LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.state='cancel_requested' AND (d.state IS NULL OR d.state='prepared')`.
  - In `serve.rs:444-458`, `tokio::select!` on `cancel.cancelled()` ONLY while awaiting `tick.tick()`, letting in-flight `intake()`, `execute()`, and `deliver()` observe `cancel` and complete deterministic cleanup. Thread `CancellationToken` through `SpecialistRunner::run` / `run_dispatch` (`execution.rs`) and `HttpxTransport` (`transport/http.rs:69`).
- **Tests**:
  - Non-executable `noko-wrike-writer` file -> `RemoteError::Permanent` without entering `uncertain`; pre-cancelled token -> `RemoteError::Retryable(None)`.
  - Cancel queued task with no dispatch row + `specialist serve --once` -> task transitions to `cancelled`.
  - Cancel `specialist serve` while slow tracker subprocess runs -> subprocess exits cleanly (not orphaned) and outbox row finalizes cleanly rather than staying `delivering`.

### T2: `noko gc --output text` Human-Readable Summary (`CR-05`)
- **Target**: `src/commands/maintenance/gc.rs:261-281`, `tests/cli_maintenance.rs:841-858`
- **Key points & pitfalls**:
  - Format `results` and `messages` using explicit fields (`state`, `selectedFamilies`, `deletedFamilies`, `protectedFamilies`, `beforeBytes`, `remainingBytes`, `capAchieved`, plus optional `pendingCleanup`/`executionLocked` when non-zero) and `logs` (`state`, `selected`, `removed`, `beforeBytes`, `remainingBytes`, `capAchieved`).
  - Zero `{` or `}` JSON object syntax anywhere in `--output text`. Leave `--output json` identical.
- **Tests (`tests/cli_maintenance.rs`)**:
  - Update `gc_output_text_prints_a_human_summary` asserting `results:`, `messages:`, `logs:` lines contain `state=` and no `{` or `}`.

### T3: Plugin Uninstall Warning, `$HOME` CWD Fix, and `plugin action` Official Trust (`CR-06` CLI, `FR-09`)
- **Target**: `src/commands/plugin.rs:716-718`, `src/commands/plugin/config.rs:168-178, 310-321`, `src/commands/plugin/action.rs:69-73`, `tests/cli_plugin_acquire.rs`, `tests/cli_plugin.rs`
- **Key points & pitfalls**:
  - Call `uninstall_with_outcome` / `uninstall_and_purge_with_outcome` in `src/commands/plugin.rs:716-718` and emit `eprintln!("{warning}")` when `Some`.
  - Skip project-config and project-store checks in `config.rs` whenever `work.canonicalize().ok() == ctx.home.canonicalize().ok()` (still rejecting distinct project directories).
  - Resolve `CatalogTrust` in `plugin/action.rs:69-73` via the shared official-trust helper used by `exec.rs:123-133` and `acquire.rs:62-72`.
- **Tests (`tests/cli_plugin_acquire.rs`, `tests/cli_plugin.rs`)**:
  - Corrupted `auto-install-suppressed.json`: `noko plugin uninstall <id>` exits `0` and writes warning to stderr.
  - `cwd == HOME`: `noko plugin download <id>` and `noko plugin config set-egress` succeed (distinct project dir still rejected).
  - `noko plugin action` auto-install resolves official trust root when `registry_id == OFFICIAL_REGISTRY_ID` and `keys` is empty.

### T4: `noko --version` / `-V` & `noko mesh serve` Signal Exit (`CR-08`, `FR-20(e)`)
- **Target**: `src/cli/mod.rs:36-52, 137-145`, `tests/cli_help.rs`, `tests/cli_mesh.rs`
- **Key points & pitfalls**:
  - Handle `"-V" | "--version"` adjacent to `"-h" | "--help" | "help"`: `args.len() == 1` prints `noko_buildinfo::format_version("noko")` to stdout and exits `0`; extra trailing args print usage error to stderr and exit `2`. Keep `noko version` untouched.
  - Route `mesh serve` (`src/cli/mod.rs:139`) through `signals::run_serve` so graceful SIGINT/SIGTERM returns `ExitStatus::Success` (`0`).
- **Tests (`tests/cli_help.rs`, `tests/cli_mesh.rs`)**:
  - `noko --version` and `noko -V` exit `0` with stdout matching `noko version` and empty stderr; `noko --version extra` exits `2`.
  - `noko mesh serve` sent SIGINT/SIGTERM exits `0`.

### T5: TUI Profile Socket Token Dir & SIGTERM Terminal Cleanup (`FR-20(a)(b)`)
- **Target**: `src/commands/tui.rs:109-125`, `crates/tui/noko-tui/src/app.rs:22-37`, `crates/tui/noko-tui/tests/busy_turn_control.rs`
- **Key points & pitfalls**:
  - Derive token directory from `socket.parent()` in `tui.rs:109-111` instead of `ctx.app_root`.
  - Thread `CancellationToken` into `noko_tui::app::run_terminal` / `App::run` so SIGTERM exits the event loop immediately and runs terminal cleanup (`LeaveAlternateScreen`, `disable_raw_mode`).
- **Tests**:
  - Profile socket token lookup unit test verifying `socket.parent().join("operator.token")` is read.
  - `noko-tui` test cancelling `CancellationToken` while `App::run` is active -> returns cleanly immediately.

### T6: `run --endpoint`, Async `instances::client::request`, and `sandbox run --env` (`FR-20(c)(d)(f)`)
- **Target**: `src/commands/run/remote.rs:17-48, 107-139`, `src/commands/services/instance.rs:476-480`, `src/composition/instances/client.rs:23-88`, `src/commands/sandbox/run.rs:135, 217-221`, `tests/cli_{run_remote,instance,sandbox_run}.rs`
- **Key points & pitfalls**:
  - In `run/remote.rs`, set `ClientOptions.timeout` from `args.timeout_ms.map(Duration::from_millis)` (or `None` when omitted, governed by `cancel`), and reject all remaining local-only flags (`--attach`, `--allow-git-commit`, `--allow-git-push`, `--runtime-environment-file`, `--supervisor-mode`, `--sandbox`, etc.) with `ExitStatus::Usage`.
  - Make `instances::client::request` / `request_at` async using `tokio::net::UnixStream` + `tokio::select!` on `cancel.cancelled()`, dropping the stream immediately upon cancellation (update callers in `instance.rs` and `tui.rs`).
  - Align `src/commands/sandbox/run.rs:135` USAGE to `[--env NAME]...` and reject `--env` values containing `=` with `UsageError` (exit `2`).
- **Tests (`tests/cli_run_remote.rs`, `tests/cli_instance.rs`, `tests/cli_sandbox_run.rs`)**:
  - `run --endpoint` rejects local-only flags with exit `2` and honors `--timeout-ms` / cancellation without hardcoded 30s cutoff.
  - Cancelled `instances::client::request` against a silent Unix socket aborts immediately.
  - `sandbox run --help` shows `[--env NAME]...` (not `NAME=VALUE`) and `--env FOO=bar` exits `2`.

### T7: Fresh-Install `apple::admission` Directory Creation (`FR-23(a)`)
- **Target**: `src/composition/apple.rs:122-125`
- **Key points & pitfalls**:
  - Call `noko_fsafe::ensure_private_dir(&ctx.app_root, &noko_fsafe::PrivateDirOptions::platform_defaults())` before `canonicalize()`.
- **Tests**: Unit test in `src/composition/apple.rs` under a fresh non-existent `app_root` path succeeds without `NotFound`.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`, isolated `HOME`/`NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/cli/`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-cli-commands-specialist-tui.log`:
- `HOME="$PWD/target/IMPL-07/tmp/final-review/cli/home" NOKO_STATE_DIR="$PWD/target/IMPL-07/tmp/final-review/cli/state" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-tui --test busy_turn_control -p noko --test cli_specialist_serve --test cli_specialist_tracker --test cli_maintenance --test cli_plugin_acquire --test cli_plugin --test cli_help --test cli_mesh --test cli_run_remote --test cli_instance --test cli_sandbox_run` -> must exit `0`.
- `HOME="$PWD/target/IMPL-07/tmp/final-review/cli/home" NOKO_STATE_DIR="$PWD/target/IMPL-07/tmp/final-review/cli/state" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko --lib -E 'test(commands::work::specialist::) | test(commands::tui::) | test(composition::instances::client::) | test(composition::apple::)'` -> must exit `0` (executes internal library unit tests in `specialist`, `tui`, `instances::client`, and `composition::apple`).
- `mise exec -- rustfmt --edition 2024 --check src/commands/work/specialist/tracker.rs src/commands/work/specialist/serve.rs src/commands/work/specialist/serve/tests.rs src/commands/work/specialist/execution.rs src/commands/work/specialist/transport/http.rs src/commands/work/specialist/transport/loopback_tests.rs src/commands/maintenance/gc.rs src/commands/plugin.rs src/commands/plugin/config.rs src/commands/plugin/action.rs src/cli/mod.rs src/commands/tui.rs crates/tui/noko-tui/src/app.rs crates/tui/noko-tui/tests/busy_turn_control.rs src/commands/run/remote.rs src/commands/services/instance.rs src/composition/instances/client.rs src/commands/sandbox/run.rs src/composition/apple.rs tests/cli_specialist_serve.rs tests/cli_specialist_tracker.rs tests/cli_maintenance.rs tests/cli_plugin_acquire.rs tests/cli_plugin.rs tests/cli_help.rs tests/cli_mesh.rs tests/cli_run_remote.rs tests/cli_instance.rs tests/cli_sandbox_run.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**: Added `--edition 2024` to standalone `rustfmt --check` matching workspace `Cargo.toml` (`edition = "2024"`), and confirmed that standard Cargo compiler outputs in gitignored `target/` (with `CARGO_TARGET_DIR` and `CARGO_BUILD_BUILD_DIR` unset and `artifactRoots: []`) are authorized runtime outputs outside tracked plan paths.

## 5. Completion Criteria

- [x] `T1`..`T7` implemented with green-after regression tests; red-before omitted under D-FINAL-REVIEW-REDBEFORE-2.
- [x] All touched `.rs` files `< 1000` lines; zero real `HOME` mutations.
- [x] Focused `nextest` and package-scoped format checks exit `0`; logs recorded under `target/IMPL-07/evidence/FR10-CLI/` as directed by the dispatch.
- [x] Progress log updated below.

## 6. Progress Log

- 2026-12-11: Implemented T1–T7, including cancellation propagation, queued-task finalization, plain-text GC reporting, plugin trust and warning handling, version and signal handling, profile token selection, remote timeout and option validation, async instance requests, sandbox environment validation, and fresh-install admission. The standalone specialist caller was updated mechanically to pass its existing cancellation token.
- Regression coverage pins pre-spawn tracker classification and cancellation, queued cancellation and in-flight tracker/outbox shutdown, and transport cancellation. GC text coverage prevents raw JSON output. Plugin coverage pins suppression warnings, home-directory scope, official trust resolution, and fail-closed action behavior. Version and mesh tests cover flags and graceful signals (mesh test skips without a suitable tailnet interface). TUI tests pin profile token selection and cancellation cleanup; remote, instance, sandbox, and Apple tests pin timeout/option validation, socket cancellation, environment syntax, and fresh app-root creation.
- Red-before runs were omitted under D-FINAL-REVIEW-REDBEFORE-2. The embedded official trust root is unprovisioned, so an official signed-install success fixture cannot be produced; resolver and fail-closed behavior are covered.
- Focused unit suite passed 42 tests; TUI clippy passed. Initial integration failure was repaired and its targeted test passed. Root clippy encountered a concurrent-slice `noko-store-sqlite` type-complexity warning. Final integration passed 115 tests (one skipped), focused unit passed 42, package format check passed, and TUI clippy passed. Root clippy remains blocked by the concurrent `noko-store-sqlite` warning; logs are under `target/IMPL-07/evidence/FR10-CLI/`.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.

### Final review repair: 2026-12-11
- Specialist lanes now prioritize cancellation, stop dispatch iteration after cancellation, and distinguish external shutdown from sibling-lane errors. The in-flight intake regression pins graceful shutdown and prevents a post-cancellation retry.
- Official and custom plugin trust tests pin replacement of caller keys by embedded official trust and preservation of custom keys, respectively.
- Remote client options coverage pins omitted and explicit timeouts; a delayed mock SIGTERM test pins prompt cancellation without a timeout. TUI socket fallback and active-loop cancellation timing were also corrected.
- Red-before was omitted under D-FINAL-REVIEW-REDBEFORE-2. Green-after: `integration-repair.log` (116 passed, one skipped), `unit-repair.log` (46 passed), `fmt-repair.log`, `clippy-root-repair-final.log`, and `clippy-tui-repair.log` under `target/IMPL-07/evidence/FR10-CLI/`, each with EXIT_STATUS=0. The previously reported dependency warning remains owned by the concurrent slice.
