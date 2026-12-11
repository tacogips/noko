# Phase 7 TUI Bot Execution Mode & ACP Delegating Orchestrator Implementation Plan

**Status**: Planning (Phase 7 `IMPL-07` extension waves, alongside `p7-bot-drone-orchestration.md` `BD8` and before `IMPL-09`)
**Design Reference**: [design-tui-bot-orchestrator.md](../../design-docs/specs/design-tui-bot-orchestrator.md), [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md), [design-aiagents-acp.md](../../design-docs/specs/design-aiagents-acp.md), [decisions.md](../../design-docs/specs/decisions.md) (`D18`, `D20`, `D24`, `D25`, `D26`, `D27`, `D28`)
**Created**: 2026-12-02
**Last Updated**: 2026-12-02

---

## Design Document Reference

**Source**: `design-docs/specs/design-tui-bot-orchestrator.md` (§§1–5)

### Summary
Implement **`noko tui`** (`crates/tui/noko-tui`, `ratatui` + `crossterm`, `unsafe_code = "forbid"`), giving operators full terminal parity with the in-scope `noko-app` GUI in an Orca/`herdr`-style multi-pane workspace backed by `noko-app-core` (`ExecutionMode::Serve`), plus a **T3 Code-style ACP delegating orchestrator** with cross-harness native session reuse and redacted delta context handoff.

### Scope
**Included**: `crates/tui/noko-tui`, `noko tui` CLI subcommand wiring in `bins/noko`, ACP cross-harness session registry & delta handoff coordinator in `noko-orchestrator`.
**Excluded**: GPUI desktop rendering (separate project), legacy `noko-ask` or `rp1.` pairing (`D25`), direct Layer 3 `crates/plugins/*` coupling (`D20`).

---

## Tasks and Dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|----|-------------|------------|----------------|--------|
| TUI1 | `noko-tui` crate scaffold (`unsafe_code = "forbid"`), `ratatui`/`crossterm` event loop, bounded `HostCommand`/`HostEvent` bridge to `noko-app-core` (`EmbeddedServe` / `LocalDaemon` / `RemoteServe`) | `noko-app-core`, `p7-bot-drone-orchestration` BD4 | Yes | NOT_STARTED |
| TUI2 | Orca/`herdr`-style 4-region shell: Top Status Bar, collapsible `Bot -> Topic -> Drone` rail, `Ctrl+K` Command Palette, zero-LLM deterministic control bar (`/answer`, `/approve`, `/cancel`, `/handover`) | TUI1 | No | NOT_STARTED |
| TUI3 | Views 1–3: `BotChat` (single per-instance Bot `D30` + inline `DroneOutputRef` cards for execution & research Drones), `DroneInspector` (DAG, redacted tail, `D18` watchdog & guarded manual controls, `D27` monitor status), `NeedsYouQueue` (single-resolution cards) | TUI2, BD2, BD5 | Yes | NOT_STARTED |
| TUI4 | Views 4–8: `Workflows`, `TasksKnowledge` (`monja`/`kaiba` + search), `Plugins` (`herdr`-style `D20`/`D23`/`D24`), `AgentsMesh` (ACP harnesses & Tailcat quota bars), `Settings` | TUI2, `p7-tasks-knowledge-stores`, `p7-tailcat-mesh-delegation` | Yes | NOT_STARTED |
| TUI5 | T3-style ACP cross-harness delegator & delta context handoff coordinator (`HarnessSessionBinding`, single-writer turn fence, live delta resume, expired fresh-session fallback, `noko-redact` enforcement, monotonic `D24` ceiling) | `noko-acp`, `noko-ai-agents`, BD4 | Yes | NOT_STARTED |
| TUI6 | `bins/noko` `noko tui` subcommand wiring & end-to-end TUI + ACP handoff integration tests | TUI3, TUI4, TUI5 | No | NOT_STARTED |

---

## Modules and Public Interfaces

```text
crates/tui/noko-tui/src/{lib,app,bridge,layout,palette,views/{mod,bot_chat,drone_inspector,needs_you,workflows,tasks_knowledge,plugins,agents_mesh,settings}}.rs
crates/services/noko-orchestrator/src/acp_handoff.rs
```

### Key Contracts

```rust
pub enum TuiBackendMode {
    EmbeddedServe,
    LocalDaemon { socket_path: PathBuf },
    RemoteServe { endpoint: Url },
}

pub enum TuiView {
    BotChat,
    DroneInspector,
    NeedsYouQueue,
    Workflows,
    TasksKnowledge,
    Plugins,
    AgentsMesh,
    Settings,
}

pub struct HarnessSessionBinding {
    pub harness_id: HarnessId,
    pub acp_session_id: AcpSessionId,
    pub synced_through_turn: u64,
    pub session_alive: bool,
}

pub enum HarnessHandoffPlan {
    ReuseAlreadySynced { acp_session_id: AcpSessionId },
    ResumeNativeDelta { acp_session_id: AcpSessionId, from_turn_exclusive: u64, to_turn_inclusive: u64 },
    FreshSessionWithSummary { new_session_id: AcpSessionId, redacted_summary: RedactedText },
}
```

**Invariants**:
- `noko tui` always resolves to `ExecutionMode::Serve` (never `DirectRun`), preserving `D27` supervision semantics.
- Zero blocking I/O on the TUI render thread; urgent control commands execute on the zero-LLM deterministic control plane even while `llm_busy == true`.
- `NeedsYouQueue` cards enforce atomic at-most-once resolution; manual `D18` recovery commands remain runner-authoritative.
- ACP harness switching enforces single-writer turn fencing, mandatory `noko-redact` sanitization, `DroneOutputRef` isolation, and monotonic `D24` sandbox ceilings.

---

## Completion Criteria

- [ ] `crates/tui/noko-tui` compiles under `unsafe_code = "forbid"` with zero `std::env` usage and zero Layer 3 plugin crate dependencies.
- [ ] All 8 GUI-parity views operate via keyboard navigation and bounded async event streams.
- [ ] Unit/integration tests verify zero-LLM control bypass while LLM busy, single-resolution escalation cards, live ACP delta resume, expired-session fallback, unredacted handoff rejection, and monotonic `D24` policy intersection.
- [ ] Lean 4 model `Services/TuiBotOrchestrator.lean` invariants compile cleanly under `mise run formal:verify` and match runtime transitions.

## Related Plans

- **Depends On**: `p7-bot-drone-orchestration.md`, `p7-tasks-knowledge-stores.md`, `p7-tailcat-mesh-delegation.md`
- **Next**: `p9-lean-oracle-differential-tests.md`
