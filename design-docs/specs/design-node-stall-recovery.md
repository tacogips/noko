# Node Stall Watchdog and Escalating Recovery (D18)

This document specifies `noko`'s built-in workflow node stall monitor and escalating recovery mechanism (binding owner decision D18 in [decisions.md](decisions.md)): periodic stall detection with workflow-level defaults and per-node/per-step overrides, configurable primary recovery via follow-up nudge messages (e.g., `"continue"`) or attempt re-execution, deterministic escalation to a fresh-session handover-prompt restart after repeated unanswered nudges, durable crash-safe resume reconstruction, and complete Lean 4 formal verification in `formal/NokoSpec/Core/NodeStallWatchdog.lean` (D17).

---

## 1. Overview

Long-running agent and command nodes can stall silently (blocking on an unresponsive backend stream, stopping mid-turn without emitting terminal output, or waiting indefinitely without making progress). Passive silence warnings alone do not unblock stalled executions. `noko-runner` therefore embeds an active, bounded, self-healing stall watchdog with no external supervisor dependencies.

### Recovery Policy Summary

For each monitored node execution attempt:

1. **Periodic Monitoring**: A Tokio watchdog task driven by the injected `Clock` ticks every `check_interval_seconds` (default `30s`) while an attempt is active.
2. **Stall Detection**: A node attempt is stalled when no progress signal (non-heartbeat backend event, tool call/result, stdio output, or optional workspace change) has been observed for at least `stall_threshold_seconds` (default `180s`).
3. **Primary Recovery (`strategy`)**:
   - `Nudge` (default for conversational agent backends with an observed bound backend session ID): deliver a follow-up message (`nudge_prompt`, default `"continue"`) to the active session.
   - `Rerun`: cancel and drain the stalled attempt, settle it durably as non-terminal `FailureKind::Stalled`, and start a fresh attempt (also the automatic fallback when `strategy == Nudge` on a non-conversational adapter such as `command`, or when no backend session ID has been observed yet).
4. **Escalation to Handover-Prompt Fresh-Session Restart**:
   - After `max_nudges` follow-up messages (default `2`) are delivered with **no observed progress** across each nudge's `nudge_grace_seconds` window (default `90s`), the runner cancels and drains the stalled attempt, durably settles it non-terminally, synthesizes a secret-redacted **handover prompt** from the original prompt, recent backend events, partial output, and git/workspace diff summary, and launches a **fresh backend session** (`SessionMode::New`) with that handover prompt.
5. **Bounded Restarts and Terminal Failure**:
   - Both `Rerun` and `HandoverRestart` charge a shared `handover_restarts` counter capped at `max_handover_restarts` (default `2`). When restarts are exhausted and no further nudges are permitted, the attempt terminates cleanly with `FailureKind::Stalled` and diagnostic evidence.

---

## 2. Configuration Schema and Inheritance Precedence

`StallRecoveryPolicy` may be declared at workflow `defaults.stallRecovery`, per-node at `workflow.nodes[].stallRecovery` (copied onto materialized `NodeRef.stall_recovery`), per-step at `workflow.steps[].stallRecovery`, and as a run-level override on `RunRequest.stall_recovery` (wired to CLI flags in Phase 7).

Effective field resolution merges `Option<T>` overrides in strict precedence order:

`RunRequest.stall_recovery > StepRef.stall_recovery > NodeRef.stall_recovery > Defaults.stall_recovery > built-in defaults`

Wire JSON uses `camelCase` keys (`#[serde(rename_all = "camelCase")]`) and omits `None` fields (`#[serde(skip_serializing_if = "Option::is_none")]`) so workflows without stall recovery remain unchanged.

```json
{
  "stallRecovery": {
    "enabled": true,
    "checkIntervalSeconds": 30,
    "stallThresholdSeconds": 180,
    "nudgeGraceSeconds": 90,
    "strategy": "nudge",
    "nudgePrompt": "continue",
    "maxNudges": 2,
    "maxHandoverRestarts": 2,
    "handoverPromptTemplate": ""
  }
}
```

| Rust Field (`snake_case`) | JSON Wire Key (`camelCase`) | Default | Constraint | Description |
|---|---|---|---|---|
| `enabled` | `enabled` | `false` | `bool` | Opt-in watchdog enablement per workflow/node/step or run request. |
| `check_interval_seconds` | `checkIntervalSeconds` | `30` | `>= 5` | Periodic watchdog poll interval in seconds. |
| `stall_threshold_seconds` | `stallThresholdSeconds` | `180` | `>= 5` (field-local), `>= check_interval_seconds` (resolved) | Idle duration without progress before declaring a stall. |
| `nudge_grace_seconds` | `nudgeGraceSeconds` | `90` | `>= 1` | Grace duration after a delivered nudge before checking for resumed progress. |
| `strategy` | `strategy` | `Nudge` (`"nudge"`) | `"nudge" \| "rerun"` | Primary recovery strategy. |
| `nudge_prompt` | `nudgePrompt` | `"continue"` | non-empty after trim | Follow-up prompt delivered on stall under `Nudge`. |
| `max_nudges` | `maxNudges` | `2` | `>= 0` | Max consecutive unanswered nudges before escalating to handover restart. |
| `max_handover_restarts` | `maxHandoverRestarts` | `2` | `>= 0` | Shared cap on `Rerun` + `HandoverRestart` replacements before `FailureKind::Stalled`. |
| `handover_prompt_template` | `handoverPromptTemplate` | built-in template | valid template syntax when non-empty | Optional Rust-native template override (e.g., `minijinja` / strict placeholder syntax; no Go `text/template` dependency per D15/D19). |

---

## 3. Three-Boundary Validation Rules

