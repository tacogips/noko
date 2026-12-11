# Phase 7 Tailcat Node-Bot Mesh and Unidirectional Delegation Implementation Plan

**Status**: Completed (GitRemoteRef synchronization remains deferred to IMPL-11 as P7-ED1)
**Design Reference**: [design-distributed-tailcat-p2p.md](../../design-docs/specs/design-distributed-tailcat-p2p.md), [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md) (§7–§8, §10), [decisions.md](../../design-docs/specs/decisions.md) (`D17`, `D19`, `D21`, `D22`, `D24`, `D25`)
**Created**: 2026-12-01
**Last Updated**: 2026-12-11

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
| M1 (P7-E14/P7-E16/P7-E22) | Yamux framing, stream-class budgets (`control` vs `data`/`artifact`) & `agent/hello` epoch fencing | `noko-store-sqlite`, `noko-clock` | Yes | NOT_STARTED |
| M2 (P7-E15) | Heartbeat liveness watchdog (`Online -> Suspected -> Offline`) & bounded durable outbox | M1 | No | NOT_STARTED |
| M3 (P7-E23) | `node/telemetry` (CPU/RAM/disk/slots + `noko-ai-agents` quota headroom + capability/auth tags) | `noko-ai-agents`, M1 | Yes | NOT_STARTED |
| M4 (P7-E23) | Multi-factor Placement Scheduler (hard filter + soft score + optimistic slot reservation + spillover) | M3, `noko-tasks` | No | NOT_STARTED |
| M5 (P7-E32) | Content-addressed `workflow/bundle.push`, Sub-Node `D24` policy ceiling & declarative tool gate | M1, `noko-workflow`, `noko-sandbox` | Yes | NOT_STARTED |
| M6 (P7-E33/P7-E34) | Unidirectional `drone/delegate` (`max_hops = 1`), `drone/progress`, `drone/escalate`, `drone/result` | M2, M4, M5, `noko-orchestrator` | No | NOT_STARTED |
| M7 (P7-E42/P7-E52) | Topic git workspace sync (`PreSyncedCheckout`, `GitBundleDelta`; GitRemoteRef deferred P7-ED1) & integration tests | M6, `noko-procrun`, `noko-fsafe` | No | NOT_STARTED |

---

## Modules and Public Interfaces

