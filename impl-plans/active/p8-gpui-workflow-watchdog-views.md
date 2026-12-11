# Phase 8 GPUI Workflow and Watchdog Views Implementation Plan

> Roadmap status: Skipped for Noko. This Phase 8 plan is historical reference for a separate desktop project.

**Status**: Skipped for Noko
**Design Reference**: `design-docs/specs/design-gpui-desktop.md` §§4.2–4.3, 4.6, 6–8; `design-docs/specs/design-gui-visual-system.md` §§4–7 (Bento `OpsDeck`, chart primitives, Live Cards, view styling); `design-docs/specs/design-verification-cutover.md` §§2.2.2, 2.6; decisions D17, D18, D19, D21  
**Created / Last Updated**: 2026-11-28

Implement native GPUI entities and views after GATE-0. Shell, host actor and routing are owned by `p8-gpui-shell-navigation.md`; runner policy and recovery are coordinated with `p4-node-stall-recovery.md`. Plugins, Bots, Ask and packaging remain in `p8-gpui-plugins-agents-packaging.md`. UI projects state and submits commands; the runner owns recovery admission and side effects.

| Task | Deliverables under `crates/desktop/noko-desktop/src/views/` | Depends on | Status |
|---|---|---|---|
| W1 | `workflows.rs`, `workflow_studio.rs` | shell, registry and workflow services | NOT_STARTED |
| W2 | `sessions.rs`, `ops_deck.rs` | shell, sessions and observe services | NOT_STARTED |
| W3 | `watchdog.rs` and runner manual-command seam | W2, D18 runner | NOT_STARTED |
| W4 | `tasks.rs`, `routines.rs`, `events.rs`, `instances.rs` | work, events and host services | NOT_STARTED |
| W5 | matrix, Lean correspondence and integration tests | W1–W4 | NOT_STARTED |

Each entity owns its `gpui::Task<()>` stream subscription; dropping the view cancels it. Commands use the bounded RuntimeBridge, never blocking the GPUI thread, and high-rate changes coalesce at 16 ms. Mutation requests include active profile and optimistic revision; conflict refreshes state without applying a stale edit.

## W1: catalog, studio and launch

```rust
pub struct WorkflowsEntity { pub filters: WorkflowFilters, pub selected: Option<WorkflowKey>, pub subscription: gpui::Task<()> }
pub struct WorkflowFilters { pub scope: ScopeFilter, pub provenance: ProvenanceFilter, pub activation: ActivationFilter, pub tags: Vec<String>, pub query: String }
pub struct WorkflowStudio { pub key: WorkflowKey, pub draft: WorkflowDraft, pub expected_revision: u64, pub subscription: gpui::Task<()> }
pub struct RunLaunchRequest { pub variables: serde_json::Value, pub node_patch: Option<serde_json::Value>, pub instance: Option<String>, pub bot: Option<String>, pub remote: Option<RemoteName>, pub stall: StallRecoveryPolicy }
pub fn validate_draft(draft: &WorkflowDraft) -> Vec<ValidationDiagnostic>;
pub fn launch_run(request: RunLaunchRequest) -> Result<SessionId, HostUiError>;
```

Catalog searches tags and filters active/deactivated, mutable/immutable and project/user/all, showing digest, validation badge and quick run. Immutable definitions are read-only; mutable definitions support edits. Version history shows snapshots, canonical side-by-side diff and explicit restore; import and GitHub catalog use shell-owned importer. Studio provides pan/zoom and topological layout, local/cross-workflow/dynamic/fanout transitions and loop corridors, node/edge inspectors, branch conditions, placement targets, prompt/tool/sandbox settings and per-node/step stall policy overrides. Live diagnostics cover raw schema, typed validation and resolved semantic boundaries. Ask `draft` proposals are validated and loaded into the canvas only after confirmation; registry changes only on explicit guarded save. Launcher supports typed variables and raw `--variables` JSON, `--node-patch`, `--instance`, `--bot`, `--remote` and all D18 `--stall-*` policy fields; validate before session creation.

## W2: sessions and operations

```rust
pub struct SessionsEntity { pub sessions: Vec<SessionSummary>, pub subscription: gpui::Task<()> }
pub struct OpsDeck { pub active: Vec<SessionSummary>, pub recent: Vec<SessionSummary> }
pub struct OpsRun { pub instance_id: InstanceId, pub session_id: SessionId, pub trace: RunTrace }
pub enum SessionAction { Cancel { reason: String }, RerunFromStep { step_id: StepId, preserve_history: bool }, Resume, Handover }
pub fn child_session_tree(root: SessionId, links: &[SessionLink]) -> SessionTree;
```

Render active/recent overview, qualified session detail, cycle-safe nested child tree from `noko-observe`, execution graph and `RunTrace` waterfall. Stream stdout/stderr, ACP, loop-gate and SARIF through bounded 10,000-line ring buffers with visible truncation counters. Cancel carries reason; rerun from step carries `--preserve-history`; resume and handover dispatch through host/runner, never directly mutating session state.

## W3: D18 policy-bound Watchdog

```rust
pub struct WatchdogEntity { pub rows: Vec<WatchdogRow>, pub timeline: Vec<RecoveryEvent>, pub subscription: gpui::Task<()> }
pub enum WatchdogBadge { Active, Quiet, NudgeSent, RerunTriggered, HandoverRestart, StalledExhausted }
pub enum ManualWatchdogCommand { Nudge { session_id: SessionId, step_id: StepId, execution_id: ExecutionId }, HandoverRestart { session_id: SessionId, step_id: StepId, execution_id: ExecutionId } }
pub fn decide_manual_nudge(input: &WatchdogPanelInput) -> Result<u32, ManualRecoveryError>;
pub fn decide_manual_handover_restart(input: &WatchdogPanelInput) -> Result<u32, ManualRecoveryError>;
```