Validation is partitioned into three boundaries so valid field-level inheritance is never falsely rejected while no execution can ever observe `stall_threshold_seconds < check_interval_seconds`:

1. **Raw & Typed Authored Boundaries (`noko-workflow::validate`) — field-local checks only**:
   - Accept `stallRecovery` on `workflow.defaults`, `workflow.nodes[]`, and `workflow.steps[]`.
   - Raw JSON layer rejects unknown keys inside `stallRecovery` and mismatched JSON types (strict `bool`, integer, string checks).
   - Enforce field-local bounds even when `enabled` is `false` or omitted:
     - `check_interval_seconds >= 5`
     - `stall_threshold_seconds >= 5` (floor only; cross-field check runs post-resolution)
     - `nudge_grace_seconds >= 1`
     - `max_nudges >= 0`
     - `max_handover_restarts >= 0`
     - `strategy` in `{"nudge", "rerun"}`
     - `nudge_prompt` non-empty after whitespace trim when present
     - `handover_prompt_template` parses cleanly when non-empty
2. **Materialized Semantic Boundary (`DefaultValidator::validate`) — resolved cross-field check**:
   - Materialization copies `NodeRegistryRef.stall_recovery` onto `NodeRef.stall_recovery` (including synthesized 1:1 steps when `steps` is omitted).
   - For every materialized step, resolve `resolve_stall_recovery(defaults, node, step, None)` and enforce `resolved.stall_threshold_seconds >= resolved.check_interval_seconds` (even when `enabled == false`). Do not reject a standalone `defaults` pair overridden to validity on all materialized steps.
   - Pinned inheritance outcomes:
     - `defaults.checkIntervalSeconds = 5` + `node.stallThresholdSeconds = 10` -> `(5, 10)` -> **valid**.
     - `defaults.checkIntervalSeconds = 60` + `node.stallThresholdSeconds = 45` -> `(60, 45)` -> **invalid**.
     - `defaults.checkIntervalSeconds = 240` + `node.stallThresholdSeconds = 300` -> `(240, 300)` -> **valid**.
     - `defaults.checkIntervalSeconds = 240` (no node threshold override -> inherits `180`) -> `(240, 180)` -> **invalid**.
3. **Runner Request Preflight (`WorkflowRunner::run` before any store mutation or dispatch)**:
   - Validate `req.stall_recovery` with the same field-local rules.
   - For every step, resolve `resolve_stall_recovery(defaults, node, step, req.stall_recovery)` and enforce `resolved.stall_threshold_seconds >= resolved.check_interval_seconds`. Reject violations with `RunnerError::InvalidWorkflow` and zero store mutations.

---

## 4. Progress Signals, Monitored Adapter Boundary, and Pre-Send Baseline

### 4.1 Runner-Owned Monitored Adapter Boundary (Backward-Compatible)

`noko-session::contracts::{NodeAdapter, StdioNodeExecutor}` expose a minimal request/response surface (`NodePayload -> NodeOutcome`) and unit `RunEvent::BackendEvent` that must remain backward-compatible for existing callers. To supply live per-attempt progress, observed backend session identity, and per-attempt cancellation on the **normal** `Agent` and `Stdio` dispatch paths (never via test-only side channels and without breaking `noko-session` or SQLite isolation), `noko-runner` defines a runner-owned monitored execution boundary (`crates/core/noko-runner/src/dispatch/mod.rs`):

- **`ObservedBackendEvent`**: attempt-scoped event emitted live by a monitored `Agent` or `Stdio` adapter before the attempt finishes:
  - `kind: String` (e.g., `"agent_message_chunk"`, `"tool_call"`, `"tool_result"`, `"stdout"`, `"stderr"`, `"heartbeat"`)
  - `is_heartbeat: bool` (`true` for keepalive/heartbeat frames that MUST NOT count as progress; `false` for genuine progress signals)
  - `backend_session_id: Option<BackendSessionId>` (strictly backend-observed non-empty `BackendSessionId`; NEVER synthesized from workflow `ExecutionId`)
  - `streamed_text_delta: Option<String>` (incremental partial output appended to durable `streamedResponseText` for handover synthesis)
  - `payload: serde_json::Value` (bounded recent-event payload persisted in `recentBackendEvents`, trailing `<= 20` events)
  - `observed_at: Option<DateTime<Utc>>` (defaults to runner `Clock::now()`)
- **`AttemptEventSink` (`Send + Sync`)**: object-safe async sink (`on_event(&self, event: ObservedBackendEvent) -> Pin<Box<dyn Future<Output = Result<(), RunnerError>> + Send + '_>>`) passed inside `AttemptExecutionContext { session_envelope, step_envelope, cancel: CancellationToken, events: Arc<dyn AttemptEventSink> }`. On every live `on_event` call **before** attempt completion, the runner executes in strict two-stage order:
  1. **Immediate non-blocking ingress publication (before ANY receipt persistence or observer work)**:
     - If `event.backend_session_id` is `Some(id)`, atomically bind `id` on `ProgressTracker` (activating `supports_follow_up = follow_up_sender.is_some() && observed_backend_session_id.is_some()`).
     - If `!event.is_heartbeat`, atomically increment `ProgressTracker.last_backend_event_seq` by `1` and stamp `last_backend_event_at = clock.now()` **immediately at ingress with zero awaits**. Because watchdog liveness visibility happens before any potentially blocking receipt persistence or observer forwarding, genuine progress arriving while `send_follow_up` is in flight is immediately visible (`current_seq > pre_send_seq`) to any concurrent delivery-error or delivery-only timeout decision (`U-P4-10`) even when receipt persistence or `ActivityRecorder` forwarding is delayed across the delivery deadline. Heartbeat events (`is_heartbeat == true`) never advance `last_backend_event_seq` or `last_backend_event_at`.
  2. **Receipt-gated durable persistence and observer forwarding (strictly after ingress publication)**:
     - Durably record the event receipt onto the active `StepExecution` (`recentBackendEvents` trailing `<= 20` / `streamedResponseText`).
     - **ONLY after durable receipt persistence succeeds**, forward to `ActivityRecorder` and emit `RunEvent::BackendEvent` (preserving strict receipt-before-forwarding ordering; if durable receipt persistence fails, return the error with zero early `ActivityRecorder` or `RunEvent::BackendEvent` forwarding).
