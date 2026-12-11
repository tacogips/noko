# TUI Bot Execution Mode & ACP Delegating Orchestrator (`noko tui`, D28)

This document specifies **`noko tui`** (binding owner decision `D28` in [decisions.md](decisions.md)), a keyboard-first, Orca/`herdr`-style terminal UI for Bot-Drone orchestration with **full feature parity with the in-scope GUI (`noko-app`)**, combined with a **T3 Code-style ACP delegating orchestrator** that coordinates multiple ACP-capable agent harnesses (`Claude Code`, `Codex`, `Gemini`, `Cursor`, `OpenCode`) with session-preserving delta context handoff.

**Related Specifications**:
- [decisions.md](decisions.md) — Binding owner rulings (`D1`–`D29`), especially `D18`, `D20`, `D24`, `D25`, `D26`, `D27`, `D28`, `D29`
- [design-bot-drone-orchestration.md](design-bot-drone-orchestration.md) — Three-Bot hierarchy, `Topic`, `DroneOutputRef`, `kaiba`/`monja`, `D27` `serve`-only monitors, and Tailcat mesh delegation
- [design-aiagents-acp.md](design-aiagents-acp.md) — `noko-acp` protocol and `noko-ai-agents` harness drivers
- [design-gpui-desktop.md](design-gpui-desktop.md) — `noko-app-core` host bridge and GUI view inventory
- [design-node-stall-recovery.md](design-node-stall-recovery.md) — `D18` Node Stall Watchdog and guarded manual recovery admission

---

## 1. Overview and Core Goals

1. **Full GUI-to-TUI Parity**: Every operational workflow available in `noko-app` (Bot chat, Knowledge/Research portal, live Drone DAG & `D18`/`D27` supervision, `NeedsYou` escalations/approvals, Workflow catalog/launcher, `monja` tasks & `kaiba` knowledge search, `herdr`-style Plugin Manager, ACP agent & Tailcat mesh quota dashboard, and Settings) is first-class inside `noko tui`.
2. **Orca / `herdr`-Style Ergonomics**: Fast, keyboard-driven multi-pane terminal layout with a collapsible `Bot -> Topic -> Drone` navigation rail, split inspection panes, inline status/quota pills, and a `Ctrl+K` command palette.
3. **T3 Code-Style ACP Delegating Agent**: `noko`'s Bot/Orchestrator delegates execution across ACP-capable agent harnesses (`noko-acp`) without replacing their native post-trained loops, supporting **cross-harness switching with native session reuse and redacted delta context handoff**.
4. **Single `serve` Control Plane**: `noko tui` never duplicates orchestration state. It attaches to a running `noko serve` daemon (local Unix socket or remote `--connect`) or starts an embedded local `ExecutionMode::Serve` host via `noko-app-core`. Consequently, `D27` `serve`-only ephemeral Monitor Workflow Instances, `D26` artifact handoffs, and `DroneOutputRef` isolation behave identically across TUI, CLI (`noko send`), and GUI.

---

## 2. CLI Surface and Runtime Architecture

### 2.1 CLI Entrypoint

```bash
# Attach to running local `noko serve` or auto-start embedded local `serve` host
noko tui [--topic <slug>] [--bot main|research] [--agent <harness-id>]

# Attach to a specific local socket or remote `noko serve` endpoint
noko tui --connect <unix-socket|https-url> [--topic <slug>]

# Force an isolated embedded `serve` runtime for this terminal session
noko tui --embedded-serve [--topic <slug>]
```

### 2.2 Crate Topology & Thread Isolation

```mermaid
flowchart LR
    CLI["bins/noko (`noko tui` subcommand)"]
    TUI["crates/tui/noko-tui (Layer 6b: ratatui + crossterm, unsafe_code = forbid)"]
    BRIDGE["Bounded Channels: mpsc HostCommand (cap 256) + 33ms Coalesced HostEvent"]
    CORE["crates/app/noko-app-core (Layer 6a: EmbeddedServe or RemoteClient)"]
    ORCH["crates/services/noko-orchestrator (MainBot, KnowledgeBot, Drones, D27 Monitor)"]
    ACP["noko-acp + noko-ai-agents (Claude Code, Codex, Gemini, Cursor, OpenCode)"]

    CLI --> TUI
    TUI <--> BRIDGE
    BRIDGE <--> CORE
    CORE --> ORCH
    ORCH --> ACP
```

- **`crates/tui/noko-tui`** inherits `unsafe_code = "forbid"` and has zero compile-time dependency on Layer 3 `crates/plugins/*` (`D20`).
- **Zero Blocking I/O on Render Loop**: Terminal rendering and key-event handling run on a dedicated TUI loop (`ratatui` + `crossterm`), communicating with the Tokio runtime exclusively over bounded channels (`HostCommand` / `HostEvent` with frame coalescing).
- **Deterministic Zero-LLM Control Path**: Urgent operator commands (`/answer`, `/approve`, `/cancel`, `/handover`, manual `D18` recovery) bypass the `MainBot` LLM queue and execute immediately on the deterministic Rust control plane even while an LLM turn is in flight (`llm_busy == true`).

