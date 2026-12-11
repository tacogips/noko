# Phase 7 Bot-Drone Orchestration Implementation Plan

**Status**: Completed (core BD1-BD8; BD9a-c library complete, production enablement deferred)
**Deferred to 1.1**: BD9 autonomous pools production enablement and the remaining BD9a-c test/Lean-replay coverage (D-P7-BD9-DEFER, D-OWNER-1.0-RESOLUTIONS item 2; enabled pools return AUTONOMY_NOT_AVAILABLE in 1.0)
**Design Reference**: [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md) (§§1–8, 10), [design-node-stall-recovery.md](../../design-docs/specs/design-node-stall-recovery.md), [decisions.md](../../design-docs/specs/decisions.md) (`D17`, `D18`, `D19`, `D21`, `D24`, `D25`, `D26`, `D27`, `D29`, `D38`)
**Created**: 2026-12-01
**Last Updated**: 2026-12-11

---

## Design Document Reference

**Source**: `design-docs/specs/design-bot-drone-orchestration.md` (§§1.3, 4, 5, 6)

### Summary
Implement the **Single-Bot-Per-Instance (`D38`)** orchestration layer (replacing legacy `noko-ask`, flat multi-bot records, and the retired `MainBot`/`KnowledgeBot` two-bot split per `D25`/`D38`):
- **Per-Instance `Bot` (`MainBot`)**: Exactly 1 human-facing Bot per `noko` instance, realized as a workflow instance with Persona and rolling `BotSessionEpoch` over 3-tier `noko-memory`. Split into a deterministic non-LLM Rust control plane (answers, cancels, status, direct output streaming) + async LLM routing queue handling both task orchestration (`noko send`) and knowledge/research (`noko research`, `kaiba` RAG, `monja` tasks).
- **Execution & Read-Only Research Drones (`DroneMonitorTask`)**: 3-tier workflow resolution (Registered -> Parameterized Archetype -> Governed Dynamic Generation), read-only Research Drones with `kaiba` `chat-log` archival & category distillation, `DroneOutputRef` zero-context-bloat delivery + Drone-to-Drone `previous_output_refs` handoff, isolated git worktree execution for mutating Drones, and per-Drone Tokio `JoinSet` monitors unified with D18 stall recovery and alert coalescing.

### Scope
**Included**: `noko-orchestrator` crate (`crates/services/noko-orchestrator`), reusable `noko-bot` activity/memory primitives, and `noko-modelcatalog`.
**Excluded**: Tailcat P2P transport (in `p7-tailcat-mesh-delegation.md`), legacy `noko-ask`, legacy `rp1.` pairing, and GPUI rendering.

---

## Tasks and Dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|----|-------------|------------|----------------|--------|
| BD1 (P7-E12) | `DroneId`, `DroneState`, `DroneOutputRef`, `DroneCompletionReceipt` (<=256B) & artifact store | `noko-store-sqlite`, `noko-redact` | Yes | NOT_STARTED |
| BD2 (P7-E21) | Per-Drone async `DroneMonitorTask` (`JoinSet`), D18 integration, escalation & coalescer | BD1, `noko-runner`, `noko-observe` | No | NOT_STARTED |
| BD3 (P7-E20) | 3-tier workflow resolver (Registered -> Archetype -> Governed Dynamic Gen + D24 gate) | `noko-workflow`, `noko-registry`, `noko-sandbox` | Yes | NOT_STARTED |
| BD4 (P7-E30/P7-E40/P7-E45) | `MainBot` control plane + async LLM router + Persona + rolling `BotSessionEpoch` | BD1–BD3, `noko-memory`, `noko-tasks` | No | NOT_STARTED |
| BD5 (P7-E31/P7-E41) | Read-only Research Drones, `kaiba`/`monja` RAG tooling & distillation (owned by single per-instance Bot per `D38`) | BD1–BD2, `noko-knowledge`, `noko-tasks` | Yes | NOT_STARTED |
| BD6 (P7-E13) | Isolated git worktree manager for concurrent mutating `GitRepo` Drones | `noko-procrun`, `noko-fsafe` | Yes | NOT_STARTED |
| BD7 (P7-E52) | `noko-modelcatalog` (retained from legacy plan) & end-to-end orchestration tests | BD4–BD6 | No | NOT_STARTED |
| BD8 | `serve`-only ephemeral Monitor Workflow Instance (`D27`, configurable interval default 15m, session intervention, handover restart with redacted logs, auto-cleanup & recreation on forced resume) — final wave | BD2, BD4 | Yes | DONE |
| BD9a | Declarative `autonomousPool` / `monitorInstance` 3-boundary config (`economy`/`throughput` presets, monotonic host ceiling), event-driven `monja` pull-queue (`claim_next_task`, `Claimed -> Dispatched` compensating release, 429-aware ramp, `retireAfterMerges` worker rotation, `InProgress`+`PendingReview`+`ApprovedForMerge` `conflict_zones` lock, heartbeat-renewed `TaskLease`, wake-safe reaper, epoch-fenced completion & `Blocked` retry cap) (`D29`) — final wave | BD4, `p7-tasks-knowledge-stores` TK2, `p7-tailcat-mesh-delegation` | No | Library complete; production enablement deferred (D-P7-BD9-DEFER) |
| BD9b | Independent read-only Reviewer Drone gate (`PendingReview -> ApprovedForMerge`, spec/no-fake-data/real-source checks, 30m SLA) & two-phase optimistic durable Merge Integrator (out-of-lock sandboxed rebase+test, short lock fast-forward on `noko/integration/<topic>`, post-merge regression check, `GitBundleDelta` validation) (`D29`) — final wave | BD6, BD9a | No | Library complete; production enablement deferred (D-P7-BD9-DEFER) |
| BD9c | Typed Discovery Drone (periodic + on-drain triggers, `Proposed`/`approved = false` tasks, structural fingerprint dedup, Stalled Backlog escalation, persisted `cycles_used` & global autonomous-session budget + kill switch) (`D29`) — final wave | BD5, BD9a, BD9b | No | Library complete; production enablement deferred (D-P7-BD9-DEFER) |

---

## Modules and Public Interfaces

```text
crates/services/noko-bot/src/{store,activity,requests,epochs,memory,jobs,suggestions}.rs
crates/services/noko-orchestrator/src/{ids,state,output_ref,approval,monitor,resolver,worktree,control,router,knowledge_bot,task_pool,merge_queue,discovery}.rs
src/composition/{drones,bots,mesh,stores,relevance}.rs
crates/services/noko-modelcatalog/src/{lib,registry,probe}.rs
```

### 1. Drone Lifecycle, Direct Delivery, and Monitor

```rust
pub struct DroneId(pub String);
pub struct DroneOutputRef(pub String); // opaque durable handle; body never enters MainBot LLM prompt

pub enum DroneState {
    Queued, Starting, Running, Stalled, WaitingUser, Disconnected,
    Completed, Failed, Cancelled,
}

pub struct DroneCompletionReceipt {
    pub drone_id: DroneId,
    pub topic: TopicId,
    pub status: DroneTerminalStatus,
    pub exit_code: Option<i32>,
    pub steps_completed: u32,
    pub artifact_count: u32,
    pub output_ref: DroneOutputRef, // opaque handle; zero untrusted free text in MainBot context
}

pub enum DroneEscalation {
    QuestionRequested { request_id: String, prompt: String, options: Vec<String> },
    PermissionRequested { request_id: String, action_summary: String },
    StallExhausted { reason: String },
    HardTimeout,
    QuotaExhausted { vendor: String },
    NodeDisconnected { node_id: String },
}

/// Injected at composition root (implemented by `noko-mesh`) to avoid circular Layer 5 deps.
pub trait RemoteDroneExecutor: Send + Sync {
    async fn delegate(&self, plan: &ResolvedLaunchPlan) -> Result<DroneId, OrchestratorError>;
    async fn cancel_remote(&self, drone: &DroneId) -> Result<(), OrchestratorError>;
    async fn deliver_answer(&self, drone: &DroneId, req_id: &str, answer: EscalationAnswer) -> Result<(), OrchestratorError>;
}

pub trait DroneSupervisor: Send + Sync {
    async fn spawn(&self, plan: ResolvedLaunchPlan) -> Result<DroneId, OrchestratorError>;
    async fn answer_escalation(&self, drone: &DroneId, req_id: &str, answer: EscalationAnswer) -> Result<(), OrchestratorError>;
    async fn cancel(&self, drone: &DroneId) -> Result<(), OrchestratorError>;
    fn subscribe_output(&self, caller: &CallerScope, topic: &TopicId, output: &DroneOutputRef) -> Result<OutputStream, OrchestratorError>;
}
```

### 2. Three-Tier Workflow Resolution and Governed Generation

```rust
pub enum ResolvedDroneWorkflow {
    Registered { workflow_id: String, content_sha256: String },
    Archetype { kind: ArchetypeKind, params: serde_json::Value }, // ReadonlyQa | CodeTask | WebResearch | ShellCheck
    Generated { definition: WorkflowDefinition, mutating: bool, requires_approval: bool },
}
```

### 3. Single Per-Instance Bot Control Plane (`D38`)

```rust
pub enum SendOutcome {
    DroneDispatched { drone_id: DroneId, topic: TopicId, placement: PlacementTarget, output_ref: DroneOutputRef },
    ResearchDispatched { drone_id: DroneId, topic: TopicId, output_ref: DroneOutputRef },
    DirectReply { topic: TopicId, message: String },
    ApprovalRequired { proposal_id: String, preview: WorkflowPreview },
}

pub trait MainBotService: Send + Sync {
    async fn send(&self, req: SendInstruction) -> Result<SendOutcome, OrchestratorError>;
    async fn research(&self, topic: TopicId, question: &str) -> Result<SendOutcome, OrchestratorError>;
    async fn control(&self, cmd: DeterministicControlCmd) -> Result<ControlReply, OrchestratorError>; // zero-LLM path
}
```

### 4. Autonomous Pull-Queue, Read-Only Review Gate, Two-Phase Merge Integrator & Typed Discovery (`D29`, `BD9a`–`BD9c`)

```rust
pub struct DroneScopePolicy {
    pub drone_id: DroneId,
    pub topic: TopicId,
    pub primary_categories: Vec<String>,
    pub fallback_categories: Vec<String>,
    pub tasks_submitted: u32,
    pub retire_after_tasks: u32, // validated >= 1, default 5
    pub max_tasks: u32,
    pub token_budget_exhausted: bool,
}

pub enum MergeOutcome {
    Merged { new_tip_sha: String },
    StaleBase { current_tip_sha: String },
    Conflict { summary: String },
    TestFailed { summary: String },
    RegressionFailed { revert_sha: String },
}

pub struct DiscoveryFinding {
    pub test_id: String,
    pub spec_ref: Option<String>,
    pub failure_class: FailureClass,
    pub redacted_excerpt: String, // bounded & redacted; never raw prompt or scheduling metadata
}

pub trait AutonomousTaskScheduler: Send + Sync {
    async fn on_queue_event(&self, topic: &TopicId) -> Result<Vec<DispatchedClaim>, OrchestratorError>;
    async fn renew_lease_on_heartbeat(&self, task: &WorkItemId, drone: &DroneId, epoch: u64) -> Result<(), OrchestratorError>;
    async fn reap_expired(&self, topic: &TopicId, drain: OutboxDrainToken) -> Result<u32, OrchestratorError>;
    async fn submit_for_review(&self, task: &WorkItemId, drone: &DroneId, epoch: u64, head_sha: &str) -> Result<(), OrchestratorError>;
    async fn claim_next_review(&self, topic: &TopicId, reviewer_id: &DroneId) -> Result<Option<ReviewClaim>, OrchestratorError>;
    async fn record_review_outcome(&self, task: &WorkItemId, epoch: u64, reviewer_id: &DroneId, verdict: ReviewVerdict) -> Result<(), OrchestratorError>;
    async fn approve_proposed(&self, task: &WorkItemId, zones: Vec<String>, approval_digest: &str) -> Result<(), OrchestratorError>;
}

pub trait MergeIntegrator: Send + Sync {
    async fn prepare_merge(&self, task: &WorkItemId, epoch: u64) -> Result<MergeIntent, OrchestratorError>; // phase 1: parallel-safe outside lock
    async fn commit_merge(&self, intent: &MergeIntent) -> Result<MergeOutcome, OrchestratorError>; // phase 2: short durable lock on noko/integration/<topic>
    async fn abort_merge(&self, task: &WorkItemId, epoch: u64) -> Result<(), OrchestratorError>; // crash/cancel lock recovery
    async fn run_post_merge_regression(&self, topic: &TopicId, tip_sha: &str) -> Result<MergeOutcome, OrchestratorError>;
}

pub trait DiscoveryCoordinator: Send + Sync {
    async fn run_if_drained(&self, topic: &TopicId) -> Result<DiscoveryOutcome, OrchestratorError>;
    async fn run_periodic_sweep(&self, topic: &TopicId) -> Result<DiscoveryOutcome, OrchestratorError>; // skips if integration tip unchanged
}
```

### 4. Autonomous Pull-Queue, Read-Only Review Gate, Two-Phase Merge Integrator & Typed Discovery (`D29`, `BD9a`–`BD9c`)