- **`MonitoredNodeAdapter` and `MonitoredStdioExecutor` (with Teardown-Safe Legacy Compatibility Bridges)**:
  - `dispatch/agent.rs` and `dispatch/stdio.rs` ALWAYS execute inside `execute_monitored_step_attempt` with an attempt-scoped `AttemptExecutionContext` carrying the per-attempt child `cancel: CancellationToken` and live `events: Arc<dyn AttemptEventSink>`, invoking `MonitoredNodeAdapter::execute_monitored(payload, &ctx)` (for `Agent`) and `MonitoredStdioExecutor::execute_stdio_monitored(payload, &ctx)` (for `Stdio`, after `noko-loop::policy::evaluate_step`). Monitored adapters own cancellation of their underlying backend/process via `ctx.cancel` and MUST NOT resolve their attempt future until underlying attempt work has stopped, so awaiting the monitored task to exit in the attempt `JoinSet` proves complete teardown before any replacement launches (`U-P4-04`).
  - Existing `noko-session::contracts::{NodeAdapter, StdioNodeExecutor}` implementations remain 100% backward-compatible via runner-owned legacy compatibility bridges without changing `noko-session` signatures. Because legacy adapter signatures accept no `CancellationToken` and provide no teardown acknowledgment, dropping a legacy future inside `tokio::select!` and joining the wrapper task proves only that the wrapper exited — **not** that adapter-owned external work has stopped. Therefore legacy bridges enforce an explicit fail-closed teardown policy symmetrically across **BOTH `StepSupervisor` timeout retries (whether stall recovery is enabled or disabled) AND D18 watchdog recovery replacements**:
    1. **Default — Unverified-teardown legacy bridge (`LegacyTeardownPolicy::Unverified`)**: Fully supports normal single-attempt execution (disabled recovery or non-stalled/in-deadline completion), emits zero fabricated `BackendSessionId` (`supports_follow_up == false`), and cancels/drains its wrapper task in `JoinSet` on cancellation. However, whenever EITHER an expired `StepSupervisor` deadline (even when `retry` permits further attempts and regardless of whether `stall_recovery.enabled` is `true` or `false`) OR a watchdog recovery claim (`Rerun` / `HandoverRestart`) fires and teardown of external legacy work cannot be proved, the runner **forbids automatic retry or replacement** (preventing simultaneous old and replacement effects): it cancels and drains the wrapper task, settles activity as `SettleReason::Timeout` / `"failed"`, and terminates cleanly (`keeps_session_running = false`) while **preserving the winning failure classification** — `FailureKind::NodeTimeout` when `StepSupervisor` deadline won (zero retries launched), and `FailureKind::Stalled` (plus `StallExhausted` diagnosing unverified legacy teardown) when watchdog won.
    2. **Verified-teardown legacy bridge (`LegacyTeardownHook`)**: Callers wrapping a cooperatively stoppable legacy `NodeAdapter` / `StdioNodeExecutor` may pair it with a host-supplied `LegacyTeardownHook: Send + Sync` (`stop_and_wait(&self, execution_id: &ExecutionId) -> Pin<Box<dyn Future<Output = Result<(), AdapterError>> + Send + '_>>`) that stops the underlying attempt work and resolves ONLY once teardown is proven. Any automatic retry (`StepSupervisor` timeout retry) OR watchdog `Rerun` replacement may proceed ONLY after BOTH `stop_and_wait` succeeds AND the wrapper task exits the `JoinSet`; if `stop_and_wait` errors or times out without proof, skip retry/replacement and fail closed preserving the winning failure classification (`FailureKind::NodeTimeout` for supervisor win; `FailureKind::Stalled` for watchdog win; `keeps_session_running = false`).

### 4.2 Progress Signals and Pre-Send Baseline

A `ProgressTracker` records progress continuously from the attempt's `AttemptEventSink` (and optional workspace probe):

