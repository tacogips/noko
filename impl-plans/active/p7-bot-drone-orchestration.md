# Phase 7 Bot-Drone Orchestration and Knowledge Bot Implementation Plan

**Status**: Planning (Phase 7 `IMPL-07` extension waves, after core CLI waves and before `IMPL-09`; gated on design closure)
**Design Reference**: [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md) (§§1–6, 8, 10), [design-node-stall-recovery.md](../../design-docs/specs/design-node-stall-recovery.md), [decisions.md](../../design-docs/specs/decisions.md) (`D17`, `D18`, `D19`, `D21`, `D24`, `D25`, `D26`, `D27`)
**Created**: 2026-12-01
**Last Updated**: 2026-12-02

---

## Design Document Reference

**Source**: `design-docs/specs/design-bot-drone-orchestration.md` (§§1.3, 4, 5, 6)

### Summary
Implement the human-facing **Three-Bot** orchestration layer (replacing legacy `noko-ask` and flat multi-bot records per `D25`):
- **`MainBot` (`OrchestratorBot`)**: Realized as a workflow instance with Persona and rolling `BotSessionEpoch` over 3-tier `noko-memory`. Split into a deterministic non-LLM Rust control plane (answers, cancels, status, direct output streaming) + async LLM routing queue.
- **`KnowledgeBot` (`ResearchBot`)**: Takes conversational initiative for Q&A/research via RAG over `noko-knowledge` + `noko-tasks`, spawns read-only Research Drones, exposes the `ResearchThreadRef` Embedded Portal contract, archives transcripts to `kaiba` `chat-log`, and distills knowledge categories.
- **Drone Lifecycle & `DroneMonitorTask`**: 3-tier workflow resolution (Registered -> Parameterized Archetype -> Governed Dynamic Generation), `DroneOutputRef` zero-context-bloat delivery + Drone-to-Drone `previous_output_refs` handoff, isolated git worktree execution for mutating Drones, and per-Drone Tokio `JoinSet` monitors unified with D18 stall recovery and alert coalescing.

### Scope
**Included**: `noko-orchestrator` crate (`crates/services/noko-orchestrator`), reusable `noko-bot` activity/memory primitives, and `noko-modelcatalog`.
**Excluded**: Tailcat P2P transport (in `p7-tailcat-mesh-delegation.md`), legacy `noko-ask`, legacy `rp1.` pairing, and GPUI rendering.

---

## Tasks and Dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|----|-------------|------------|----------------|--------|
| BD1 | `DroneId`, `DroneState`, `DroneOutputRef`, `DroneCompletionReceipt` (<=256B) & artifact store | `noko-store-sqlite`, `noko-redact` | Yes | NOT_STARTED |
| BD2 | Per-Drone async `DroneMonitorTask` (`JoinSet`), D18 integration, escalation & coalescer | BD1, `noko-runner`, `noko-observe` | No | NOT_STARTED |
| BD3 | 3-tier workflow resolver (Registered -> Archetype -> Governed Dynamic Gen + D24 gate) | `noko-workflow`, `noko-registry`, `noko-sandbox` | Yes | NOT_STARTED |
| BD4 | `MainBot` control plane + async LLM router + Persona + rolling `BotSessionEpoch` | BD1–BD3, `noko-memory`, `noko-tasks` | No | NOT_STARTED |
| BD5 | `KnowledgeBot` RAG/Research Drones, `ResearchThreadRef` Portal handoff & distillation | BD1–BD2, `noko-knowledge`, `noko-tasks` | Yes | NOT_STARTED |
| BD6 | Isolated git worktree manager for concurrent mutating `GitRepo` Drones | `noko-procrun`, `noko-fsafe` | Yes | NOT_STARTED |
| BD7 | `noko-modelcatalog` (retained from legacy plan) & end-to-end orchestration tests | BD4–BD6 | No | NOT_STARTED |
| BD8 | `serve`-only ephemeral Monitor Workflow Instance (`D27`, configurable interval default 15m, session intervention, handover restart with redacted logs, auto-cleanup & recreation on forced resume) — final wave | BD2, BD4 | Yes | NOT_STARTED |

---

## Modules and Public Interfaces

```text
crates/services/noko-orchestrator/src/{lib,types,output_ref,monitor,resolver,worktree,main_bot,knowledge_bot}.rs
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

### 3. Main Bot Control Plane vs. Knowledge Bot Handoff

```rust
pub struct ResearchThreadRef(pub String); // binds MainBot inline portal card <-> KnowledgeBot chat pane