```rust
pub struct DroneScopePolicy {
    pub drone_id: DroneId,
    pub topic: TopicId,
    pub primary_categories: Vec<String>,
    pub fallback_categories: Vec<String>,
    pub tasks_submitted: u32,
    pub retire_after_tasks: u32, // validated >= 1, default 5
    pub max_tasks: u32,
    pub token_budget_exhausted: bool,
}

pub enum MergeOutcome {
    Merged { new_tip_sha: String },
    StaleBase { current_tip_sha: String },
    Conflict { summary: String },
    TestFailed { summary: String },
    RegressionFailed { revert_sha: String },
}

pub struct DiscoveryFinding {
    pub test_id: String,
    pub spec_ref: Option<String>,
    pub failure_class: FailureClass,
    pub redacted_excerpt: String, // bounded & redacted; never raw prompt or scheduling metadata
}

pub struct QueueEventOutcome {
    pub dispatched: Vec<DispatchedClaim>,
    pub errors: Vec<DroneDispatchError>,
}

pub struct DroneDispatchError {
    pub drone_id: DroneId,
    pub error: SchedulerError,
    pub release_error: Option<TaskError>,
}

pub enum SchedulerError {
    Task(TaskError),
    InvalidConfig(&'static str),
    Rejected(String),
    Host(String),
}

pub trait AutonomousTaskScheduler: Send + Sync {
    fn on_queue_event<'a>(&'a self, topic: &'a TopicId) -> BoxFuture<'a, Result<QueueEventOutcome, SchedulerError>>;
    fn renew_lease_on_heartbeat<'a>(&'a self, task: &'a WorkItemId, drone: &'a DroneId, epoch: u64) -> BoxFuture<'a, Result<(), SchedulerError>>;
    fn reap_expired<'a>(&'a self, topic: &'a TopicId, drain: OutboxDrainToken) -> BoxFuture<'a, Result<u32, SchedulerError>>;
    fn submit_for_review<'a>(&'a self, task: &'a WorkItemId, drone: &'a DroneId, epoch: u64, head_sha: &'a str, bundle: &'a std::path::Path) -> BoxFuture<'a, Result<(), SchedulerError>>;
}

pub trait MergeIntegrator: Send + Sync {
    async fn prepare_merge(&self, task: &WorkItemId, epoch: u64) -> Result<MergeIntent, OrchestratorError>; // phase 1: parallel-safe outside lock
    async fn commit_merge(&self, intent: &MergeIntent) -> Result<MergeOutcome, OrchestratorError>; // phase 2: short durable lock on noko/integration/<topic>
    async fn abort_merge(&self, task: &WorkItemId, epoch: u64) -> Result<(), OrchestratorError>; // crash/cancel lock recovery
    async fn run_post_merge_regression(&self, topic: &TopicId, tip_sha: &str) -> Result<MergeOutcome, OrchestratorError>;
}

pub trait DiscoveryCoordinator: Send + Sync {
    async fn run_if_drained(&self, topic: &TopicId) -> Result<DiscoveryOutcome, OrchestratorError>;
    async fn run_periodic_sweep(&self, topic: &TopicId) -> Result<DiscoveryOutcome, OrchestratorError>; // skips if integration tip unchanged
}
```

`QueueEventOutcome` retains accepted claims and per-drone `DroneDispatchError` values,
including any compensating release failure. An accepted claim whose durable dispatch mark fails appears in both `dispatched` and `errors`; it must not be dispatched again. `SchedulerError` distinguishes task-store,
configuration, and host failures. Review claiming and proposal approval are separate
task-store operations, rather than methods on `AutonomousTaskScheduler`.

**Invariants**:
- Terminal `DroneState` (`Completed | Failed | Cancelled`) is strictly absorbing; escalations resolve at most once atomically for the current attempt. When D18 exhausts recovery, the runner terminates that attempt as `Failed(Stalled)` and the supervisor escalates to authorize a **new** attempt rather than mutating a terminal runner.
- `MainBot` LLM context NEVER ingests raw `DroneOutputRef` content or untrusted free-text summaries (strictly typed `DroneCompletionReceipt` only); `subscribe_output` enforces `(caller, topic)` authorization; follow-up execution Drones receive `previous_output_refs: Vec<DroneOutputRef>` directly.
- **Resolved-Launch Approval Binding**: Policy and approval checks run on the fully resolved `ResolvedLaunchPlan` (covering registered, archetype, and generated workflows identically) and bind any required approval to the SHA-256 digest of `(workflow_digest, resolved_params, workspace_snapshot, executor, effective_d24_policy)`.
- Concurrent mutating `GitRepo` Drones always execute in isolated git worktrees (`noko/drone-<id>`), never touching the user's checked-out working tree.
- **No default live P2P Drone-to-Drone Mailbox (`D26`)**: Cross-Drone handoff uses `previous_output_refs: Vec<DroneOutputRef>` and Topic-scoped `monja`/`kaiba` records.
- **`serve`-only ephemeral Monitor Workflow Instance (`D27`, final wave `BD8`)**: Only active in `noko serve` (never `noko run`), configurable check interval (default `15m`), read-only / zero workspace side effects with durable counters stored on the target workflow record, auto-deleted on terminal target, recreated on forced resume, non-recursive (`system-supervisor`), and fenced by confirmed teardown + `max_instance_restarts` before handover restart.
- Zero reverse crate dependency: `noko-orchestrator` defines `RemoteDroneExecutor`, implemented by `noko-mesh` and wired at `bins/noko`.

---

## Completion Criteria