- `last_backend_event_seq: u64` and `last_backend_event_at: Timestamp`: monotonically increasing count and timestamp of non-heartbeat `ObservedBackendEvent` signals (`is_heartbeat == false`: `agent_message_chunk`, `tool_call`, `tool_result`, command `stdout`/`stderr`) delivered through `AttemptExecutionContext.events` during execution.
- `observed_backend_session_id: Option<BackendSessionId>`: populated solely when an `ObservedBackendEvent` carries a non-empty `backend_session_id`; never populated from `ExecutionId`.
- `workspace_fingerprint: Option<String>`: optional lightweight workspace change digest (e.g., `git status --porcelain` hash or mtime digest) polled non-blocking with a bounded timeout on each watchdog tick via an optional injected `WorkspaceFingerprintProbe` trait for workspace-writing nodes so silent long-running builds actively writing files are not falsely declared stalled (remediating `vemna`'s unpolled `UpdateWorkspaceFingerprint` gap per D21).

**Pre-Send Baseline Rule**: Immediately **before** invoking `FollowUpSender::send_follow_up`, the watchdog captures `(pre_send_seq, pre_send_fingerprint)` and preserves that baseline across **every** delivery outcome (`Ok(())`, delivery error, or delivery-only timeout). Any genuine progress arriving either **during** follow-up delivery via `AttemptExecutionContext.events` or `WorkspaceFingerprintProbe` (regardless of whether `send_follow_up` succeeds, fails, or hits its delivery-only timeout) or within the subsequent `nudge_grace_seconds` window satisfies `current_seq > pre_send_seq || current_fingerprint != pre_send_fingerprint`, setting `progress_since_last_nudge = true`, clearing the unanswered streak (`consecutive_nudges = 0`), and continuing the active attempt without charging a restart (remediating `vemna`'s error-branch bypass at `stall_watchdog.go:148,197-204` per D21 `U-P4-10`).

---

## 5. State Machine and Pure Decision Function

```mermaid
stateDiagram-v2
    [*] --> Running
    Running --> Running: "progress observed (reset timer and nudge count)"
    Running --> Stalled: "idle >= stall_threshold"

    Stalled --> NudgeSent: "strategy == Nudge && bound target && nudges < max_nudges"
    Stalled --> RerunAttempt: "(strategy == Rerun || !supports_follow_up || max_nudges == 0) && restarts < max_restarts"
    Stalled --> HandoverRestart: "nudges >= max_nudges && restarts < max_restarts"
    Stalled --> FailedStalled: "restarts >= max_restarts"

    NudgeSent --> Running: "progress observed during send (even on send error/timeout) or within nudge_grace"
    NudgeSent --> Stalled: "no progress after nudge_grace (or send failed/timed out without progress)"

    RerunAttempt --> Running: "old attempt drained & settled non-terminally; fresh attempt (nudges = 0, restarts++)"
    HandoverRestart --> Running: "old attempt drained & settled non-terminally; fresh session with handover prompt (nudges = 0, restarts++)"
    FailedStalled --> [*]
```

### Pure Decision Function (`decide_stall_action`)

All escalation decisions live in one pure, total Rust function (mirrored 1:1 in `formal/NokoSpec/Core/NodeStallWatchdog.lean`):

```rust
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StallAction {
    None,
    ResetNudges,
    Nudge,
    Rerun,
    HandoverRestart,
    FailStalled,
}

pub fn decide_stall_action(policy: &ResolvedStallPolicy, state: &StallState) -> StallAction { /* ... */ }
```

Decision rules (evaluated in exact order):

1. If `!policy.enabled` -> `StallAction::None`.
2. If `state.consecutive_nudges > 0`:
   - If `state.progress_since_last_nudge` -> `StallAction::ResetNudges`.
   - Else if `state.idle_since_last_nudge_seconds < policy.nudge_grace_seconds` -> `StallAction::None`.
   - Else if `policy.strategy == StallStrategy::Nudge && state.supports_follow_up && state.consecutive_nudges < policy.max_nudges` -> `StallAction::Nudge`.
   - Else if `state.handover_restarts < policy.max_handover_restarts` -> `StallAction::HandoverRestart`.
   - Else -> `StallAction::FailStalled`.
3. Else (`state.consecutive_nudges == 0`):
   - If `state.idle_seconds < policy.stall_threshold_seconds` -> `StallAction::None`.
   - Else if `policy.strategy == StallStrategy::Nudge && state.supports_follow_up && policy.max_nudges > 0` -> `StallAction::Nudge`.
   - Else if `state.handover_restarts < policy.max_handover_restarts` -> `StallAction::Rerun`.
   - Else -> `StallAction::FailStalled`.

---

## 6. Backend Capability Seam (`FollowUpSender`)

Adapters capable of mid-turn conversational follow-up implement an optional object-safe async trait in `noko-session::contracts` (re-exported from `noko-session`, returning `Pin<Box<dyn Future<...> + Send + '_>>` with zero `async-trait` proc-macro dependency per `design-workflow-runner.md` §2 Rule 5):

```rust
pub trait FollowUpSender: Send + Sync {
    fn send_follow_up<'a>(
        &'a self,
        backend_session_id: &'a BackendSessionId,
        message: &'a str,
        cancel: CancellationToken,
    ) -> Pin<Box<dyn Future<Output = Result<(), AdapterError>> + Send + 'a>>;
}
```

- **Strict Target Binding**: `send_follow_up` requires a non-empty `BackendSessionId` observed via `AttemptExecutionContext.events` (`ObservedBackendEvent.backend_session_id`) on the running attempt. The runner **never** substitutes a workflow `ExecutionId`. Until a backend session ID is observed (or on non-conversational adapters such as `command`, legacy `NodeAdapter` bridges without live events, or when no `FollowUpSender` is configured), `supports_follow_up` is `false`, so `decide_stall_action` emits zero nudges and selects `Rerun` or `FailStalled`.
- **Bounded Delivery Timeout**: Each `send_follow_up` call runs under a child `CancellationToken` cancelled on parent/attempt cancellation, supervisor step/attempt deadline expiry, or a delivery-only timeout of `min(check_interval_seconds, nudge_grace_seconds)` driven by the injected `Clock`.
- **Counting & Grace Window**: Only `Ok(())` increments `consecutive_nudges`, emits `RunEvent::StallNudgeSent`, and records `last_nudge_at = clock.now()` while preserving the pre-send baseline.
- **Deterministic Handling on Delivery Error / Timeout**:
  1. **Higher-priority outcome precedence first**: if parent `run_token.is_cancelled()` -> yield to parent cancellation; if supervisor step/attempt deadline expired -> yield to supervisor timeout (`FailureKind::NodeTimeout`); if attempt already completed -> yield to normal completion.
  2. **Pre-send baseline progress check (before fallback, D21 `U-P4-10`)**: compare current progress against the captured `(pre_send_seq, pre_send_fingerprint)` baseline for **both** transport errors and delivery-only timeouts. If genuine progress arrived during delivery (`current_seq > pre_send_seq || current_fingerprint != pre_send_fingerprint`):
     - Do **not** increment `consecutive_nudges` and do **not** emit `StallNudgeSent`.
     - Clear the unanswered nudge streak (`consecutive_nudges = 0`, equivalent to `StallAction::ResetNudges`) and continue monitoring the current healthy attempt with **zero** restart charge and **no** immediate `Rerun`, `HandoverRestart`, or `FailStalled` (even when `handover_restarts >= max_handover_restarts`).
  3. **No-progress fallback**: ONLY when no progress occurred since the pre-send baseline, do **not** increment `consecutive_nudges` and do **not** emit `StallNudgeSent`; mark `supports_follow_up = false` for the rest of the attempt and immediately route to fallback:
     - `handover_restarts >= max_handover_restarts` -> `FailStalled`
     - `consecutive_nudges > 0` -> `HandoverRestart`
     - `consecutive_nudges == 0` -> `Rerun`

---

## 7. Attempt Outcome Races, Durable Settlement, and Resume Reconstruction

### 7.1 Activation Scope and Outcome Race Precedence

Every eligible `Agent` and `Stdio` (`command`/`container`) attempt executes through `execute_monitored_step_attempt`, activating the Node Stall Watchdog whenever the resolved `StallRecoveryPolicy` has `enabled == true` — **regardless of whether `deadline_ms` or `retry` is configured on the step**. Optional `StepSupervisor` deadlines and retries compose cleanly around the monitored attempt without gating watchdog activation.

Each monitored attempt runs with a per-attempt child `CancellationToken` coordinated by an atomic attempt-winner latch:

1. **Parent run cancellation** (`run_token.is_cancelled()`) always wins: watchdog exits with zero recovery actions; normal cancellation finalization runs.
2. **Expired supervisor step/attempt deadline** (when a supervisor deadline is configured and `step_deadline <= clock.now()`) wins over watchdog recovery and follow-up fallback: `FailureKind::NodeTimeout` governs, cancelling `attempt_token` and applying the exact same §4.1 verified-teardown precondition before launching any configured `StepSupervisor` retry (for monitored adapters: `ctx.cancel` + full `JoinSet` drain; for legacy bridges: `LegacyTeardownHook::stop_and_wait` + wrapper `JoinSet` drain, or **skipping retry and failing terminally as `FailureKind::NodeTimeout`** when the hook is absent, errors, or times out — identically whether `stall_recovery.enabled` is `true` or `false`).
3. **Normal attempt completion** (returning before watchdog claims the attempt) wins: watchdog stops and drains cleanly; zero replacement attempt is launched.
4. **Watchdog recovery claim** (`Rerun`, `HandoverRestart`, or `FailStalled`) while `run_token` is active and no supervisor deadline expired cancels `attempt_token` (observed directly by monitored adapters via `AttemptExecutionContext.cancel` and by legacy bridges via wrapper cancellation + `LegacyTeardownHook` when configured), **awaits verified teardown and complete draining of every task in the attempt `JoinSet`** (preventing concurrent attempts, overlapping legacy external work, leaked tasks, or duplicate publications per §4.1 and `U-P4-04`), and discards any post-cancel output before settling the attempt or launching any replacement. On an unverified-teardown legacy adapter (or failed `LegacyTeardownHook::stop_and_wait`), fail closed to terminal `FailureKind::Stalled` (`keeps_session_running = false`) with zero automatic replacement.

### 7.2 Durable Non-Terminal Settlement and Shared Restart Cap

- **Never use `ExecutionStatus::Cancelled`** for recovery-stopped attempts (which transitions the session to terminal `SessionStatus::Cancelled` and prevents resumption).
- For `Rerun` and `HandoverRestart`, before recording or dispatching the replacement attempt, durably settle the stopped attempt via `update_step_execution` (preserving `recent_backend_events` and `streamed_response_text`):
  - `status`: `ExecutionStatus::Failed`
  - `failure_kind`: `Some(FailureKind::Stalled)`
  - `failure_reason`: canonical recovery marker encoding action, 1-based shared restart index `k`, and nudge count `n`:
    - `Rerun`: `stall_recovery:rerun:restart=<k>; attempt stalled; triggering rerun`
    - `HandoverRestart`: `stall_recovery:handover:restart=<k>:nudges=<n>; attempt stalled after <n> nudges; triggering handover restart`
  - `current_step_id`: `Some(step.id)`
  - `keeps_session_running`: `true`
  - Settle the prior attempt's `ActivityRecorder` once with `SettleReason::Timeout` and step status `"failed"`.
- Record replacement attempt's `input_snapshot.stallRecovery = { action, restartIndex, previousExecutionId }`.
- Both `Rerun` and `HandoverRestart` charge the same `handover_restarts` counter against `max_handover_restarts`.
- For terminal exhaustion (`FailStalled`), emit `StallExhausted`, cancel and drain the attempt, settle activity as `SettleReason::Timeout` / `"failed"`, and mark the execution and session terminally failed (`FailureKind::Stalled`, `keeps_session_running = false`).

### 7.3 Deterministic Resume Reconstruction (Zero Schema Changes)

When resuming `step.id` (`SessionStatus::Running`, `current_step_id == step.id`), inspect the trailing contiguous non-imported executions of `step.id` (stopping at any completed execution or other step):

- **Shared Restart Charge Recovery**: Count executions in that trailing slice with `status == Failed`, `failure_kind == Stalled`, and a canonical `stall_recovery:(rerun|handover):restart=<k>` prefix -> initialize `handover_restarts = charged_count`. Thus crashes before or after recording the replacement row never reset or double-charge the cap.
- **Ordered Resume Priority on Last Trailing Execution**:
  1. **Staged publication replay (highest priority)**: `ExecutionStatus::Running` with `pending_route_publication.is_some() && accepted_output.is_some()` -> replay staged publication with zero adapter dispatch.
  2. **Pending replacement (pre-record interruption)**: `ExecutionStatus::Failed` + `FailureKind::Stalled` + canonical `stall_recovery:handover:restart=<k>:nudges=<n>` -> treat as already-charged handover replacement (`handover_restarts = charged_count`); **recompose the step's `ComposedPrompts`** from the step definition, variables, and resolved input snapshot (remediating `vemna`'s empty `ComposedPrompts{}` defect at `stall_watchdog.go:60` per D21) before reconstructing the redacted handover prompt via `build_stall_handover_prompt` from the settled execution's persisted `recent_backend_events`/`streamed_response_text` and current workspace summary; force `SessionMode::New`; record replacement with `stallRecovery` metadata; emit `StallHandoverRestart`; dispatch. For `stall_recovery:rerun:restart=<k>`, record replacement with standard prompt, emit `StallRerunTriggered`, and dispatch under `charged_count`.
  3. **Unaccepted recorded handover replacement orphan (post-record, pre-acceptance interruption)**: `ExecutionStatus::Running` without `accepted_output` whose `input_snapshot.stallRecovery.action == "handover"` and `previousExecutionId` resolves to a settled `stall_recovery:handover:...` execution -> recompose the step's `ComposedPrompts` and reconstruct the redacted handover prompt from `previousExecutionId`, force `SessionMode::New`, carry forward the identical `input_snapshot.stallRecovery` linkage (preventing fallback to `SessionMode::Reuse` even across repeated pre-dispatch crashes), and run under `charged_count` (no extra charge).
  4. **Ordinary orphan or normal execution**: run standard orphan/step dispatch with `handover_restarts = charged_count`.

---

## 8. Handover Prompt Synthesis

When escalating to `HandoverRestart`, `build_stall_handover_prompt` constructs a self-contained continuation prompt:

1. Original node objective and output contract/schema requirements (from the step's composed prompts).
2. Restart reason (`stalled after <N> follow-up nudges with no progress`).
3. Bounded, secret-redacted partial state summary:
   - Tail of recent assistant/tool events (up to 20 events) and streamed partial text from the stalled attempt, truncated strictly on **UTF-8 character boundaries** to at most `8,192` bytes (never slicing mid-codepoint, remediating `vemna`'s raw byte-slice defect at `stall_handover.go:49-51` per D21) and redacted using injected `RuntimeEnv` and agent environment secrets via `noko-redact`.
   - Bounded, redacted workspace diff summary (`git status --short` + `git diff --stat --no-ext-diff`, capped at `8,192` bytes on UTF-8 char boundaries) obtained via an injected `WorkspaceSummaryProvider` honoring the runner's `Clock`, `CancellationToken`, and configured `RuntimeEnv` paths (remediating `vemna`'s uncancelled `context.Background()` wall-clock timeout and hardcoded `PATH=/usr/bin:/bin` at `stall_handover.go:85-104` per D21; cleanly omitted outside git workspaces or on timeout).
4. Explicit directive to inspect existing workspace changes, avoid redoing completed work, and finish the remaining task.
5. If `handover_prompt_template` is configured, renders that template with the 8 redacted context fields: `original_prompt`, `step_id`, `node_id`, `consecutive_nudges`, `handover_restart_index`, `previous_execution_id`, `recent_events`, `workspace_summary` (also accepting `camelCase` aliases for workflow compatibility).

The restarted attempt always forces `StepSessionPolicy { mode: SessionMode::New }` so any wedged backend conversation ID is never reused.

---

## 9. Observability Events

`RunEvent` defines 5 stall recovery variants following the flat `camelCase` payload / `snake_case` `type` wire contract (in addition to `SessionEnvelope` + `StepEnvelope`):

| Rust `RunEvent` Variant | Wire `"type"` | Flat Wire Payload Keys |
|---|---|---|
| `StallDetected` | `"stall_detected"` | `idleSeconds`, `consecutiveNudges`, `handoverRestarts` |
| `StallNudgeSent` | `"stall_nudge_sent"` | `nudgeIndex`, `nudgePrompt` |
| `StallRerunTriggered` | `"stall_rerun_triggered"` | `restartIndex` |
| `StallHandoverRestart` | `"stall_handover_restart"` | `handoverRestartIndex`, `previousExecutionId` |
| `StallExhausted` | `"stall_exhausted"` | `consecutiveNudges`, `handoverRestarts` |

---

## 10. Formal Specification and Proof Contract (`formal/NokoSpec/Core/NodeStallWatchdog.lean`)

Per D17 and D18, `formal/NokoSpec/Core/NodeStallWatchdog.lean` MUST formally model and prove all watchdog safety and liveness properties with zero `sorry` or `admit` under Lean 4.36.0 (`-DwarningAsError=true`):

### Modeled Types and Pure Semantics

- `StallStrategy`: `nudge | rerun`
- `SessionMode`: `reuse | fresh`
- `RestartPrompt`: `original | handoverSynthesized` (distinguishes ordinary rerun input from synthesized handover continuation input)
- `StallConfig`: `enabled`, `checkIntervalSeconds`, `stallThresholdSeconds`, `nudgeGraceSeconds`, `strategy`, `maxNudges` (default `2`), `maxHandoverRestarts` (default `2`)
- `StallState`: `idleSeconds`, `idleSinceLastNudgeSeconds`, `consecutiveNudges`, `handoverRestarts`, `supportsFollowUp`, `progressSinceLastNudge`, `sessionMode`, `restartPrompt`
- `StallAction`: `none | resetNudges | nudge | rerun | handoverRestart | failStalled`
- Pure predicates and functions:
  - `recoveryReady (cfg : StallConfig) (st : StallState) : Prop`: `cfg.enabled = true` AND either `(st.consecutiveNudges > 0 ∧ st.progressSinceLastNudge = false ∧ st.idleSinceLastNudgeSeconds ≥ cfg.nudgeGraceSeconds)` OR `(st.consecutiveNudges = 0 ∧ st.idleSeconds ≥ cfg.stallThresholdSeconds)`
  - `nudgeEligible (cfg : StallConfig) (st : StallState) : Prop`: `cfg.strategy = .nudge ∧ st.supportsFollowUp = true ∧ st.consecutiveNudges < cfg.maxNudges`
  - `decideStallAction : StallConfig -> StallState -> StallAction`
  - `decideDeliveryFailureAction : StallConfig -> StallState -> Bool -> StallAction` (pure delivery error / delivery-only timeout transition parameterized by `progressedDuringSend : Bool` after higher-priority outcomes are absent: returns `.resetNudges` whenever `progressedDuringSend = true`; otherwise returns `.failStalled` if `handoverRestarts ≥ maxHandoverRestarts`, else `.handoverRestart` if `consecutiveNudges > 0`, else `.rerun`)
  - `applyAction : StallAction -> StallState -> StallState`:
    - `.nudge`: increments `consecutiveNudges` by `1`
    - `.resetNudges`: sets `consecutiveNudges := 0`, preserving `handoverRestarts`
    - `.rerun`: sets `consecutiveNudges := 0`, increments `handoverRestarts` by `1`, sets `restartPrompt := .original`
    - `.handoverRestart`: sets `consecutiveNudges := 0`, increments `handoverRestarts` by `1`, sets `sessionMode := .fresh` and `restartPrompt := .handoverSynthesized`
    - `.none` / `.failStalled`: preserves counters unchanged (halting on `.failStalled`)
  - `resolvePolicy : Option PartialPolicy -> ... -> StallConfig` (4-layer precedence)
  - `reconstructCharge : List ExecutionMarker -> Nat` (counts canonical `stall_recovery:*` settlements)

### Mandatory Proved Theorems

1. **Disabled No-Op**: `cfg.enabled = false -> decideStallAction cfg st = .none`.
2. **Bounded Nudges (`<= maxNudges`, default `2`)**:
   - Guard theorem: `decideStallAction cfg st = .nudge -> st.consecutiveNudges < cfg.maxNudges ∧ st.supportsFollowUp = true ∧ cfg.strategy = .nudge`.
   - Inductive trace invariant: starting from `consecutiveNudges = 0`, any finite sequence of `applyAction (decideStallAction cfg s) s` preserves `s.consecutiveNudges ≤ cfg.maxNudges` (and specifically `≤ 2` under `defaultConfig`).
3. **Progress-Reset Theorem (Including Failed / Timed-Out Delivery)**:
   - When `cfg.enabled = true`, `st.consecutiveNudges > 0`, and `st.progressSinceLastNudge = true`, `decideStallAction cfg st = .resetNudges`.
   - When `progressedDuringSend = true`, `decideDeliveryFailureAction cfg st true = .resetNudges` (never `.rerun`, `.handoverRestart`, or `.failStalled`, even when `st.handoverRestarts ≥ cfg.maxHandoverRestarts`), and when `progressedDuringSend = false`, `decideDeliveryFailureAction cfg st false` selects the deterministic fallback (`.failStalled` / `.handoverRestart` / `.rerun`).
   - Applying `.resetNudges` produces `(applyAction .resetNudges st).consecutiveNudges = 0` and preserves `handoverRestarts` unchanged.
4. **Deterministic Escalation to Handover-Prompt Fresh-Session Restart**:
   - When `cfg.enabled = true`, `st.consecutiveNudges > 0`, `st.progressSinceLastNudge = false`, `st.idleSinceLastNudgeSeconds ≥ cfg.nudgeGraceSeconds`, `st.consecutiveNudges ≥ cfg.maxNudges`, and `st.handoverRestarts < cfg.maxHandoverRestarts`, `decideStallAction cfg st = .handoverRestart`.
   - Applying `.handoverRestart` sets `consecutiveNudges = 0`, increments `handoverRestarts` by `1`, sets `sessionMode = .fresh`, **and** sets `restartPrompt = .handoverSynthesized` (distinguishing fresh-session handover input from ordinary `.rerun`, which selects `restartPrompt = .original`).
5. **Shared Restart Cap & Recovery-Ready Exhaustion to `FailStalled`**:
   - Both `.rerun` and `.handoverRestart` increment `handoverRestarts` by `1` and require `st.handoverRestarts < cfg.maxHandoverRestarts`.
   - **Pre-threshold/pre-grace preservation**: When `st.consecutiveNudges = 0 ∧ st.idleSeconds < cfg.stallThresholdSeconds` (or `st.consecutiveNudges > 0 ∧ st.progressSinceLastNudge = false ∧ st.idleSinceLastNudgeSeconds < cfg.nudgeGraceSeconds`), `decideStallAction cfg st = .none` even when `st.handoverRestarts ≥ cfg.maxHandoverRestarts`.
   - **Recovery-ready exhaustion**: Whenever `recoveryReady cfg st`, `¬ nudgeEligible cfg st`, and `st.handoverRestarts ≥ cfg.maxHandoverRestarts`, `decideStallAction cfg st = .failStalled`.
   - Inductive cap invariant: `st.handoverRestarts ≤ cfg.maxHandoverRestarts` holds across all reachable states from `handoverRestarts = 0`.
6. **Resume Charge Conservation**:
   - `reconstructCharge` counts only canonical `stall_recovery:(rerun|handover)` settled markers and ignores unaccepted running rows, ensuring pre-record and post-record interruptions recover the exact charge without double-charging.

---

## 11. Verification Strategy

1. **Formal Proof Gate (Wave 5 — verifying all 10 Core imports in `formal/NokoSpec/Core.lean` and root import in `formal/NokoSpec.lean` alongside `lake build`)**:
   ```bash
   rg -qx 'import NokoSpec\.Core' formal/NokoSpec.lean \
     && (for module in WorkflowGraph WorkflowValidate SessionStore LoopPolicy LoopConvergence RunnerCore NodeStallWatchdog NestedFanout DistributedLeaseFence SpecialistStore; do \
           rg -qx "import NokoSpec\.Core\.${module}" formal/NokoSpec/Core.lean || exit 1; \
         done) \
     && (cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean)
   ```
2. **Rust Unit and Deterministic Fake-Clock Integration Tests (Phase 4 Implementation)**:
   - Exhaustive table tests on `decide_stall_action` (including the pre-threshold cap case returning `StallAction::None` when `idle_seconds < stall_threshold_seconds` and `handover_restarts >= max_handover_restarts`) and 3-boundary policy inheritance validation.
   - Fake-clock async race tests driven through the **normal `Agent` and `Stdio` dispatch paths** via `MonitoredNodeAdapter` / `MonitoredStdioExecutor` and legacy `NodeAdapter` / `StdioNodeExecutor` bridges (with Tokio structured concurrency, receipt-gated activity ordering, verified teardown, and zero orphan task leaks) covering:
     - **Normal-path live observation, ingress-before-receipt visibility, disabled recovery, and missing backend ID**: (a) live non-heartbeat Agent and Stdio events emitted through `AttemptExecutionContext.events` publish progress to `ProgressTracker` immediately at ingress, persist durable receipts strictly before forwarding to `ActivityRecorder` / `RunEvent::BackendEvent`, and prevent false stalls while `is_heartbeat == true` events do not reset idle time; (b) delaying durable receipt persistence AND `ActivityRecorder` forwarding across a `send_follow_up` error AND delivery-only timeout at `handover_restarts == max_handover_restarts` STILL yields `ResetNudges` with zero restart charge AND zero early `ActivityRecorder` forwarding before receipt persistence completes; (c) Agent attempts observing `backend_session_id = "backend-1"` address nudges strictly to `"backend-1"`; (d) Agent attempts with missing `backend_session_id` or no `FollowUpSender` never nudge and never substitute `ExecutionId` (falling back to `Rerun` / `FailStalled`); (e) disabled recovery (`enabled == false`) runs through the same dispatch path with zero watchdog ticks or recoveries.
     - **Legacy teardown safety across BOTH supervisor retries and watchdog recovery (zero overlapping effects)**: (a) default unverified legacy `NodeAdapter`/`StdioNodeExecutor` triggering a retryable `StepSupervisor` deadline (tested with `stall_recovery.enabled == true` AND `enabled == false`) cancels/drains its wrapper and fails terminally as `FailureKind::NodeTimeout` with **zero** retries launched (preserving supervisor deadline precedence over watchdog when `enabled == true`); (b) default unverified legacy adapter triggering watchdog recovery fails closed to terminal `FailureKind::Stalled` with **zero** overlapping replacement; (c) legacy adapter paired with `LegacyTeardownHook::stop_and_wait` launches a `StepSupervisor` timeout retry OR watchdog `Rerun` strictly AFTER `stop_and_wait` proves prior work has stopped and the wrapper exits `JoinSet` (and launches zero retry/replacement while preserving `NodeTimeout` / `Stalled` if `stop_and_wait` fails or times out).
     - **No-deadline / no-retry recovery**: (a) conversational agent step with no `deadline_ms` and no `retry` completes full 2-nudge escalation -> cancellation and complete `JoinSet` drain of old attempt -> fresh-session handover-prompt restart -> completion; (b) non-conversational `command` (stdio) step with no `deadline_ms` and no `retry` triggers cancellation + complete drain -> `Rerun` recovery and completes.
     - **Supervised deadline precedence**: step with both `deadline_ms` and enabled stall recovery yields cleanly to `FailureKind::NodeTimeout` when the supervisor deadline expires (including during blocked `send_follow_up`).
     - **Workspace fingerprint progress**: `WorkspaceFingerprintProbe` returning changing digests prevents false stall detection on silent file-writing steps (D21 `U-P4-02`).
     - Progress observed *during* `send_follow_up` delivery resets `consecutive_nudges` to `0` via preserved pre-send baseline on **both** `Ok(())` and transport error / delivery-only timeout, continuing the active attempt with zero restart charge even when `handover_restarts == max_handover_restarts` (D21 `U-P4-10`).
     - Delivery error or delivery-only timeout under active `run_token` **without** intervening progress routes to deterministic fallback (`Rerun` / `HandoverRestart` / `FailStalled`).
     - Shared restart cap exhaustion across mixed `Rerun` and `HandoverRestart` events.
     - Both SQLite reopen interruption boundaries (pre-record settlement and post-record unaccepted handover orphan) preserving `SessionMode::New`, recomposed `OriginalPrompt` inside the redacted handover prompt (D21 `U-P4-01`), `stallRecovery` linkage, and exact restart charge `1/1`, while keeping staged-publication replay highest priority.
     - Handover prompt UTF-8 char-boundary tail truncation (`<= 8192` bytes on multi-byte CJK/Unicode input, D21 `U-P4-03`) and secret redaction tests verifying injected environment secrets and bearer/API tokens never appear in synthesized handover prompts.

## References

- [design-docs/specs/decisions.md](decisions.md) (D15, D17, D18, D19, D20, D21)
- [design-docs/specs/design-workflow-runner.md](design-workflow-runner.md)
- Read-only reference source: `/Users/taco/gits/tacogips/vemna/design-docs/specs/design-node-stall-recovery.md`