---

## 3. Orca / `herdr`-Style Layout and GUI Parity Matrix

### 3.1 Four-Region Terminal Frame

```text
+------------------------------------------------------------------------------+
| noko tui | Topic: topic:noko | Bot: MainBot | ACP: codex (cached) | Needs: 2 |
+----------------------+-------------------------------------------------------+
| [1] Bot Chat         | MainBot Timeline / Split: Drone #104 Live Trace       |
| [2] Drones & D18/D27 |  > user: Run nextest and fix clippy warnings          |
| [3] NeedsYou (2)     |  > MainBot: Dispatched Drone #104 [codex @ local]     |
| [4] Workflows        |  +-[DroneOutputRef #104 (Direct Delivery)]----------+ |
| [5] Tasks & Kaiba    |  | cargo nextest: 341 passed, 0 failed              | |
| [6] Plugins (herdr)  |  +--------------------------------------------------+ |
| [7] ACP & Mesh       |  +-[ResearchThreadRef #12 (Press 'p' for Portal)]---+ |
| [8] Settings         |  | KnowledgeBot: 3 notes matched in kaiba           | |
| -------------------- |  +--------------------------------------------------+ |
| TOPICS / DRONES      |                                                       |
| v topic:noko         |                                                       |
|   * #104 [RUN] codex |                                                       |
|   ! #105 [ASK] claude|                                                       |
|   ~ #106 [STL] D18   |                                                       |
+----------------------+-------------------------------------------------------+
| > /agent claude | /send | /research | /answer | /approve | Ctrl+K Palette    |
+------------------------------------------------------------------------------+
```

### 3.2 Complete 8-View GUI-to-TUI Parity Inventory

| Key | TUI View (`TuiView`) | Parity Coverage with GUI (`noko-app`) & Bot-Drone Spec |
|---|---|---|
| `1` | `BotChat` | `MainBot` conversation timeline, inline `DroneOutputRef` direct-delivery cards, `ResearchThreadRef` portal cards (`p` opens split `KnowledgeBot` pane with full conversational initiative). |
| `2` | `DroneInspector` | Live workflow DAG/step list, streaming redacted stdout/ACP activity tail, `D18` Node Stall Watchdog telemetry & guarded manual `Nudge`/`HandoverRestart`/`Cancel` (runner-authoritative), and `D27` anomaly-triggered Monitor Workflow Instance status. |
| `3` | `NeedsYouQueue` | Pending `QuestionRequested`, `PermissionRequested`, `ResolvedLaunchPlan` approval cards, `D29` `Proposed` discovery-task approval cards (assigning `conflict_zones` + approval class), and `Blocked` / `StalledBacklog` escalations with single-resolution atomic lock and live timeout countdown. |
| `4` | `Workflows` | Workflow catalog search/filter (`scope`, `provenance`, `activation`), validation badges, digest, variable launcher, and version history diff/restore. |
| `5` | `TasksKnowledge` | `monja` hierarchical Kanban/List board, `kaiba` search (`tantivy` + `lindera` + optional Jev), note reader, and one-key promote-to-task. |
| `6` | `Plugins` | `herdr`-style Plugin Manager (`D20`/`D23`): catalog search, install/link/enable/disable, pinned action runner, live log tail, and `D24` sandbox binary policy preview. |
| `7` | `AgentsMesh` | ACP harness registry & active sessions (`Claude Code`, `Codex`, `Gemini`, `Cursor`, `OpenCode`), `D29` role-based model routing (`planner`/`reviewer`/`worker`/`discovery`), zero-token pool health alerts (`PendingReview`/`ApprovedForMerge` SLA breaches, `Blocked` tasks, `StalledBacklog`, red integration branch, worker rotation overdue, per-provider 429 spikes, active-vs-idle ratio, merge conflict rate), autonomous-session kill switch, Tailcat Sub-Nodes, CPU/RAM/slots, and normalized AI subscription quota bars. |
| `8` | `Settings` | Profiles, connection switcher (`EmbeddedServe` / `LocalDaemon` / `RemoteServe`), `D27` monitor check interval (default `15m`), `D24` sandbox ceilings, and redacted diagnostics. |

---

## 4. T3 Code-Style ACP Delegating Orchestrator & Delta Context Handoff

### 4.1 Cross-Harness Delegation Model

`noko` wraps isolated, native ACP harnesses (`noko-acp` + `noko-ai-agents`) rather than forcing all models into a single generic prompt loop:

