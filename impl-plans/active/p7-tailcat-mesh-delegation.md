# Phase 7 Tailcat Node-Bot Mesh and Unidirectional Delegation Implementation Plan

**Status**: Planning (Phase 7 `IMPL-07` extension waves, after core CLI waves and before `IMPL-09`; gated on design closure)
**Design Reference**: [design-distributed-tailcat-p2p.md](../../design-docs/specs/design-distributed-tailcat-p2p.md), [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md) (§7–§8, §10), [decisions.md](../../design-docs/specs/decisions.md) (`D17`, `D19`, `D21`, `D22`, `D24`, `D25`)
**Created**: 2026-12-01
**Last Updated**: 2026-12-01

---

## Design Document Reference

**Source**: `design-docs/specs/design-distributed-tailcat-p2p.md` & `design-docs/specs/design-bot-drone-orchestration.md` (§7)

### Summary
Implement the machine-to-machine **Node Bot** (`noko-mesh`, `crates/services/noko-mesh`) over Tailcat + Yamux + length-prefixed JSON-RPC 2.0 + raw binary Yamux `artifact` streams, replacing legacy `riela` HTTP polling workers (`/distributed/v1/worker`) and `rp1.` paired-remote GraphQL forwarding (`D25`). Covers peer authentication, epoch fencing, control-plane stream isolation, `node/telemetry` + local AI quota headroom gossip, content-addressed `workflow/bundle.push`, unidirectional **Main-to-Sub** `drone/delegate` (`max_hops = 1`), multi-factor Placement Scheduler with optimistic local reservations, and Topic git workspace synchronization.

### Scope
**Included**: `noko-mesh` crate (`crates/services/noko-mesh`), Tailcat/Yamux transport adapter, JSON-RPC 2.0 dispatcher, durable outbox & `TaskId` deduplication, Placement Scheduler, and Sub-Node workflow/workspace staging.
**Excluded**: Legacy HTTP `/distributed/v1/worker`, `rp1.` pairing codes, multi-hop Sub-to-Sub delegation, and shipping raw AI credentials across nodes.

---

## Tasks and Dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|----|-------------|------------|----------------|--------|
| M1 | Yamux framing, stream-class budgets (`control` vs `data`/`artifact`) & `agent/hello` epoch fencing | `noko-store-sqlite`, `noko-clock` | Yes | NOT_STARTED |
| M2 | Heartbeat liveness watchdog (`Online -> Suspected -> Offline`) & bounded durable outbox | M1 | No | NOT_STARTED |
| M3 | `node/telemetry` (CPU/RAM/disk/slots + `noko-ai-agents` quota headroom + capability/auth tags) | `noko-ai-agents`, M1 | Yes | NOT_STARTED |
| M4 | Multi-factor Placement Scheduler (hard filter + soft score + optimistic slot reservation + spillover) | M3, `noko-tasks` | No | NOT_STARTED |
| M5 | Content-addressed `workflow/bundle.push`, Sub-Node `D24` policy ceiling & declarative tool gate | M1, `noko-workflow`, `noko-sandbox` | Yes | NOT_STARTED |
| M6 | Unidirectional `drone/delegate` (`max_hops = 1`), `drone/progress`, `drone/escalate`, `drone/result` | M2, M4, M5, `noko-orchestrator` | No | NOT_STARTED |
| M7 | Topic git workspace sync (`PreSyncedCheckout`, `GitRemoteRef`, `GitBundleDelta`) & integration tests | M6, `noko-procrun`, `noko-fsafe` | No | NOT_STARTED |

---

## Modules and Public Interfaces

```text
crates/services/noko-mesh/src/{lib,transport,framing,handshake,heartbeat,outbox,telemetry,scheduler,bundle,delegate,sync}.rs
```

### 1. Transport, Fencing, and Unidirectional Role Enforcement

```rust
pub enum NodeRole { Main, Sub }
pub enum StreamClass { Control, Task, Event, Artifact }
pub enum PeerLiveness { Online { missed: u32 }, Suspected { missed: u32 }, Offline }

pub struct PeerBinding {
    pub env_id: EnvId,
    pub tailcat_peer_id: TailcatPeerId,
    pub role: NodeRole,
    pub active_bot: RepBotId,
    pub known_epoch: u64,
}
```

### 2. Telemetry, AI Quota Headroom, and Placement Scheduler

```rust
pub struct AiQuotaHeadroom {
    pub vendor: String,
    pub remaining_ratio: f32, // 0.0..=1.0; never raw keys or tokens
    pub rate_limited: bool,
    pub resets_at: Option<InstantUtc>,
}

pub struct NodeTelemetry {
    pub node_id: EnvId,
    pub role: NodeRole,
    pub cpu_utilization: f32,
    pub memory_free_mib: u64,
    pub disk_free_mib: u64,
    pub active_drones: u32,
    pub max_drones: u32,
    pub delegatable_tags: Vec<String>,
    pub capability_tags: Vec<String>, // e.g. "rust:1.100", "auth:github", "plugin:web"
    pub ai_quotas: Vec<AiQuotaHeadroom>,
    pub workflow_catalog_digest: String,
}

pub enum PlacementDecision { Local, Remote(EnvId), NoEligibleNode(String) }

pub trait PlacementScheduler: Send + Sync {
    fn select_node(&self, req: &PlacementRequest, snapshot: &[NodeTelemetry]) -> PlacementDecision;
    fn reserve_slot(&self, node: &EnvId, drone: &DroneId) -> Result<SlotReservation, MeshError>;
    fn release_slot(&self, reservation: SlotReservation);
}
```

