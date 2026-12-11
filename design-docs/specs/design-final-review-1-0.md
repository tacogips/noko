# Noko 1.0 (macOS arm64) Final Review and Repair Design

Specification of confirmed defects, repair boundaries, red/green regression test contracts, and verification evidence requirements for the Noko 1.0 (macOS arm64) final review on branch `impl/p7-cli-noko-root` at baseline commit `8630375c5341c20164a981a8df385973e2765b50` (`local:noko-1.0-final-review@8630375`).

---

## 1. Overview and Scope Boundaries

### 1.1 Baseline Audit Summary

Independent adversarial review of the shipped Noko 1.0 surface (`src/`, `bins/`, `crates/core/`, `crates/foundation/`, `crates/sdk/`, `crates/services/`, `crates/plugins/`, `crates/ai-agents/`, `crates/tui/`, and `crates/tooling/noko-parity/`) evaluated:

1. All **9 carried residual items** (`CR-01`..`CR-09`) from `workflowInput.constraints` and `impl-plans/records/p7-decisions.md`: **8 confirmed real defects** (`CR-01`..`CR-06`, `CR-08`, `CR-09`) and **1 already fixed at baseline `8630375`** (`CR-07`, documented as `not-a-defect` with evidence; a distinct related edge case on empty `source: Some("")` is tracked as `FR-14`).
2. **23 independently discovered findings** (`FR-01`..`FR-23`) spanning security, concurrency/cancellation, data loss, correctness, and user-visible behavior: **2 Critical**, **12 High** (11 to fix in 1.0, plus `FR-15` split into `FR-15a` `deferred-1.1` and `FR-15b` `fixed`), **7 Medium**, and **2 Low**.

### 1.2 Clarifications Against Intake Unknowns

- **Root `noko` binary location**: Confirmed via root `Cargo.toml` (`[[bin]] name = "noko" path = "src/main.rs"`) and `impl-plans/records/p7-decisions.md` (AMB-03) that there is no `bins/noko` directory; `bins/` holds the 54+ standalone plugin and AI-agent binaries, while the primary `noko` CLI lives in `src/`.
- **Carried item `CR-01` crate path**: `LocalPushPort` resides in `crates/services/noko-server/src/builtin_execution/local_git/push.rs`, not in `crates/services/noko-orchestrator/`.

### 1.3 Inviolable Constraints