1. **Capability Injection (Hybrid)**:
   - *Structured ACP/MCP Tools* for high-reliability orchestration calls (`delegate_drone`, `inspect_drone`, `handoff_research`, `search_knowledge`, `create_task`).
   - *`noko` CLI + Skill* inside Drone terminals for low-overhead shell/pipeline composition (`noko search`, `noko task`, `git diff | jq`).
2. **Thread State & Per-Harness Session Bindings**:
   - Each logical thread maintains a canonical monotonic turn counter (`current_turn`) and a map of per-harness bindings:
     `HarnessSessionBinding { harness_id, acp_session_id, synced_through_turn, session_alive }`.
3. **Session-Preserving Delta Context Handoff**:
   - Example: User or Bot runs turns `1..3` on `codex`, switches to `claude_code` for turns `4..5`, and switches back to `codex` on turn `6`.
   - **Single-Writer Turn Fence**: Harness switching is rejected while `turn_in_flight == true`; the active harness turn must settle before switching.
   - **Already-Synced Reuse**: If the target harness has an existing binding with `session_alive == true` and `synced_through_turn == current_turn`, `noko` re-activates `acp_session_id` directly (`ReuseAlreadySynced`) with zero redundant delta replay.
   - **Live Session Delta Resume**: If the target harness has an existing binding with `session_alive == true` and `synced_through_turn < current_turn`, `noko` resumes its native `acp_session_id` and transmits **only the non-empty, secret-redacted delta turns `(synced_through_turn, current_turn]`**, then updates `synced_through_turn = current_turn`. This preserves prior tool-call context and maximizes provider prompt-cache hits.
   - **Expired Session Fresh Fallback**: If `session_alive == false` (or no prior binding exists), `noko` allocates a strictly newer ACP session (`new_session_id = max(next_session_id, old_session_id + 1)`) seeded with a bounded, `noko-redact`-sanitized handover summary and sets `synced_through_turn = current_turn`.
4. **Security Invariants Across Harness Switches**:
   - **Mandatory Redaction**: Unredacted delta turns or handover summaries are unconditionally rejected before ACP dispatch.
   - **`DroneOutputRef` Firewall Preserved**: Switching harnesses on `MainBot` never pulls raw untrusted `DroneOutputRef` payloads into the thread history.
   - **Monotonic `D24` Sandbox Ceiling**: Switching from harness A to harness B computes `effective_policy = host_policy ∩ topic_policy ∩ target_harness_policy`, so a harness switch can NEVER widen binary/filesystem/network privileges.

---

## 5. Formal Verification Boundary (`formal/NokoSpec/Services/TuiBotOrchestrator.lean`)

The formal Lean 4 model proves (zero `sorry`/`admit`, `-DwarningAsError=true`):
1. `tui_always_binds_serve_mode`: `noko tui` (embedded or attached) always resolves to `ExecutionMode.serve`, guaranteeing `D27` supervision compatibility.
2. `deterministic_control_bypasses_busy_llm`: Urgent control commands (`answer`, `approve`, `cancel`, `handover`, `manualWatchdog`) execute immediately even when `llmBusy = true`.
3. `tui_escalation_card_single_resolution`: TUI approval/question cards resolve at most once atomically.
4. `harness_switch_blocked_while_turn_in_flight`: Enforces the single-writer turn fence across ACP harness switches.
5. `synced_live_harness_reuses_without_empty_delta`: Returning to a live ACP harness already synced at `currentTurn` reuses its session directly without dispatching an empty delta.
6. `live_harness_switch_resumes_native_session_with_exact_delta`: Returning to a live ACP harness behind `currentTurn` (`syncedThroughTurn < currentTurn`) reuses its existing `acpSessionId`, sends only the non-empty redacted delta `(syncedThroughTurn, currentTurn]`, and advances `syncedThroughTurn` to `currentTurn`.
7. `expired_harness_switch_opens_strictly_newer_fresh_session`: Switching to a harness whose native ACP session expired unconditionally allocates `freshId > oldSessionId` (`max nextSessionId (oldSessionId + 1)`) with a redacted summary and never reuses the dead session ID.
8. `unredacted_handoff_always_rejected`: Unredacted delta/summary handoffs fail closed with zero state mutation.
9. `harness_switch_preserves_sandbox_ceiling`: Effective `D24` sandbox capabilities after a harness switch remain a monotonic subset of the host/topic ceiling.

---

## 6. References

- [decisions.md](decisions.md) (`D18`, `D20`, `D24`, `D25`, `D26`, `D27`, `D28`, `D29`)
- [design-bot-drone-orchestration.md](design-bot-drone-orchestration.md)
- [design-gpui-desktop.md](design-gpui-desktop.md)
- [design-aiagents-acp.md](design-aiagents-acp.md)
- [p7-tui-bot-orchestrator.md](../../impl-plans/completed/p7-tui-bot-orchestrator.md)
