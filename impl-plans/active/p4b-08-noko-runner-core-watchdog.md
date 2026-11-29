# IMPL-04B Wave 4: Workflow Runner Core and D18 Node Stall Watchdog (noko-runner Part 1)

**Plan ID**: `p4b-08-noko-runner-core-watchdog`
**Status**: Ready
**Parent Umbrellas**: `impl-plans/active/p4-runner-core.md` (R1–R5 core), `impl-plans/active/p4-node-stall-recovery.md` (W2–W5)
**Depends On**: `[]` (`p4b-03-noko-store-sqlite-extensions` and `p4b-06-noko-distributed` already landed at HEAD `9fc83db`; Wave 1 parallel with `p4b-07-noko-specialist`)
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §7.1–7.2, §12 `U-P4-01..05`, `U-P4-08`, `U-P4-10`); `design-docs/specs/design-node-stall-recovery.md` (§§1–11); `design-docs/specs/decisions.md` (`D12`, `D15`, `D18`, `D19`, `D20`, `D21`); `formal/NokoSpec/Core/{RunnerCore,NodeStallWatchdog}.lean`

---

## 1. Intent, Context, and Ownership

Implement the sequential runner core and first-class **D18 Node Stall Watchdog & Escalating Recovery** in `crates/core/noko-runner` strictly over SQLite-free `noko-session`, `noko-workflow`, `noko-loop`, `noko-distributed`, and Layer 0 Foundation traits (with real `noko-store-sqlite` + `noko-memory` E1 watchdog/reopen tests strictly in external `crates/core/noko-runner/tests/` via `[dev-dependencies]`):

1. Runner preflight, entry modes (`Fresh`, `Resume`, `Rerun`), step budget resolution (`Cli` vs `ComputedDefault = max(1, steps.len() + max_loop)`), pre-persist `SessionExecutionAdmission` (`U-P4-05`), step loop with staged-publication replay priority, and `RunEndObserver`.
2. All 6 node dispatchers (`Agent` and `Stdio` on the normal dispatch path via runner-owned `MonitoredNodeAdapter` / `MonitoredStdioExecutor` carrying `AttemptExecutionContext` with live `ObservedBackendEvent` progress, heartbeat classification, optional `BackendSessionId`, receipt-gated activity, and per-attempt `CancellationToken`, plus backward-compatible bridges for `noko-session::contracts::{NodeAdapter, StdioNodeExecutor}`; `Plugin` consuming preflight-bound `ValidatedStep.plugin_target` through optional `PluginResolver` + async `PluginExecutor`; `Projection`; `Sleep`; and `Placed` routing via `DistributedNodeExecutor` carrying `ValidatedStep.plugin_target` unchanged per `IMPL-04B-DR-04` with zero silent local fallback).
3. `StepSupervisor`, strict outcome-race precedence (`parent_cancel > supervisor_deadline > normal_completion > watchdog_claim`), structured Tokio `JoinSet` draining (`U-P4-04`), and unmasked cancellation finalization.
4. Prompt size guard (`400_000` UTF-8 bytes, selective `>= 4096B` spilling under `PinnedRoot` `0600`, 256-grapheme preview, post-compaction `BotContext.memory_block`), SQLite-free memory trait orchestration (4-layer merge, root precedence/confinement, 6 excluded memory plugins, inbox + success/failure outbox), ordered activity threading, and `ScenarioAdapter`.
5. Complete D18 Node Stall Watchdog (`stall/{mod,decision,progress,watchdog,resume,handover}.rs`): pure `decide_stall_action` and `decide_delivery_failure_action` matching `NodeStallWatchdog.lean`, `ProgressTracker` + non-blocking `WorkspaceFingerprintProbe` (`U-P4-02`), pre-send baseline preservation across delivery error/timeout (`U-P4-10`), non-terminal `ExecutionStatus::Failed` + `FailureKind::Stalled` durable settlement (`keeps_session_running = true`, never `Cancelled`), crash-resume charge & recomposed-prompt reconstruction (`U-P4-01`), and UTF-8 char-boundary `<= 8192B` redacted handover synthesis via `WorkspaceSummaryProvider` (`U-P4-03`).