Provide a split panel in SessionDetail and aggregated filterable `WatchdogMonitor`. Each row displays step/node, adapter kind, bound/unbound backend session, badge, last event, threshold or grace progress and optional workspace fingerprint delta. Popover identifies effective policy and winning source `request > step > node > defaults > built-in`. Timeline contains stall detection, nudge, rerun, handover, exhaustion and progress reset; cap at 200 with truncation count. Emit only `noko-redact`-redacted handover prompt preview and links to settled stalled attempts.

UI eligibility is advisory: `noko-runner` atomically rechecks target session, step and live execution ID and arbitration `parent_cancel > expired_supervisor_deadline > normal_completion > manual_recovery` before side effects. `decide_manual_nudge` requires running, matching attempt, no parent cancellation or expired deadline, enabled policy, `StallStrategy::Nudge`, bound follow-up capability and `consecutive_nudges < max_nudges`, matching `NodeStallWatchdog.lean` `nudgeEligible`. Zero max, exhausted cap, Rerun, unbound session, stale execution or unavailable follow-up reject with zero outbound prompt and budget change. Successful delivery increments once, records pre-send progress baseline and arms grace; failure or delivery-only timeout calls `decide_delivery_failure_action`, resetting nudges without restart charge if progress arrived, otherwise applying shared restart budget.

`decide_manual_handover_restart` requires running, matching live attempt, no cancellation/deadline expiry, enabled policy and `handover_restarts < max_handover_restarts`. At or above cap reject without new session or budget mutation; confirmation cannot override it. When eligible drain active attempt, settle `FailureKind::Stalled` with canonical marker, charge exactly one shared restart, then launch `SessionMode::New` with redacted prompt. Normal completion and higher-priority cancellation/deadline defeat either manual action. No UI-side budget override.

## W4: tasks, routines, events and instances

```rust
pub struct TasksEntity { pub tasks: Vec<WorkTask>, pub subscription: gpui::Task<()> }
pub struct RoutinesEntity { pub routines: Vec<Routine>, pub subscription: gpui::Task<()> }
pub struct EventsEntity { pub sources: Vec<EventSource>, pub subscription: gpui::Task<()> }
pub struct InstancesEntity { pub instances: Vec<InstanceSummary>, pub subscription: gpui::Task<()> }
pub enum InstanceAction { Start, Stop, Restart, Reload, Cancel, EnableAtLaunch(bool), ReloadEnvironment }
pub struct EnvReadiness { pub key: String, pub is_set: bool }
```

Tasks list intents, attempts, leases, handovers, takeovers and questions with Accept, Reject, Rerun, Cancel and answer controls. Routines display six-field cron, timezone, next/previous fire and `OverlapPolicy` badges (`Skip`, `CancelRunning`, `Queue`, `Concurrent`) with enable, disable and complete. Events display cron, file-change, telegram, discord, slack, matrix and supervised webhooky sources plus receipt/replay. Instances show lifecycle states and actions above; `.env` and runtime readiness contain key names and set/unset only, never values, including logs and errors.

## W5: test matrix and traceability

| Input or condition | Expected outcome |
|---|---|
| nudge max_nudges=0, count at cap, Rerun, or unbound | disabled and rejected; no send or charge |
| stale execution_id, cancelled parent, expired deadline, completed attempt | runner rejects; zero side effects; precedence preserved |
| eligible below-cap nudge | successful send charges +1 once and captures pre-send baseline/grace |
| send failure with progress | `decide_delivery_failure_action` resets streak, no restart charge |
| handover_restarts at cap | rejected; zero override, charge or session |
| eligible handover | drain, stalled settlement, +1 shared charge and fresh session |
| secret in handover or environment | preview redacted; readiness emits name and set/unset only |
| flood log/timeline, close view | ring limits and truncation counts hold; subscription cancelled |
| cyclic session links | finite tree with cycle indicated |
| invalid workflow at each validation boundary, stale save | diagnostic before launch; no registry mutation on conflict |
| Ask draft, restore and immutable workflow | confirmed proposal stays draft until save; guarded restore; immutable cannot edit |
| six-field schedule and each event/instance action | correct timezone/overlap projection and authorized host command |

Trace manual guards and badges to `formal/NokoSpec/Desktop/GpuiStateMachine.lean`, and policy, delivery failure and shared caps to `formal/NokoSpec/Core/NodeStallWatchdog.lean` (`nudgeEligible`, bounded nudge and shared restart invariants). Phase 9 owns differential oracle wiring. After implementation run `CARGO_TERM_QUIET=true cargo fmt --all -- --check`, `CARGO_TERM_QUIET=true cargo clippy -p noko-desktop -p noko-runner --all-targets -- -D warnings`, and `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-desktop -p noko-runner`; include fake-clock cancellation/delivery race cases and record results.

## Completion Criteria

- [ ] W1–W4 implemented with runner-authoritative recovery and bounded UI state.
- [ ] W5 matrix and verification commands pass; Lean correspondence recorded.

## Progress Log

### 2026-11-28
Plan authored; implementation awaits GATE-0 and prerequisite services.
