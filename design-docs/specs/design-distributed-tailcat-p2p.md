# Distributed Representative-Bot Mesh over Tailcat + Yamux + JSON-RPC 2.0

> Noko uses the [Bot/Drone orchestration design](design-bot-drone-orchestration.md) §§7–8 for execution authority and Node Bot methods. Reuse this document for transport, epoch fencing, stream isolation, deduplication and delivery. The symmetric task catalog below describes an earlier model. Return traffic for the original delegation, such as telemetry, progress, escalation and results, carries no reverse dispatch authority.

This document specifies the greenfield P2P distributed messaging architecture for **noko** agents, where each environment is represented by a single active **Representative Bot** that communicates directly with representative bots in other environments over **Tailcat**, without SSH and without backward-compatibility constraints to legacy `riela` HTTP/polling worker designs.

## Overview

In a distributed `noko` deployment (for example, a developer laptop, a build server, a staging host, and a CI runner), each environment runs a `noko` node and exposes **exactly one active Representative Bot** at a time. Representative bots exchange typed tasks, progress notifications, results, cancellations, and domain events directly peer-to-peer as a native `noko` subsystem.

### Design Principles

1. **No SSH, no ambient shell**: Remote peers can only invoke explicitly typed, capability-gated JSON-RPC 2.0 methods. Shell execution is never exposed over the network transport.
2. **Delegate transport security to Tailcat**: Tailcat (WireGuard / Tailscale) provides peer authentication (`TailcatPeerId`), encryption, and NAT traversal. The application layer does not re-implement NAT traversal, DHT discovery, or redundant TLS handshakes.
3. **JSON-RPC 2.0 over Yamux (native to `noko`) + raw binary artifact streams**: Because `noko` already uses JSON-RPC 2.0 across `noko-acp` and `serde_json` workspace-wide, representative-bot control, task, and event streams use length-prefixed **JSON-RPC 2.0** rather than introducing MessagePack or CBOR. Bulk binary payloads (logs, build artifacts, files) are streamed directly over dedicated raw binary Yamux `artifact` streams referenced by `(stream_id, sha256, byte_len)` in JSON-RPC params/results — avoiding base64 bloat while keeping control/task traffic human-inspectable and consistent with `noko-acp`.
4. **Single Representative Bot per environment (epoch-fenced)**: Every environment (`EnvId`) has at most one active representative bot (`RepBotId`) identified by a monotonically increasing `epoch`. Restarting or failing over a representative bot increments `epoch` and fences all stale-epoch traffic.
5. **Multiplexed streams with control-plane isolation**: Yamux runs over the Tailcat TCP stream to provide bidirectional logical streams with flow control. Control streams (`bot/hello`, `bot/heartbeat`, `bot/cancel`, `bot/goodbye`) have a reserved stream budget so bulk log or artifact transfers never starve cancellation or liveness probes.
6. **Offline resilience and idempotency at the application layer**: Because Tailcat + Yamux only guarantee in-order delivery within a live TCP session, offline queueing (bounded outbox), bounded retransmission, and receiver-side `TaskId` deduplication are first-class protocol invariants.
7. **Formally verified in Lean 4**: All protocol state machines, fencing rules, stream isolation guarantees, JSON-RPC envelope dispatch, deduplication properties, outbox bounds, and heartbeat liveness transitions are formally specified and machine-checked in [TailcatBotMesh.lean](file:///Users/taco/gits/tacogips/noko/formal/NokoSpec/Protocol/TailcatBotMesh.lean).

## Technical Details

### 1. Layered Protocol Stack

```mermaid
flowchart TD
    L4["Layer 4: Representative-Bot JSON-RPC 2.0 Protocol\n(bot/hello, bot/task.request, bot/task.progress, bot/task.result, bot/task.cancel, bot/event, bot/heartbeat)"]
    L3["Layer 3: Stream Framing\n(Control/Task/Event: u32 BE length-prefixed UTF-8 JSON-RPC 2.0 <= maxFrameBytes)\n(Artifact: raw binary Yamux stream with declared byte_len + SHA-256)"]
    L2["Layer 2: Yamux Stream Multiplexing\n(Bidirectional streams, flow control, reserved Control vs Data budgets)"]
    L1["Layer 1: Tailcat P2P TCP Transport\n(WireGuard encryption, NAT traversal, authenticated TailcatPeerId)"]

    L4 --> L3 --> L2 --> L1
```

#### Why JSON-RPC 2.0 instead of MessagePack / CBOR?

| Aspect | JSON-RPC 2.0 + Binary Artifact Streams (Chosen) | MessagePack / CBOR |
|--------|--------------------------------------------------|--------------------|
| `noko` ecosystem fit | Reuses `noko-acp` JSON-RPC 2.0 conventions, `serde_json`, and existing error-code discipline (`-32700`..`-32099`). Zero new codec dependencies. | Introduces a second RPC wire format parallel to `noko-acp` and `noko-ask` MCP. |
| Debuggability & audit | Wire transcripts are directly readable in `noko` audit logs and session histories. | Requires binary decoding tooling to inspect logs. |
| Request/Response & Notifications | Built-in `id` correlation for requests (`bot/task.request`, `bot/cancel`, `bot/heartbeat`) and `id`-less notifications (`bot/task.progress`, `bot/event`). | Must invent custom correlation IDs and error envelopes. |
| Large binary payloads | Handled out-of-band on dedicated raw binary Yamux `artifact` streams (zero base64 overhead, zero JSON memory blowup). | Native binary fields, but still requires chunking/streaming over Yamux for large artifacts. |

### 2. Identity, Handshake, and Epoch Fencing

Every environment has a stable `EnvId` bound in the peer allowlist to an authenticated `TailcatPeerId`. When a Tailcat connection is established, peers exchange `agent/hello` (JSON-RPC 2.0 request/response) on Stream 0 (a `control` stream) before any application method is accepted:

1. **Peer Identity Verification (Fail-Closed)**: The `TailcatPeerId` authenticated by Tailcat MUST match the expected peer for the claimed `EnvId`. Mismatches immediately terminate the connection with `-32000` (`AuthRequired`) without transitioning to `ready`.
2. **Protocol Version Negotiation**: The responder selects the highest protocol version in the exact intersection of `hosted` and `offered` version sets (`selectVersion hosted offered`). If the intersection is empty, the handshake fails closed with `-32022` (`UnsupportedVersion`).
3. **Representative Bot Epoch Fencing & Live Session Invalidation**: Each peer tracks `(activeBot, knownEpoch)` per `EnvId`.
   - An `agent/hello` with `epoch < knownEpoch` is rejected (`StaleEpoch`).
   - An `agent/hello` at `epoch == knownEpoch` with a different `botId != activeBot` is rejected (`ConflictingBotAtEpoch`).
   - An `agent/hello` with `epoch > knownEpoch` replaces `activeBot` and advances `knownEpoch := epoch`.
   - Every RPC ingress (`dispatchRpc`) checks the connection's `(peerEnv, peerBot, peerEpoch)` against the live `PeerBinding`, so an epoch upgrade immediately fences all existing `.ready` sessions from prior epochs, and `.closed` connections reject all methods including `agent/hello`.
   - Task mutations (`task/submit`, `task/result`, `task/cancel`, `cancelAck`) and permission resolution require exact `msgEpoch == knownEpoch`.
4. **Pre-Ready, Frame-Cap, and Stream-Class Gate**: `dispatchRpc` enforces `frameLen <= maxFrameBytes` and `streamClass == methodStreamClass(method)` before dispatch, and rejects any non-`hello` method prior to `ready`.

### 3. Yamux Stream Classes and Control-Plane Isolation

Logical Yamux streams are partitioned into two budget classes:

| Stream Class | Framing | Methods / Traffic | Budget |
|--------------|---------|-------------------|--------|
| `control` | Length-prefixed JSON-RPC 2.0 | `bot/hello`, `bot/heartbeat`, `bot/task.cancel`, `bot/goodbye` | Dedicated `maxControlStreams` (never shared with data) |
| `task` / `event` | Length-prefixed JSON-RPC 2.0 | `bot/task.request`, `bot/task.progress`, `bot/task.result`, `bot/event` | Shared `maxDataStreams` |
| `artifact` | Raw binary stream | Bulk logs, files, task artifacts referenced by `(stream_id, sha256, byte_len)` | Shared `maxDataStreams` |

- **Control-Plane Non-Starvation**: Even when `activeData == maxDataStreams` (all task/event/artifact streams saturated), a peer can still open a `control` stream as long as `activeControl < maxControlStreams`.
- **Frame Cap**: Every JSON-RPC 2.0 frame is checked against `maxFrameBytes` before UTF-8/JSON parsing; oversized frames are rejected immediately.

### 4. JSON-RPC 2.0 Method Catalog (Symmetric Agent Collaboration)

Every environment exposes one active Representative Bot as its addressable actor endpoint (`EnvId -> (RepBotId, epoch)`). Both peers can initiate requests symmetrically over independent Yamux streams (for example, Bot A sends `task/submit` to Bot B, and while executing, Bot B opens a reverse stream to send `context/query` or `permission/request` back to Bot A).

| Method | Kind | Stream Class | Role & Key Semantics |
|--------|------|--------------|----------------------|
| `agent/hello` | Request -> Response | `control` | Handshake: protocol version negotiation, `TailcatPeerId <-> EnvId` binding, monotonic `epoch` fencing, advertised capabilities. |
| `agent/discover` | Request -> Response | `control` | Discover active representative bot identity and addressable local agents in the peer environment. |
| `agent/capabilities` | Request -> Response | `control` | Query available models, tools, plugins, and environment capabilities. |
| `agent/status` | Request -> Response | `control` | Query liveness, active task count, and capacity/load. |
| `agent/heartbeat` | Request -> Response | `control` | Liveness probe (`seq`, `timestampMs`) -> ack (`seq`). |
| `agent/goodbye` | Notification | `control` | Graceful session shutdown notification. |
| `task/submit` | Request -> Response | `task` | Delegate a task (`taskId = (originEnv, seq)`, `requiredCaps`, `hopCount`, `deadlineMs`, `payload`, `artifactRefs?`) with idempotent dedup response (`accepted \| duplicateInFlight \| replayTerminal \| rejected`). |
| `task/cancel` | Request -> Response | `control` | Cancel an in-flight or queued task; returns `stoppedAtMs` once teardown is confirmed. |
| `task/progress` | Notification | `task` | Streaming progress updates (`taskId`, `seq`, `status`, `payload`). |
| `task/result` | Request -> Response | `task` | Deliver terminal outcome (`taskId`, `executorEpoch`, `succeeded \| failed`, `resultHash`, `payload`, `artifactRefs?`). |
| `context/query` | Request -> Response | `task` | Symmetric question from executing bot back to requesting bot (scoped to an active non-terminal `taskId`). |
| `permission/request` | Request -> Response | `control` | Explicit permission request for a privileged action (fail-closed on timeout, stale epoch, or terminal task). |
| `review/request` | Request -> Response | `task` | Request code/artifact/proof review from another environment's representative bot. |
| `artifact/share` | Request -> Response | `task` (announcement) + `artifact` (bulk bytes) | Announce files/build artifacts over JSON-RPC 2.0 on a `task` stream and stream raw bytes on a dedicated binary Yamux `artifact` stream referenced by `(streamId, sha256, byteLen)`. |
| `event/subscribe` | Request -> Response | `event` | Subscribe to domain events (`topic`, `afterSeq`); subsequent deliveries arrive as `event/notify` notifications. |

**Persistence & Interop Boundaries**:
- **SQLite (`noko-store-sqlite`)**: Persists peer allowlists, `knownEpoch[envId]`, task deduplication table (`seenTasks`), durable outbound outbox queue, and audit transcripts.
- **Management UI (`noko-app` / `noko serve`)**: Observes peer mesh topology and intervenes (cancel, approve `permission/request`), without acting as a mandatory message relay.
- **External A2A Adapter (Optional Boundary)**: Translates external Agent2Agent (A2A) HTTP/SSE calls into internal representative-bot JSON-RPC 2.0 messages at the perimeter.

### 5. Task Lifecycle, Deduplication, and Loop Prevention

Each task is uniquely identified by `TaskId = (origin_env, seq)`.

```mermaid
stateDiagram-v2
    [*] --> queued: bot/task.request accepted
    queued --> dispatched: Assigned to local worker
    queued --> cancelled_acked: bot/task.cancel (no worker started)
    dispatched --> running: Worker started
    dispatched --> cancelled_unacked: bot/task.cancel
    running --> succeeded: bot/task.result(ok)
    running --> failed: bot/task.result(err)
    running --> cancelled_unacked: bot/task.cancel
    cancelled_unacked --> cancelled_acked: CancelAck
```

Invariants:
1. **TaskId Origin Ownership**: Before querying the task store, `task/submit` enforces `taskId.originEnv == authenticatedSenderEnv`, preventing cross-origin key hijacking or terminal-state probing.
2. **Idempotent Deduplication**: Receiving a `task/submit` whose `TaskId` already exists in the local task store NEVER spawns a duplicate execution or mutates the existing task state. It responds with `duplicateInFlight` (if non-terminal) or `replayTerminal` (if terminal).
3. **Capability Gating & Loop Prevention**: A `task/submit` is rejected unless every capability in `requiredCaps` is supported and `hopCount < maxHops`.
4. **Strict Result & Terminal Absorption**: `task/result` finalizes ONLY `.running` tasks at exact `msgEpoch == knownEpoch`. Once a task enters `succeeded`, `failed`, or `cancelled`, no subsequent `task/result` or `task/cancel` can change its terminal outcome.
5. **Bound Fail-Closed Permissions**: `permission/request` grants ONLY when the referenced task is `.running`, `(requestId, taskId, approverEnv)` matches the pending request, `msgEpoch == knownEpoch`, and the request is neither timed out nor revoked and is explicitly approved.

### 6. Offline Outbox, Bounded Retry, and Heartbeat Liveness

1. **Bounded Deduplicated Outbox with Capacity Reclamation**: Outbound `task/submit` and `task/cancel` entries are keyed by `(targetEnv, taskId, op)`. `enqueueOutbox` rejects duplicate keys and fails closed when at `maxOutboxSize`. `ackOutbox` removes acknowledged keys and `pruneDeadLetters` removes exhausted entries (`attempts >= maxAttempts`), reclaiming outbox slots.
2. **Heartbeat Liveness State Machine (`0 < suspectThreshold < offlineThreshold`)**:
   - `online(missed)` -> on missed tick: if `missed + 1 >= offlineThreshold` then `offline`, else if `missed + 1 >= suspectThreshold` then `suspected(missed + 1)`, else `online(missed + 1)`.
   - `suspected(missed)` -> on missed tick: if `missed + 1 >= offlineThreshold` then `offline`, else `suspected(missed + 1)` (never regresses to `online` on a miss).
   - `offline` -> absorbs further missed ticks AND is NEVER resurrected by a bare `agent/heartbeat` ACK (returning online requires a fresh authenticated `agent/hello` handshake).
   - On a non-offline session, a `agent/heartbeat` ACK restores `online(0)` ONLY when `sessionReady == true` and `ackSeq == expectedSeq`.

## Formal Verification Summary

Protocol transition invariants are formalized in Lean 4 ([TailcatBotMesh.lean](file:///Users/taco/gits/tacogips/noko/formal/NokoSpec/Protocol/TailcatBotMesh.lean)) under `-DwarningAsError=true` with zero `sorry` and zero `admit`. Note that this module verifies the discrete protocol state machines and transition gates (not network scheduling, SQLite crash recovery, or OS process supervision):

| Subsystem | Key Proven Theorems |
|-----------|---------------------|
| Handshake, Fencing & Ingress Gate | `selectVersion_is_highest_common`, `spoofed_peer_rejected`, `stale_epoch_fenced`, `same_epoch_different_bot_rejected`, `epoch_upgrade_fences_old_session_and_hello`, `closed_connection_rejects_everything`, `pre_ready_rejects_app_messages`, `oversized_frame_rejected_at_dispatch`, `wrong_stream_class_rejected_at_dispatch` |
| Yamux Stream Budgets | `control_stream_never_starved_by_data`, `open_then_close_restores_usage`, `stream_capacity_preserved` |
| Task Lifecycle, Ownership & Permissions | `cross_origin_task_id_rejected`, `duplicate_task_never_reexecutes`, `result_only_finalizes_running`, `terminal_task_states_absorbing`, `unauthorized_or_mismatched_epoch_cannot_mutate_task`, `permission_requires_running_task_and_matching_request` |
| Offline Outbox & Capacity Reclamation | `outbox_capacity_invariant`, `outbox_rejects_duplicate`, `ack_reclaims_key`, `prune_removes_exhausted_entries`, `retry_bounded_by_max_attempts` |
| Heartbeat Liveness Watchdog | `offline_not_resurrected_by_heartbeat_ack`, `valid_ack_restores_online_and_consumes_probe`, `replayed_heartbeat_ack_ignored`, `wrong_seq_ack_ignored`, `suspected_never_regresses_to_online_on_miss`, `missed_heartbeats_reach_offline`, `offline_absorbs_further_misses` |

## References

- Lean 4 Specification: [TailcatBotMesh.lean](file:///Users/taco/gits/tacogips/noko/formal/NokoSpec/Protocol/TailcatBotMesh.lean)
- Related JSON-RPC Wire Spec: [AcpWire.lean](file:///Users/taco/gits/tacogips/noko/formal/NokoSpec/Protocol/AcpWire.lean)
- Related Core Lease Spec: [DistributedLeaseFence.lean](file:///Users/taco/gits/tacogips/noko/formal/NokoSpec/Core/DistributedLeaseFence.lean)
- Related Bot/Pairing Spec: [BotPairingAuth.lean](file:///Users/taco/gits/tacogips/noko/formal/NokoSpec/Services/BotPairingAuth.lean)

## mesh/v2 implementation profile

- **Identity and listeners (EXT-13):** Resolve the stable Tailscale node ID using tailscaled LocalAPI `whois` over the configured Unix socket, inbound before Yamux and outbound by Main; fail closed (3 s timeout, 64 KiB body). Sub binds only configured tailnet IPv4 `100.64.0.0/10` or IPv6 `fd7a:115c:a1e0::/48` and rejects other sources. Main never listens; loopback and static identity are test-only.
- **Wire (EXT-14):** Each Yamux stream begins with a class byte (1 control, 2 task, 3 artifact), carries one request and one response, then closes. JSON-RPC frames use a u32 big-endian length checked before allocation (default 1 MiB); batches and non-u64 IDs are rejected, and params require epoch. Artifacts have a JSON header followed by exactly the declared bytes, hashed while streaming.
- **Limits (EXT-15):** MeshLimits allow 4 control and 16 data streams, 64 KiB chunks, 256 MiB artifacts and 8 MiB bundles, with 10 s control write and 30 s handler deadlines. PriorityGate withholds data/artifact permits while control is queued (queues 64/256); excess streams reset.
- **Errors (EXT-14):** -32700 parse; -32600 invalid request; -32601 method not found; -32602 invalid params; -32000 AuthRequired; -32010 StaleSession; -32011 StaleEpoch; -32012 ConflictingBotAtEpoch; -32013 WrongStreamClass; -32014 FrameTooLarge; -32015 RoleForbidden; -32016 HopLimitExceeded; -32017 PreReady; -32022 UnsupportedVersion.
- **Epochs (EXT-16):** Each start holds `mesh/node.lock`, increments the persisted epoch and creates a UUID v7 bot ID. A second node fails AlreadyRunning; peer epoch and bot bindings persist before hello. Only Main–Sub pairs are valid.
- **Durable v2 outboxes:** Main persists DroneCancel and DroneAnswer; Sub persists DroneEscalate and DroneResult until ACK. Progress is best effort. Attempt/epoch fencing and idempotent result commit precede acknowledgement (EXT-07, EXT-12, EXT-22).
- **Catalog (D25, EXT-23):** The symmetric catalog in §4 is not implemented. Rust implements the unidirectional `MeshDelegation.WireMethod` mesh/v2 catalog; TailcatBotMesh handshake, dispatch, stream budget, heartbeat and outbox models remain applicable.