### 3. Unidirectional Delegation & Workspace Sync

```rust
pub enum DelegateAck { Accepted, DuplicateInFlight, ReplayTerminal, Rejected(RejectReason) }
pub enum RejectReason { UnauthorizedRole, HopLimitExceeded, Overloaded, QuotaExhausted, MissingToolchain, PolicyBlocked }

pub trait NodeMeshService: Send + Sync {
    async fn push_workflow_bundle(&self, target: &EnvId, bundle: WorkflowBundle) -> Result<String, MeshError>;
    async fn delegate_drone(&self, target: &EnvId, req: DelegateDroneRequest) -> Result<DelegateAck, MeshError>;
    async fn cancel_remote_drone(&self, target: &EnvId, task_id: &TaskId) -> Result<(), MeshError>;
}
```

**Invariants**:
- Strictly satisfies all theorems in `formal/NokoSpec/Protocol/TailcatBotMesh.lean` plus extended `mesh/v2` catalog (`drone/delegate`, `drone/cancel`, `drone/answer`, `drone/escalate`, `drone/progress`, `drone/result`, `workflow/bundle.push`, `node/telemetry`, `node/workflows.list`).
- **Unidirectional authority**: `drone/delegate`, `drone/cancel`, `drone/answer`, and `workflow/bundle.push` require authenticated sender `role == NodeRole::Main`, receiver `role == NodeRole::Sub`, and `hop_count == 0` (`max_hops = 1`). Return traffic from Sub grants zero execution authority.
- **Lost-ACK Single-Executor Fence**: Main persists `(task_id, selected_sub, attempt_epoch)` BEFORE sending `drone/delegate`. Ambiguous timeouts/disconnects retry strictly against that persisted Sub; spillover to a second Sub is permitted ONLY after confirmed `Rejected(...)` or confirmed teardown `CancelAck` (or enforceable lease/epoch expiry). Sub admission and slot reservation are atomic.
- **Confined Staging & Workspace Sync**: Bundle extraction, git apply/unbundle (`core.hooksPath=/dev/null`), and optional pinned declarative `mise`/container setup execute inside `noko-fsafe` + `noko-sandbox` with byte/disk caps, bound to `(peer, epoch, topic_id, task_id)`; unverified bytes never become executable. Dirty-tree diffs include tracked, non-gitignored files only.
- **Control-Plane Priority & Latency**: `control` streams have strict scheduling priority over `data`/`artifact` streams with bounded queues and explicit write/handler deadlines so saturated artifact transfers never starve `agent/heartbeat` or `drone/cancel`.
- **Clean Layering**: `noko-mesh` implements `noko_orchestrator::RemoteDroneExecutor` and is injected at the root package (zero circular dependency).
- **Sub-Node local policy supremacy (`D24`) & Zero credential shipping**: Effective policy is `sub_node_policy ∩ topic_policy ∩ workflow_policy`; `NodeTelemetry` never contains keys or tokens.

---

## Completion Criteria

- [ ] `noko-mesh` compiles under `unsafe_code = "forbid"` with zero `std::env` usage.
- [ ] In-memory/loopback Yamux integration tests verify epoch fencing, control-stream non-starvation under artifact load, unidirectional role rejection, optimistic reservation + spillover on `Rejected::Overloaded`, and `PreSyncedCheckout` / `GitBundleDelta` round-trip.
- [ ] Extended Lean 4 theorems (`Protocol/TailcatBotMesh.lean` or `Protocol/MeshDelegation.lean`) pass `cd formal && lake build` with zero `sorry`.

## Related Plans

- **Previous**: `impl-plans/active/p7-bot-drone-orchestration.md`
- **Next**: `impl-plans/completed/p7-cli-noko-root.md`
- **Depends On**: `p7-bot-drone-orchestration.md`, `p2-aiagents-agent-cli-embed.md`, `p6-sandbox-publicweb.md`

## 2026-12-02 evidence reconciliation

Phase 7 core Rust and Lean gates are recorded in `target/IMPL-07/evidence/P7-90/` and `P7-90-FIX1/`. Task-specific extension evidence is not present in those gate logs; unchecked criteria remain open pending attribution. Deferred to IMPL-11: GitRemoteRef synchronization, remote multi-client Main Bot access, non-CLI escalation channels, and declarative Sub tool setup. Lindera awaits an approved vendored dictionary.