pub enum SendOutcome {
    DroneDispatched { drone_id: DroneId, topic: TopicId, placement: PlacementTarget, output_ref: DroneOutputRef },
    ResearchHandedOff { thread_ref: ResearchThreadRef, topic: TopicId },
    ApprovalRequired { proposal_id: String, preview: WorkflowPreview },
}

pub trait MainBotService: Send + Sync {
    async fn send(&self, req: SendInstruction) -> Result<SendOutcome, OrchestratorError>;
    async fn control(&self, cmd: DeterministicControlCmd) -> Result<ControlReply, OrchestratorError>; // zero-LLM path
}

pub trait KnowledgeBotService: Send + Sync {
    async fn start_or_continue(&self, thread: Option<ResearchThreadRef>, topic: TopicId, question: &str) -> Result<ResearchTurnStream, OrchestratorError>;
    async fn promote_to_task(&self, thread: &ResearchThreadRef, title: &str) -> Result<WorkItemId, OrchestratorError>;
}
```

**Invariants**:
- Terminal `DroneState` (`Completed | Failed | Cancelled`) is strictly absorbing; escalations resolve at most once atomically for the current attempt. When D18 exhausts recovery, the runner terminates that attempt as `Failed(Stalled)` and the supervisor escalates to authorize a **new** attempt rather than mutating a terminal runner.
- `MainBot` LLM context NEVER ingests raw `DroneOutputRef` content or untrusted free-text summaries (strictly typed `DroneCompletionReceipt` only); `subscribe_output` enforces `(caller, topic)` authorization; follow-up execution Drones receive `previous_output_refs: Vec<DroneOutputRef>` directly.
- **Resolved-Launch Approval Binding**: Policy and approval checks run on the fully resolved `ResolvedLaunchPlan` (covering registered, archetype, and generated workflows identically) and bind any required approval to the SHA-256 digest of `(workflow_digest, resolved_params, workspace_snapshot, executor, effective_d24_policy)`.
- Concurrent mutating `GitRepo` Drones always execute in isolated git worktrees (`noko/drone-<id>`), never touching the user's checked-out working tree.
- **No default live P2P Drone-to-Drone Mailbox (`D26`)**: Cross-Drone handoff uses `previous_output_refs: Vec<DroneOutputRef>` and Topic-scoped `monja`/`kaiba` records.
- **`serve`-only ephemeral Monitor Workflow Instance (`D27`, final wave `BD8`)**: Only active in `noko serve` (never `noko run`), configurable check interval (default `15m`), read-only / zero workspace side effects with durable counters stored on the target workflow record, auto-deleted on terminal target, recreated on forced resume, non-recursive (`system-supervisor`), and fenced by confirmed teardown + `max_instance_restarts` before handover restart.
- Zero reverse crate dependency: `noko-orchestrator` defines `RemoteDroneExecutor`, implemented by `noko-mesh` and wired at the root package.

---

## Completion Criteria

- [ ] `noko-orchestrator` and `noko-modelcatalog` compile under `unsafe_code = "forbid"` with zero `std::env` usage.
- [ ] Unit/integration tests verify D18 stall escalation, single-resolution answers, `DroneOutputRef` isolation, 3-tier resolution, worktree isolation, and MainBot -> KnowledgeBot handoff.
- [ ] Lean 4 model `Services/BotDroneLifecycle.lean` invariants match runtime state transitions.

## Related Plans

- **Previous**: `impl-plans/active/p7-tasks-knowledge-stores.md`
- **Next**: `impl-plans/active/p7-tailcat-mesh-delegation.md`, `impl-plans/completed/p7-cli-noko-root.md`
- **Depends On**: `p7-tasks-knowledge-stores.md`, `p4-runner-core.md`, `p4-node-stall-recovery.md`

## 2026-12-02 evidence reconciliation

Phase 7 core Rust and Lean gates are recorded in `target/IMPL-07/evidence/P7-90/` and `P7-90-FIX1/`. Task-specific extension evidence is not present in those gate logs; unchecked criteria remain open pending attribution. Deferred to IMPL-11: GitRemoteRef synchronization, remote multi-client Main Bot access, non-CLI escalation channels, and declarative Sub tool setup. Lindera awaits an approved vendored dictionary.