- [x] `noko-orchestrator` and `noko-modelcatalog` compile under `unsafe_code = "forbid"` with zero `std::env` usage. (evidence: both Cargo.toml use `[lints] workspace = true` with root `unsafe_code = "forbid"` (Cargo.toml:74-75); grep finds no `std::env` in either crate's src; strict workspace clippy and noko-archtest EnvIsolation pass, impl-plans/records/p7-decisions.md:1763 D-FINAL-HEAD-GATES)
- [x] Unit/integration tests verify D18 stall escalation, single-resolution answers, `DroneOutputRef` isolation, 3-tier resolution, worktree isolation, and MainBot -> KnowledgeBot handoff. (evidence: noko-orchestrator tests/monitor.rs `stall_exhausted_terminates_attempt_and_escalates`, `answer_resolves_once_and_forwards`; tests/state_store.rs `escalation_resolves_once_atomic`; tests/control.rs `approve_reject_single_resolution`; tests/lean_vectors.rs `lean_bd_vectors_output_authorization`, tests/send_pipeline.rs `main_context_contains_only_receipts`, tests/router.rs `router_prompt_excludes_output_bodies`; tests/resolver.rs `registered_preferred_over_archetype`, `archetype_used_when_no_registered_match`, `generated_only_when_route_requests_and_persona_allows`; tests/worktree.rs `worktree_isolated_from_user_checkout`, root tests/orchestration_e2e.rs `e2e_concurrent_mutating_drones_distinct_worktrees`; tests/knowledge_bot.rs `main_handoff_returns_ref_only`, tests/send_pipeline.rs `question_routes_to_knowledge_handoff`, tests/orchestration_e2e.rs `e2e_question_handoff_then_research_close_distills`; workspace nextest 8827/8827 on final HEAD 4931d43, impl-plans/records/p7-decisions.md:1772 D-FINAL-HEAD-NEXTEST)
- [ ] Lean 4 model `Services/BotDroneLifecycle.lean` and `Services/AutonomousTaskPool.lean` invariants match runtime state transitions. (deferred to 1.1: D-P7-BD9-DEFER (impl-plans/records/p7-decisions.md:956) confirmed by D-OWNER-1.0-RESOLUTIONS item 2 (impl-plans/records/p7-decisions.md:1013); enabled pools return AUTONOMY_NOT_AVAILABLE in 1.0; BotDroneLifecycle part is done: noko-orchestrator tests/lean_vectors.rs `lean_bd_vectors_*` and lake build EXIT 0 in target/IMPL-07/evidence/FINAL-HEAD/lake.log; the AutonomousTaskPool functions are recorded as `pendingW10Replay` residuals in formal/Oracle/Exclusions.lean:18ff citing D-P7-BD9-DEFER)
- [ ] `BD9a`–`BD9c` tests verify `InProgress`+`PendingReview`+`ApprovedForMerge`+`VerifyingIntegration` hierarchical conflict-zone locking, `active_count < current_slots <= effective_max`, per-provider 429 backoff, `retire_after_tasks` rotation, heartbeat lease renewal & `OutboxDrainToken`-gated reaping, stale-epoch & `reviewed_sha` fencing, `StaleBase` rebase retries vs. `Blocked` poison-pill cap, red-branch revert on post-merge regression, and `approved = false` + `approve_proposed` on Discovery-created tasks. (deferred to 1.1: D-P7-BD9-DEFER (impl-plans/records/p7-decisions.md:956) confirmed by D-OWNER-1.0-RESOLUTIONS item 2 (impl-plans/records/p7-decisions.md:1013); enabled pools return AUTONOMY_NOT_AVAILABLE in 1.0; library tests exist (noko-tasks tests/autonomous.rs `empty_conflict_zones_lock_whole_repo_in_both_directions`, `lease_expiry_renewal_fencing_and_compensation`, `merge_rejects_stale_epoch`, `stale_base_preserves_approved_and_merge_failures`, `merge_failures_retry_then_block_at_cap`, `retirement_and_max_tasks_gate_claims`, `discovery_is_unapproved_and_structurally_deduplicated`; noko-orchestrator tests/merge_git.rs `failed_post_merge_gate_reverts_and_marks_integration_red`), but no test found for per-provider 429 backoff or the adaptive slot invariant)

## Related Plans

- **Previous**: `impl-plans/completed/p7-tasks-knowledge-stores.md`
- **Next**: `impl-plans/completed/p7-tailcat-mesh-delegation.md`, `impl-plans/completed/p7-cli-noko-root.md`
- **Depends On**: `p7-tasks-knowledge-stores.md`, `p4-runner-core.md`, `p4-node-stall-recovery.md`

## 2026-12-02 evidence reconciliation

Phase 7 core Rust and Lean gates are recorded in `target/IMPL-07/evidence/P7-90/` and `P7-90-FIX1/`. Task-specific extension evidence is not present in those gate logs; unchecked criteria remain open pending attribution. Deferred to IMPL-11: GitRemoteRef synchronization, remote multi-client Main Bot access, non-CLI escalation channels, and declarative Sub tool setup. Lindera awaits an approved vendored dictionary.

## Phase 7 extension mapping (2026-12-04)

**BD1**: P7-E12, **BD2**: P7-E21, **BD3**: P7-E20, **BD4**: P7-E30/P7-E40/P7-E45, **BD5**: P7-E31/P7-E41, **BD6**: P7-E13, **BD7**: P7-E52. Composition belongs to the root package: `src/composition/{drones,bots,mesh,stores,relevance}.rs`. Extension implementation and the P7-E90 gate remain pending.

## P7-E90-IMPL progress (2026-12-04)

E90 implementation review found four extension end-to-end scenarios still ignored; their product gaps and the orchestration carry-overs remain open. Static scan evidence: `target/IMPL-07/evidence/P7-E90-IMPL/static.log`. The quiescent P7-E90-GATE is separate and remains pending.

Adapter and ACP nextest passed: `target/IMPL-07/evidence/P7-E90-IMPL/adapter-acp-nextest.log`. A targeted strict clippy run failed in `src/composition/bots.rs`; see `target/IMPL-07/evidence/P7-E90-IMPL/check-live-clippy.log`.

Repair review: `hidden_worker_signal_cancels_read` reproduced the missing exit code on the first stress iteration (exit 100; `target/IMPL-07/evidence/P7-E90-IMPL/hidden-worker-stress-rerun.log`). The run stopped on failure; 20 successful iterations under parallel load and a race fix remain outstanding.

Subsequent repair replaced the clippy-reported collection expression; a successful root-package clippy run remains required. The end-to-end scenarios and other carry-overs remain open, and no workspace gate has been claimed.

The five extension checks passed (`target/IMPL-07/evidence/P7-E90-IMPL/repair-extension-full.log`, exit 0). Mesh bundle tests and strict clippy passed (`check-agent-mesh-bundle.log` and `check-agent-mesh-clippy.log`, exit 0). Root-package strict clippy remains failing on a concurrent voice-code warning (`check-agent-noko-clippy.log`, exit 101).

## P7-E90-C progress (2026-12-04)

Root composition, orchestration CLI, and tests received carry-over fixes. All nine orchestration end-to-end tests passed without ignores, including concurrent active drones with distinct worktrees; the combined run is recorded in `target/IMPL-07/evidence/P7-E90-C/orchestration-overlap.log` (exit 0). Production remote Git workspace delegation and the remaining package gates require further work. The architecture test failed on an environment-isolation violation in `src/composition/execution_factory_fanout_tests.rs`; see `target/IMPL-07/evidence/P7-E90-C/archtest.log` (exit 100). No completion criteria are marked complete on this evidence alone.

The node-scoped tool-kind grant now has focused adapter coverage (`target/IMPL-07/evidence/P7-E90-C/tool-grant-nextest.log`, exit 0). The hidden-worker signal test passed 20 runs without retries after waiting for signal-handler readiness (`target/IMPL-07/evidence/P7-E90-C/hidden-worker-20-ready.log`, exit 0). Broader package verification and remote Git workspace delegation remain open.

Follow-up checks passed for send cancellation and escalation (`target/IMPL-07/evidence/P7-E90-C/send-regressions-rerun.log`, exit 0), board and drone CLI (`board-drone-follow.log`, exit 0), and strict four-package clippy (`final-clippy-after-cli.log`, exit 0). The signal stress test synchronizes on handler readiness; signals before readiness retain the operating system default. The narrowed static scan still reports two environment reads in a concurrently owned fanout test (`static-checks.log`, exit 1).

Final per-package format and strict clippy passed (`target/IMPL-07/evidence/P7-E90-C/final-fmt-after-cli.log` and `final-clippy-after-cli.log`, exit 0); `noko-acp` nextest passed 39 tests (`acp-nextest.log`, exit 0). Four-package nextest failed (`final-nextest.log`, exit 100); its no-fail-fast rerun was interrupted after additional failures (`final-nextest-no-fail-fast.log`, exit 100). Remote Git workspace delegation, search relevance trait error propagation, and the failing verification remain open.

## P7-E90-A progress (2026-12-04)

Output staging and retry checks, injectable clocks, typed retry authorization, Git hardening and focused regressions, shared vendor/preset admission, and migration hash pins received updates. Knowledge archival now uses a stable thread identity. Combined workflow, agents and orchestrator nextest passed 646 tests (9 skipped), with strict clippy and formatting checks passing: `target/IMPL-07/evidence/P7-E90-A/vendor-nextest-rerun.log`, `vendor-clippy-final.log`, and `vendor-fmt-check.log` (exit 0). Output range seeking and exclusive stage creation remain open, as does conversion of all output-store callers to clock injection. The E90 gate remains pending.

Repair review: ephemeral send now detects early host termination and bounds cancellation and runtime shutdown; the real CLI host-failure regression and the requested integration suites passed (`target/IMPL-07/evidence/P7-E90-C/repair-verified-integration.log`, exit 0). Full runner and adapter nextest passed (`repair-noko-runner-nextest.log`, `repair-noko-adapter-nextest-rerun.log`, exit 0). Server nextest failed with six failures (`repair-noko-server-nextest.log`, exit 100); individual native lifecycle reruns are recorded in `repair2-*.log` and belong to the concurrent P11-IMPL11-NATIVE2 work. Strict clippy remains blocked by concurrent GraphQL unconditional recursion (`repair-verified-clippy.log`, exit 101). Hidden-worker stress remains limited to serial runs after handler readiness; signals before readiness retain the operating system default behavior. Remote Git workspace delegation and relevance error propagation remain open.

The ephemeral send cancellation grace is five seconds. A dispatch receipt arriving after that bound can leave a drone orphaned; this remains an open limitation and is not an owner waiver.

Further repair added composition configuration and host-level remote delegation tests (`target/IMPL-07/evidence/P7-E90-C/repair-mesh-composition-final.log`, exit 0). Package format and strict clippy passed (`repair3-fmt.log`, `repair3-clippy.log`, exit 0), as did runner nextest (`repair3-runner-nextest.log`, exit 0). Root nextest ran 713 tests, with four native-state fixture failures (`repair3-noko-nextest.log`, exit 100); the concurrent native-state work and the final gate remain open.

The handler-ready hidden-worker signal check passed 20 iterations with retries disabled and 256 test threads while other package checks ran (`target/IMPL-07/evidence/P7-E90-C/repair-hidden-worker-20-final.log`, exit 0). Signals before handler readiness retain the operating system default behavior.

## P7-E90-GATE progress (2026-12-04)

The quiescent gate checks passed, including workspace build, strict Clippy, locked offline nextest, extension and merge-gate tests, Hakari, audit, architecture, static checks, and both 20-run stress checks. Formal verification and formal registry, manifest, and replay checks passed after scoped coverage exclusions; see `target/IMPL-07/P7-E90/formal-review-repair-final.log` and `formal-registry-manifest-replay-verified.log`. Evidence and remaining follow-ups are recorded in `target/IMPL-07/nonblocking.md`; this gate does not complete outstanding feature or cross-platform parity work.

## P7-BD8-MONITOR progress (2026-12-05)

Added an injectable serve-gated monitor core with a mock clock, bounded redacted handover, teardown-before-restart ordering, and an interface for target-owned supervision counters. Production serve attachment, durable target authority and control adapter, configuration ingestion, forced-resume integration, and a serve composition test remain open. BD8 is not complete until these are wired and verified.

Orchestrator nextest passed 197 tests (`target/IMPL-07/evidence/P7-BD8-MONITOR/orchestrator-nextest.log`, exit 0). A later verification attempt and strict clippy were blocked by a concurrent incomplete TUI workspace manifest (`verify-nextest.log`, exit 102; `verify-clippy-retry.log`, exit 101, in the same evidence directory). Rerun the package gates after the workspace manifest is repaired.

### P7-BD8-MONITOR review repair (2026-12-05)

BD8 remains IN_PROGRESS. Observation errors now retry on the next interval and restart-limit escalation ends monitoring; unit tests cover intervention, timing, retry, bounded redacted handover, and single escalation. A fail-closed session-store bridge reads terminal status but refuses attachment and control operations. Production attachment and forced-resume recreation remain blocked by missing atomic target-record epoch/counter reservations, progress and intervention controls, and asynchronous confirmed-drain/fenced-restart APIs. Authored workflow configuration also needs model and validation support for monitor opt-in, interval, and restart limit. The existing session snapshot load/save interface cannot safely implement atomic monitor authority alongside runner writes.

Final orchestrator nextest and strict clippy passed (exit 0; `target/IMPL-07/evidence/P7-BD8-MONITOR/final-orchestrator-nextest.log` and `final-orchestrator-clippy.log`). Server nextest and strict clippy passed (exit 0; `repair-server-nextest.log` and `repair-server-clippy.log` in the same directory). Root strict clippy passed (exit 0; `repair-root-clippy.log`); the first isolated root nextest run failed in `tests/cli_board.rs` (exit 100; `repair-root-nextest-isolated-retry.log`).

A complete isolated root nextest rerun passed 810 tests and failed `default_server_overview_tracks_live_instance_inventory` with `catalog error: symbolic link encountered` (exit 100; `target/IMPL-07/evidence/P7-BD8-MONITOR/final-root-nextest-isolated.log`); the earlier board failure passed on rerun. The root test gate remains unresolved.

### P7-BD8-MONITOR supervisor repair (2026-12-05)

BD8 remains IN_PROGRESS. Serve now owns a cancellable monitor supervisor that joins attachments on shutdown and exposes a forced-resume replacement entry point; a mock-clock composition test exercises this entry point. Production target discovery, monitor opt-in configuration, and a forced-resume event callback are not yet connected. Durable monitor authority and fenced execution controls remain required before the fail-closed session target can attach safely. The supervisor entry point alone does not deliver production monitoring.

Review repair verification: locked offline orchestrator nextest and strict clippy passed (`review3-noko-orchestrator-nextest.log`, `review3-noko-orchestrator-clippy.log`, exit 0); root strict clippy and targeted supervisor nextest passed (`review3-noko-clippy.log`, `supervisor-targeted-nextest-retry.log`, exit 0). Root nextest failed on the existing `default_server_overview_tracks_live_instance_inventory` symbolic-link catalog error, with remaining tests not run due to fail-fast (`review3-noko-nextest.log`, exit 100). Logs are under `target/IMPL-07/evidence/P7-BD8-MONITOR/`.

## P7-BD9A-POOL progress (2026-12-05)

Implemented an injectable pull scheduler and store validation improvements. BD9a remains in progress: production host integration, authoritative topic-scoped outbox drain proof, cross-instance dispatch fencing, and the remaining scheduler interface operations require work. Verification results are recorded under `target/IMPL-07/evidence/P7-BD9A-POOL/`.

Locked offline verification passed: `noko-tasks` nextest (44 tests) and `noko-orchestrator` nextest (201 tests), plus strict all-target clippy for both packages (exit 0). Complete command and output logs: `target/IMPL-07/evidence/P7-BD9A-POOL/noko-tasks-nextest.log`, `noko-tasks-clippy.log`, `noko-orchestrator-nextest.log`, and `noko-orchestrator-clippy.log`. The current drain token is forgeable, so reaping does not yet satisfy the wake-safe contract.

### P7-BD9A-POOL review repair (2026-12-05)

BD9a remains IN_PROGRESS. At that point the scheduler returned `SchedulerError` rather than the originally planned `OrchestratorError`; the current interface is documented above. The planned `claim_next_review`, `record_review_outcome`, and `approve_proposed` methods remain BD9b/BD9c work. Production host wiring and a real topic-scoped outbox drain authority remain outstanding; the present token is forgeable and does not establish wake-safe reaping. Cross-instance dispatch coordination and recovery from a crash after host acceptance but before dispatch marking also remain open.

Queue events now return a `QueueEventOutcome` containing accepted dispatches and per-drone errors, including a separate release error when compensation fails. The current interface is documented above.

The repair continues processing idle drones after a dispatch failure, reports both host and compensation errors, and retains accepted dispatches even if marking fails. Mock tests cover compensation, attempts, epoch fencing, conflict-zone scheduling, retry cap, and stale heartbeat. Locked offline nextest passed for `noko-orchestrator` (202 tests) and `noko-tasks` (44 tests), and strict all-target clippy passed for both (all exit 0). Complete logs are `target/IMPL-07/evidence/P7-BD9A-POOL/repair-noko-orchestrator-nextest.log`, `repair-noko-orchestrator-clippy.log`, `repair-noko-tasks-nextest.log`, and `repair-noko-tasks-clippy.log`.

### P7-BD9B-MERGE progress (2026-12-05)

Added transactional review and merge-intent store APIs, a two-phase integrator with Git ref compare-and-swap and recovery, and a sandbox runner. BD9b remains in progress: bundle validation is not wired into review submission, post-merge regression and revert are not implemented, patch equivalence is asserted by the integrator rather than independently authenticated by the store, and production host wiring and reviewer gate remain outstanding. Verification evidence is under `target/IMPL-07/evidence/P7-BD9B-MERGE/`.

### P7-BD8-MONITOR-R continuation (2026-12-05)

BD8 remains IN_PROGRESS. Added authored monitor configuration and validation, SQLite epoch and restart-counter authority, and a SQLite-backed target adapter. Supervisor recreation and redacted error handling were strengthened; repeated observation failures now warn and escalate. The adapter remains unattached because the production recovery provider rejects terminal resumes and the confirmed-drain, intervention, restart and escalation controls required by D27 are unavailable. A process crash also leaves authority held until a safe lifecycle-lock recovery mechanism is provided. Three-boundary configuration inheritance, forced-resume notification, production serve attachment, and real serve/direct-run coverage remain open. Verification results are recorded in `target/IMPL-07/evidence/P7-BD8-MONITOR-R/`.

The continuation's locked offline combined nextest and strict clippy attempts were interrupted while waiting for concurrent Cargo work; neither passed (`check-agent-nextest.log` and `check-agent-clippy.log`, command exit 130). Their zsh wrapper also exited 1 due to use of a reserved variable. Rerun both with fresh isolated HOME and state directories after the shared build lock is available.

### P7-BD8-MONITOR-R review continuation (2026-12-05)

BD8 remains IN_PROGRESS. Serve now uses the configured redactor; monitor observation warnings have explicit redaction and consecutive failure reset coverage. Direct-run coverage checks that opting in does not create monitor authority. Existing databases execute the idempotent session schema on store open, including the monitor authority table. Production attachment and forced-resume recreation still require safe workflow-policy binding and a resume event; session intervention, confirmed drain, fenced handover restart, and escalation remain fail-closed. Three-boundary monitor configuration inheritance remains incomplete. Verification results and any failures are recorded in `target/IMPL-07/evidence/P7-BD8-MONITOR-R/`.

Review-continuation verification: strict clippy passed for workflow, SQLite store, orchestrator, root, runner, and server (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/repair-final-clippy.log`, exit 0). Workflow, SQLite store, and orchestrator nextest passed 486 tests (`repair-core-nextest.log`, exit 0). Full nextest with canonical temporary paths ran 1,303 tests: 1,294 passed and nine unrelated root tests failed (`repair-private-tmp-nextest.log`, exit 100); the monitor authority, direct-run, and named supervisor cases passed in that run. Production attachment, forced-resume wiring and real serve-path coverage remain open.

### P7-BD8-MONITOR-R subsequent review (2026-12-06)

BD8 remains IN_PROGRESS. The session monitor now reports nonterminal sessions as healthy rather than treating every observation as an error. Production attachment remains open: the available session-start notification precedes snapshot persistence, and the admission record does not consistently bind the validated monitor policy to the session. Forced terminal resume is still rejected by the GraphQL recovery implementation, outside this slice's write set; the forced-resume event and real serve-path test remain open. Intervention, confirmed drain, redacted handover restart, and escalation remain fail-closed; no architect deferral has been identified. Three-boundary monitor policy inheritance and crash recovery of held authority also remain open.

Verification: strict clippy passed for workflow, SQLite store, orchestrator, and root (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/continuation-clippy.log`, exit 0). The short private temporary-directory full nextest run passed 1,301 of 1,303 tests and failed two container image resolution tests (`continuation-short-nextest.log`, exit 100); those two failures reproduced in isolation (`continuation-container-retry.log`, exit 100). The monitor target and direct-run tests passed in the full run.

### P7-BD8-MONITOR-R final review continuation (2026-12-06)

BD8 remains IN_PROGRESS. Serve discovery now polls persisted sessions and attaches configured monitors using the existing application store, and a real serve-process integration test covers attachment, terminal cleanup, simulated persisted resumption and shutdown. Snapshot-based resumption detection is not a forced-resume event and can miss transitions between polls; the GraphQL recovery path still rejects terminal resumes. Confirmed drain, intervention, handover restart and durable escalation remain unimplemented. Crash recovery of held authority and three-boundary policy inheritance remain open. Final-source strict clippy passed (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/final-source-clippy.log`, exit 0). Final-source nextest passed 1,291 of 1,304 tests, including real serve and monitor authority cases, and failed 13 other tests (`final-source-nextest.log`, exit 100). The initial targeted test failed to compile because shared build artifacts could not resolve `quote` (`serve-lifecycle-targeted.log`, exit 101); its retry passed (`final-review-serve-targeted-retry.log`, exit 0).

### P7-BD8-MONITOR-R repair continuation (2026-12-06)

BD8 remains IN_PROGRESS. Added store-scoped monitor ownership and fenced stale-authority recovery, durable fenced escalation with suppression of unchanged escalated sessions, and a serve resume-admission notification. Discovery now isolates per-session errors and caches negative policy results; shutdown continues after a discovery task failure. A serve-process crash/restart test and resume notifier tests were added. Final verification results are recorded under `target/IMPL-07/evidence/P7-BD8-MONITOR-R/`.

Open: production intervention, confirmed drain, D18 exhaustion detection and fenced handover restart remain unimplemented; the existing asynchronous stop transitions to terminal, while terminal recovery is rejected and no fenced handover launch exists. A real resume API end-to-end test remains outstanding. Monitor policy still resolves from the current catalog rather than the session-bound workflow, and three-boundary inheritance remains incomplete. These are not architect-approved deferrals.

Verification: configured Rust 1.100.0 strict clippy passed for workflow, SQLite store, orchestrator and root (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/post-diagnostic-configured-clippy.log`, exit 0). Configured locked offline nextest ran 1,306 tests: 1,296 passed and 10 failed, with seven skipped (`post-modify-configured-nextest-nowrap.log`, exit 100). Failures include serve-instance startup, plugin SIGINT, direct-run environment, container resolution and Apple admission cases; their causes are not established. A test-only diagnostic change captures startup stderr for subsequent investigation.

Final diagnostic verification: strict clippy passed after all test diagnostic edits (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/final-diagnostic-configured-clippy.log`, exit 0). The configured full run passed the store authority, resume notifier, serve crash/restart and direct-run monitor tests, but its overall exit was 100. Subsequent targeted instance startup diagnostics also exited 100 (`repair-startup-diagnostic-nextest3.log`); clients received a failed workflow result with no reason and empty stderr before the synthetic agent started. Root cause is unresolved.

### P7-BD8-MONITOR-R architect decision request (2026-12-06)

BD8 remains IN_PROGRESS. Request architect decision D-P7-BD8-R on the missing production intervention and handover restart: persist authoritative D18 stall-exhaustion evidence; provide manager-message publication atomically fenced by the monitor epoch and authorized routing; and define an asynchronous confirmed drain followed by epoch-fenced successor admission. Snapshot age alone does not establish exhaustion, and checking an epoch before an unfenced launch permits a stale monitor to start a duplicate. These controls remain unimplemented pending that decision; this request is not an approval or deferral decision.

The recovery provider accepts Running and Suspended snapshots, subject to ownership, admission, matching workflow and recovery witness checks; Created or Running snapshots without executions can instead be settled as failed. A real GraphQL resume integration test remains outstanding.

Discovery owner recovery and snapshot enumeration now run on the blocking pool; per-session SQLite and catalog calls still require further work. A pre-change enabled-discovery comparison failed three instance startup tests in both iterations (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/regression-enabled-1100.log`, exit 1); no disabled comparison established causation. An isolated final-source nextest run passed 1,302 of 1,306 tests, with four failures and seven skipped (`final-isolated-build-nextest.log`, exit 100): monitor target and serve catalog symbolic-link errors, and two container image resolution errors. The full verification gate remains open.

### P7-BD8-MONITOR-R latest review repair (2026-12-06)

BD8 remains IN_PROGRESS. The monitor authority test now canonicalizes its temporary root before opening SQLite; the focused regression passed (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/canonical-root-repair-nextest.log`, exit 0). A real authenticated HTTP GraphQL resume attempt failed with `scope_insufficient` before the notification: the server constructs a principal without local trust while resume requires local trust (`graphql-resume-repair-nextest.log`, exit 100). The experimental failing test was removed. A decision on the server trust boundary is needed before real HTTP resume notification can be demonstrated. Production intervention and fenced handover remain unimplemented pending the previously requested architect decision; no deferral has been granted.

Final-source locked offline nextest ran 1,308 tests: 1,305 passed, three failed and seven were skipped (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/review-repair-final-nextest.log`, exit 100). The failures were the serve catalog symbolic-link case and two container image-resolution cases, also observed in earlier review evidence.
Strict clippy passed for workflow, SQLite store, orchestrator and root (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/review-repair-final-clippy.log`, exit 0).

### P7-BD8-MONITOR-R serve admission repair (2026-12-06)

BD8 remains IN_PROGRESS. Discovery and forced-resume handling now require a durable serve-admission marker; GraphQL execute and instance-control launch record it. The shared-store direct-run test exercises a live serve alongside `noko run`. GraphQL rerun and other serve launch surfaces still need admission coverage, and the serve attachment fixture currently seeds its marker rather than exercising real admission. The intervention and HTTP resume decisions above remain outstanding.

Focused serve and direct-run nextest passed 13 tests (`target/IMPL-07/evidence/P7-BD8-MONITOR-R/admission-final-focused-nextest.log`, exit 0). The four-package locked offline gate passed 1,304 tests and failed four Apple container admission/fake-runner tests, with seven skipped (`admission-final-nextest.log`, exit 100). Strict clippy passed for those packages (`admission-final-clippy.log`, exit 0); both logs are in the same evidence directory.

### P7-BD8-COMPLETE continuation (2026-12-06)

BD8 remains IN_PROGRESS. This continuation adds epoch-checked manager-message publication, terminal and authority checks for redacted handover, a serve-specific rerun admission path, session-bound workflow policy with active-step overrides, and serve timing options. These changes require final verification. Confirmed drain, atomically fenced successor admission and production monitor system-principal resume wiring remain open. The rerun admission marker is not atomic with destination creation; complete admission-surface coverage and behavioral timing verification remain open.

Repaired-source formatting and strict clippy passed (exit 0; `target/IMPL-07/evidence/P7-BD8-COMPLETE/repaired-fmt-check.log` and `repaired-clippy.log`). Locked offline nextest ran 1,552 tests: 1,546 passed, six failed and seven were skipped (exit 100; `repaired-nextest.log` in that directory). All four previously failing Apple admission and fake-runner cases passed with canonical TMPDIR. Two remaining container tests report unavailable images; four plugin execution or timeout failures remain unclassified.

The `cli_sandbox_container` cases `container_resolve_profile_and_runtime_overrides` and `container_show_resolve_env_override` failed because the selected container image was unavailable in the chosen runtime (exit 125). Under ruling 6, an image absent offline is an environmental failure; see `target/IMPL-07/evidence/P7-BD8-COMPLETE/repaired-nextest.log`. The serve parser diff also includes pre-existing profile and snapshot-option changes alongside the monitor timing flags; those unrelated concurrent changes are preserved.

### P7-BD8-COMPLETE review repair (2026-12-06)

BD8 remains IN_PROGRESS. Serve rerun admission now commits the marker with destination creation; a rollback regression test passed. Monitor restart now records drain evidence and atomically fences successor admission and linkage, with store-level tests. Bounded cancellation uses the serve stop path, but epoch ownership is not pinned across the asynchronous stop. Successful drain and restart still need production-target tests. The monitor still has no anomaly observation or safe explicit forced-resume trigger; the in-process forced-resume requirement is not complete. Admission failures now produce a redacted structured warning with the session ID. A real serve-launch test attempt failed validation and direct plugin execution and was removed; its fixture and logs are retained under `target/IMPL-07/evidence/P7-BD8-COMPLETE/`.

All three previously unclassified CLI plugin cases reproduced in isolation, with logs named `isolation-no-sccache-<test-name>.log`; their cause and relationship to this slice remain unclassified. The GraphQL plugin timeout passed in isolation (`isolation-no-sccache-graphql.log`), but its original cause is unproven. Shared compiler-cache E0463 failures were avoided by using isolated build directories with the compiler wrapper disabled.

Final review-round verification: format check passed (`review-round-fmt-check2.log`, exit 0); strict clippy passed for the five requested packages (`review-round-clippy.log`, exit 0, before removal of the unfinished test fixture). Locked offline nextest with canonical TMPDIR ran 1,555 tests: 1,552 passed, three failed and seven skipped (`review-round-nextest.log`, exit 100). The three failures are the reproduced CLI plugin cases; the GraphQL timeout and both container-image cases passed in this run. All logs are in `target/IMPL-07/evidence/P7-BD8-COMPLETE/`.

### P7-BD8-COMPLETE subsequent review repair (2026-12-06)

BD8 remains IN_PROGRESS. The monitor now detects unchanged progress, uses configurable drain timings, checks stale drain epochs transactionally, and invokes in-process resume as the serve system principal. A focused notifier test passed for system resume and remote scope denial. A three-boundary monitor precedence test was added. The production-target success test exposed an active-execution intervention conflict: manager publication requires settled attempts, so the running target cannot receive the intervention. Safe delivery needs a runner-integrated queued protocol; the failing test is retained. Real serve launch versus concurrent direct-run attachment coverage remains open.

The clean HEAD baseline passed the one plugin test present there (`target/IMPL-07/evidence/P7-BD8-COMPLETE/baseline-plugin-tests-retry.log`, exit 0); the other two tests are absent at HEAD. The current plugin failures remain unclassified. Final locked offline nextest ran 1,558 tests: 1,554 passed, four failed and seven were skipped (`repair-final3-nextest.log`, exit 100). The failures are the intervention test and three plugin tests; the adjusted lifecycle test and system-principal resume test passed. Final format and strict clippy checks passed (`repair-final4-fmt-check.log` and `repair-final4-clippy.log`, both exit 0); logs are in the same evidence directory.

Post-removal strict clippy also passed (`review-round-final-clippy.log`, exit 0).

### P7-BD8-COMPLETE final review repair (2026-12-06)

Serve run and rerun admission is committed with session creation. Real serve and direct-run coverage checks that only the serve session attaches; an in-process rerun test checks successor admission, production discovery and authority, and cancellation. Monitor messages for active attempts are queued durably and applied at a settled runner boundary. Production target tests cover intervention, bounded drain, redacted handover and fenced successor linkage. Live rerun cancellation resolves the destination to its source registry entry. The system-principal resume notification and supervisor recreation are tested separately; a single integrated assertion that the notification produces a new authority epoch remains a coverage follow-up.

The three plugin failures were caused by a symlinked build-target path: all three passed with canonical build paths (`target/IMPL-07/evidence/P7-BD8-COMPLETE/plugin-canonical-target.log`, exit 0); a same-binary path differential is in `plugin-executable-path-differential.log`. Final formatting and strict clippy passed for the seven touched packages (`closeout-fmt.log`, `closeout-clippy.log`, exit 0). Locked offline nextest with canonical temporary and build paths passed 1,813 tests, with seven skipped (`closeout-nextest.log`, exit 0). These logs are under `target/IMPL-07/evidence/P7-BD8-COMPLETE/`.

### Session: 2026-12-06 — BD9c discovery

Added a typed coordinator, mock discovery tests, and durable cycle and session reservation state. BD9c remains IN_PROGRESS: the production host and other autonomous roles do not yet share the budget and kill-switch authority; the host must enforce token reservations and supply authoritative snapshots. A running drone is stopped by polling at 50 ms intervals. Verification evidence is under `target/IMPL-07/evidence/P7-BD9C-DISCOVERY/`.

### Session: 2026-12-06 — BD9c discovery review repair

BD9c remains IN_PROGRESS pending production host wiring and shared autonomous controls. Added bounded cancellation coverage using a second SQLite state, verifying that a running drone future is dropped and no proposals are filed, plus a deterministic stop after discovery completes before filing. Scoped the discovery future to end before filing; added budget cycle-count and SLA escalation coverage. Locked offline discovery nextest passed seven tests (`target/IMPL-07/evidence/P7-BD9C-DISCOVERY/review-nextest-clean.log`, exit 0); strict all-target clippy passed (`target/IMPL-07/evidence/P7-BD9C-DISCOVERY/review-clippy-clean.log`, exit 0). Shared build artifacts caused E0463 failures in two initial attempts; isolated build directories with the compiler wrapper disabled passed.

### Session: 2026-12-06 — P7-BD9-WIRE partial progress

BD9a–BD9c remain IN_PROGRESS. Queue dispatch no longer holds the heartbeat and submission lock during the host await; tests exercise a slow dispatch and renewal past the original lease deadline. Discovery validates the complete batch before filing, redacts identity fields and persists the bounded excerpt, distinguishes budget exhaustion, reserves a five-minute per-topic stalled-backlog escalation cooldown, and runs discovery-state SQLite operations via `spawn_blocking`. A reserved cycle remains consumed when the discovery host fails. The integrator recognizes a reviewed commit already contained in the locked integration tip. Focused verification and further checks are recorded under `target/IMPL-07/evidence/P7-BD9-WIRE/`.

Production host wiring, authoritative drain tokens, durable dispatch reconciliation, shared autonomy controls, sandbox metadata protection, mandatory bundle validation, regression/revert and durable integration state, safe candidate-ref cleanup and the serve end-to-end test remain open. The contained-commit transition also needs recovery between its two store transactions. The existing host lease holds an exclusive host lock, but does not itself provide the missing idempotent dispatch acceptance contract.

Final-source orchestrator and task-store nextest and strict all-target clippy for both packages passed (exit 0); see `verification-orchestrator-final2-nextest.log`, `verification-tasks-nextest.log`, and `verification-final-clippy.log` in the evidence directory. Full `noko` nextest with fail-fast disabled ran 828 tests: 827 passed and `cli_serve::default_server_overview_tracks_live_instance_inventory` failed with a symbolic-link catalog error; seven were skipped (`verification-noko-complete-nextest.log`, exit 100).

### Session: 2026-12-06 — P7-BD9-WIRE review repair

BD9a–BD9c remain IN_PROGRESS; this slice is partial. Dispatch intents are persisted with claims, ambiguous dispatch errors retain their claims, and pending intents are not reaped; a restart test covers this fail-closed state. Host acceptance lookup and reconciliation, and a real topic-scoped outbox drain proof, remain necessary. The current mesh outboxes are remote and not topic-scoped; a bounded flush cannot fence later producers or in-flight messages. The existing host lock is not an acceptance record.

Landed merge-candidate refs are cleaned up with recovery coverage. The sandbox runner now gives the test gate a distinct policy denying writes to the trusted common Git directory; the Seatbelt hostile-gate test exercises refs, config and hooks through a scratch worktree link. Production construction, protection against pre-existing hard-link aliases, mandatory validation at review submission, post-merge regression/revert, durable red/last-green state, cleanup of unlanded candidate refs, and atomic recovery of the already-contained transition remain open.

Discovery tests now cover redacted identities and excerpts, `approved = false`, Discovery origin, fingerprint variants, and deduplication against Done and Cancelled items. Production service wiring, authoritative discovery snapshots, token-limited discovery execution, shared budget and kill switch, proposal approval integration, and the serve end-to-end test remain open. The current task model does not provide an authorized launch plan or durable task-to-drone acceptance key, and the host has no typed bounded discovery runner or authoritative integration snapshot.

Focused evidence is `repair-isolated-nextest-final.log` (277 passed), `repair-isolated-clippy.log`, `repair-merge-cleanup-isolated.log`, `discovery-repair-nextest-isolated.log`, and `repair-hostile-gate-nextest.log`, under `target/IMPL-07/evidence/P7-BD9-WIRE/`; all exited 0. Earlier intermediate logs in that directory are superseded by these and by any final verification recorded below.

Final-source locked offline verification: `repair-final2-services-nextest.log` passed 278 tests, `repair-final2-services-clippy.log` passed strict all-target clippy, and `repair-final-noko-nextest-private.log` passed all 828 `noko` tests with seven skipped; each exited 0. The previous symbolic-link catalog failure passed. The earlier full-suite `repair-final-noko-nextest.log` is superseded: its temporary directory had a writable ancestor and its nested build hit E0463. The passing rerun used a canonical private temporary directory and isolated build paths.

### Session: 2026-12-06 — P7-BD9-WIRE subsequent review repair

BD9a–BD9c remain IN_PROGRESS. Pending dispatch intents now have an acceptance lookup and reconciliation path; the caller must hold the machine host lease, and the production host must provide durable acceptance records. The already-contained merge transition now atomically marks the task Done and removes its intent, with restart coverage. Patch-mismatched candidates no longer create persistent candidate refs. A sandbox runner constructor derives the common Git directory from the repository, but serve does not yet construct or use it.

Production wiring and the serve end-to-end test, an unforgeable topic-scoped outbox drain authority, production acceptance and enforced machine lease, mandatory bundle validation at submission, regression/revert and durable integration state, cleanup of remaining unlanded candidate refs, and discovery host, budget, kill switch and approval wiring remain open. These are required before BD9 can be considered complete.

Final verification for this repair: locked offline services nextest passed 282 tests (`review3-final-services-nextest.log`), strict services clippy passed (`review3-final-services-clippy.log`), and full `noko` nextest passed 828 tests with seven skipped (`review3-final-noko-nextest.log`); all exited 0. Logs are under `target/IMPL-07/evidence/P7-BD9-WIRE/`. The earlier `review3-services-nextest.log` and `recovery-nextest-clean.log` failed before the subsequent fixes and are superseded. No serve autonomy end-to-end test exists yet.

### Session: 2026-12-06 — P7-BD9-WIRE further review repair

BD9a–BD9c remain IN_PROGRESS. The scheduler requires a unique host dispatch lease retaining the EXT-04 lock; reconciliation remains dependent on a production host with durable keyed acceptance. A local topic outbox issues private drain tokens only after its own queue is delivered and fenced, but production outboxes are not connected to it. Reaping shares the dispatch lock with host dispatch, so a slow dispatch can delay reaping, while heartbeat and review submission use a separate queue lock. Review submission requires the host to validate the bundle and fails closed when no validator is supplied. Candidate refs associated with stale, aborted and cancelled intents are cleaned up. Durable integration state records pending regression, last-green and red states and blocks claims or merge intents as appropriate.

Production serve wiring, real outbox integration, production bundle validation, automated regression execution and revert, operator recovery of red state, orphan candidate cleanup after a crash before intent persistence, discovery integration and the serve end-to-end test remain open. Evidence is stored under `target/IMPL-07/evidence/P7-BD9-WIRE/` per the common rules, despite the slice write-set path naming IMPL-11. Earlier logs are historical; final verification for this repair is recorded separately.

Verification: services nextest passed 284 tests (`review4-fixed-services-nextest.log`); strict services clippy passed (`review4-fixed-services-clippy.log`); the token compile-fail doc test passed (`review4-tasks-doc.log`); full `noko` nextest passed 828 tests with seven skipped (`review4-full-noko-nextest.log`). All exited 0 under `target/IMPL-07/evidence/P7-BD9-WIRE/`. Earlier review4 service runs are superseded. The required serve autonomy end-to-end test is still absent.

### Session: 2026-12-06 — P7-BD9-WIRE latest review repair

BD9a–BD9c remain IN_PROGRESS. The public merge preparation entry point now validates its bundle before entering the private preparation path. The task-store review-submission method still accepts a bare SHA: enforcing validation there requires a trusted validation boundary shared across the task-store and orchestrator crates. The host lease row now stays present until the last holder of the flock drops, including a scheduler dispatch lease; cleanup is best effort and the next lock holder clears stale rows.

Production host and serve autonomy wiring, a durable task-to-drone acceptance record, an authoritative outbox drain and fence, production sandbox construction, shared budget and kill switch, bounded discovery execution and authoritative snapshots, automated regression/revert and red-state recovery, orphan candidate cleanup, and the serve autonomy end-to-end test remain open. Reaping intentionally serializes with dispatch, so a slow dispatch can delay reaping without delaying heartbeats or review submissions. The existing independently constructible outbox is not an authoritative proof of production message drainage.

Latest repair verification: locked offline service nextest passed 285 tests (`target/IMPL-07/evidence/P7-BD9-WIRE/review5-services-nextest.log`, exit 0), and strict all-target service clippy passed (`target/IMPL-07/evidence/P7-BD9-WIRE/review5-services-clippy.log`, exit 0). The earlier `review5-merge-*.log` attempts did not pass and are superseded.
Full `noko` locked offline nextest passed 828 tests with seven skipped (`target/IMPL-07/evidence/P7-BD9-WIRE/review5-full-noko-nextest.log`, exit 0). The required serve autonomy end-to-end test remains absent.

### Session: 2026-12-06 — P7-BD9-WIRE additional review repair

BD9a–BD9c remain IN_PROGRESS. Added a durable integration-state read and a red recovery operation that runs the regression gate under the topic lock and clears red only if the integration tip is unchanged. Candidate preparation and orphan cleanup now share a repository-wide candidate lock; cleanup retains refs referenced by durable merge intents. Production startup does not yet invoke cleanup.

Production serve wiring and the requested end-to-end test remain outstanding. The production drone lifecycle lacks a durable task-and-epoch acceptance binding and an idle-worker pool; the mesh outbox lacks a topic-scoped drain and producer fence. The task-store review API still permits submission without trusted bundle validation. Production sandbox and discovery integration, shared autonomous controls, automated post-merge regression and crash-safe revert also remain open. Do not treat the local outbox or mock acceptance as production safety guarantees.

Verification for this repair: locked offline service nextest passed 287 tests (`target/IMPL-07/evidence/P7-BD9-WIRE/review6-services-nextest-private.log`, exit 0); strict service clippy passed (`target/IMPL-07/evidence/P7-BD9-WIRE/review6-services-clippy.log`, exit 0); full `noko` nextest passed 828 tests with seven skipped (`target/IMPL-07/evidence/P7-BD9-WIRE/review6-full-noko-nextest-private.log`, exit 0). The initial `review6-services-nextest.log` and `review6-full-noko-nextest.log` failed and are superseded by the private-directory reruns. The serve autonomy end-to-end test is still absent.

### Session: 2026-12-06 — P7-BD9-WIRE regression follow-up

BD9a–BD9c remain IN_PROGRESS. The merge path now retains its intent through post-landing regression verification and records a task-and-epoch-scoped revert ref before updating the integration branch; restart recovery is exposed for an interrupted verification. This change requires final verification. Production startup still needs to invoke recovery and candidate cleanup, and obsolete regression-revert refs need cleanup.

Production serve wiring and its end-to-end test, durable drone acceptance and startup reconciliation, authoritative mesh outbox producer and drain fences, mandatory trusted bundle validation at the task-store boundary, sandbox construction, and discovery with shared controls remain open. The mesh outbox's producers currently write independently of the local topic outbox fence. The trusted Git validator resides downstream of the task store, so a public witness constructor would not secure the store boundary. Evidence remains under `target/IMPL-07/evidence/P7-BD9-WIRE/` as required by the common rules, despite the IMPL-11 path in the slice write set.

Verification: service nextest passed 289 tests (`final-fixed-services-nextest.log`, exit 0), and strict service clippy passed (`final-fixed-services-clippy.log`, exit 0). The full `noko` run with private temporary directories had 827 passes and one failure in the concurrent serve monitor timeout test (`final-fixed-noko-nextest-private.log`, exit 100). An earlier full run under `/private/tmp` failed four Apple admission checks due to a writable ancestor (`final-fixed-noko-nextest.log`, exit 100). The initial service run exposed a cancellation recovery failure which was subsequently fixed (`final-review-services-nextest.log`, exit 100). All paths are under the evidence directory above.

The failed monitor timeout test passed in isolation (`final-monitor-retry.log`, exit 0); this does not turn the full-suite failure into a pass or establish its cause.

### Session: 2026-12-06 — P7-BD9-WIRE acceptance and cleanup follow-up

BD9a–BD9c remain IN_PROGRESS. The inbox now offers a durable task-and-epoch acceptance binding to a drone and command, with idempotent replay and restart coverage. It is not connected to the production drone host or scheduler. Regression-revert refs are removed after completed outcomes and swept as orphans while retaining refs associated with durable intents. Serve startup still needs to invoke recovery and cleanup.

Production serve composition and its end-to-end test, startup reconciliation using the acceptance binding, authoritative outbox producer and drain fencing, mandatory trusted bundle validation at the store boundary, sandbox construction, and discovery with shared budget, kill switch, bounded execution and approval remain open.

Final verification: locked offline service nextest passed 290 tests (`target/IMPL-07/evidence/P7-BD9-WIRE/round8-services-nextest-private.log`, exit 0), strict service clippy passed (`round8-services-clippy.log`, exit 0), and full `noko` nextest passed 828 tests with seven skipped (`round8-full-noko-nextest-secure.log`, exit 0). Earlier attempts with cache errors or insecure temporary paths are superseded; their complete logs are retained in the evidence directory.

### Session: 2026-12-06 — P7-BD9-WIRE-R continuation

BD9a–BD9c remain IN_PROGRESS. Bundle validation now uses a scratch clone of the integration base for prerequisite-bearing deltas, and review proofs include the work item and epoch. The default orphan-revert cleanup fails closed. Scheduler and merge constructors require a shared budget with token reservations; scheduler budget and bundle validation calls use blocking workers. A durable host acceptance adapter retains the host lease and checks the task, epoch and drone.

Production serve composition, a production task drone and discovery snapshot provider, startup recovery and dispatch reconciliation, producer-fenced authoritative mesh outbox, execution token enforcement, and the serve-level autonomy end-to-end test remain open. Merge budget SQLite access remains synchronous. The existing sandbox hostile-gate test covers Git metadata writes, but production use of that sandbox is not yet wired. Verification results for this continuation are recorded under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`; no completion is claimed without passing final checks.

Initial isolated service verification passed 298 tests and strict service clippy (exit 0; `verify-services-nextest-rerun.log` and `verify-services-clippy.log`). The full `noko` nextest did not compile: unrelated `src/commands/tui/remote.rs` tests have unresolved `crossterm` and `ratatui` imports (exit 101; `verify-noko-nextest.log`). A subsequent scheduler compensation fix requires the final service rerun recorded separately in the same evidence directory.

Final service verification after the scheduler compensation fix passed 299 tests and strict all-target clippy, both exit 0 (`verify-services-nextest-final.log` and `verify-services-clippy-final.log` in the evidence directory). The full `noko` failure above remains unresolved.

### Session: 2026-12-06 — P7-BD9-WIRE-R review repair

BD9a–BD9c remain IN_PROGRESS. The local topic outbox constructor remains public: restricting it broke cross-crate fixtures, and no authoritative mesh outbox factory exists to replace it. Producer-fenced drain proofs remain open. An async merge preparation wrapper moves the entire blocking budget reservation and Git preparation to a blocking worker; no production caller exists yet. A macOS integration test exercises hostile gate writes through GitMergeWorkspace and NokoSandboxRunner.

Production serve wiring remains open: the host does not expose scheduler dispatch, worker inventory, completion and token limits; production discovery host and authoritative snapshots, autonomy configuration and approval authority are also missing. Shared controls, startup recovery and reconciliation, end-to-end autonomy, authoritative producer-fenced outbox, and enforced merge token allowance remain incomplete. Verification for this repair is recorded under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`; passing status is not assumed until final logs complete.

Review-repair verification: the hostile sandbox workspace test passed (`hostile-workspace-gate-final3.log`, exit 0); settled-source service nextest passed 300 tests and strict service clippy passed (`verify-r3-services-nextest.log`, `verify-r3-services-clippy.log`, exit 0). Full `noko` nextest did not pass: the first run had 854 passes and one temporary-workflows directory failure (`verify-r2-noko-nextest.log`, exit 100); the retry had 853 passes and failures in `cli_plugin::plugin_search_lists_official` and `cli_superseded::flags_after_separator_are_not_rejected` (`verify-r3-noko-nextest.log`, exit 100). Logs are under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`.

### Session: 2026-12-06 — P7-BD9-WIRE-R second review repair

BD9a–BD9c remain IN_PROGRESS. The local topic outbox constructor is restricted to the crate, with a feature-gated fixture constructor; this does not establish the authoritative mesh producer fence. The dispatch interface now carries the reserved token allowance, but no production host enforces it. Added coverage of the asynchronous merge preparation and commit path. Production serve wiring, startup recovery and reconciliation, discovery snapshots and execution, fenced mesh outbox draining, and the serve-level autonomy end-to-end test remain open. The mesh producers independently write to an out-of-scope crate, and the existing production bot host does not expose the worker lifecycle or bundle delivery contracts required for safe composition. Verification results are recorded under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`.

Second review-repair verification: service nextest passed 301 tests (`verify-final2-services-nextest.log`, exit 0), and strict service clippy passed (`verify-final2-services-clippy.log`, exit 0). Full `noko` nextest failed to compile with unresolved `crossterm` and `ratatui` imports in the TUI slice (`verify-final2-noko-nextest.log`, exit 101); logs are under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`.

### Session: 2026-12-06 — P7-BD9-WIRE-R third review repair

BD9a–BD9c remain IN_PROGRESS. Review submission now has explicit cross-item and stale-epoch proof rejection tests. The task store supplies a transactional discovery input snapshot covering statuses, eligible and active tasks, and integration red state; it is not yet a complete production discovery provider.

Production serve still needs a task drone host with durable acceptance, lifecycle, bundle delivery and enforced token limits; one shared budget and kill switch; scheduler, sandboxed Git merge integrator and discovery coordinator construction and execution; startup dispatch reconciliation through the acceptance adapter and merge recovery; and authoritative discovery inputs including Git tip, SLA and cadence. The serve-level end-to-end test remains missing. The authoritative mesh outbox and producer fence remain a cross-slice dependency. Verification for this session is recorded under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`.

Verification: service nextest passed 303 tests (`verify-r4-services-nextest-fixed.log`, exit 0), strict service clippy passed (`verify-r4-services-clippy.log`, exit 0), and full `noko` nextest passed 856 tests with seven skipped using a secure canonical temporary directory (`verify-r4-noko-nextest-secure.log`, exit 0). The initial full run (`verify-r4-noko-nextest.log`, exit 100) failed four Apple Container admission tests because its temporary path had a writable ancestor.

### Session: 2026-12-06 — P7-BD9-WIRE-R further review repair

BD9a–BD9c remain IN_PROGRESS. An injectable serve autonomy constructor composes the scheduler, sandboxed Git merge integrator and discovery coordinator around one durable budget, and exposes startup reconciliation and merge recovery. An authoritative task and integration snapshot provider accepts trusted SLA and cadence decisions. This constructor is not connected to the production serve lifecycle: configured-only activation, a production task and discovery host, enforced execution token limits, and a trusted production policy source remain open. Startup must be enforced before dispatch. The authoritative mesh outbox and producer fence remain a cross-slice dependency, so reaping must remain disabled. Serve-level end-to-end coverage and final verification are tracked in the P7-BD9-WIRE-R evidence directory; no completion is claimed without passing checks.

The new synthetic serve-composition test completed the validated review, sandboxed merge and discovery approval path with Rust 1.99.1 and `--ignore-rust-version` (one passed, `target/IMPL-07/evidence/P7-BD9-WIRE-R/serve-autonomy-e2e-rerun5.log`, exit 0). This does not establish production activation. The configured-toolchain verification is recorded separately.

Configured-toolchain verification passed: service nextest 304 tests (`verify-agent-services-canonical.log`), strict clippy for `noko`, `noko-orchestrator` and `noko-tasks` (`verify-agent-clippy-canonical.log`), and full `noko` nextest 860 passed, seven skipped, including the serve autonomy test (`verify-agent-noko-canonical.log`). All exited 0; logs are under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`.

### Session: 2026-12-06 — P7-BD9-WIRE-R startup ordering repair

BD9a–BD9c remain IN_PROGRESS. The unstarted autonomy runtime no longer exposes its services: startup consumes it and returns a started handle only after dispatch reconciliation and successful merge recovery, including a fail-closed red-state check. A compile-fail example and a startup-failure test cover the boundary. The serve autonomy integration tests currently run only on macOS; Linux serve-level coverage remains open.

Production activation remains open. The existing launcher and bot host do not yet provide the task-to-worker mapping, durable acceptance delivery, aggregate token enforcement, completion and bundle transport needed by a production `TaskDroneHost`. Serve still needs default-off configuration and lifecycle loops for dispatch, review, merge and discovery. The current end-to-end test manually drives the stages and uses the authoritative checkout instead of a separate drone worktree. The mesh outbox and producer fence remain a cross-slice dependency; reaping must remain disabled until connected.

Verification passed with exit status 0: 304 service tests, 862 full `noko` tests (seven skipped, one marked leaky), the startup-order compile-fail doctest, and strict all-target clippy for the three affected crates. Logs are `verify-recheck-services.log`, `verify-recheck-noko.log`, `verify-recheck-doctest.log`, and `verify-recheck-clippy.log` under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`.

### Session: 2026-12-06 — P7-BD9-WIRE-R final review continuation

BD9a–BD9c remain IN_PROGRESS. The synthetic drone now creates its commit and bundle in an isolated worktree; the startup-failure test is no longer restricted to macOS. The complete sandboxed flow still runs only on macOS and manually drives the composed runtime rather than the serve lifecycle.

Production activation remains open: serve must parse the specified default-off autonomous pool configuration, share the existing host lease, construct the runtime and own its loops after successful recovery. The production task and discovery hosts still require aggregate token enforcement, durable completion and bundle delivery, and topic SLA and cadence policy. An unfenced mesh outbox must not issue drain tokens; production reaping remains disabled until the authoritative producer fence is connected. A serve-entry end-to-end test and Linux sandbox coverage remain required.

Verification passed with exit status 0: full `noko` nextest (863 passed, seven skipped), service nextest (304 passed), and strict all-target clippy for `noko`, `noko-orchestrator` and `noko-tasks`. Complete logs are `verify-continuation-noko.log`, `verify-continuation-services.log`, and `verify-continuation-clippy.log` under `target/IMPL-07/evidence/P7-BD9-WIRE-R/`.

### Session: 2026-12-06 — P7-BD9-CONFIG

BD9a–BD9c remain IN_PROGRESS. Added initial autonomous pool and task configuration, an injectable managed runtime lifecycle with startup reconciliation before loops, and fail-closed admission for explicitly enabled topics without an authoritative mesh outbox. The authoritative mesh producer fence, full configuration boundary integration and direct-run rejection, production per-topic activation, task/discovery hosts, and end-to-end serve execution remain outstanding. The managed lifecycle is not yet the production serve lifecycle. Verification results are recorded under `target/IMPL-07/evidence/P7-BD9-CONFIG/`; no passing result is assumed until complete logs exist.

Verification: package format checks passed for `noko`, `noko-workflow`, `noko-tasks`, `noko-orchestrator`, `noko-mesh`, and `noko-search`; strict all-target clippy passed for all six (`clippy-recheck.log`, exit 0). Locked offline nextest passed 1,324 tests with seven skipped across `noko`, `noko-workflow`, `noko-tasks`, `noko-orchestrator`, and `noko-search` (`nextest.log`, exit 0); after the lint fix, workflow and mesh nextest passed 363 tests with one skipped (`nextest-recheck.log`, exit 0). Logs are under `target/IMPL-07/evidence/P7-BD9-CONFIG/`. Direct-run rejection requires execution admission outside this slice; production activation and authoritative fencing remain incomplete.

### Session: 2026-12-06 — P7-BD9-CONFIG review repair

BD9a–BD9c remain IN_PROGRESS. Workflow and topic boundaries reject a non-host request to disable the review gate; typed pool inheritance no longer relies on fallible serialization assumptions. Added inheritance and configuration intersection coverage, a foreign local outbox token regression, and host-aware serve admission. Production runtime wiring, authoritative producer-fenced mesh tokens, direct-run rejection, and serve-level lifecycle coverage remain open. Mesh outboxes include independent remote producers and lack topic mapping and remote fence acknowledgements; local identity alone does not establish the required authority. Production host work remains assigned to P7-BD9-HOSTS.

Review repair verification: package formatting and locked offline strict all-target clippy passed (exit 0); locked offline nextest passed 1,567 tests with eight skipped (exit 0). Complete logs are `fmt-review-repair-final.log`, `clippy-review-repair-final.log`, and `nextest-review-repair.log` under `target/IMPL-07/evidence/P7-BD9-CONFIG/`. The first clippy attempt failed on a needless borrow, which was corrected before the successful rerun.

### Architect escalation: authoritative mesh drain protocol

BD9a–BD9c remain IN_PROGRESS. The mesh `outbox` and `sub_result_spill` tables identify messages by target environment, task and attempt, but do not persist a topic or identify the complete set of producer Subs for a topic. Sub-side escalation and result staging write directly to their own durable database (`delegate_sub.rs`), including overflow, while the Main-side cancellation path also writes directly (`delegate_main_health.rs`). Locking an `Outbox` instance on Main cannot fence these independent writers. The `mesh/v2` RPC catalog (`rpc.rs`) has no request/acknowledgement that fences a Sub's producers and establishes that all pre-fence messages, including overflow, have been delivered; a disconnected Sub can retain or create messages after a Main-local queue appears empty.

Architect decision required: specify durable topic-to-task/attempt and topic-to-producer membership, an authenticated epoch-bound remote fence and drain acknowledgement, its persistence and recovery semantics, how producers resume, and the behavior for disconnected or unresponsive Subs (including any enforceable lease/epoch expiry alternative). The protocol must cover every direct database writer, outbox spill and pending delivery before issuing an authoritative token. Until this contract and implementation exist, no local token or mutex establishes the required proof; production pool admission and lease reaping must remain fail-closed. The required authoritative-token rejection and serve-enabled lifecycle tests remain outstanding.

### Session: 2026-12-06 — P7-BD9-CONFIG second review repair

BD9a–BD9c remain IN_PROGRESS. Local direct `noko run` now rejects an enabled workflow pool with a usage error, with CLI coverage for enabled, disabled and absent configuration. Remote endpoint admission remains unverified. A serve-entry regression verifies that an enabled topic without an authoritative binding fails before the bot host starts. Production per-topic runtime activation and the authoritative mesh binding remain open for the protocol and host/lease reasons recorded above; no local fence substitutes for remote producer acknowledgements.

Second review repair verification: formatting and locked offline strict all-target clippy passed, and locked offline nextest passed 1,572 tests with eight skipped. Logs `fmt-round3.log`, `clippy-round3.log`, and `nextest-round3-private.log` under `target/IMPL-07/evidence/P7-BD9-CONFIG/` each record exit status 0. The initial `nextest-round3.log` exited 100 because four Apple admission tests rejected writable `/private/tmp` ancestors; all four passed with a private canonical temporary directory.

### Session: 2026-12-06 — BD9 config review follow-up

BD9a–BD9c remain IN_PROGRESS. Serve admission currently reads the host ceiling from the app configuration and the persisted topic block from `tasks/tasks.sqlite`; it has no workflow or RunRequest input at this startup boundary. P7-BD9-HOSTS owns identifying and threading the applicable workflow defaults and request policy into per-topic runtime admission before enabling production autonomy. The remote `noko run` endpoint admission path also needs an owner-scoped follow-up to enforce and test the direct-run pool restriction; the local guard does not establish remote enforcement. The authoritative mesh producer-fence protocol and production runtime integration remain blocked as described in the escalation above.

Review repair: an absent topic pool no longer enables autonomy under an enabled host; present blocks with omitted `enabled` are consistently enabled in resolution and local direct-run admission. Regression coverage includes resolution, serve admission, and CLI cases. Package formatting, strict clippy and locked offline nextest passed in `target/IMPL-07/evidence/P7-BD9-CONFIG/{fmt,clippy,nextest}-round4.log` (exit 0; nextest 1,572 passed, 8 skipped).

### Session: 2026-12-06 — P7-BD9-HOSTS partial

BD9a–BD9c remain IN_PROGRESS. Added a store-backed local outbox fence foundation with a stale-epoch test, direct inbound pool rejection, autonomous task unknown-key validation and policy boundary cases, and an exact discovery approval assertion. The outbox is not yet the sole serve-owned production factory and its producers are not connected; admission remains fail-closed. Production worker, reviewer and discovery hosts, confined ACP lifecycle hookup, per-topic serve runtime lifecycle, role-routing rejection, workflow/request admission and serve-level end-to-end coverage remain outstanding. The existing discovery test exercises the runtime directly, and its full flow is macOS-only. Verification results for this session are recorded under `target/IMPL-07/evidence/P7-BD9-HOSTS/`; incomplete or failed checks do not establish completion.

Verification: scoped formatting and strict clippy passed, and locked offline nextest passed 1,294 tests with seven skipped. Complete logs with exit status 0: `target/IMPL-07/evidence/P7-BD9-HOSTS/fmt-final.log`, `clippy-final.log`, and `nextest-final-retry.log`. The outbox migration fixtures were formatted separately in `mesh-migration-fmt.log`. These gates do not establish the missing production serve behavior.

### Session: 2026-12-06 — P7-BD9-HOSTS review repair

BD9a–BD9c remain IN_PROGRESS. The outbox fence regression now opens an independent store and checks both the fenced epoch and an older epoch against the durable fence; its test was moved below the Rust file size limit. The runtime can accept shared discovery state, with a runtime-level kill-switch test. A resolved-pool discovery policy uses durable cycle reservations and pending-review entry times; existing pending reviews are conservatively backfilled from creation time. This policy is not yet wired into serve. Production activation, worker/reviewer/discovery hosts and their enforcement, serve-owned outbox producers, admission inputs and remote routing, confined ACP session lifecycle, and serve-level end-to-end coverage remain incomplete. Enabled pools remain fail-closed. Verification for this repair is recorded under `target/IMPL-07/evidence/P7-BD9-HOSTS/`.

Repair verification: scoped formatting and strict all-target clippy passed, and locked offline nextest passed 1,547 tests with seven skipped. Complete logs with exit status 0 are `target/IMPL-07/evidence/P7-BD9-HOSTS/fmt-check-repair-sla.log`, `clippy-repair-sla.log`, and `nextest-repair-sla-private.log`. An initial E0463 required a fresh isolated build with `NOKO_SCCACHE=0`; the first full nextest attempt failed private-directory admission under `/private/tmp` and passed on retry with a canonical private temporary directory. The Linux bubblewrap serve flow cannot run because that serve-level flow is not implemented.

### Session: 2026-12-06 — P7-BD9-HOSTS second review repair

BD9a–BD9c remain IN_PROGRESS. Serve now constructs one ACP handoff registry and shares it across its socket and HTTP control paths. Confined executors still cannot register or deregister sessions: their private ACP connection has no adapter to the registry transport. Production autonomy hosts, serve runtime lifecycle, sole serve-owned outbox and producer integration, remote routing validation, workflow/request admission, and the serve-level synthetic ACP tests remain outstanding. Serve admission runs before workflow selection; the current request and routing models do not yet represent the required autonomous pool and role targets. Enabled pools remain fail-closed. Verification evidence for this repair is under `target/IMPL-07/evidence/P7-BD9-HOSTS/`; the earlier passing gates do not verify these new edits.

### Session: 2026-12-06 — BD9 host review repair

BD9a–BD9c remain IN_PROGRESS. Added a batch runtime startup prerequisite that performs recovery for all supplied topics before starting their loops; it is not wired into serve and has no multi-topic or serve-level test. Production worker, reviewer and discovery hosts, shared dispatch authority and budget, token enforcement, sole serve-owned outbox and producers, remote-routing and workflow/request admission, confined ACP registration, and synthetic ACP serve-level tests remain outstanding. The confined executor owns a private connection and its session interface does not expose a capability-bound handoff transport. Enabled pools remain fail-closed. Verification evidence is recorded under `target/IMPL-07/evidence/P7-BD9-HOSTS/`.

Verification: `fmt-acp-repair.log`, `clippy-acp-repair.log`, and `nextest-acp-private-tmp.log` in that evidence directory all end with `EXIT_STATUS=0`; nextest reports 1,547 passed and seven skipped. Earlier nextest attempts failed due to temporary-directory path length and writable-ancestor requirements. These checks do not establish the missing production serve flows.

### Session: 2026-12-06 — P7-BD9-HOSTS latest review repair

BD9a–BD9c remain IN_PROGRESS. The existing local outbox construction and binding APIs are now limited to test-support; this prevents an unrestricted production factory but does not supply the required serve-owned factory or connect producers. Managed scheduling now retries an explicitly rejected dispatch only when its claim was released; ambiguous host failures and release failures remain fatal. Discovery error classification remains incomplete.

Production activation and end-to-end coverage remain open. The exclusive host lease and single-issued dispatch authority cannot safely be cloned across topic schedulers without topic-bound authority and shared coordination. The existing launch path does not expose the aggregate token enforcement required by production drone hosts. Serve still needs the worker, reviewer and discovery hosts, per-topic lifecycle and shared budget, outbox producer integration, remote routing and workflow/request admission. Confined executor registration needs a capability-bound connection adapter and registry injection into the executor composition, currently outside this slice's write set. Synthetic ACP tests through serve and the Linux bubblewrap variant remain outstanding. Enabled pools remain fail-closed.

Verification: scoped formatting, strict clippy and locked offline nextest for `noko`, `noko-workflow`, `noko-graphql`, `noko-tasks` and `noko-orchestrator` passed with `EXIT_STATUS=0` in `target/IMPL-07/evidence/P7-BD9-HOSTS/fmt-final9.log`, `clippy-final9.log` and `nextest-final9.log`; nextest reports 1,548 passed and seven skipped. Focused no-feature task-store check and stale-producer test also passed in `check-outbox-isolation.log` and `nextest-outbox-isolation.log`. These gates do not establish the missing serve flows.

### Session: 2026-12-06 — P7-BD9-HOSTS coordinator follow-up

BD9a–BD9c remain IN_PROGRESS. A host dispatch coordinator issues topic-scoped leases while retaining host ownership, and the pool resolver can intersect workflow defaults and request limits. The local outbox now checks for its durable backing before consuming queued messages. These are prerequisites only: production serve still does not construct the runtimes or hosts, admission does not yet supply workflow/request inputs or reject remote routing, and the production outbox and confined ACP session integration remain absent. Serve-level synthetic ACP flows and Linux bubblewrap verification remain outstanding. Verification evidence for this follow-up is recorded under `target/IMPL-07/evidence/P7-BD9-HOSTS/`.

### Session: 2026-12-06 — P7-BD9-HOSTS recovery diagnostics

BD9a–BD9c remain IN_PROGRESS. Batch startup now identifies a failing topic and reports that no topic loops will start. Discovery host failures are retried; configuration and state errors remain fatal. Production hosts and serve lifecycle wiring, the serve-owned outbox and producers, admission inputs and remote routing, confined ACP registration, and serve-level synthetic ACP tests remain outstanding. Enabled pools remain fail-closed.

Verification: `target/IMPL-07/evidence/P7-BD9-HOSTS/fmt-review13-final.log`, `clippy-review13-final.log`, and `nextest-review13-final.log` all record `EXIT_STATUS=0`; nextest reports 1,552 passed and seven skipped. These checks do not establish the missing production serve flows.

### Session: 2026-12-06 — P7-BD9-HOSTS acceptance prerequisite

BD9a–BD9c remain IN_PROGRESS. The host dispatch coordinator can now record durable task acceptance after the original host lease is consumed, with replay and wrong-drone coverage. This is a prerequisite rather than a production drone host. Serve lifecycle and shared resource wiring, worker, reviewer and discovery hosts, outbox ownership and producers, admission inputs and remote routing, confined ACP session registration, and synthetic ACP serve-level tests remain outstanding. Enabled pools remain fail-closed. The Linux bubblewrap flow cannot be verified until the serve-level flow exists.

Verification: scoped formatting and strict clippy passed, and locked offline nextest passed 1,552 tests with seven skipped. Complete logs ending in `EXIT_STATUS=0`: `target/IMPL-07/evidence/P7-BD9-HOSTS/fmt-check-repair14.log`, `clippy-repair14.log`, and `nextest-repair14.log`. These checks do not establish the missing production serve flows.

### Session: 2026-12-06 18:04 JST — P7-BD9-HOSTS shared authority prerequisite

BD9a–BD9c remain IN_PROGRESS. Batch runtime startup now rejects distinct budget and kill-switch authorities before recovery begins. Tests cover budget authority identity and rejection of a different command replayed for the same task, epoch and drone; the original durable acceptance remains intact. These changes are prerequisites and do not connect the runtime to serve.

Production serve startup and awaited shutdown, worker, read-only reviewer and discovery hosts, token enforcement, validated bundle submission, serve-owned outbox and producer fencing, workflow/request admission and remote routing validation, confined ACP session registration, and synthetic ACP serve-level tests remain outstanding. Enabled pools remain fail-closed. The Linux bubblewrap flow remains unverified because the serve-level flow is not implemented.

Verification: scoped formatting and strict clippy passed in `target/IMPL-07/evidence/P7-BD9-HOSTS/fmt-review17.log` and `clippy-review17.log`, both with `EXIT_STATUS=0`. Locked offline nextest passed 1,136 tests with seven skipped in `nextest-review17-retry.log`, `EXIT_STATUS=0`. The initial `nextest-review17.log` exited 100 because of a writable `/private/tmp` ancestor. These gates do not establish the missing production serve flows.

### Session: 2026-12-06 — P7-BD9-HOSTS review follow-up

BD9a–BD9c remain IN_PROGRESS. A regression now checks that batch startup rejects distinct budget authorities before recovery or dispatch. Production serve lifecycle, worker, reviewer and discovery hosts, outbox ownership and producers, workflow/request and remote routing admission, confined ACP session registration, and serve-level synthetic ACP tests remain outstanding. Enabled pools remain fail-closed. The local outbox currently holds per-instance in-memory queues; exposing its factory without a shared durable queue or unique authority could permit an incomplete drain. The Linux bubblewrap flow remains unverified until the serve-level flow exists.

Verification: scoped formatting and strict clippy passed in `target/IMPL-07/evidence/P7-BD9-HOSTS/fmt-mismatch-final.log` and `clippy-mismatch-final.log`, both `EXIT_STATUS=0`. Locked offline nextest passed 883 tests with seven skipped in `nextest-mismatch-canonical.log`, `EXIT_STATUS=0`. The initial `nextest-mismatch-final.log` exited 100 on a writable temporary-directory ancestor; the retry used a private canonical directory. These checks do not establish production serve flows.

### Session: 2026-12-06 — P7-BD9-H1 review repair

BD9a–BD9c remain IN_PROGRESS. Serve now uses a managed lifecycle wrapper that starts supplied runtimes before its lifecycle and joins their handles afterward; the production caller supplies no runtimes and enabled pools remain fail-closed. The test runtime exercises the wrapper. Admission resolves role routes and rejects remote nodes before returning enabled topics; workflow and request layers are covered through the resolver, but the serve caller still lacks those inputs. The route shape and local-node convention require integration with the eventual production routing model. The existing inbound direct-run guard and different-budget test remain in place.

Enabled-topic runtime construction and serve-level lifecycle tests remain outstanding. The fixture task host creates synthetic commits and findings; production repository and discovery-parent mapping and access to the bot host's dispatch coordinator are not available in this composition. Verification for this repair is recorded under `target/IMPL-07/evidence/P7-BD9-H1/`.

Verification: `fmt-final-verification.log` and `clippy-final-verification.log` under the H1 evidence directory each exited 0. `nextest-final-short.log` exited 100 with 1,238 passed, eight failed and seven skipped; the admission resolver, managed runtime wrapper, mismatched-budget and inbound direct-run tests passed. Four failures report writable temporary-directory ancestors; plugin, contract and monitor tests account for the other four. These results do not establish the missing enabled-topic production flow.

### Session: 2026-12-06 — P7-BD9-H1 routing assumption

The current autonomy configuration represents `roleRouting` as a map from role names to objects with optional `node`, `harness`, and `model` fields. Admission treats an omitted node or the literal `local` as local, and rejects other node strings for an enabled pool. This is an interim interpretation for P7-BD9-H1; P7-BD9-H3 and the routing-model work must reconcile it with their canonical node resolution.

### Session: 2026-12-06 — P7-BD9-H1 lifecycle follow-up

Serve now constructs enabled-topic runtimes with synthetic hosts and a shared discovery state, starts them through the managed lifecycle, and awaits shutdown. Remote routing rejection and enabled/disabled topic behavior are exercised through serve. This remains incomplete: admission still lacks selected workflow defaults and request overrides; the exclusive bot-host lease conflicts when the bot host is also enabled; and serve-level ordering of recovery and reconciliation before loop ticks is not directly observed. The synthetic host can write commits and findings and the temporary merge test command is unconditional; production host and gate integration remains for H3.

Verification: the canonical full nextest run `target/IMPL-07/evidence/P7-BD9-H1/nextest-h1-review-final.log` exited 100 with 1,214 passed and 36 failed, many due to Unix socket path length. The short-root run `target/IMPL-07/evidence/P7-BD9-H1/nextest-h1-short-final.log` exited 100 with 1,244 passed and six failed; both new serve tests, the mismatched-budget test, and inbound guard test passed. Four failures involve the writable temporary ancestor and two container tests report image unavailability. These results do not establish a green gate.

Final follow-up checks: `fmt-h1-last.log` and `clippy-h1-last.log` exited 0, and `nextest-h1-apple-last.log` exited 0 with the four Apple cases passing under a private canonical temporary directory. The full nextest gate remains failing as recorded above.
### Session: 2026-12-06 — P7-BD9-H3 host integration

BD9a–BD9c remain IN_PROGRESS. Serve constructs per-topic outboxes before the task store is shared with its test autonomy runtimes. Production autonomy remains disabled until worker, reviewer and discovery hosts exist. The ACP external driver currently reports no token usage, and the existing drone launcher does not enforce a reserved token limit; enabling dispatch without those guarantees would violate the host contract. The completion and discovery producers, read-only host tests and synthetic ACP integration tests remain outstanding.


The SQLite task store permits ordinary store opens without outbox authority, so independent readers and non-outbox task operations remain available. Authority is acquired lazily when the first durable topic outbox is created and retained by the store and its outbox handles; a competing outbox authority fails with a typed error. With no enabled topics, no outbox authority is acquired.

### Session: 2026-12-06 — P7-BD9-H3 second review repair assessment

BD9a–BD9c remain IN_PROGRESS. The production worker, reviewer and discovery hosts, fenced completion/result producers, and synthetic ACP host tests remain outstanding. The ACP external driver exposes no cumulative token spend; context occupancy cannot enforce a reserved budget. The limitation is recorded in `target/IMPL-07/p7-decisions.md`; enabled production pools remain fail-closed. The authority test for symlinked and hard-linked databases passed in `target/IMPL-07/evidence/P7-BD9-H3/nextest-revision.log` (the full run exited 100 on six unrelated CLI/plugin tests). No Rust files were modified in this repair assessment.

### Session: 2026-12-06 — P7-BD9-H3 production host integration assessment

The production host remains incomplete and enabled pools remain fail-closed. Durable acceptance is available through `HostDispatchCoordinator::accept_task_dispatch`, but its `InboxCommand::Send` payload carries neither the scheduler-selected drone identity nor the reserved token allowance. The host must bind both to actual execution and recover them after a restart. The existing `LocalDroneLauncher` requires a resolved workflow plan and worktree, and its execution construction has no token-budget input. Completion must be delivered through the topic outbox and then to the scheduler's validated-bundle submission; neither producer nor consumer exists yet. A read-only sandbox projection already exists for non-mutating drone capabilities, but it is not wired to an autonomous reviewer or discovery host. Tests must exercise these paths through synthetic ACP rather than treating those prerequisites as completed hosts.

Added a durable outbox test for preserving the task and epoch in a delivered payload and rejecting a fenced stale producer. This verifies an outbox prerequisite only; it does not establish production producer wiring.

### Session: 2026-12-06 — P7-BD9-H3 review replay and budget migration

BD9a–BD9c remain IN_PROGRESS. Dispatch budget reservations now use a versioned migration and checked positive SQLite integers. Review submission recognizes an exact task, epoch, author and head replay atomically, allowing an interrupted outbox delivery to be retried without accepting a different submission. These are prerequisites only: production worker, reviewer and discovery hosts, metered launch integration, fenced producers and runtime reaping remain outstanding. Enabled production pools remain fail-closed.

The receipt migration cannot reconstruct submissions that had already entered rework before the migration. Those historical submissions do not gain durable replay recognition retroactively.

### Session: 2026-12-06 — P7-BD9-H3 ACP dispatcher prerequisite

The multi-vendor dispatcher can now apply a reservation to a single confined ACP session and rejects unmetered vendors and zero limits. Synthetic ACP coverage exercises this path. Production launch does not yet supply the reservation: executor assembly and drone launch cross the slice's write-set boundary. The production hosts, outbox integration and end-to-end budget enforcement remain outstanding; enabled production pools remain fail-closed.

### Session: 2026-12-06 — P7-BD9-H3-R partial integration

Production autonomy remains fail-closed: the worker inbox is not yet connected to the budgeted launch, and completion, reviewer and discovery hosts and fenced producer delivery remain unfinished. The launch path has preliminary per-instance token-limit plumbing, and the bot coordinator and managed-loop failure handling have been adjusted. Synthetic ACP host coverage and final verification are still required before enabling a pool. The prior receipt migration limitation for submissions already in rework remains applicable.

### Session: 2026-12-06 — P7-BD9-H3-R route consistency

The read-only role planner now accepts an explicit `local` node, consistent with serve admission, and a regression test checks the resulting local discovery plan is non-mutating. This is a planning prerequisite, not a production discovery host. The worker, reviewer and discovery hosts, durable acceptance through metered execution, fenced completion and result producers, synthetic ACP host tests, and production runtime wiring remain outstanding. The production startup gate remains in place until those guarantees are connected.

### Session: 2026-12-06 — P7-BD9-H3-R completion producer prerequisite

BD9a–BD9c remain IN_PROGRESS. `AutonomyCompletion::enqueue` now derives the fenced outbox task and epoch from the completion payload itself; a durable outbox test covers stale-epoch rejection and delivery. The helper is a prerequisite and is not yet called by a production worker. Scoped formatting passed in `target/IMPL-07/evidence/P7-BD9-H3-R/fmt-completion-producer.log` with `EXIT_STATUS=0`; the new test and final gates still require verification.

The production worker must durably accept each task and epoch, launch the role-routed drone with its reserved ACP token limit, and publish its validated-bundle completion and results through the fenced outbox. The read-only reviewer and discovery hosts, policy enforcement and synthetic ACP tests, production runtime construction and enabled-pool startup remain outstanding. The bot host continues to reject budgeted sends rather than execute them without enforcement.

Read-only planning currently rejects executable allow and deny lists because that sandbox projection cannot enforce them. The receipt migration cannot reconstruct submissions that had already entered rework before migration.

### Session: 2026-12-06 — P7-BD9-H3-R final repair assessment

BD9a–BD9c remain IN_PROGRESS. Split the drone launch tests into a separate module to leave room for the worker implementation. The existing budgeted acceptance inserts into the bot inbox, whose consumer rejects budgeted sends; launching separately would race that consumer and would not recover accepted work after restart. A durable worker execution and recovery path, metered launch, validated bundle and fenced completion handoff are still required. Reviewer and discovery hosts, synthetic ACP coverage, and production runtime construction remain outstanding. The production gate remains in place.

### Session: 2026-12-07 — P7-BD9-H3-R verification environment

The full nextest gate passed with TMPDIR resolved to its physical path (`target/IMPL-07/evidence/P7-BD9-H3-R/nextest-final-review-physical-tmp.log`, exit 0). The inherited symlinked `/var/folders` spelling produced SQLite path verification failures; use a canonical temporary root for this gate. The plugin-trust integration test file is gated to macOS, so its `/private/tmp` socket fixture is not compiled on Linux.

### Session: 2026-12-07 — P7-BD9-H3-R further repair

BD9a–BD9c remain IN_PROGRESS. The durable outbox now rejects a producer once the task leaves InProgress. A worker launch-plan prerequisite rejects remote and unmetered routes and requires a worktree. A read-only host adapter can launch a metered discovery or review drone and parse bounded findings, but it is not connected to production runtime construction. Bound read-only workflows receive static validation. These changes do not provide durable worker execution and restart recovery, production completion and result producers, reviewer consumption, or the required synthetic ACP host tests. The production startup guard remains in place. The read-only sandbox execution path currently fails closed outside macOS, and stalled-backlog escalation is not implemented in the adapter. The previously documented executable-list and receipt-migration limitations remain.

Verification: package formatting and strict Clippy passed in `target/IMPL-07/evidence/P7-BD9-H3-R/fmt-final-verification-agent.log` and `clippy-final-verification-agent.log` (exit 0). Locked offline nextest using canonical TMPDIR passed 1,234 tests, with seven skipped, in `target/IMPL-07/evidence/P7-BD9-H3-R/nextest-final-verification-agent.log` (exit 0). These checks do not establish production host integration.

### Session: 2026-12-07 — direct dispatch and escalation prerequisites

BD9a–BD9c remain IN_PROGRESS. A separate durable direct-dispatch ledger records task attempts and their reserved budgets without inserting a budgeted message into the bot inbox. It is not connected to a worker or recovery lifecycle. The read-only adapter now records stalled backlog as a topic-scoped MainBot NeedsYou activity. Neither change wires the adapter into production. Worker execution and recovery, fenced completion and result delivery, reviewer consumption, discovery runtime wiring, synthetic ACP host tests, and production startup remain outstanding. The production guard remains in place. Read-only execution continues to fail closed outside macOS; the executable-list and historical receipt limitations above remain.

### Session: 2026-12-07 — direct acceptance and read-only adapter follow-up

BD9a–BD9c remain IN_PROGRESS. The acceptance reader recognizes direct-dispatch ledger records and the coordinator can enumerate them by topic; this is a recovery prerequisite, not an execution lifecycle. The read-only adapter decodes ACP text envelopes. A reviewer-host synthetic-agent test could not complete workflow execution and was removed; reviewer-host and discovery synthetic-agent coverage and discovery policy coverage remain outstanding. Production worker execution and recovery, budget enforcement coverage, completion and result producers, reviewer and discovery runtime wiring, and production startup remain outstanding. The startup guard remains in place.

### Session: 2026-12-07 — P7-BD9-H4 deferral

BD9a–BD9c are library complete, production enablement deferred (D-P7-BD9-DEFER). Remaining production work from the H3-R review:

- [ ] Connect a production worker host to the direct-dispatch ledger, recover owned work after restart, enforce reserved token budgets through launch, and test an over-budget synthetic ACP worker. (deferred to 1.1: D-P7-BD9-DEFER (impl-plans/records/p7-decisions.md:956) confirmed by D-OWNER-1.0-RESOLUTIONS item 2 (impl-plans/records/p7-decisions.md:1013); enabled pools return AUTONOMY_NOT_AVAILABLE in 1.0)
- [ ] Route worker completion through `submitForReview` with a validated bundle and fenced completion/result producers; wire topic outboxes and the live drain-before-reap lifecycle, with production-host end-to-end coverage. (deferred to 1.1: D-P7-BD9-DEFER (impl-plans/records/p7-decisions.md:956) confirmed by D-OWNER-1.0-RESOLUTIONS item 2 (impl-plans/records/p7-decisions.md:1013); enabled pools return AUTONOMY_NOT_AVAILABLE in 1.0)
- [ ] Wire the read-only reviewer host and test synthetic ACP workspace-write denial. (deferred to 1.1: D-P7-BD9-DEFER (impl-plans/records/p7-decisions.md:956) confirmed by D-OWNER-1.0-RESOLUTIONS item 2 (impl-plans/records/p7-decisions.md:1013); enabled pools return AUTONOMY_NOT_AVAILABLE in 1.0)
- [ ] Wire discovery with the resolved pool policy and test that policy with synthetic ACP. (deferred to 1.1: D-P7-BD9-DEFER (impl-plans/records/p7-decisions.md:956) confirmed by D-OWNER-1.0-RESOLUTIONS item 2 (impl-plans/records/p7-decisions.md:1013); enabled pools return AUTONOMY_NOT_AVAILABLE in 1.0)
- [ ] Construct production runtimes and enable configured pools after the preceding work is complete. (deferred to 1.1: D-P7-BD9-DEFER (impl-plans/records/p7-decisions.md:956) confirmed by D-OWNER-1.0-RESOLUTIONS item 2 (impl-plans/records/p7-decisions.md:1013); enabled pools return AUTONOMY_NOT_AVAILABLE in 1.0)

Read-only execution fails closed outside macOS. The read-only executable-list restriction and inability to reconstruct submissions entering rework before receipt migration remain limitations.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled every unchecked criterion against code, tests and `impl-plans/records/p7-decisions.md`. The tree is code-identical to final HEAD 4931d43, where workspace nextest passed 8827/8827 (D-FINAL-HEAD-NEXTEST) and fmt, strict clippy, archtest and lake build passed (D-FINAL-HEAD-GATES).

- DONE (2): crate lint/env criterion; D18/single-resolution/DroneOutputRef/3-tier/worktree/KnowledgeBot handoff test criterion.
- DEFERRED to 1.1 (7): Lean AutonomousTaskPool runtime correspondence (BotDroneLifecycle part done); BD9a-c test criterion (library tests exist in noko-tasks tests/autonomous.rs and noko-orchestrator tests/task_pool.rs, merge_git.rs for zone locking, lease renewal/fencing, drain tokens, stale epoch, reviewed_sha, StaleBase, block caps, revert, approve_proposed; no test found for per-provider 429 backoff or the adaptive `active_count < current_slots <= effective_max` invariant); the five H3-R production-host items.
- SUPERSEDED: 0. OPEN: 0.