### Write Ownership

- **writePaths**: `crates/core/noko-runner/src`, `crates/core/noko-runner/tests`, `impl-plans/active/p4b-08-noko-runner-core-watchdog.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, or any crate outside `crates/core/noko-runner/`.
- Do NOT import `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-memory`, or `noko-bot` anywhere in `crates/core/noko-runner/src/` (`D19`, `U-P4-08`, `IMPL-04B-DR-03`).
- Do NOT implement nested/cross-workflow/dynamic/fanout/loop-guard/rerun-history/git-finalization in this plan (owned by Wave 5 `p4b-09-noko-runner-nested-fanout-e1`); expose clean internal dispatch/hook seams in `runner.rs` so Wave 5 plugs them in cleanly.
- Do NOT use `ExecutionStatus::Cancelled` for watchdog-stopped attempts, do NOT slice UTF-8 strings by raw byte index, do NOT hardcode `PATH` in `WorkspaceSummaryProvider`, and do NOT spawn detached/unjoined tasks.
- Do NOT use `unsafe`, `std::env` in `src/`, or `"gateway"` in diagnostics; keep every `.rs` file strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- W1 stall policy & handover template rendering: `crates/core/noko-workflow/src/model/policy.rs:{StallRecoveryPolicy, ResolvedStallPolicy, resolve_stall_recovery, validate_stall_policy_fields, validate_resolved_stall_policy, render_handover_template}` and `crates/core/noko-workflow/src/validate.rs:{DefaultValidator, validate_entry_modes, validate_request_stall_override}`.
- Session contracts & `send_observed_follow_up` + 5 D18 `RunEvent` variants: `crates/core/noko-session/src/contracts.rs` and `crates/core/noko-session/src/store.rs`.
- Placed execution & worker contracts: `crates/core/noko-distributed/src/dispatch.rs`.
- Redaction & pinned roots & fake clock: `crates/foundation/noko-redact/src/lib.rs`, `crates/foundation/noko-fsafe/src/root.rs:Root`, `crates/foundation/noko-clock/src/lib.rs:{Clock, FakeClock}`.
- Formal proofs: `formal/NokoSpec/Core/RunnerCore.lean`, `formal/NokoSpec/Core/NodeStallWatchdog.lean`.

---

## 3. Deliverables and Contracts

Split cleanly under `crates/core/noko-runner/src/` (`lib.rs`, `error.rs`, `preflight.rs`, `entry.rs`, `runner.rs`, `dispatch/{mod,agent,stdio,plugin,projection,sleep,placed}.rs`, `supervisor.rs`, `cancel.rs`, `prompt_guard.rs`, `memory.rs`, `activity.rs`, `scenario.rs`, `stall/{mod,decision,progress,watchdog,resume,handover}.rs`) so every file stays well below 1,000 lines:

### 3.1 Preflight, Entry, Runner Loop, and Dispatch (`preflight.rs`, `entry.rs`, `runner.rs`, `dispatch/*`)

- `WorkflowRunner`: constructed with injected `Arc<dyn SessionStore>`, optional `Arc<dyn NestedInvocationStore>`, `Arc<dyn Clock>`, `RuntimeEnv` (`BTreeMap<String, String>`), adapters (`MonitoredNodeAdapter` and `MonitoredStdioExecutor`, with backward-compatible wrapper bridges accepting existing `noko-session::contracts::{NodeAdapter, StdioNodeExecutor}`, optional `FollowUpSender`, optional `PluginResolver`, optional `PluginExecutor`, optional `DistributedNodeExecutor`, optional `RunnerMemoryStore`, optional `ActivityRecorder`, optional `WorkspaceFingerprintProbe`, optional `WorkspaceSummaryProvider`, optional `SessionExecutionAdmission`, `Vec<Arc<dyn RunEndObserver>>`).
- `preflight(request, validation_ctx) -> Result<ValidatedRun, RunnerError>`: runs `DefaultValidator::validate_with_payloads`, `requirements::unsupported_features`, `validate_entry_modes`, `validate_request_stall_override` (if `req.stall_recovery.is_some()`), and step budget resolution (`req.max_steps` -> `StepBudgetSource::Cli`, else `max(1, steps.len() + max_loop)` -> `ComputedDefault`) BEFORE any store mutation (`RunnerError::InvalidWorkflow` on failure).
- `SessionExecutionAdmission`: evaluated BEFORE persisting a new `Created` session row (`U-P4-05`), guaranteeing zero orphan `Created` rows on rejection.
- Step loop: budget check -> staged publication replay (`ExecutionStatus::Running` with `pendingRoutePublication` + `accepted_output`: idempotent, zero adapter dispatch, no budget charge) -> fresh/monitored dispatch -> validation & publication hooks -> cursor advance -> `RunEndObserver` notification.
- `dispatch/`:
  - `mod.rs`: runner-owned backward-compatible monitored execution boundary (`ObservedBackendEvent { kind, is_heartbeat, backend_session_id, streamed_text_delta, payload, observed_at }`, object-safe `AttemptEventSink::on_event`, `AttemptExecutionContext { session_envelope, step_envelope, cancel: CancellationToken, events: Arc<dyn AttemptEventSink> }`, `MonitoredNodeAdapter::execute_monitored`, `MonitoredStdioExecutor::execute_stdio_monitored`, plus teardown-safe legacy compatibility wrappers for `noko-session::contracts::{NodeAdapter, StdioNodeExecutor}` with `LegacyTeardownPolicy::Unverified` default and optional `LegacyTeardownHook::stop_and_wait`). Every live `on_event` call before attempt completion runs in strict two-stage order:
    1. **Immediate non-blocking ingress publication (zero awaits, BEFORE receipt persistence or observer forwarding)**: bind non-empty `ObservedBackendEvent.backend_session_id` on `ProgressTracker` (never `ExecutionId`), and if `!event.is_heartbeat`, atomically increment `ProgressTracker.last_backend_event_seq` and update `last_backend_event_at = clock.now()` so progress is immediately visible to concurrent delivery-error / delivery-only timeout decisions (`U-P4-10`) even under receipt/observer delay (`is_heartbeat == true` never advances progress);
    2. **Receipt-gated durable persistence & observer forwarding**: durably persist event receipt (`recentBackendEvents` / `streamedResponseText`) and ONLY after durable receipt succeeds forward to `ActivityRecorder` and emit `RunEvent::BackendEvent` (zero early activity forwarding).
    - **Verified teardown before ANY retry or replacement (`StepSupervisor` AND D18 watchdog)**: Applies symmetrically to BOTH `StepSupervisor` timeout retries (with `stall_recovery.enabled` either `true` or `false`) AND D18 watchdog replacements. `MonitoredNodeAdapter`/`MonitoredStdioExecutor` observe `ctx.cancel` and must not resolve until underlying attempt work has stopped (drained in `JoinSet`); default unverified legacy `NodeAdapter`/`StdioNodeExecutor` wrappers (`LegacyTeardownPolicy::Unverified`) forbid automatic overlapping retry or replacement (cancelling/draining wrapper and terminating cleanly with `keeps_session_running = false` while preserving the winning failure classification: `FailureKind::NodeTimeout` on supervisor deadline win, `FailureKind::Stalled` on watchdog win), while a legacy bridge paired with `LegacyTeardownHook::stop_and_wait` launches a `StepSupervisor` retry or watchdog `Rerun` strictly AFTER both `stop_and_wait` succeeds and the wrapper exits `JoinSet` (skipping retry/replacement and preserving `NodeTimeout`/`Stalled` if `stop_and_wait` fails or times out).
  - `agent.rs`: resolves variants, output contract, tool policy, `RuntimeEnv`, validation retries, applying `BotContext.force_read_only_sandbox` to execution copy only, and executes on the normal dispatch path via `MonitoredNodeAdapter::execute_monitored(payload, &ctx)` inside `execute_monitored_step_attempt`.
  - `stdio.rs`: evaluates `noko-loop::policy::evaluate_step` (nested process / write-root / backend policy) before executing on the normal dispatch path via `MonitoredStdioExecutor::execute_stdio_monitored(payload, &ctx)` inside `execute_monitored_step_attempt`.
  - `plugin.rs`: deterministic operation ID, attachment projection, passes preflight-bound `ValidatedStep.plugin_target` (`AuthorizedPluginTarget`, never bare name) through optional `PluginResolver::resolve` and `PluginExecutor::execute`, plus best-effort `FinalizationAcknowledger` / `TerminalRecorder`.
  - `projection.rs`: controller-only projection.
  - `sleep.rs`: injected `Clock::sleep` deadline.
  - `placed.rs`: defines runner-owned object-safe async trait `DistributedNodeExecutor` (`execute(&self, request: noko_distributed::model::NodeRequest, deadline: Option<DateTime<Utc>>, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<noko_distributed::model::JobResult, RunnerError>> + Send + '_>>`) with a concrete adapter impl over `noko_distributed::dispatch::QueuedNodeExecutor`, routing placed steps with `execution_key = <session_id>/<step_execution_id>`, attaching exact `ValidatedStep.plugin_target` unchanged onto `NodeRequest.preflight_plugin_target` for placed `Plugin` steps (`IMPL-04B-DR-04`), with zero silent fallback to local execution.

### 3.2 Supervision, Cancellation, Prompt Guard, Memory, Activity, and Scenario (`supervisor.rs`, `cancel.rs`, `prompt_guard.rs`, `memory.rs`, `activity.rs`, `scenario.rs`)

- `execute_monitored_step_attempt` + `StepSupervisor`: activates D18 watchdog on every `Agent` and `Stdio` attempt whenever resolved `StallRecoveryPolicy.enabled == true` (even with neither `deadline_ms` nor `retry`); enforces race precedence `parent_cancel > expired_supervisor_deadline > normal_completion > watchdog_claim`; drains and joins every spawned child via `JoinSet` before returning or launching a replacement (`U-P4-04`).
- `is_run_cancellation(run_token)` checks ONLY parent `run_token`; `finalize_cancellation` persists outside cancelled tokens with reason precedence `handover_trigger (stalled | leaseLost | cancelled) > operator CancellationReason > mapped error`, logging `riela.workflow.finalize.failure` and emitting `session_completed` from an in-memory snapshot if persistence fails.
- `guard_prompt`: UTF-8 byte budget `system.len() + fresh.len().max(resumed.len())` (`node > defaults > 400_000`), spilling ONLY for local unsandboxed unrestricted CLI agents, selecting smallest `>= 4096B` covering excess else largest (`RunnerCore.lean`), writing `0600` files via `PinnedRoot` (`O_NOFOLLOW`) at `<workdir>/tmp/riela-prompt-spill/<sessionId>/<stepId>/<sha256>.json` (differing content -> `PolicyBlocked`), 256-grapheme preview, re-applying `BotContext.memory_block` after every compaction.
- `memory.rs`: pure SQLite-free `RunnerMemoryStore` trait; 4-layer `effective_node_memories`, root precedence (`req > workflowInput.memoryRoot > variables.memoryRoot > NOKO_MEMORY_ROOT > VEMNA_MEMORY_ROOT > RIELA_MEMORY_ROOT > workspace .noko/memory`) anchored to workspace rejecting symlink/`..` escape (`PolicyBlocked`), 6 excluded built-in memory plugins across `noko/`/`vemna/`/`riela/`, inbox pre-dispatch + outbox on BOTH success and terminal failure, bounded sanitization (depth 6, 20 items, 2000 chars), `noko memory ...` help text.
- `activity.rs`: strict ordering `record_step_execution -> step_started -> RunEvent::StepStarted -> receipted BackendEvent -> settle` exactly once.
- `scenario.rs`: `ScenarioAdapter`, `ScenarioMode::{Strict, Fallback}`, `scenario_index(consumed, execution_index, attempt) = max(consumed + 1, max(1, execution_index + attempt - 1))`.

### 3.3 D18 Node Stall Watchdog (`stall/{mod,decision,progress,watchdog,resume,handover}.rs`)

- `decision.rs`: pure `StallAction::{None, ResetNudges, Nudge, Rerun, HandoverRestart, FailStalled}`, `StallState`, `decide_stall_action`, and `decide_delivery_failure_action` matching `formal/NokoSpec/Core/NodeStallWatchdog.lean` 1:1.
- `progress.rs`: `ProgressTracker` tracking monotonic non-heartbeat `last_backend_event_seq`/`last_backend_event_at` + optional `WorkspaceFingerprintProbe` polled non-blocking with bounded timeout on each tick (`U-P4-02`), strict non-empty `BackendSessionId` binding (never `ExecutionId`), pre-send `(pre_send_seq, pre_send_fingerprint)` baseline preserved across `Ok`, error, and delivery-only timeout (`U-P4-10`).
- `watchdog.rs`: Tokio structured task driven by injected `Clock::sleep`, per-attempt child `CancellationToken`, delivery-only timeout `min(check_interval_seconds, nudge_grace_seconds)`; durable non-terminal settlement (`ExecutionStatus::Failed`, `FailureKind::Stalled`, `keeps_session_running = true`, canonical `stall_recovery:rerun:restart=<k>` or `stall_recovery:handover:restart=<k>:nudges=<n>` marker, replacement `input_snapshot.stallRecovery = { action, restartIndex, previousExecutionId }`); emits all 5 `RunEvent::Stall*` variants.
- `resume.rs`: `reconstruct_charge(executions)` counting trailing non-imported canonical `stall_recovery:(rerun|handover)` markers only; `select_resume_action` enforcing strict priority (staged publication replay > pre-record settled handover/rerun > post-record unaccepted handover orphan > ordinary orphan), recomposing `ComposedPrompts` from step definition + variables + resolved input snapshot on BOTH handover crash boundaries (`U-P4-01`), forcing `SessionMode::New`, preserving `stallRecovery` linkage and exact charge.
- `handover.rs`: `WorkspaceSummaryProvider` honoring `RuntimeEnv`, `Clock`, and `CancellationToken` (never hardcoding `PATH`); `build_stall_handover_prompt` combining original prompt, up to 20 recent events + streamed text (`<= 8192B` strictly on UTF-8 char boundaries, `U-P4-03`), bounded workspace summary (`<= 8192B` UTF-8 char boundaries), secret redaction via `noko-redact`, and `noko_workflow::model::render_handover_template` (supporting all 8 canonical snake_case fields + camelCase aliases).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Watchdog MUST activate on `Agent` and `Stdio` attempts when `enabled == true` even when `deadline_ms == None && retry == None`.
  - Pre-threshold (`idle < stall_threshold`) and pre-grace (`idle_since_nudge < nudge_grace`) MUST return `StallAction::None` even when `handover_restarts >= max_handover_restarts`.
  - Progress observed *during* `send_follow_up` on BOTH error and delivery-only timeout resets `consecutive_nudges = 0` with zero restart charge even at cap (`U-P4-10`).
  - Never truncate multi-byte UTF-8 text at raw byte offset `len - 8192`; walk to a valid `is_char_boundary` (`U-P4-03`).
- **Test cases (`crates/core/noko-runner/tests/{runner_core,stall_watchdog,stall_sqlite_reopen}.rs`, input -> expected)**:
  - Preflight & admission: invalid entry modes, unsupported feature, invalid request stall override -> zero store mutations; admission rejection -> zero `Created` rows (`U-P4-05`); explicit vs computed default budget including empty graph.
  - Dispatch: all 6 node kinds; `BotContext.force_read_only_sandbox` leaves definition unmutated; preflight-bound `AuthorizedPluginTarget` passed through local plugin and placed `DistributedNodeExecutor` (`IMPL-04B-DR-04`); unavailable placement fails with zero local fallback.
  - Supervision & prompt/memory/activity: simultaneous cancel/deadline/completion/watchdog precedence; drained `JoinSet` with zero orphan tasks; **deterministic `StepSupervisor` deadline teardown regression on legacy `Stdio`/`Agent` adapters** (retryable attempt deadline with `stall_recovery.enabled == true` AND `enabled == false`: unverified legacy adapter -> zero retries + terminal `FailureKind::NodeTimeout` preserving supervisor precedence; legacy adapter with `LegacyTeardownHook::stop_and_wait` -> retries strictly after stop proof + wrapper drain, and skips retry preserving `FailureKind::NodeTimeout` when hook fails/times out); UTF-8 byte budget, spill selection, collision -> `PolicyBlocked`, 256-grapheme preview, post-compaction memory block; all 7 memory root precedence levels, symlink/`..` escape rejection, 6 excluded plugins across aliases, inbox + success & failure outbox; activity receipt ordering.
  - D18 Watchdog (`NodeStallWatchdog.lean` traceability + fake clock + SQLite reopen, exercised end-to-end through normal `Agent` and `Stdio` dispatch paths via `MonitoredNodeAdapter` / `MonitoredStdioExecutor` and legacy `NodeAdapter` / `StdioNodeExecutor` bridges — zero test-only progress injection): exhaustive `decide_stall_action` / `decide_delivery_failure_action` table (including pre-threshold cap -> `None`); normal-path live `ObservedBackendEvent` binding `backend-1` and addressing nudges strictly to `backend-1` with receipt-gated activity forwarding before completion; **delayed receipt persistence AND delayed `ActivityRecorder` forwarding across `send_follow_up` error and delivery-only timeout at `handover_restarts == max_handover_restarts`** asserting `ResetNudges`, zero restart charge, AND zero early `ActivityRecorder` forwarding before receipt persistence completes (`U-P4-10`); live non-heartbeat Agent and Stdio progress preventing false stall while `is_heartbeat == true` does not reset idle time; disabled stall recovery (`enabled == false`) and missing `backend_session_id` / non-conversational fallback (`Rerun` / `FailStalled`, zero nudges, never substituting `ExecutionId`); **legacy teardown safety** asserting default unverified legacy `NodeAdapter`/`StdioNodeExecutor` fails closed to terminal `FailureKind::Stalled` with **zero** overlapping replacement while a legacy adapter with `LegacyTeardownHook::stop_and_wait` starts replacement strictly after teardown proof (and zero replacement on hook failure); no-deadline/no-retry agent 2 nudges -> `ctx.cancel` propagation + complete `JoinSet` drain of old attempt -> fresh-session handover restart -> completion; no-deadline stdio `ctx.cancel` + drain -> `Rerun`; workspace fingerprint preventing false stall (`U-P4-02`); no-progress delivery error/timeout fallback; shared restart cap exhaustion -> `FailureKind::Stalled`; CJK/multibyte `8192B` handover truncation (`U-P4-03`) + secret redaction; real SQLite reopen at BOTH pre-record settled handover and post-record unaccepted handover orphan preserving recomposed `OriginalPrompt` (`U-P4-01`), `SessionMode::New`, `stallRecovery` linkage, and exact charge `1/1`, with staged publication replay highest priority.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-runner --all-targets --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-runner -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-runner --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-runner --locked`
- `CARGO_TERM_QUIET=true cargo tree --locked --all-features -p noko-runner -e normal` -> confirms zero `noko-store-sqlite`, `noko-sqlitex`, `rusqlite`, `libsqlite3-sys`, `noko-memory`, `noko-bot`.

### Completion Criteria

- [ ] Runner core R1–R5 and D18 Node Stall Watchdog W2–W5 implemented under `crates/core/noko-runner/src/` with zero SQLite/memory/bot normal dependencies
- [ ] All core, fake-clock watchdog, handover UTF-8/redaction, and SQLite reopen tests pass
- [ ] Every `.rs` file is `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env` in `src/`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-docs/specs/design-workflow-runner.md` (§2 Rule 6, §7), `design-docs/specs/design-node-stall-recovery.md`, `impl-plans/active/{p4-runner-core,p4-node-stall-recovery}.md`, and `formal/NokoSpec/Core/{RunnerCore,NodeStallWatchdog}.lean`.
- Aligned for `IMPL-04B-CONT` Wave 1 parallel dispatch (`dependsOn: []`, `p4b-03` and `p4b-06` landed at HEAD `9fc83db`) incorporating accepted `IMPL-04B-CONT-DESREV-01` (two-stage ingress-before-receipt `AttemptEventSink`, runner-owned `MonitoredNodeAdapter`/`MonitoredStdioExecutor`, unified supervisor+watchdog `LegacyTeardownHook` gate, and concrete `DistributedNodeExecutor` wrapper over `QueuedNodeExecutor`).