```text
crates/services/noko-mesh/src/{transport,framing,rpc,identity,handshake,heartbeat,outbox,telemetry,scheduler,bundle,delegate_main,delegate_sub,sync,node}.rs
src/composition/mesh.rs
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

- [x] `noko-mesh` compiles under `unsafe_code = "forbid"` with zero `std::env` usage. (evidence: crates/services/noko-mesh/Cargo.toml `[lints] workspace = true` with root `unsafe_code = "forbid"`; grep finds no `std::env` in crates/services/noko-mesh/src; strict clippy and archtest pass, impl-plans/records/p7-decisions.md:1763 D-FINAL-HEAD-GATES)
- [x] In-memory/loopback Yamux integration tests verify epoch fencing, control-stream non-starvation under artifact load, unidirectional role rejection, optimistic reservation + spillover on `Rejected::Overloaded`, and `PreSyncedCheckout` / `GitBundleDelta` round-trip. (evidence: noko-mesh tests/handshake.rs `stale_epoch_rejected`, `epoch_upgrade_fences_old_session`, `sub_to_sub_pair_rejected`, `unenrolled_and_mismatched_claimed_roles_are_rejected`; tests/transport.rs `new_connection_hello_fences_old_connection`, `control_not_starved_by_saturated_artifact`, `artifact_purpose_obeys_same_role_policy_as_rpc`; tests/bundle.rs `bundle_from_sub_role_rejected`, `stale_epoch_bundle_discarded`; tests/scheduler.rs `reservations_prevent_burst_overcommit`, `reservations_are_atomic_across_connections`, `exclude_list_supports_spillover`; tests/support/delegate_main_placement.rs `spillover_only_after_confirmed_reject` (Overloaded); tests/delegate_sub.rs Overloaded admission; tests/sync.rs `bundle_delta_roundtrip_returns_branch`, `presynced_uses_worktree_not_checkout`; P7-E90-B mesh nextest 233 passed, target/IMPL-07/evidence/P7-E90-B/verify-mesh-nextest-retry.log; workspace nextest 8827/8827 on final HEAD 4931d43, impl-plans/records/p7-decisions.md:1772 D-FINAL-HEAD-NEXTEST)
- [x] Extended Lean 4 theorems (`Protocol/TailcatBotMesh.lean` or `Protocol/MeshDelegation.lean`) pass `cd formal && lake build` with zero `sorry`. (evidence: both files exist and are imported by formal/NokoSpec/Protocol.lean; grep finds 0 `sorry`; lake build EXIT_STATUS=0 in target/IMPL-07/evidence/FINAL-HEAD/lake.log; mesh Lean vectors replayed in noko-mesh tests/lean_vectors_*.rs)

## Related Plans

- **Previous**: `impl-plans/completed/p7-bot-drone-orchestration.md`
- **Next**: `impl-plans/completed/p7-cli-noko-root.md`
- **Depends On**: `p7-bot-drone-orchestration.md`, `p2-aiagents-agent-cli-embed.md`, `p6-sandbox-publicweb.md`

## 2026-12-02 evidence reconciliation

Phase 7 core Rust and Lean gates are recorded in `target/IMPL-07/evidence/P7-90/` and `P7-90-FIX1/`. Task-specific extension evidence is not present in those gate logs; unchecked criteria remain open pending attribution. Deferred to IMPL-11: GitRemoteRef synchronization, remote multi-client Main Bot access, non-CLI escalation channels, and declarative Sub tool setup. Lindera awaits an approved vendored dictionary.

## Phase 7 extension mapping (2026-12-04)

**M1**: P7-E14/P7-E16/P7-E22, **M2**: P7-E15, **M3**: P7-E23, **M4**: P7-E23, **M5**: P7-E32, **M6**: P7-E33/P7-E34, **M7**: P7-E42/P7-E52. Composition belongs to the root package: `src/composition/{drones,bots,mesh,stores,relevance}.rs`. Extension implementation and the P7-E90 gate remain pending.

## P7-E90-IMPL progress (2026-12-04)

E90 implementation review found the delegate test already split below the size limit; mesh wire and uncertain-delivery carry-overs remain open pending targeted verification. Static scan evidence: `target/IMPL-07/evidence/P7-E90-IMPL/static.log`. The quiescent P7-E90-GATE is separate and remains pending.

A direct Linux bubblewrap mount check passed in the isolated Lima guest: `target/IMPL-07/evidence/P7-E90-IMPL/bubblewrap-lima.log`. This does not establish the required cross-platform parity or hard-link protections.

The E90 vector inventory still identifies missing `lean_md_vectors_bundle_publish` from P7-E32; the gate remains blocked. The four non-vector extension checks passed before the SDL set was pinned (`target/IMPL-07/evidence/P7-E90-IMPL/extension-four-final.log`); the pinned SDL check passed afterward (`extension-sdl-final.log`).

## P7-E90-B progress (2026-12-04)

Mesh wire and artifact handling, admission and placement reservation, listen policy, migration pinning, and authenticated attempt reconciliation received targeted changes. The remote query confirms accepted attempts; absent attempts remain uncertain because rejections are not durably recorded. The receive temporary file still requires a reopen because `noko-fsafe` does not provide an exclusive writable descriptor.

Focused loopback and migration checks passed in `target/IMPL-07/evidence/P7-E90-B/query-nextest-retry.log`; the bundle internal-error regression passed in `bundle-internal-test.log`. Package-wide verification and the separate quiescent extension gate remain necessary; see the P7-E90-B evidence directory for final check statuses.

Final targeted checks passed: mesh nextest 233 passed and 1 skipped (`verify-mesh-nextest-retry.log`), orchestrator nextest 189 passed (`verify-orchestrator-nextest.log`), architecture nextest 28 passed (`verify-archtest-nextest.log`), strict clippy (`verify-mesh-clippy-retry.log`, `verify-orchestrator-clippy.log`) and package formatting checks (`verify-mesh-fmt-final.log`, `verify-orchestrator-fmt.log`), all with exit status 0 under `target/IMPL-07/evidence/P7-E90-B/`. The earlier mesh nextest failure was a stale uppercase digest assertion and was fixed before the passing rerun.

## P7-E90-GATE progress (2026-12-04)

The quiescent gate checks passed, including workspace build, strict Clippy, locked offline nextest, extension and merge-gate tests, Hakari, audit, architecture, static checks, and both 20-run stress checks. Formal verification and formal registry, manifest, and replay checks passed after scoped coverage exclusions; see `target/IMPL-07/P7-E90/formal-review-repair-final.log` and `formal-registry-manifest-replay-verified.log`. Evidence and remaining follow-ups are recorded in `target/IMPL-07/nonblocking.md`; this gate does not complete outstanding feature or cross-platform parity work.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled every unchecked criterion. Code is identical to final HEAD 4931d43 (workspace nextest 8827/8827, D-FINAL-HEAD-NEXTEST; lake build EXIT 0, D-FINAL-HEAD-GATES).

- DONE (3): crate lint/env criterion; loopback Yamux/epoch/starvation/role/spillover/sync round-trip tests; mesh Lean theorems with zero `sorry`.
- SUPERSEDED: 0. DEFERRED: 0. OPEN: 0. The M1-M7 table statuses (NOT_STARTED) are stale; the work landed in P7-E14..E52 and P7-E90-B.