- **Platform scope**: macOS arm64 only (`D-OWNER-LINUX-DEFER`). Do not implement or verify Linux-only runtime features, and do not break Linux compilation (`#[cfg(...)]` boundaries must remain clean).
- **HOME safety**: Never execute `noko` or plugin binaries against the real user `HOME`. Every test or CLI verification run must isolate `HOME` and `NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/`.
- **Offline and loopback only**: External network access is forbidden. All HTTP/WebSocket/OAuth/Tailscale/ACP tests use loopback mocks and synthetic fixtures.
- **Read-only owner/scanner/parity/Lean surfaces**:
  - Do not edit `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `Cargo.toml` dependencies, or `Cargo.lock`.
  - Do not edit `testdata/parity/**`.
  - Do not edit `formal/**` or regenerate `testdata/formal/**` vectors unless a repaired Rust behavior actually requires it (none of the repairs in this design alter Lean models or `noko-formal-harness` differential contracts).
- **Architecture and coding guardrails**:
  - Zero `std::env` reads in library crates (`noko-archtest`).
  - Zero prohibited wording (`D12` / `noko-archtest` cutover policy) on user-facing surfaces.
  - Every touched `.rs` file must remain strictly under **1000 lines** (split into submodules per `.claude/skills/rust-coding-standards/SKILL.md` when touching near-limit files: `crates/services/noko-mesh/src/node.rs` at 986 lines, `crates/services/noko-mesh/src/transport.rs` at 944 lines, and `crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs` at 926 lines).
  - Local commits only (`gitPush: false`); no AI/tool attribution, no `Co-Authored-By`, no private email addresses.
- **Out of scope**: Performance/maintainability refactors, 1.1 features, and owner-gated items (parity residual ratification, chrono advisories, gitleaks allowlist).

---

## 2. Carried Residual Items (`CR-01`..`CR-09`)

| ID | Severity | Category | Disposition | Location |
|----|----------|----------|-------------|----------|
| `CR-01` | Medium | Security / Concurrency | `fixed` | `crates/services/noko-server/src/builtin_execution/local_git/push.rs:126-219, 289-298` |
| `CR-02` | Low | Reliability (Flaky Test) | `fixed` | `crates/tooling/noko-parity/src/mocks/egress_recorder.rs:91-97`, `tests/mocks.rs:68-87` |
| `CR-03` | Medium | Correctness / Concurrency | `fixed` | `src/commands/work/specialist/tracker.rs:64-77` |
| `CR-04` | Medium | Concurrency / Reliability | `fixed` | `crates/plugins/x/read/src/stream.rs:218-281`, `tests/stream.rs:237-304` |
| `CR-05` | Medium | User-Visible | `fixed` | `src/commands/maintenance/gc.rs:261-281`, `tests/cli_maintenance.rs:841-858` |
| `CR-06` | Low | Correctness / Testability | `fixed` | `crates/services/noko-plugin/src/lifecycle/installed.rs:164-210`, `tests/catalog_install_contract.rs:149-157`, `src/commands/plugin.rs:716-718` |
| `CR-07` | Low | Correctness | `not-a-defect` | `crates/plugins/apple/native/src/platform/calendar.rs:22-23, 28-29, 119, 124, 180-182` |
| `CR-08` | Medium | User-Visible | `fixed` | `src/cli/mod.rs:36-52` |
| `CR-09` | Low | Build Hygiene | `fixed` | `crates/plugins/wrike/core/src/executor.rs:201-215` |

### 2.1 Detailed Specifications for `CR-01`..`CR-09`

#### `CR-01`: `LocalPushPort` Claim Recheck Immediately Before `git push`
- **Problem**: `LocalPushPort::finalize` (`push.rs:290`) calls `recheck_before_mutation`, then calls `self.push(...)` (`push.rs:296`), which runs multiple subprocesses including `admit_transport` (`push.rs:178`) and network `git ls-remote` (`self.tip`, `push.rs:188`) before executing `git push --porcelain` (`push.rs:206`). A session claim revoked or replaced while `ls-remote` is in flight still mutates the remote.
- **Required behavior**:
  - Pass `record: &GitAttemptRecord` into `LocalPushPort::push`.
  - Keep the early recheck in `finalize()` (line 290) to avoid unnecessary network calls when already fenced.
  - Immediately before line 206 (`remote_git(..., &["push", "--porcelain", ...])`), verify both `!cancel.is_cancelled()` and `GitCommitAuthority::recheck_before_mutation(&*self.authority, record)`. If either fails, return `Push::Refused(None)` without running `git push`.
- **Regression test**: Revoke/replace the active claim generation in SQLite during pre-push work (e.g. between `finalize` entry and `git push` execution using a hook/slow helper or staged claim fence transition) and assert the remote ref does not advance and `finalize` returns refused (`NoEffect`/`Ambiguous`).

#### `CR-02`: Widen Flaky 100ms Margin in `egress_accepted_stream_blocks_for_a_late_request`
- **Problem**: `EgressRecorder::handle` (`egress_recorder.rs:92`) sets `read_timeout = 200ms`, while `egress_accepted_stream_blocks_for_a_late_request` (`mocks.rs:76`) sleeps `100ms` after `TcpStream::connect` before writing `CONNECT`, leaving only a `100ms` scheduling margin under parallel test load and coupling the client sleep to unmeasured accept-poll and worker-spawn startup latency.
- **Required behavior**:
  - Preserve `stream.set_nonblocking(false)` immediately after `listener.accept()` (`egress_recorder.rs:49`) so accepted streams on macOS/BSD do not inherit `O_NONBLOCK`.
  - Separate initial request-line/header waiting from `pump()`'s `200ms` shutdown poll interval: factor the handler through an internal `handle_with_deadline(..., header_deadline, on_read_ready)` helper using a `200ms` socket read timeout looped on `WouldBlock | TimedOut` while `!stopping.load(Ordering::Acquire)` up to a `2s` overall header deadline (`HEADER_READ_DEADLINE = Duration::from_secs(2)`), keeping `Drop` responsive within `<= 200ms` while giving late client writes a `>= 1.5s` safety margin.
  - Keep `EgressRecorder::start(log_path)` unchanged in signature and production behavior (`on_read_ready = None`, `2s` deadline), and add a harness constructor `EgressRecorder::start_with_read_ready(log_path, on_read_ready: std::sync::mpsc::SyncSender<()>)` that signals `on_read_ready.try_send(())` inside the worker thread immediately after `stream.set_nonblocking(false)`, `set_read_timeout(Some(200ms))`, and `BufReader::new(...)`, right before entering the request-line read.
  - In `mocks.rs::egress_accepted_stream_blocks_for_a_late_request`, start the recorder with `start_with_read_ready`, connect over loopback TCP, wait on `ready_rx.recv_timeout(Duration::from_secs(2))` so the delay starts strictly from server-side request-read readiness (eliminating accept-poll and thread-spawn skew), then sleep `400ms` (crossing the baseline `200ms` read deadline by `200ms`) before writing `CONNECT` and asserting `HTTP/1.1 403`.
- **Red/green regression tests**:
  1. The exact same readiness-synchronized `400ms` late-write fixture (`egress_accepted_stream_blocks_for_a_late_request`) **fails at the baseline `200ms` read deadline** (server-side read deterministically expires and closes before responding `HTTP/1.1 403`, also permanently covered by an in-crate unit test comparing `handle_with_deadline` at `200ms` vs `2s`) and **passes after repair** (receives `HTTP/1.1 403` and logs the attempt against the `2s` header deadline, while preserving the macOS accepted-stream blocking check).
  2. Dedicated idle-drop regression test verifying that dropping `EgressRecorder` while a client holds an open silent loopback connection completes within `< 1s`.

#### `CR-03`: Specialist `tracker.rs:67` Spawn-Before-Start Error Classification
- **Problem**: `Tracker::query` (`src/commands/work/specialist/tracker.rs:64-67`) maps every `ProcrunError` to `RemoteError::Uncertain`. Pre-spawn failures (`InvalidCommand`, `Launch` such as `EACCES`/`ENOEXEC`, `Unsupported`, and pre-spawn `Cancelled`) never started a subprocess and could not have mutated Wrike, yet they stall the delivery outbox in `uncertain`.
- **Required behavior**:
  - Call `SystemProcessRunner.run_with_shutdown(spec, self.cancel.clone()).await` in `Tracker::query`.
  - When `report.shutdown == ShutdownProof::NeverStarted`:
    - Map `ProcrunError::InvalidCommand(_) | ProcrunError::Launch(_) | ProcrunError::Unsupported` to `RemoteError::Permanent`.
    - Map `ProcrunError::Cancelled` to `RemoteError::Retryable(None)` (so cancellation before launch does not poison the delivery row or trigger spurious reconciliation).
  - Any error after process start (`ShutdownProof::ConfirmedStopped | ShutdownProof::Unverified`), nonzero exit code, signal, truncation, invalid JSON, or GraphQL `errors` remains `RemoteError::Uncertain`.
- **Regression test**: Execute `Tracker::query` / `DeliveryWorker::deliver_pending` with (a) a non-executable `noko-wrike-writer` file (passes `is_file()`, fails `spawn` with `EACCES` -> `RemoteError::Permanent`, outbox fails without entering `uncertain`) and (b) an already-cancelled token (`ShutdownProof::NeverStarted` -> `RemoteError::Retryable(None)`).

#### `CR-04`: X Stream Consecutive Reconnect Failure Cap and Header-Timeout Test Guard
- **Problem**: After a single `2xx` response sets `received_response = true` (`crates/plugins/x/read/src/stream.rs:236`), subsequent header timeouts (`None`) and transport failures (`Some(Err(_))`) retry indefinitely until the outer `duration` timer (up to 24h) fires and returns `Ok(())`, masking a persistent outage as success. Additionally, `tests/stream.rs:238` (`silent_server_hits_header_timeout`) lacks a wall-clock timeout guard and no test covers resetting backoff/failure count after a pre-200 failure streak.
- **Required behavior**:
  - Add `pub const MAX_CONSECUTIVE_FAILURES: u32 = 5;` (and optional builder `.with_max_consecutive_failures(u32)` clamped/validated `>= 1`).
  - Track `consecutive_failures: u32`. Increment on header timeout (`None`) or transport error (`Some(Err(_))`) after `received_response == true`; when `consecutive_failures >= self.max_consecutive_failures`, return `Err(StreamError::Transport)`.
  - Reset `consecutive_failures = 0` and `attempt = 0` on receiving a `2xx` response (preserving the existing `successful_responses_reset_the_reconnect_attempt_counter` test contract in `tests/stream.rs:266-304`).
  - Wrap `silent_server_hits_header_timeout` in `tokio::time::timeout(Duration::from_secs(5), ...)` so a broken fake-clock timeout fails fast rather than hanging.
- **Regression tests**:
  1. After an initial `200 OK` (with an event), consecutive failed reconnects (connection refused or header timeouts) terminate with `Err(StreamError::Transport)` once `MAX_CONSECUTIVE_FAILURES` is reached rather than looping to `duration`.
  2. A transient failure streak followed by a `200 OK` resets both `consecutive_failures` and `attempt` backoff.
  3. `silent_server_hits_header_timeout` asserts completion within a 5s wall-clock guard.

#### `CR-05`: `noko gc --output text` Prints Human-Readable Summary Instead of Raw JSON
- **Problem**: `text_summary` (`src/commands/maintenance/gc.rs:272-274`) formats `report["results"]`, `report["messages"]`, and `report["logs"]` directly with `serde_json::Value`'s `Display`, printing raw JSON objects (`{"beforeBytes":0,...}`) inside `--output text`.
- **Required behavior**:
  - Format `results` and `messages` as structured plain text using their fields (`state`, `selectedFamilies`, `deletedFamilies`, `protectedFamilies`, `beforeBytes`, `remainingBytes`, `capAchieved`, and optional `pendingCleanup` / `executionLocked` when non-zero).
  - Format `logs` as plain text using `state`, `selected`, `removed`, `beforeBytes`, `remainingBytes`, `capAchieved`.
  - Guarantee zero raw JSON object syntax (`{...}`) anywhere in `--output text` output. Leave `--output json` completely unchanged.
- **Regression test**: Update/extend `tests/cli_maintenance.rs::gc_output_text_prints_a_human_summary` to assert that `results:`, `messages:`, and `logs:` lines are human-readable text containing `state=` and no `{` or `}` JSON object syntax.

#### `CR-06`: Plugin Uninstall Suppression-Warning Observability and Assertion
- **Problem**: `PluginLifecycle::remove_installed` (`crates/services/noko-plugin/src/lifecycle/installed.rs:201-208`) writes a suppression failure warning directly via `eprintln!` and discards it from the return value; `catalog_install_contract.rs:149-157` never asserts that the warning is produced.
- **Required behavior**:
  - Introduce `pub struct UninstallOutcome { pub record: PluginRecord, pub suppression_warning: Option<String> }` and `PluginLifecycle::uninstall_with_outcome(&self, id: &PluginId) -> Result<UninstallOutcome, LifecycleError>` (and `uninstall_and_purge_with_outcome`).
  - Keep `uninstall` / `uninstall_and_purge` returning `Result<PluginRecord, LifecycleError>` for backwards compatibility (emitting the warning to stderr if `Some`). Update `src/commands/plugin.rs:716-718` to call `uninstall_with_outcome` and emit `eprintln!("{warning}")` when `Some`.
- **Regression tests**:
  1. `crates/services/noko-plugin/tests/catalog_install_contract.rs::suppression_failure_after_committed_uninstall_still_reports_success` calls `uninstall_with_outcome` and asserts `outcome.suppression_warning` contains the plugin ID and `"auto-install suppression could not be recorded"`.
  2. `tests/cli_plugin_acquire.rs` adds a CLI test with corrupted `auto-install-suppressed.json` asserting `noko plugin uninstall <id>` exits 0 and writes the warning to stderr.

#### `CR-07`: Empty-Calendar-Array Short-Circuit in Apple `calendar.rs` (`not-a-defect`)
- **Verification result**: **Not a defect at baseline `8630375`**. Lines 23 and 29 of `crates/plugins/apple/native/src/platform/calendar.rs` already execute `if (cs && cs.length===0) { out=[]; break; }` before constructing EventKit predicates, and `platform::calendar::tests::source_filter_matches_calendar_source_title` (lines 119, 124, 180-182) already verifies under `/usr/bin/osascript -l JavaScript` that an empty calendar array never reaches EventKit.
- **Recording**: Document `CR-07` as `not-a-defect` with these exact file/line references and test results in `target/IMPL-07/evidence/FINAL-REVIEW/final-review.md`. (The distinct empty-string filter bug `source: Some("")` is fixed under `FR-14`.)

#### `CR-08`: Support `noko --version` and `noko -V`
- **Problem**: `src/cli/mod.rs:36-52` handles `-h | --help | help`, then routes every other token through `TopLevel::from_word`, rejecting `noko --version` and `noko -V` with `unknown command` and exit code `2` (contradicting `design-docs/specs/command.md:48`).
- **Required behavior**:
  - In `src/cli/mod.rs`, handle `"-V" | "--version"` immediately adjacent to `"-h" | "--help" | "help"`:
    - If `args.len() == 1`, print `noko_buildinfo::format_version("noko")` to stdout and return `ExitStatus::Success` (exit `0`).
    - If extra trailing arguments follow `--version` or `-V`, print a usage error to stderr and return `ExitStatus::Usage` (exit `2`).
  - Keep `noko version` behavior unchanged so recorded parity dispositions (`DIFF-P11-FINAL-LENIENT`) remain unaffected without touching `testdata/parity/`.
- **Regression test**: CLI integration test under isolated `HOME`/`NOKO_STATE_DIR` asserting `noko --version` and `noko -V` exit `0` with exact stdout matching `noko version` (and empty stderr), and `noko --version extra` exits `2`.

#### `CR-09`: Remove Release-Build `unused_mut` Warning in Wrike Executor
- **Problem**: `crates/plugins/wrike/core/src/executor.rs:201` declares `|mut request|` inside `send_with_route`, where mutation occurs only inside `#[cfg(debug_assertions)]`, emitting `warning: variable does not need to be mutable` in `--release` builds.
- **Required behavior**: Change closure parameter to `|request|` and rebind `#[cfg(debug_assertions)] let mut request = request;` inside the closure (zero `#[allow(...)]` attributes, zero warnings in both debug and release builds, preserving the debug-only `test_origin` route override).
- **Red/green verification**:
  - Run the exact same promoted-lint command on baseline and repaired code: `CARGO_TERM_QUIET=true mise exec -- cargo rustc --release --locked --offline -p noko-plugin-wrike-core -- -D unused-mut`.
  - **Red baseline (verified at `8630375`)**: exits `101` with `error: variable does not need to be mutable` at `crates/plugins/wrike/core/src/executor.rs:201:68`.
  - **Green repaired**: exits `0` with zero `unused_mut` diagnostics, and debug-mode unit tests covering `test_origin` route rewriting continue to pass. Record both baseline and repaired logs with exact command and `EXIT_STATUS`.

---

## 3. Independently Discovered Confirmed Findings (`FR-01`..`FR-23`)

### 3.1 Critical Findings (Security)

#### `FR-01` [CRITICAL | Security | `fixed`]: Cross-Owner Session and Loop Data Exfiltration via Unscoped GraphQL View Sources
- **Locations**:
  - `crates/services/noko-graphql/src/session_views.rs:42-55, 62-147`
  - `crates/services/noko-graphql/src/loop_views.rs:16-87`
  - `src/composition/graphql_views/sessions.rs:13-36, 56-95`
  - `src/composition/graphql_views/loops.rs:16-20, 59-65, 97-113, 140-195`
  - `tests/cli_serve_graphql_views.rs`
- **Root cause**: `SessionViewQuery` (`workflowSessions`, `workflowSession`, `sessionProgress`, `sessionHealth`) and `LoopViewQuery` (`loopEvidence`, `loopSessions`, `loopWorkflowStats`, `loopEvidenceDiff`) are mounted on `ServeBrowser`, `ServeMachine`, and `NokoApp` with `Scope::Read`, yet `SessionListSource`, `SessionViewSource`, and `LoopViewSource` never receive the caller's `ExecutionPrincipal`. `Sessions::list` queries `SELECT session_id FROM workflow_runtime_snapshots` across all owners; `Sessions::view` and `Loops::load` call unowned `store.load(&id)`. Any authenticated `Scope::Read` or `Scope::Operate` client can read every other principal's and `local-owner`'s sessions, variables, messages, and child trees. Additionally, `Loops::policy` hardcodes `local_session_owner_id()`, failing on any non-local session.
- **Required behavior**:
  - Pass an explicit viewer context (authenticated `owner: &str` and `allow_all_owners: bool`, where `allow_all_owners` is `true` ONLY when `principal.scope().allows(Scope::Admin)` or `principal.locally_trusted()`) into `SessionListSource::list`, `SessionViewSource::view`, and `LoopViewSource::view`.
  - For non-admin remote principals (`!allow_all_owners`):
    - Listing queries join `workflow_execution_owners` (`WHERE owner = ?1`) before projection so only the caller's owned sessions are enumerated.
    - Single-session reads (`workflowSession`, `sessionProgress`, `sessionHealth`, `loopEvidence`, `loopEvidenceDiff` baseline and target) load strictly via `store.load_owned_snapshot(&id, owner)` (returning `SESSION_NOT_FOUND` on foreign or unowned sessions), and child rollups include only children owned by `owner`.
    - `Loops::policy` loads admission via `store.load_owned_snapshot_with_admission(&snapshot.session_id, owner)` (never hardcoded `local_session_owner_id()`).
  - For host-wide viewers (`allow_all_owners == true`: `Scope::Admin` or `locally_trusted`):
    - In `Loops::policy` and `Loops::list`, resolve each session's own persisted owner and admission directly from SQLite in one read transaction (querying `workflow_execution_owners` and `workflow_execution_admissions` by `session_id` rather than asserting a single fixed `owner` across all rows). If a legacy unowned session has no admission/pinned workflow source, skip it in `loopSessions`/`loopWorkflowStats` (`"gate policy pending: session has no pinned workflow source"`) rather than failing the whole host-wide request; preserve pinned workflow ID verification when an admission exists.
    - Update `tests/cli_serve_graphql_views.rs` to issue `Scope::Admin` for host-local CLI session inspection.
- **Regression tests**:
  1. Mixed-owner fixture containing both a local-owned loop (with pinned admission) and a remote-owned loop (with pinned admission, owned by Principal A):
     - `Scope::Admin` queries `loopSessions` and `loopWorkflowStats` and sees/counts **both** loops without error.
     - Principal A (`Scope::Operate`) queries `workflowSessions`, `loopSessions`, and `loopWorkflowStats` and sees/counts **only** Principal A's loop.
     - Principal B (`Scope::Read` / `Scope::Operate`) receives empty `workflowSessions`/`loopSessions`, zero counts in `loopWorkflowStats`, and `SESSION_NOT_FOUND` on direct `workflowSession`, `sessionProgress`, `sessionHealth`, `loopEvidence`, and `loopEvidenceDiff` lookups for both Principal A's and local-owner's sessions.

#### `FR-02` [CRITICAL | Security & Correctness | `fixed`]: HTTP TUI Control Endpoint Privilege Escalation, Owner Bypass, and Broken `RunPinned` IPC Registry
- **Locations**:
  - `src/composition/serve/tui_http.rs:82-125`
  - `src/composition/serve/tui_plugin.rs:35-165`
  - `src/composition/serve/control.rs`
  - `src/composition/serve/application.rs`
- **Root cause**:
  1. `TuiRoutes::handle` (`tui_http.rs:82`) checks only `Scope::Operate` instead of `Scope::Admin`, exposing host-admin actions (`tui.plugin` with hardcoded `PluginBinaryTier::Admin` at `tui_plugin.rs:42`, `tui.set_sandbox_ceiling`, `tui.settings_change`, `tui.approve`, `tui.handoff`, `tui.manual_control`, `tui.task`) and unscoped host views to non-admin `Operate` keys.
  2. `tui_http.rs:101` passes `None` for `monitor_notifier` into `manual_control_blocking`, causing `CancelAndDrain` and `Restart` to fail over HTTP even when `serve` owns an active `ResumeNotifier`.
  3. `tui_plugin.rs:128,134,151` (`PluginRequest::RunPinned`) constructs a throwaway `PluginInvocationRegistry::new()` disconnected from `plugin-api.sock` (causing 401 on any host-scoped IPC call), calls uncanonicalized `std::env::current_exe()` (failing no-symlink checks on Homebrew macOS installs), and passes a fresh `CancellationToken::new()` instead of the request/server cancellation token.
- **Required behavior**:
  - Require `principal.scope.allows(noko_graphql::Scope::Admin)` on `TuiRoutes::handle`, returning `403 Forbidden` for `Scope::Read` and `Scope::Operate` tokens.
  - Thread `monitor_notifier` from `ServeState` / `lifecycle` into `TuiRoutes`.
  - Pass `serve`'s shared `Arc<PluginInvocationRegistry>`, the canonical `Composition.executable`, and the server/request `CancellationToken` into `tui_plugin::dispatch` for `RunPinned`.
- **Regression tests**:
  1. `Scope::Operate` bearer token to `POST /api/v1/tui/control` (`tui.plugin`, `tui.set_sandbox_ceiling`, `tui.settings_change`, `tui.drones`) returns `403 Forbidden`; `Scope::Admin` succeeds.
  2. `tui.plugin` `RunPinned` uses the shared `PluginInvocationRegistry` (token registered during launch is accepted by the shared registry) and cancels promptly when the request/server token is cancelled.

---

### 3.2 High Findings

#### `FR-03` [HIGH | Concurrency-Cancellation | `fixed`]: AB-BA Deadlock in `DurableMergeIntegrator`
- **Locations**: `crates/services/noko-orchestrator/src/merge_queue.rs:314, 323, 339, 344, 353, 371, 381, 400, 475, 494, 561, 606`
- **Root cause**: `prepare_merge` acquires `lock_candidates()` (line 314) then `lock(topic)` (lines 339, 371), while `recover_pending_regression` (381), `commit_merge` (475), `abort_merge` (561), and `cancel_merge` (606) acquire `lock(topic)` first and then invoke `finish_regression`, which acquires `lock_candidates()` (line 400). Both locks are blocking exclusive `flock`s with no timeout, producing a classic AB-BA deadlock under concurrent preparation and commit/recovery.
- **Required behavior**:
  - Enforce one strict global lock acquisition hierarchy across all methods in `DurableMergeIntegrator`: **`lock_candidates()` MUST always be acquired before `lock(topic)`** whenever both locks are needed.
  - Specifically, `recover_pending_regression`, `commit_merge`, `abort_merge`, and `cancel_merge` acquire `_candidate_lock = self.workspace.lock_candidates()?` BEFORE `self.workspace.lock(topic)?`, and `finish_regression` assumes the caller holds both locks (dropping its nested `lock_candidates()` at line 400).
- **Regression test**: Concurrent test with a lock-order-tracking `MergeWorkspace` (and real two-thread `flock` barrier test) verifying that concurrent `prepare_merge` and `commit_merge`/`recover_pending_regression` never invert lock order and complete without deadlocking.

#### `FR-04` [HIGH | Security & Data-Loss | `fixed`]: `noko-knowledge` Reserved `owner:` Prefix Bypass and Missing `busy_timeout` / `DEFERRED` Transactions
- **Locations**: `crates/services/noko-knowledge/src/lib.rs:77-84, 133-142, 202, 247, 275`, `distill.rs:9, 41, 66`, `chatlog.rs:34, 49`, `notes.rs:109-188`
- **Root cause**: `distill_into_category` and `archive_chat_log` call `notes::save` directly, bypassing the `topic.starts_with("owner:")` guard in `upsert_note`, allowing untrusted notes to enter the privileged `owner:local` search scope. Simultaneously, `SqliteKnowledgeStore::open` sets no `busy_timeout` or WAL mode, and write methods open `DEFERRED` transactions that read before writing, failing immediately with `SQLITE_BUSY` under multi-connection writes.
- **Required behavior**:
  - Move `topic.starts_with("owner:")` rejection into `notes::save` so all write entrypoints enforce it uniformly.
  - In `SqliteKnowledgeStore::open`, set `conn.busy_timeout(Duration::from_secs(5))` and `PRAGMA journal_mode = WAL;` before `schema::initialize(&conn)`.
  - Use `TransactionBehavior::Immediate` for all write transactions (`upsert_note`, `delete_note`, `add_link`, `attach_to_note`, `archive_chat_log`, `distill`).
- **Regression tests**:
  1. `distill_into_category` and `archive_chat_log` with `topic: Some("owner:local".into())` return `Err(KnowledgeError::Invalid(_))`.
  2. Two concurrent `SqliteKnowledgeStore` handles on the same SQLite file execute overlapping `upsert_note` / `distill_into_category` calls without `SQLITE_BUSY` failures.

#### `FR-05` [HIGH | Data-Loss & Concurrency | `fixed`]: `noko-search` Watermark/Index Divergence Race and Pre-Timeout `SQLITE_BUSY`
- **Locations**: `crates/services/noko-search/src/indexer.rs:219-292`, `crates/services/noko-search/src/watermark.rs:17-18, 65-77`
- **Root cause**: `Watermark::open` executes `CREATE TABLE IF NOT EXISTS sync_state` before setting `conn.busy_timeout(5s)`. `SearchIndex::sync_with_commit` reads `applied_seq` before acquiring any exclusive sync lock, and `Watermark::set_many` uses a `DEFERRED` transaction that unconditionally overwrites `applied_seq`, allowing concurrent sync processes to interleave and regress `applied_seq` or diverge Tantivy from SQLite.
- **Required behavior**:
  - Call `conn.busy_timeout(Duration::from_secs(5))` before `CREATE TABLE` in `Watermark::open`.
  - Using only `noko-search`'s existing dependencies (`noko_fsafe::Root::open_lock_file` and stdlib `std::fs::File::try_lock` via the existing `lock_with_deadline` helper in `indexer.rs:314-338`; zero `Cargo.toml`/`Cargo.lock` changes), acquire a dedicated cross-process exclusive lock on `sync.lock` (mode `0o600` in the index directory, with bounded timeout) in `SearchIndex::sync_with_commit` **before** reading `applied_seq` (`indexer.rs:219`) and hold that lock across `IndexWriter` creation, document updates, `writer.commit()`, `self.reader.reload()`, and `self.watermark.set_many(...)` until `sync_with_commit` returns.
  - Use `TransactionBehavior::Immediate` in `Watermark::set_many` and guard updates against regressing `applied_seq` within the same `(schema_version, analyzer_identity)`.
- **Regression test**: Two concurrent `SearchIndex` handles on the same index directory invoking `sync_from_stores()` / `sync()` concurrently while writes occur serialize cleanly without `SQLITE_BUSY` or watermark regression, and all committed items remain searchable.

#### `FR-06` [HIGH | Correctness & Concurrency | `fixed`]: `noko-mesh` IPv6 Whois URI Failure, Unbounded Send/Shutdown Hangs, and Mutex Held Across Network I/O
- **Locations**:
  - `crates/services/noko-mesh/src/identity.rs:68-73`
  - `crates/services/noko-mesh/src/transport.rs:270-291, 609-620` (944 lines — split if approaching 1000 lines)
  - `crates/services/noko-mesh/src/node.rs:268-305` (986 lines — split into submodules before/during edit)
- **Root cause**:
  1. `TailscaleLocalApiResolver::lookup` builds `/localapi/v0/whois?addr={remote}` without percent-encoding `[` and `]` for IPv6 `SocketAddr`s, causing `http::Uri` parsing to fail unconditionally for all IPv6 Tailnet peers.
  2. `MeshConnection::notify` and `ArtifactWriter::finish` await `open_stream`, `write_all`, and `shutdown` with no timeout (holding a `PriorityGate` permit in `ArtifactWriter::finish`), hanging forever on stalled connections.
  3. `MainDelegateAdapter::handle` holds `self.result_artifacts.lock().await` across `artifact.read_exact(&mut bytes).await` and eagerly allocates `vec![0; header.byte_len]` before any bytes arrive, blocking all healthy peers behind one slow/stalled Sub.
- **Required behavior**:
  - Percent-encode `remote.to_string()` in the `/localapi/v0/whois?addr=` query parameter (using `form_urlencoded::byte_serialize`).
  - Wrap `MeshConnection::notify` and `ArtifactWriter::finish` stream open/write/shutdown operations in `tokio::time::timeout` using `self.limits.control_write_timeout` / `self.limits.handler_timeout`.
  - In `MainDelegateAdapter::handle` (`node.rs:254-316, 421-480`) and `node/artifact_wait.rs`, protect artifact staging state with a synchronous `std::sync::Mutex<ArtifactStaging>` that is **never held across any `.await` point** (preserving `Send` on the returned `BoxFuture`), configured with `max_artifact_bytes` (defaulting to `MeshLimits::default().max_artifact_bytes` in production and injectable for fast bounded tests) and tracking verified `staged` entries (each tagged with a monotonic `entry_id: u64` and `Arc<Vec<u8>>`), active `in_flight` upload reservations, ref-counted `consumer_refs`, and `detached_consumer_bytes` for payloads still held by active consumers or pinned exact replays after eviction/removal:
    1. **Strict aggregate budget accounting, atomic upload admission, and zero-extra-copy exact replay under lock**: expire stale `staged` entries (`elapsed >= 300s`, moving any entry with active `consumer_refs` into `detached_consumer_bytes` until its refs drop); reject a duplicate concurrent in-flight upload for the same `key`; then branch on whether `staged.get(&key)` already holds an identical verified `ArtifactHeader`:
       - **Exact verified replay (`staged.get(&key)` has `existing.header == header`)**: reserve `key` in `in_flight` with **`0` extra reserved bytes** (keeping `key` in `staged ∪ in_flight` so its slot within the `64`-key cap remains reserved), clone `(existing.entry_id, Arc::clone(&existing.bytes))` and increment `consumer_refs` for `existing.entry_id` with an RAII `Drop` guard so `existing`'s bytes stay accounted within `staged_bytes + detached_consumer_bytes <= max_artifact_bytes` without reserving a second full payload copy.
       - **New key or different artifact (`existing.header != header`)**: enforce distinct active keys across `staged ∪ in_flight` plus `1` if `key` is new (`<= 64`) and strict total retained bytes **`staged_bytes + in_flight_bytes + detached_consumer_bytes + header.byte_len <= max_artifact_bytes`** (do **not** subtract `old_staged_bytes_for_key` while the prior verified entry remains retained in `staged`, so old and replacement payloads together never exceed the cap); insert an `in_flight` reservation for `(key, header.byte_len)` with an RAII `Drop` guard that synchronously removes the reservation on any failure, timeout, verification error, or task cancellation.
    2. **Unlocked chunked read and integrity verification**: release the mutex before network I/O:
       - **Exact verified replay**: stream the inbound `artifact` through a fixed 64 KiB scratch buffer (allocating zero extra payload storage) under `MeshLimits::default().handler_timeout`, feeding chunks into a streaming `ring::digest::Context::new(&SHA256)`, enforcing exact `header.byte_len` with a trailing-byte check (`> header.byte_len` rejected), and verifying the computed SHA-256 digest and header/task/attempt invariants match `header`. On any mismatch, timeout, or cancellation, the RAII guard clears the `in_flight` marker and drops its `consumer_refs` pin while preserving the prior verified `staged` entry intact.
       - **New key or different artifact**: read incrementally in bounded chunks (64 KiB buffer, growing `Vec<u8>` only as bytes arrive up to `header.byte_len`) under `MeshLimits::default().handler_timeout`, reject trailing bytes beyond `header.byte_len`, and run `verify_result_artifact(...)`. If a replacement fails at any step, the RAII guard releases its `in_flight` reservation and preserves the prior verified `staged` entry intact.
    3. **Atomic upload commit under lock**: re-acquire the mutex only after verification succeeds and remove the `in_flight` reservation:
       - **Exact verified replay**: if `staged[key]` still holds `pinned_entry_id`, refresh `inserted_at = Instant::now()`; if it was removed or TTL-evicted during streaming, restore `(pinned_entry_id, header, pinned_bytes, Instant::now())` into `staged[key]` (transferring its already-counted bytes from `detached_consumer_bytes` back to `staged_bytes` with zero net byte increase and within the reserved `64`-key slot); drop the replay pin and disarm the RAII guard (so `transport.rs:784` writes `ack = 1` for `Patch`).
       - **New key or different artifact**: replace `staged[key]` with `(new_entry_id, header, Arc::new(bytes), Instant::now())` (if an active consumer still holds the replaced entry's `entry_id`, account its bytes in `detached_consumer_bytes` until its `consumer_refs` reach `0`) and disarm the upload RAII guard.
    4. **Unlocked result consumption, single terminal notification separated from reservation cleanup, and conditional cleanup (`node.rs:421-480`, `delegate_main.rs:468-516`, `artifact_wait.rs`)**: `artifact_wait::wait_for_output` must **not** return a `MutexGuard` held across `.await`. Instead, poll the synchronous mutex in short lock-check-drop steps (10ms sleep while unlocked, up to the existing 2s timeout) until `key` is present; under one short lock validate `msg.output` (and `msg.patch` when present), clone the `Arc<Vec<u8>>` payload(s) and `header`(s), increment a reference-counted consumer entry per `entry_id` (`consumer_refs: HashMap<u64, (usize, usize)>`, counting each `entry_id`'s bytes once while staged or once in `detached_consumer_bytes` while detached and `ref_count > 0`) attached to an RAII consumer `Drop` guard, and **release the mutex before calling `stage_result_patch` and `commit_result_detailed(...).await`**. Preserve the existing durable serialization point (`self.outputs.lock().await` in `node.rs:453` and `self.result_lock.lock().await` + `TransactionBehavior::Immediate` in `delegate_main.rs:468-516`), and expose a structured `MainDelegator::commit_result_detailed(...) -> Result<CommitOutcome, RemoteError>` (with existing `MainDelegator::commit_result(...) -> Result<ResultAck, RemoteError>` delegating to it and returning `Err(err)` on `release_error: Some(err)` to preserve wire/public semantics) where `CommitOutcome { ack: ResultAck, committed_now: bool, release_error: Option<RemoteError> }` distinguishes pre-commit errors (`Err(_)`) from post-commit reservation cleanup failures (`Ok(CommitOutcome { ack: Committed, committed_now: true, release_error: Some(err) })` on the committing call, and `Ok(CommitOutcome { ack: Duplicate, committed_now: false, release_error })` on any already-terminal retry/overlap):
       - **Single terminal notification decoupled from reservation cleanup**: execute `self.signals.send((task.drone, attempt, DroneSignal::Event(event)))` **if and only if `outcome.committed_now`** — **before** surfacing `outcome.release_error`. Because `committed_now` is `true` strictly for the single SQLite `TransactionBehavior::Immediate` that transitioned `main_fences` to `Terminal`, overlapping `DroneResult` calls and post-commit cleanup retries publish **exactly one** terminal notification (even when `scheduler.release` fails on the committing call and succeeds on a later `ResultAck::Duplicate` retry).
       - **Retryability on pre-commit failure or post-commit cleanup failure**:
         - If `stage_result_patch` or `commit_result_detailed` returns `Err(_)` (pre-commit failure), publish no terminal signal, keep `staged` entries intact, drop the RAII consumer guard (decrementing `consumer_refs` and releasing `detached_consumer_bytes` when `ref_count` hits `0`), and return `Err(invalid())` so a retry (whether RPC-only or via `MeshSubOutboxTransport` exact artifact replay) can commit and publish the single terminal notification.
         - If `outcome.release_error.is_some()` (post-commit `scheduler.release` failure), after publishing the terminal signal when `outcome.committed_now`, keep `staged` entries intact, drop the RAII consumer guard, and return `Err(invalid())` so the wire RPC triggers retryable reservation cleanup; on the next outbox flush, `MeshSubOutboxTransport::result` resends the exact output and patch streams through the zero-extra-copy verified replay path (staying within `max_artifact_bytes`), reaches `DroneResult`, clears the reservation, returns `ResultAck::Duplicate`, and publishes no extra terminal notification.
       - **Conditional cleanup on full completion**: only when `outcome.release_error.is_none()` (for either `ResultAck::Committed` or `ResultAck::Duplicate`), re-acquire the short staging lock, remove `&key` (and `&patch_key`) from `staged` **only when the currently staged `entry_id` still matches the exact `entry_id` consumed**, drop the consumer guard, and return `serde_json::to_value(outcome.ack)`.
  - Split `node.rs` (and `transport.rs` if needed) so all touched files remain strictly `< 1000` lines.
- **Regression tests**:
  1. Mock Unix-socket LocalAPI server verifying `TailscaleLocalApiResolver::resolve` succeeds for `[fd7a:115c:a1e0::1]:9000` and sends a valid percent-encoded query.
  2. Stalled peer test proving `notify` / `ArtifactWriter::finish` return timeout errors within bounds and release permits.
  3. Bounded concurrent artifact staging and result-delivery tests:
     - (a) Two admissible concurrent uploads progress independently (slow Peer A does not block Peer B's upload or `DroneResult` delivery).
     - (b) Over-budget admission: two uploads that individually fit but together exceed `max_artifact_bytes` (or exceed the 64-entry cap) reject the second at admission before accumulating payload.
     - (c) Full-budget same-key replacement and corrupted-replay rejection: with a full-budget staged entry, a same-key upload with a **different** `ArtifactHeader` whose combined retained bytes exceed `max_artifact_bytes` is rejected at admission without exceeding budget; an admissible replacement that fails mid-stream releases its in-flight reservation and preserves the prior verified staged entry intact; and a same-header replay whose stream bytes fail SHA-256 or length verification is rejected without replacing or corrupting the verified staged entry.
     - (d) Paused commit leaves staging available: pause Peer A's `DroneResult` inside `commit_result_detailed(...).await` (holding the existing downstream `self.outputs`/`self.result_lock` serialization point) after Peer A releases the staging mutex; verify Peer A's consumed bytes stay charged against `max_artifact_bytes` until its consumer guard drops, Peer B can upload its artifact to `staged` and reach finalization without blocking on the staging mutex, and once Peer A's commit resumes and clears the existing serialization point, Peer B's finalization completes cleanly with the durable fence intact.
     - (e) Overlapping same-attempt `DroneResult`, pre-commit and post-commit failure retries via `MeshSubOutboxTransport`, and conditional cleanup: (i) pause Call 1 after checkout and submit Call 2 for the same attempt, asserting one `ResultAck::Committed`, one `ResultAck::Duplicate`, exactly **one** terminal `DroneSignal::Event`, and zero leaked consumer refs; (ii) fail a `DroneResult` finalization before durable commit, asserting zero terminal signals, intact staged entries, and a succeeding retry that publishes one terminal signal; (iii) using `MeshSubOutboxTransport::result` with an output + patch whose retained and replayed patch sizes would exceed the staging byte cap (`output + patch <= cap < output + 2 * patch`), fail `scheduler.release` once **after** durable commit and flush the outbox again, asserting the first attempt returns a wire error yet publishes the single terminal notification, and the production `MeshSubOutboxTransport` retry stays within the byte cap via exact verified replay, reaches `DroneResult`, returns `ResultAck::Duplicate`, clears both the reservation and the outbox entry, cleans up staged entries, and publishes **zero** additional terminal notifications (leaving one persisted result, one terminal notification, and no stale reservation); and (iv) verify conditional cleanup removes only the exact consumed `entry_id` without deleting a newer replacement staged under the same key.

#### `FR-07` [HIGH | Concurrency-Cancellation & Correctness | `fixed`]: `specialist serve` Aborts In-Flight Delivery/Execution on Shutdown and Never Finalizes Cancelled Queued Tasks
- **Locations**: `src/commands/work/specialist/serve.rs:370-378, 441-458`, `src/commands/work/specialist/execution.rs`, `src/commands/work/specialist/transport/http.rs:69-74`
- **Root cause**:
  1. `serve.rs:371` uses an `INNER JOIN specialist_dispatches d ON d.task_id=t.task_id` to finalize `cancel_requested` tasks, even though queued tasks do not yet have a `specialist_dispatches` row (whereas line 378 uses `LEFT JOIN`). Cancelled queued tasks remain stuck in `cancel_requested` forever.
  2. `serve.rs:444-458` wraps in-flight `intake()`, `execute()`, and `deliver()` in `tokio::select! { () = cancel.cancelled() => return Ok(()), ... }`, dropping in-flight futures immediately on SIGINT/SIGTERM—orphaning spawned subprocesses and leaving outbox rows stuck in `delivering` / tasks in `running`.
  3. `HttpxTransport::send` (`transport/http.rs:69`) allocates a disconnected `CancellationToken::new()`.
- **Required behavior**:
  - Change `serve.rs:371` to `LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id WHERE t.state='cancel_requested' AND (d.state IS NULL OR d.state='prepared')`.
  - In `serve.rs:444-458`, select on `cancel.cancelled()` only while waiting on `tick.tick()`, allowing in-flight `intake()`, `execute()`, and `deliver()` calls to observe `cancel` and complete deterministic cleanup/state transitions.
  - Thread `CancellationToken` through `SpecialistRunner::run` / `run_dispatch` and `HttpxTransport`.
- **Regression tests**:
  1. Submit a task, cancel it before dispatch (`cancel_requested` with no dispatch row), run `specialist serve --once`, and assert task transitions to `cancelled`.
  2. Cancel `specialist serve` while a slow tracker subprocess is running and assert the subprocess exits cleanly (not orphaned) and the outbox row is finalized (`uncertain`/clean state) rather than left in `delivering`.

#### `FR-08` [HIGH | Correctness & User-Visible | `fixed`]: `noko serve graphql` Always Returns 401 and All `noko serve` Probes Fail on IPv6 (`--host ::1`)
- **Locations**: `src/composition/serve/http.rs:1-64`, `src/composition/serve/lifecycle.rs:300-316`, `src/composition/serve/application.rs:126-195`
- **Root cause**:
  1. `noko serve` sets `anonymous_scope: None`, so unauthenticated `POST /graphql` from `noko serve graphql` always returns `401 Unauthorized`.
  2. `http.rs:24,27,32` writes `Host: {host}:{port}` without IPv6 brackets, causing `400 Bad Request` for all probes (`status`, `health`, `overview`, `graphql`) whenever `noko serve --host ::1` is running.
  3. `http.rs:43` reads `stream.read_to_end` with no timeout, no byte limit, no chunked-encoding decoding, and no loopback/private-file check on `serve-web.json`.
- **Required behavior**:
  - Separate the three addresses cleanly across `serve/lifecycle.rs`, `serve/application.rs`, and `serve/http.rs`:
    1. **Persisted bind address** (`~/.noko/serve-web.json`, mode `0o600`, read via `noko_fsafe::read_private` with `OwnerCheck { want_dir: false, require_single_link: true, allowed_perm: Some(0o600) }`): parse `host` as a literal `IpAddr` (reject non-IP hostnames) and `port` as nonzero `u16`.
    2. **Verified local dial address**:
       - If `bind_ip.is_loopback()` (`127.0.0.1`, `::1`, etc.): dial `(bind_ip, port)` (verified loopback connection = `true`).
       - If `bind_ip.is_unspecified()` (`0.0.0.0` -> `127.0.0.1`, `::` -> `::1`): dial the corresponding loopback IP on `port` (verified loopback connection = `true`).
       - If `bind_ip` is a concrete non-loopback, non-unspecified IP: `status`, `health`, and `overview` probes may dial `(bind_ip, port)` without any bearer token (verified loopback connection = `false`); `graphql` probe MUST NOT send `probe_token` over a non-loopback connection and MUST fail closed with an explicit error stating that local GraphQL probing requires a loopback or wildcard listener.
    3. **Admitted HTTP `Host:` authority**: format IPv6 literals with brackets (`[{ip}]:{port}` for IPv6, `{ip}:{port}` for IPv4). When `serve` binds an unspecified wildcard address (`0.0.0.0` or `::`), admit the corresponding loopback authority (`127.0.0.1:<port>` for `0.0.0.0`, `[::1]:<port>` for `::`) for connections arriving from `peer.ip().is_loopback()` so standard `noko_httpx` requests to `http://127.0.0.1:<port>` / `http://[::1]:<port>` satisfy `admit()` without disabling `Host` validation.
  - **Ephemeral loopback-only `probe_token`**: when `bound.ip().is_loopback() || bound.ip().is_unspecified()`, mint an ephemeral in-memory random 256-bit `probe_token` persisted only in `0600` `~/.noko/serve-web.json` (atomically removed on exit), never stored in `ApiKeyStore`. Keep `anonymous_scope: None`. Recognize `probe_token` strictly as a `Scope::Read`, non-admin principal (`id = "local-probe"`, owning zero sessions) **only when the accepted TCP peer satisfies `peer.ip().is_loopback()`** (never accepted from remote peers on a wildcard bind).
  - Execute probe HTTP requests via `noko_httpx::HttpxClient` (bounded timeout, bounded response body size, `RedirectPolicy::RefuseRedirects`, proper HTTP/1.1 framing and chunked decoding).
- **Regression tests**: Loopback and wildcard `noko serve` integration tests verifying: (a) `noko serve --host 127.0.0.1 --port 0` and `--host ::1 --port 0` succeed on `status`, `health`, `overview`, and `graphql`; (b) `noko serve --host 0.0.0.0 --port 0` succeeds on `status`, `health`, `overview`, and `graphql` via loopback `127.0.0.1`; (c) unauthenticated `POST /graphql` still returns `401 Unauthorized` and `local-probe` cannot list/read user sessions; (d) a concrete non-loopback persisted host in `serve-web.json` never transmits `probe_token` and fails closed on `graphql` probe.

#### `FR-09` [HIGH | Correctness & User-Visible | `fixed`]: `noko plugin` Fails When Run From `$HOME` and `noko plugin action` Fails Official Catalog Auto-Install
- **Locations**: `src/commands/plugin/config.rs:168-178, 310-321`, `src/commands/plugin/action.rs:69-73`
- **Root cause**: `config::catalog_trust` and `config::approval_for_install` check `work.join(".noko/config.toml")` and `work.join(".noko/plugins")` without checking whether canonical `work == canonical ctx.home`, rejecting user-scope catalog config and user-installed releases as forbidden project-scope config/plugins whenever `cwd == $HOME`. Separately, `plugin/action.rs:69-73` passes `config.keys` directly without resolving `noko_pkg::trust_root::official_trust()` for `OFFICIAL_REGISTRY_ID`, failing verification when official `keys` is omitted/empty.
- **Required behavior**:
  - Skip project-config and project-store checks in `config.rs:168-178` and `config.rs:314-321` when `work.canonicalize()` matches `ctx.home.canonicalize()`.
  - Resolve `CatalogTrust` in `plugin/action.rs:69-73` through the shared official-trust helper used by `exec.rs:123-133` and `acquire.rs:62-72`.
- **Regression tests**:
  1. With `cwd == HOME`, `noko plugin download <id>` and `noko plugin config set-egress --release <id> --allow-host example.invalid` succeed against user-scope config/store (while a distinct project directory with `[plugin.catalog]` or project-installed plugin is still rejected).
  2. `noko plugin action` auto-install resolves the official trust root when `registry_id == OFFICIAL_REGISTRY_ID` and `keys` is empty.

#### `FR-10` [HIGH | Correctness & User-Visible | `fixed`]: Google OAuth Loopback Callback Rejects Multi-Scope (`%20`) and Workspace (`hd`) Callbacks and Aborts on Closed Probes
- **Locations**: `crates/sdk/noko-google-auth/src/callback.rs:54-99`
- **Root cause**: `validate_callback` rejects ASCII space `0x20` (`33..=126`) in percent-decoded `scope` values (breaking all multi-scope Google OAuth redirects), omits `"hd"` (breaking all Google Workspace logins), and `CallbackServer::accept` propagates `conn.respond(400, ...)` write errors (`EPIPE`/`ECONNRESET` from browser speculative preconnects) as fatal login errors while resetting `timeout` per probe (32x timeout amplification).
- **Required behavior**:
  - Add `"hd"` to the allowed query key set in `validate_callback`.
  - Allow ASCII space `0x20` (`32..=126`) specifically for `"scope"` values while keeping `33..=126` for all other keys (`state`, `code`, `error`, `iss`, `authuser`, `prompt`, `hd`).
  - In `CallbackServer::accept`, ignore I/O errors from `conn.respond(400, ...)` on invalid probes so closed preconnect sockets do not abort login, and compute remaining timeout from a single shared deadline across the 32-probe loop.
- **Regression tests**: Loopback tests verifying (a) multi-scope `%20`-delimited `scope` and `hd=example.invalid` callbacks return `Ok(CallbackResult::Code(_))`, (b) control chars / spaces in `state`/`code`/`hd` remain rejected, (c) a client connecting and immediately closing before the real callback does not abort `accept()`, and (d) repeated probes obey the single overall timeout deadline.

#### `FR-11` [HIGH | Correctness & Concurrency-Cancellation | `fixed`]: `ConfinedAcpExecutor` Hardcodes 120s Turn Timeout and Blocks `read_loop` During Permission/Question Requests
- **Locations**:
  - `crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs:38, 208-338, 693-741` (926 lines — split into submodules if edits approach 1000 lines)
- **Root cause**:
  1. `AcpSession::prompt` pins a hardcoded non-resetting 120s `tokio::time::sleep(TIMEOUT)` deadline, unconditionally killing Cursor/Kiro/OpenCode turns longer than 120s even when actively streaming and even when the step timeout is larger.
  2. `Handler::on_request` awaits `opencode::permission(...)` (`:232`) and `self.client.request_question(...)` (`:316-319`) inline on `noko_acp::conn::read_loop`, preventing `read_loop` from reading `$/cancel_request` or concurrent updates/requests while awaiting operator input.
- **Required behavior**:
  - Retain `TIMEOUT` (120s) for `setup::establish` handshake, and remove the hardcoded 120s turn deadline from `AcpSession::prompt` so turn lifetime is controlled by the caller's `cancel` token (step timeout, D18 stall watchdog, operator cancellation).
  - In `Handler::on_request`, perform synchronous validation/admission checks and return `Disposition::Run(Box::pin(async move { ... }))` when delegating to `opencode::permission` or `client.request_question`, moving the async await and `Update::Denied` reporting into the spawned task so `noko_acp::conn::read_loop` stays responsive and delivers `$/cancel_request` cancellations.
- **Regression tests**:
  1. Fake ACP agent streaming chunks past a short test turn timeout/override (or using `tokio::time::pause()` past 120s) completes normally when `cancel` is not triggered, and aborts cleanly when `cancel` fires.
  2. Fake ACP agent sends `session/request_permission` (or `session/request_question`) that blocks awaiting input, then sends `$/cancel_request` for that request ID; verify the handler's `cancel` token fires while awaiting input (impossible when `read_loop` was blocked).

#### `FR-12` [HIGH | Concurrency-Cancellation | `fixed`]: `HttpxClient::post_json` and `PluginCatalog::index` Ignore Timeout and `CancellationToken` During Body Reads
- **Locations**: `crates/foundation/noko-httpx/src/json_post.rs:47-69`, `crates/core/noko-pkg/src/plugin_catalog.rs:44-61`
- **Root cause**: `HttpxClient::execute` bounds only response-header arrival. Both `post_json` and `PluginCatalog::index` subsequently await `read_body(...)` without deadline or `cancel.cancelled()` selection, hanging indefinitely on stalled mid-body responses.
- **Required behavior**:
  - Compute `deadline = self.options.timeout.map(|d| tokio::time::Instant::now() + d)` at entry and guard `read_body(...)` with `tokio::select!` against `cancel.cancelled()` and `tokio::time::timeout_at(deadline, ...)` in both `HttpxClient::post_json` and `PluginCatalog::index` (mapping cancellation/timeout to `HttpxError` / error string cleanly).
- **Regression tests**: Loopback server sending `200 OK` + `Content-Length: 100` headers then stalling body bytes: verify both `post_json` and `PluginCatalog::index` abort promptly on (a) `timeout` expiry and (b) `cancel.cancel()`.

#### `FR-13` [HIGH | Security & Concurrency-Cancellation | `fixed`]: Resend SSRF/Timeout Gaps and Webhooky SSRF, IPv6 Origin Bug, and Unbounded Handshake Read
- **Locations**:
  - `crates/plugins/resend/core/src/transport.rs:81-135`
  - `crates/plugins/webhooky/stream/src/lib.rs:159-238`
- **Root cause**:
  1. **Resend**: `dispatch()` builds `HttpxClient` with `ip_guard: None`, `timeout: None`, `header_timeout: None` and reads body without timeout/cancel, permitting GET redirects to private/loopback/metadata HTTPS IPs and unbounded hangs. Note: `redirect_policy(&Method::GET)`'s cross-origin HTTPS credential-stripping behavior is explicitly tested by `noko-formal-harness` (`resendFollowsRedirect`) and `crates/plugins/resend/core/tests/transport.rs:68-112` and must be preserved.
  2. **Webhooky**: `session()` connects via `TcpStream::connect((host.as_str(), port))` with no `PublicIpGuard`, fails all IPv6 literal origins because `url.host_str()` includes `[` and `]` (producing `TcpStream::connect(("[::1]", port))` and `Host: [[::1]]:port`), and performs the WebSocket upgrade write + byte-by-byte header read loop (`lib.rs:228-238`) with no timeout.
- **Required behavior**:
  - **Resend**: Extend `noko_httpx::IpGuard` with a backwards-compatible default method `fn validate_endpoint_ip(&self, _url: &Url, ip: IpAddr, _port: u16) -> Result<(), HttpxError> { self.validate_ip(ip) }` invoked by `HttpxClient::send_one` (`crates/foundation/noko-httpx/src/client.rs:203-205`) on **every** hop before dialing. In `crates/plugins/resend/core/src/transport.rs`, always configure an `OriginScopedPublicIpGuard` on `ClientOptions`:
    - If the initial request URL is an approved loopback origin (`http://127.0.0.1:<port>` or `http://[::1]:<port>`), permit loopback dialing **only** when the hop's `(scheme, literal_host_ip, resolved_ip, port)` matches that exact approved initial origin.
    - For **every** other hop (any redirect outside that approved origin, including another loopback port, `https://127.0.0.1`, `https://169.254.169.254`, private RFC1918 IPs, or DNS names resolving to non-public IPs), enforce `PublicIpGuard::validate_ip(resolved_ip)` before dialing (`HttpxError::SsrfBlocked`).
    - When the initial request URL is not loopback, enforce `PublicIpGuard` on all hops.
    - Configure bounded `timeout` and `header_timeout` (e.g., 30s) in `ClientOptions` and select `read_body` against `cancel` and the remaining deadline. Preserve `redirect_policy(&Method::GET)` (cross-origin HTTPS credential stripping and `noko-formal-harness` `resendFollowsRedirect`) and one-shot `execute_read_once` redirect refusal.
  - **Webhooky**: Trim surrounding `[` and `]` from IPv6 literals before `lookup_host` and `ServerName::try_from`, format `Host:` cleanly as `[{trimmed}]:{port}` for IPv6, validate every resolved IP against `PublicIpGuard` for non-loopback origins and dial the validated `SocketAddr` directly, and wrap the upgrade write + header read loop in `tokio::time::timeout(config.timeout, ...)`.
- **Regression tests**:
  1. Resend: synthetic loopback tests verifying (a) requests to the approved loopback fixture succeed and `redirect_guard_rejects_downgrade_userinfo_and_strips_origin_change` still passes, (b) a GET redirect from the approved loopback fixture to a different loopback port / non-public destination (e.g. `https://127.0.0.1:<other_port>/...` or `https://169.254.169.254/...`) is rejected before dialing the second listener (asserting zero connections accepted on the second listener), and (c) stalled headers/body fails within timeout.
  2. Webhooky: loopback tests verifying (a) `http://[::1]:<port>` connects with valid `Host: [::1]:<port>`, (b) non-loopback origin resolving to private/loopback IP is refused before connecting, and (c) peer accepting TCP and withholding upgrade headers times out within `config.timeout`.

#### `FR-14` [HIGH | Correctness & Data-Loss | `fixed`]: Apple Calendar/Reminders JXA `nil` Truthiness, Fractional-Second Dates, Empty `source: Some("")` Filter Bypass, and Reminders Window Duplication
- **Locations**:
  - `crates/plugins/apple/native/src/platform/calendar.rs:10-52`
  - `crates/plugins/apple/calendar/src/lib.rs:243-252`
- **Root cause**:
  1. In macOS JXA, bridged Objective-C `nil` is truthy (`Boolean(x) === true`, `x.isNil() === true`, `ObjC.unwrap(x) === undefined`). `text(x)` returns `undefined` on `nil` (dropping JSON fields and failing serde), `date(s)` never throws on `nil`, and `if (!e)` / `if (!r)` never detect missing items. Furthermore, default `NSISO8601DateFormatter` rejects fractional-second RFC 3339 timestamps produced by `chrono::DateTime::to_rfc3339()`.
  2. `input.filter.source ? ... : null` treats `source: Some("")` as falsy, bypassing source filtering and returning all calendars; `inSource` also conflates null `c.source` with `""`.
  3. `CalendarService::reminders` calls `paginate(filter, page, |window| self.native.calendar_reminders(window))`, which splits `start..end` into 30-day windows, while `calendar.rs:27-35` ignores `start`/`end` and returns all reminders on every window, producing N duplicated copies.
- **Required behavior**:
  - Add `function isNil(x) { return !x || (typeof x.isNil === 'function' && x.isNil()); }` in `calendar.rs` JXA script and use `isNil` in `text()`, `inSource()` (returning `false` when `isNil(c.source)`), `date()`, and `save`/`remove`/`saveReminder`/`removeReminder`.
  - In `date(s)`, parse with `NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds` first, falling back to `NSISO8601DateFormatWithInternetDateTime`, and throw `Error('invalid date')` when `isNil(d)`.
  - Check `input.filter.source !== null && input.filter.source !== undefined` in both `events` and `reminders` so `source: Some("")` filters against `inSource`, matches no calendar, and short-circuits to `[]`.
  - In `CalendarService::reminders` (`calendar/src/lib.rs:243-252`), keep `formal_hooks::query_windows`/`paginate` untouched, and prevent multi-window duplication: if `filter.start.is_some() || filter.end.is_some()`, filter reminders against the `[start, end]` window or execute a single non-windowed paginated query when EventKit returns all reminders in `calendars` (specifically: if reminders do not carry a due/completion date filter in `ReminderDto` and `calendar.rs` uses `predicateForRemindersInCalendars`, either reject `start`/`end` on reminders with `InvalidArgument` OR query once with `CalendarFilter { source: filter.source.clone(), start: None, end: None }` and document the contract; rejecting unsupported `start`/`end` on `reminders` or filtering in JXA by `dueDateComponents`/`completionDate` before returning avoids silent data duplication. **Decision**: filter in JXA when `start`/`end` are set by comparing reminder `dueDateComponents` (converted via `NSCalendar.currentCalendar.dateFromComponents`) or `completionDate` against `[start, end)`—and if a reminder has neither date, exclude it from date-bounded queries—so `CalendarService::reminders` pagination across 30-day windows returns each matching reminder at most once with zero changes to `formal_hooks::query_windows`/`paginate`!).
- **Regression tests**:
  1. `osascript -l JavaScript` fixture tests in `calendar.rs` covering (a) ObjC `nil` proxy (`isNil() => true`) in `text()`, `date()`, `save`, `remove`, `saveReminder`, `removeReminder`, (b) fractional-second RFC 3339 date parsing (`2026-01-01T00:00:00.500Z`) and invalid date rejection, (c) `filter.source = ""` returning `[]` without invoking EventKit, and (d) date-window filtering of reminders across adjacent 30-day windows without duplicates.

#### `FR-15` [HIGH | Concurrency-Cancellation]: Apple EventKit/TCC JXA `ObjC.block` Background-Queue `SIGABRT` (`FR-15a`: `deferred-1.1`) and Permission Runner 30s vs 120s Timeout Mismatch (`FR-15b`: `fixed`)
- **Locations**:
  - `crates/plugins/apple/native/src/platform/calendar.rs:31-33`
  - `crates/plugins/apple/native/src/platform/scripts.rs:11, 14, 17, 20`
  - `crates/plugins/apple/native/src/platform/permissions.rs:32-45, 86-105`
  - `crates/plugins/apple/osa/src/lib.rs:121-168`
- **Baseline reproduction evidence**:
  - Recorded synthetic macOS arm64 reproduction (isolated `HOME` and `NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/fr15/`, touching no live Calendar/Contacts/TCC permissions): **`target/IMPL-07/evidence/FINAL-REVIEW/fr-15-baseline.log`**.
  - Observed result: `/usr/bin/osascript -l JavaScript target/IMPL-07/tmp/final-review/fr15/repro.js` aborts with `NSInternalInconsistencyException` inside `JavaScriptAppleEvents` (`JSOCForwardInvocation`) on `_dispatch_worker_thread2`, `EXIT_STATUS=134` (`SIGABRT`).
- **Independent Dispositions**:
  1. **`FR-15a` (`deferred-1.1`) — Background-queue `ObjC.block` `SIGABRT`**:
     - **Affected shipped operations (5)**:
       - `calendar.rs:31-33`: `reminders` (`EKEventStore.fetchRemindersMatchingPredicateCompletion`)
       - `scripts.rs:11`: `request_permission("calendar" | "calendars")` (`EKEventStore.requestFullAccessToEventsWithCompletion` / `requestAccessToEntityTypeCompletion`)
       - `scripts.rs:14`: `request_permission("reminders")` (`EKEventStore.requestFullAccessToRemindersWithCompletion` / `requestAccessToEntityTypeCompletion`)
       - `scripts.rs:17`: `request_permission("contacts")` (`CNContactStore.requestAccessForEntityTypeCompletionHandler`)
       - `scripts.rs:20`: `request_permission("microphone")` (`AVCaptureDevice.requestAccessForMediaTypeCompletionHandler`)
     - **Unaffected permission operations**: `status_script()` (`scripts.rs:3-6`), `accessibility` (`scripts.rs:23`), `automation:*` (`scripts.rs:25-28`), and `full_disk_access` (`scripts.rs:29-31`) do not invoke background `ObjC.block` completion handlers.
     - **Reason for 1.1 deferral**: EventKit/Contacts/AVFoundation provide no synchronous non-block ObjC APIs for these calls, and JXA `JavaScriptAppleEvents` cannot safely execute `ObjC.block` on background GCD threads. Fixing this cleanly requires a compiled, signed native Swift/ObjC helper binary using `DispatchSemaphore` (per `D16`, parallel to the 1.1 AVFoundation voice capture helper in `impl-plans/records/p7-decisions.md:118`), which requires macOS signing and packaging outside the 1.0 repair scope. Document `FR-15a` with the link to `target/IMPL-07/evidence/FINAL-REVIEW/fr-15-baseline.log` in `target/IMPL-07/evidence/FINAL-REVIEW/final-review.md`.
  2. **`FR-15b` (`fixed`) — `SystemOsaRunner` 30s deadline vs 120s interactive permission wait mismatch**:
     - **Problem**: `SystemOsaRunner` (`crates/plugins/apple/osa/src/lib.rs:143`) hardcodes a 30s subprocess deadline for every script, whereas `PlatformCapabilities::request` (`permissions.rs:86-105`) invokes interactive OS permission prompts (`scripts.rs:11-31`, polling up to 120s), prematurely killing prompts after 30s as `NativeFailure`.
     - **Required behavior**: Add a backwards-compatible default method `run_with_timeout(&self, script: &str, timeout: std::time::Duration)` on `OsaRunner` (defaulting to `self.run(script)` for existing fake/mock implementations) implemented by `SystemOsaRunner` to set `spec.deadline = Some(chrono::Utc::now() + timeout)` (clamped to a safe upper bound, e.g. `1..=180s`), and use a 130s runner deadline in `PlatformCapabilities::request` while keeping the 30s default for non-interactive OSA calls.
     - **Regression test**: Unit test in `noko-plugin-apple-osa` and `noko-plugin-apple-native` verifying `PlatformCapabilities::request` passes the extended permission timeout (`>= 120s`) while `status` and non-interactive calls retain the 30s default.

---

### 3.3 Medium Findings

#### `FR-16` [MEDIUM | Security | `fixed`]: Missing Routine Owner Enforcement on GraphQL Queries and Mutations
- **Locations**:
  - `crates/core/noko-store-sqlite/src/routine.rs:60-90, 185-221`
  - `crates/services/noko-graphql/src/routine/mod.rs:53-102, 134-195, 485-551, 648-700`
- **Root cause**:
  1. `RoutineRecord` (`crates/foundation/noko-routine/src/record.rs:17-39`) does not carry an `owner` field; instead, the host persists owner metadata in SQLite JSON (`json_extract(record, '$.owner')`, written by `db::create_with_owner` and read by `db::owner`).
  2. `routines`, `routine`, `set_routine_status`, `set_routine_overlap_policy`, and `delete_routine` invoke `with_service` (`principal = None`) without checking persisted SQLite owner metadata, allowing one `Scope::Operate` principal to read, disable, modify overlap, or delete another principal's routines.
  3. Filtering records in the GraphQL resolver after `db::list` executes `ORDER BY id LIMIT ?` would hide owned routines whenever foreign routines sort ahead of them.
- **Required behavior**:
  - Extract caller principal and `enforce_owner = !principal.locally_trusted && !principal.scope.allows(Scope::Admin)` in `routines`, `routine`, `set_routine_status`, `set_routine_overlap_policy`, `delete_routine`, and `complete_routine`, passing both into `with_service_as` / `Adapter`.
  - **Owner-scoped listing before `ORDER BY` and `LIMIT`**: Add `db::list_owned(tx, filter, owner: &str)` (or extend `db::list` with `owner: Option<&str>`) in `crates/core/noko-store-sqlite/src/routine.rs` adding `json_extract(record, '$.owner') = ?` to the SQL `WHERE` clause alongside `status` and `workflow` **before** `ORDER BY id LIMIT ?`. When `enforce_owner` is true, `Adapter::list` calls the owner-filtered SQL query.
  - **Transactional owner verification on read and protected mutations**:
    - In `Adapter::load`, when `enforce_owner` is true, verify `db::owner(tx, id)?.as_deref() == Some(caller_owner)` inside the same read transaction as `db::get(tx, id)`, returning `Ok(None)` (surfaced as `"routine not found"` / `"INVALID_ROUTINE"`) for foreign, unowned (`NULL`), or missing records.
    - Inside `Adapter::compare_write`'s `immediate_transaction` (`routine/mod.rs:166-187`), when `enforce_owner` is true and `expected.is_some()` (any update or delete), verify `db::owner(tx, id)?.as_deref() == Some(caller_owner)` atomically before executing `db::update` or `db::delete`, refusing foreign or unowned records without mutating state.
  - Preserve host-assigned `owner` on creation (`db::create_with_owner`) and preserve existing `Scope::Admin` and `locally_trusted` visibility (`enforce_owner = false`).
- **Regression tests**:
  1. Cross-owner GraphQL/HTTP test (`noko-server --test routine_http` and `noko-graphql`): Principal A creates routine `"a-foreign"` (sorting before `"b-owned"`), Principal B creates `"b-owned"`, plus an unowned routine `"0-unowned"`:
     - Principal B querying `routines(filter: { limit: 1 })` receives `["b-owned"]` (not empty).
     - Principal B cannot read (`routine`), mutate (`setRoutineStatus`, `setRoutineOverlapPolicy`), complete, or delete (`deleteRoutine`) `"a-foreign"` or `"0-unowned"`.
     - Principal A and `Scope::Admin` retain expected access.

#### `FR-17` [MEDIUM | Security & Reliability | `fixed`]: Apple Container Post-Exit `projection.revalidate()` Gap and 4096-Byte Recovery `list` Truncation
- **Locations**: `crates/services/noko-sandbox/src/container_run/apple/launch.rs:465, 491`, `crates/services/noko-sandbox/src/container_run/apple/custody.rs:128`
- **Root cause**: Post-exit checks at `launch.rs:465` and `491` check `!unchanged(&mounts)` without calling `projection.revalidate()`, missing mutations occurring in the final `<20ms` before container exit. In `custody.rs:128`, `container list --all --quiet` uses `output_limit = Some(4096)` (versus `1024 * 1024` in `launch.rs:223`), silently failing stale-container retirement and bricking `MountStagingCustody::open` with `CustodyBacklog` when >~110 containers exist.
- **Required behavior**:
  - Check `drift |= !unchanged(&mounts) || projection.as_ref().is_some_and(|p| p.revalidate().is_err());` at both `launch.rs:465` and `491`.
  - Raise `command.output_limit` in `custody.rs:128` to `Some(1024 * 1024)`.
- **Regression tests**:
  1. Synthetic Apple Container launch test mutating projected binary after container exit triggers `drift` / fail-closed error.
  2. `custody.rs` recovery test with `container list --all --quiet` returning >4096 bytes succeeds and retires the stale record.

#### `FR-18` [MEDIUM | Concurrency-Cancellation | `fixed`]: `noko-acp` Post-Cancel Hang and `noko-procrun` / `noko-ai-agents` Process-Group Drop Leak, Inherited FD Retention, and Unbounded `on_line` Buffer
- **Locations**:
  - `crates/sdk/noko-acp/src/conn.rs:229-250`
  - `crates/foundation/noko-procrun/src/runner_unix.rs:97-104, 130, 148-156, 220-248`
  - `crates/ai-agents/noko-ai-agents/src/driver/proc/spawn.rs:32, 104-144`
- **Root cause**:
  1. `Conn::call_with_admission_cancel` (`conn.rs:248`) awaits `receiver.await` unconditionally after sending `$/cancel_request`, hanging forever if a peer ignores cancellation.
  2. Dropping `runner_unix::run_tracked` (or `run_streaming_lines` in `noko-ai-agents`) mid-flight does not signal `-pgid`, leaking child/grandchild process groups.
  3. `run_tracked` keeps `spec.extra_files` open in the parent until the child exits (blocking pipe EOF).
  4. `drain` (`runner_unix.rs:148-156`) buffers `pending` without bound when `on_line` is set and `output_limit` is `None`.
- **Required behavior**:
  - In `conn.rs:248`, bound post-cancel `receiver.await` with a short grace timeout (e.g., 250ms) and return `Err(cancelled_error())` on expiry (letting `PendingGuard` remove the pending ID).
  - In `runner_unix.rs`, call `spec.extra_files.clear()` immediately after `spawn(&spec)?`, add a drop guard that kills `-pgid` and `child.start_kill()` if dropped before `ConfirmedStopped` (unless ownership was transferred to `UnverifiedProcess`), and bound `drain`'s `pending` buffer using `cap` (defaulting to a safe maximum e.g. `1 MiB` if both `cap` and `output_limit` are `None`). Add a matching `-pgid` drop guard in `noko-ai-agents/src/driver/proc/spawn.rs`.
- **Regression tests**:
  1. `noko-acp`: `Conn::call` cancelled against a silent peer returns cancelled error promptly without calling `Conn::close`.
  2. `noko-procrun`: dropping a `SystemProcessRunner::run` future terminates the child process group; pipe end passed in `extra_files` observes EOF when child closes it while still running; `on_line` with `stdout_limit` and `output_limit: None` bounds memory on newline-free output.

#### `FR-19` [MEDIUM | Concurrency-Cancellation & Reliability | `fixed`]: `noko-fsafe` `ensure_private_dir` Concurrent `EEXIST` Failure and `noko-server` Transient `accept()` Teardown
- **Locations**:
  - `crates/foundation/noko-fsafe/src/private.rs:33-42`
  - `crates/services/noko-server/src/listener.rs:111-115`
  - `crates/services/noko-server/src/listener/unix.rs:64-65`
- **Root cause**:
  1. `walk_private` treats `Errno::EXIST` from `mkdirat` as an error (`FsafeError::AlreadyExists`) instead of re-statting and verifying the concurrently created directory under `SYMLINK_NOFOLLOW` + `check_owner_policy`.
  2. `noko-server` TCP and Unix listeners abort the entire server on any transient `accept()` error (`ECONNABORTED`, `ECONNRESET`, `EINTR`, `EMFILE`/`ENFILE`).
- **Required behavior**:
  - In `private.rs:36-37`, ignore `Errno::EXIST` from `mkdirat` and fall through to the existing `statat(SYMLINK_NOFOLLOW)` + `open_dir` + `check_owner_policy` checks.
  - In `listener.rs` and `listener/unix.rs`, `continue` on `ConnectionRefused | ConnectionAborted | ConnectionReset | Interrupted | WouldBlock`, and sleep briefly (50ms, cancellable via `select!`) on `EMFILE`/`ENFILE` instead of breaking the accept loop.
- **Regression tests**:
  1. Multi-threaded `ensure_private_dir` barrier test creating the same nested directory concurrently succeeds on every thread (while still rejecting a racing symlink/file).
  2. Unit test for the listener accept-error classifier confirming transient and fd-exhaustion errors recover rather than terminating.

#### `FR-20` [MEDIUM | User-Visible & Concurrency-Cancellation | `fixed`]: Shipped `noko` CLI Cancellation, Timeout, Profile Token, and Help Alignment Defects
- **Locations**:
  - (a) `src/commands/tui.rs:109-111` (profile socket `operator.token` lookup)
  - (b) `src/commands/tui.rs:123-125`, `crates/tui/noko-tui/src/app.rs:22-37` (SIGTERM leaves terminal in raw mode)
  - (c) `src/commands/run/remote.rs:17-48, 107-139` (30s hardcoded HTTP timeout + silently ignored local-only flags)
  - (d) `src/commands/services/instance.rs:476-480`, `src/composition/instances/client.rs:23-88` (blocking Unix socket read ignoring `CancellationToken`)
  - (e) `src/cli/mod.rs:137-145` (`noko mesh serve` exits 1 on graceful SIGINT/SIGTERM)
  - (f) `src/commands/sandbox/run.rs:135, 217-221` (`--help` documents `--env NAME=VALUE` while runtime expects `--env NAME` per `command.md:382`)
- **Required behavior**:
  - (a) Derive token directory from `socket.parent()` in `tui.rs:109-111` rather than `ctx.app_root`.
  - (b) Propagate `CancellationToken` into `noko_tui::app::run_terminal` / `App::run` so SIGTERM exits the event loop immediately and runs terminal cleanup (`LeaveAlternateScreen`, `disable_raw_mode`).
  - (c) Set `ClientOptions.timeout` in `run/remote.rs` from `args.timeout_ms.map(Duration::from_millis)` (or `None` when omitted, governed by `cancel`), and reject all remaining local-only flags (`--attach`, `--allow-git-commit`, `--allow-git-push`, `--runtime-environment-file`, `--supervisor-mode`, `--sandbox`, etc.) with `ExitStatus::Usage`.
  - (d) Make `instances::client::request` async using `tokio::net::UnixStream` + `tokio::select!` on `cancel.cancelled()`, dropping the stream immediately upon cancellation.
  - (e) Route `mesh serve` through `signals::run_serve` in `src/cli/mod.rs:139` so graceful SIGINT/SIGTERM returns `ExitStatus::Success` (0).
  - (f) Align `src/commands/sandbox/run.rs:135` USAGE to `[--env NAME]...` (matching `design-docs/specs/command.md:382`) and reject `--env` values containing `=` with `UsageError` (exit 2).
- **Regression tests**: Targeted red/green unit/integration tests for each of (a)–(f) (using isolated `HOME`/`NOKO_STATE_DIR` and loopback/Unix-socket/mock fixtures).

#### `FR-21` [MEDIUM | Security & Reliability | `fixed`]: Unbounded Plugin File/Stdin Reads, Missing `web` Core Timeouts, and macOS `/tmp`/`/var` Symlink Rejections
- **Locations**:
  - (a) `crates/plugins/resend/cli-writer/src/lib.rs:26`, `crates/plugins/web/cli/src/rest_cli.rs:111`, `crates/plugins/web/cli/src/lib.rs:240-243`, `bins/noko-anydoc/src/main.rs:12`, `crates/plugins/apple/cli/src/lib.rs:318, 365`, `crates/plugins/s3/backend-posix/src/backend.rs:120-122, 221`
  - (b) `crates/plugins/web/core/src/transport.rs:73-154`
  - (c) `crates/foundation/noko-fsafe/src/private.rs`, `crates/plugins/s3/backend-upstream/src/lib.rs:60-64`, `crates/plugins/wrike/core/src/auth/file_store.rs:57`, `crates/plugins/youtube/core/src/store.rs:49`, `crates/plugins/google-service/admin/src/lib.rs:166`, `crates/plugins/meta-marketing/core/src/secure_file.rs:37`
- **Required behavior**:
  - (a) Bound file/stdin reads before allocation using explicit byte caps (`std::io::Read::take(limit + 1)` / `noko_fsafe` bounded read); stream SHA-256 hashing in `PosixBackend::head_object` instead of reading the whole object into a `Vec<u8>`, and enforce `max_object_bytes` on `PosixBackend::read`.
  - (b) Add bounded connect, header, and total request timeouts (e.g., 30s default, configurable) inside `crates/plugins/web/core/src/transport.rs`.
  - (c) Provide a shared `PrivateDirOptions::platform_defaults()` helper in `noko-fsafe` allowing root-owned `/tmp` and `/var` symlinks on `#[cfg(target_os = "macos")]` (empty on non-macOS), and adopt it in the five plugin store/staging call sites.
- **Regression tests**: Oversized file/stdin rejection tests, streaming `PosixBackend::head_object` ETag parity test, slow-peer timeout test for `web/core/src/transport.rs`, and macOS `/tmp`-path test for `ensure_private_dir` with `platform_defaults()`.

#### `FR-22` [MEDIUM | Correctness | `fixed`]: `noko-gitexec` Rejects Leading-`-` Filenames in `update-index --cacheinfo`
- **Locations**: `crates/core/noko-gitexec/src/plumbing.rs:10-48`, `crates/core/noko-gitexec/src/process.rs:65-115`, `crates/core/noko-gitexec/src/prepare.rs:49-87, 325-356`
- **Root cause**: `commit::validate` (`commit.rs:198-209`) accepts valid relative paths containing leading `-` and/or commas `,` (rejecting only leading `/` or `:`, `\0`/`\r`/`\n`, `.`/`..`, and `.git`), and all other `GitPlumbing` commands accept them after `--`, but `plumbing.rs:43-45` passes `path` as an argv operand through `operand(path)` which rejects leading `-`, turning valid commits into `CommitError::Ambiguous`.
- **Required behavior**:
  - Keep bare `["update-index", "-z", "--index-info"]` **rejected** by generic `GitPlumbing::try_from(&[String])` so generic argv admission can never approve an index-mutation command without a validated single-file edit.
  - Bind the validated single-file index edit directly into `GitPlumbing` (storing an immutable `stdin: Option<Vec<u8>>` field populated exclusively by a dedicated constructor `GitPlumbing::stage_index_entry(mode: &str, oid: &str, hash_len: usize, path: &str) -> Result<Self, FsafeError>`):
    - Validate `mode` is `"100644" | "100755"`.
    - Validate `oid` with the exact repository object-ID validator (exact `hash_len` — `40` for SHA-1 or `64` for SHA-256 — lowercase ASCII hex digits, matching `prepare::oid`).
    - Validate `path` with the exact repository path rules from `commit::validate` (non-empty, does not start with `/` or `:`, contains no `\0`/`\r`/`\n`, no empty/`. `/`..` components, first component `!= ".git"`), preserving leading dashes (`-notes.md`), commas (`notes,2026.md`), and combined filenames (`-notes,2026.md`).
    - Generate the exact single-record NUL-terminated stdin payload `format!("{mode} {oid}\t{path}\0").into_bytes()` inside `GitPlumbing::stage_index_entry` bound to `arguments = ["update-index", "-z", "--index-info"]`.
  - In `GitInvocation::command` (`process.rs`), populate `spec.stdin` from `arguments.stdin()` whenever bound, and in `prepare::Session` execute `GitPlumbing::stage_index_entry(mode, &hash, hash_len, path)` through an entry point that never allows caller-supplied stdin to overwrite a bound `GitPlumbing` stdin while preserving private-index custody (`GIT_INDEX_FILE`).
- **Regression tests**:
  1. End-to-end `noko-gitexec` commit tests asserting that `-notes.md`, `notes,2026.md`, and `-notes,2026.md` all stage and appear unchanged in the committed tree (with `-notes.md` failing on baseline).
  2. `GitPlumbing` admission tests asserting: (a) `GitPlumbing::try_from(&["update-index", "-z", "--index-info"])` is rejected; (b) `GitPlumbing::stage_index_entry` rejects invalid modes (e.g. `"120000"`, `"100600"`), invalid/wrong-length/uppercase/non-hex object IDs, and disallowed paths (`""`, `"/abs"`, `":foo"`, `"../escape"`, `".git/config"`, embedded `\0`/`\r`/`\n`); and (c) all existing `GitPlumbing` rejection tests remain green.

---

### 3.4 Low Findings

#### `FR-23` [LOW | Correctness & User-Visible | `fixed`]: Fresh-Install `apple::admission` Error, `noko-x-reader` Shadowed Help, and Plugin `-V` Flag Parity
- **Locations**:
  - (a) `src/composition/apple.rs:122-125`
  - (b) `bins/noko-x-reader/src/main.rs:33-62`
  - (c) `crates/plugins/apple/cli/src/lib.rs:105,204`, `crates/plugins/webhooky/cli/src/lib.rs:39`, `crates/plugins/resend/cli/src/runner.rs:62`, `bins/noko-instagram-writer/src/main.rs:10`, `bins/noko-tiktok-business-reader/src/main.rs:29`, `crates/plugins/x/cli/src/lib.rs:48`
- **Required behavior**:
  - (a) Ensure `ctx.app_root` exists via `noko_fsafe::ensure_private_dir(&ctx.app_root, &noko_fsafe::PrivateDirOptions::platform_defaults())` before `canonicalize()` in `apple::admission`.
  - (b) In `bins/noko-x-reader/src/main.rs`, let `READER_HELP` and `reader_stream` (`STREAM_HELP`) handle subcommand `--help`/`-h` before generic usage fallback, and do not treat arbitrary trailing `help` arguments as global help.
  - (c) Accept `"-V"` alongside `"--version"` in the listed plugin CLIs.
- **Regression tests**: Fresh-`HOME` `apple::admission` test, `noko-x-reader stream --help` printing `STREAM_HELP`, and `-V` version output tests for the updated plugin CLIs.

---

## 4. Red/Green Verification and Evidence Contract

### 4.1 Implementation Order and Parallelization Guidance

Repairs group into disjoint crate slices to avoid lock/file contention during implementation:
1. **Security & Auth slice**: `FR-01` (`noko-graphql`, `noko-store-sqlite/session`, `src/composition/graphql_views`), `FR-02` (`src/composition/serve/tui_*`), `FR-16` (`noko-store-sqlite/routine`, `noko-graphql/routine`), `FR-08` (`noko-server/application`, `src/composition/serve/http.rs`, `lifecycle.rs`, `application.rs`).
2. **Core/Foundation/Runtime slice**: `CR-01` (`noko-server/local_git/push.rs`), `FR-12` + `FR-13` `IpGuard` hook (`noko-httpx`, `noko-pkg`), `FR-18` (`noko-acp`, `noko-procrun`, `noko-ai-agents`), `FR-19` (`noko-fsafe`, `noko-server/listener`), `FR-22` (`noko-gitexec`), `FR-10` (`noko-google-auth`), `FR-11` (`noko-ai-agents/acp_external`).
3. **Orchestrator/Mesh/Store slice**: `FR-03` (`noko-orchestrator/merge_queue`), `FR-04` (`noko-knowledge`), `FR-05` (`noko-search`, existing dependencies only), `FR-06` (`noko-mesh`, with `node.rs`/`transport.rs` split <1000 lines), `FR-17` (`noko-sandbox/apple`).
4. **CLI & Specialist slice**: `CR-03` + `FR-07` (`src/commands/work/specialist/*`), `CR-05` (`src/commands/maintenance/gc.rs`), `CR-06` (`noko-plugin`, `src/commands/plugin.rs`), `CR-08` (`src/cli/mod.rs`), `FR-09` (`src/commands/plugin/*`), `FR-20` (`tui`, `run/remote`, `instance`, `mesh`, `sandbox/run`), `FR-23(a)` (`src/composition/apple.rs`).
5. **Plugins & Parity Mock slice**: `CR-02` (`noko-parity`), `CR-04` (`x/read`), `CR-09` (`wrike/core`), `FR-13` (`resend/core`, `webhooky/stream`), `FR-14` + `FR-15b` (`apple/osa`, `apple/native`, `apple/calendar`), `FR-21` (`resend`, `web`, `anydoc`, `apple/cli`, `s3`, `wrike`, `youtube`, `google-service`, `meta-marketing`), `FR-23(b)(c)` (`noko-x-reader`, plugin CLIs).

### 4.2 Required Evidence Artifacts (`target/IMPL-07/evidence/FINAL-REVIEW/`)

1. **`target/IMPL-07/evidence/FINAL-REVIEW/final-review.md`**:
   - Summary table and detailed entries for every finding (`CR-01`..`CR-09`, `FR-01`..`FR-23`, with `FR-15a` and `FR-15b` listed distinctly) grouped by severity (`critical`, `high`, `medium`, `low`) with explicit status (`fixed`, `not-a-defect`, or `deferred-1.1` with reason), exact `file:line`, red-test failure reference, green-test pass reference, and verification log pointer.
2. **Verification logs** under `target/IMPL-07/evidence/FINAL-REVIEW/` (every log must record the exact command line and `EXIT_STATUS=<n>`):
   - Red/green focused `nextest` logs per touched crate (using substring/module-qualified filters and `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1`).
   - Red/green release lint check logs for `CR-09`: `CARGO_TERM_QUIET=true mise exec -- cargo rustc --release --locked --offline -p noko-plugin-wrike-core -- -D unused-mut` (red baseline fails with `EXIT_STATUS=101` on `unused_mut` at `executor.rs:201:68`; green repaired exits `0` with 0 warnings) plus debug test pass for `test_origin`.
   - Baseline synthetic reproduction log for `FR-15a`: `target/IMPL-07/evidence/FINAL-REVIEW/fr-15-baseline.log` (`EXIT_STATUS=134`).
   - Full workspace gates (all must exit `0` after the final edit):
     - `CARGO_TERM_QUIET=true mise exec -- cargo fmt --all -- --check`
     - `CARGO_TERM_QUIET=true mise exec -- cargo clippy --workspace --all-targets --locked --offline -- -D warnings`
     - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --workspace --locked --offline`
     - `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-archtest`
     - `cd formal && mise exec -- lake build` (using mise's `lake` first on PATH).
   - File-size audit confirming every touched `.rs` file is `< 1000` lines.

---

## 5. References

- `design-docs/specs/command.md`
- `design-docs/specs/decisions.md`
- `impl-plans/records/p7-decisions.md`
- `.claude/skills/rust-coding-standards/SKILL.md`
