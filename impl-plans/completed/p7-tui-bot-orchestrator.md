# Phase 7 TUI Bot Execution Mode & ACP Delegating Orchestrator Implementation Plan

**Status**: Completed (TUI1-TUI6)
**Deferred to 1.1**: W10 Lean-to-Rust replay for `Services/TuiBotOrchestrator.lean` (D-P7-BD9-DEFER, D-OWNER-1.0-RESOLUTIONS item 2)
**Design Reference**: [design-tui-bot-orchestrator.md](../../design-docs/specs/design-tui-bot-orchestrator.md), [design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md), [design-aiagents-acp.md](../../design-docs/specs/design-aiagents-acp.md), [decisions.md](../../design-docs/specs/decisions.md) (`D18`, `D20`, `D24`, `D25`, `D26`, `D27`, `D28`)
**Created**: 2026-12-02
**Last Updated**: 2026-12-11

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
| TUI1 | `noko-tui` crate scaffold (`unsafe_code = "forbid"`), `ratatui`/`crossterm` event loop, bounded `HostCommand`/`HostEvent` bridge to `noko-app-core` (`EmbeddedServe` / `LocalDaemon` / `RemoteServe`) | `noko-app-core`, `p7-bot-drone-orchestration` BD4 | Yes | IN_PROGRESS |
| TUI2 | Orca/`herdr`-style 4-region shell: Top Status Bar, collapsible `Bot -> Topic -> Drone` rail, `Ctrl+K` Command Palette, zero-LLM deterministic control bar (`/answer`, `/approve`, `/cancel`, `/handover`) | TUI1 | No | IN_PROGRESS |
| TUI3 | Views 1–3: `BotChat` (inline `DroneOutputRef` + `ResearchThreadRef` split portal), `DroneInspector` (DAG, redacted tail, `D18` watchdog & guarded manual controls, `D27` monitor status), `NeedsYouQueue` (single-resolution cards) | TUI2, BD2, BD5 | Yes | IN_PROGRESS |
| TUI4 | Views 4–8: `Workflows`, `TasksKnowledge` (`monja`/`kaiba` + search), `Plugins` (`herdr`-style `D20`/`D23`/`D24`), `AgentsMesh` (ACP harnesses & Tailcat quota bars), `Settings` | TUI2, `p7-tasks-knowledge-stores`, `p7-tailcat-mesh-delegation` | Yes | IN_PROGRESS |
| TUI5 | T3-style ACP cross-harness delegator & delta context handoff coordinator (`HarnessSessionBinding`, single-writer turn fence, live delta resume, expired fresh-session fallback, `noko-redact` enforcement, monotonic `D24` ceiling) | `noko-acp`, `noko-ai-agents`, BD4 | Yes | IN_PROGRESS |
| TUI6 | `bins/noko` `noko tui` subcommand wiring & end-to-end TUI + ACP handoff integration tests | TUI3, TUI4, TUI5 | No | IN_PROGRESS |

---

## Modules and Public Interfaces

```text
crates/tui/noko-tui/src/{lib,app,bridge,layout,palette,views/{mod,bot_chat,drone_inspector,needs_you,workflows,tasks_knowledge,plugins,agents_mesh,settings}}.rs
crates/services/noko-orchestrator/src/acp_handoff.rs
```

### Key Contracts

TUI2 currently represents destinations with the `VIEWS` string array and keeps
layout and palette logic in `render.rs` and `shell.rs`, respectively. `TuiView`
and the separate `layout.rs` and `palette.rs` modules below remain planned
interfaces for the subsequent view implementation, not current APIs.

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

- [x] `crates/tui/noko-tui` compiles under `unsafe_code = "forbid"` with zero `std::env` usage and zero Layer 3 plugin crate dependencies. (evidence: crates/tui/noko-tui/Cargo.toml `[lints] workspace = true` with root `unsafe_code = "forbid"`; grep finds no `std::env` in src; `cargo tree -p noko-tui -e normal` lists no crate under crates/plugins; strict clippy and archtest pass, impl-plans/records/p7-decisions.md:1763 D-FINAL-HEAD-GATES)
- [x] All 8 GUI-parity views operate via keyboard navigation and bounded async event streams. (evidence: 8 view modules in crates/tui/noko-tui/src/views/; keys 1-8 select views at src/shell.rs:285 and :386; input stream is `mpsc::sync_channel(256)` at src/app.rs:284; tests src/app_tests.rs `navigation_renders_injected_host_snapshots`, `navigation_renders_workflow_and_plugin_snapshots`, tests/scaffold.rs `deterministic_controls_and_palette_are_keyboard_driven`, src/app_tests.rs `uuid_cancel_reaches_bounded_host_queue`)
- [x] Unit/integration tests verify zero-LLM control bypass while LLM busy, single-resolution escalation cards, live ACP delta resume, expired-session fallback, unredacted handoff rejection, and monotonic `D24` policy intersection. (evidence: noko-tui tests/busy_turn_control.rs `running_app_delivers_control_while_agent_turn_is_busy`; tests/tui3_views.rs `needs_you_attempt_fence_is_atomic_and_backpressure_allows_retry`; src/delegator/tests.rs `six_mock_harnesses_reuse_exact_delta_and_expire` (ResumeNativeDelta then FreshSessionWithSummary after expire), `unsafe_redaction_and_drone_references_are_isolated` (RedactionFailed), `fencing_failures_and_monotonic_caps` (effective caps == host.intersect(topic)); tests/running_acp_handoff.rs `running_app_and_mock_host_can_handoff_drone_reference_over_acp`; workspace nextest 8827/8827 on final HEAD 4931d43, impl-plans/records/p7-decisions.md:1772 D-FINAL-HEAD-NEXTEST)
- [ ] Lean 4 model `Services/TuiBotOrchestrator.lean` invariants compile cleanly under `mise run formal:verify` and match runtime transitions. (deferred to 1.1: D-P7-BD9-DEFER / D-OWNER-1.0-RESOLUTIONS item 2 (impl-plans/records/p7-decisions.md:956, :1013); the model compiles with zero `sorry` (lake build EXIT 0, target/IMPL-07/evidence/FINAL-HEAD/lake.log) and `switchHarness` matches the delegator (P7-TUI5 acceptance, impl-plans/records/p7-decisions.md:853), but dispatchTuiCommand, isUrgentControlCommand, resolveExecutionMode, submitTuiCardResolution, switchHarness and upsertBinding are `pendingW10Replay` residuals in formal/Oracle/Exclusions.lean citing that deferral)

## Related Plans

- **Depends On**: `p7-bot-drone-orchestration.md`, `p7-tasks-knowledge-stores.md`, `p7-tailcat-mesh-delegation.md`
- **Next**: `p9-lean-oracle-differential-tests.md`

## Progress Log

### Session: 2026-12-05
**Tasks In Progress**: TUI1. Added terminal scaffold and bounded app-core bridge with TestBackend tests. Concrete embedded, local daemon, and remote transports remain to be integrated with serve host APIs. Verification evidence is under `target/IMPL-07/evidence/P7-TUI1/`.

**Review repair**: Added injectable input to exercise the production event loop, tested complete connected/disconnected rendering, quit, refresh, input failure and stream closure, and report refresh backpressure. TUI1 remains in progress pending host transports.

### Session: 2026-12-06
**Tasks In Progress**: TUI2. Added the four-region shell, keyboard navigation, typed deterministic control submission, and input/output shutdown safeguards. The control consumer is injectable but is not wired to the host: the current app-core bridge only supports refresh. Live host dispatch and the zero-LLM execution contract remain outstanding. Verification evidence is under `target/IMPL-07/evidence/P7-TUI2/`.

**Review repair**: Exercised the production input loop under backpressure and quit, and verified that a blocked terminal draw does not prevent shutdown. Added a bounded output-worker wait, navigation clamping, status context, and 80-column screen snapshots. Locked offline nextest and strict clippy pass; host control dispatch remains outstanding.

### Session: 2026-12-06 (TUI3)
**Tasks In Progress**: Added snapshot-based BotChat, DroneInspector and NeedsYouQueue view components with synthetic TestBackend coverage. Host snapshot delivery, shell navigation and keyboard actions, trusted redaction, live countdowns, and host-authoritative cross-client resolution remain to be integrated. The local queue fence does not substitute for host enforcement. Verification evidence is under `target/IMPL-07/evidence/P7-TUI3/`.

### Session: 2026-12-06 (TUI4)
**Tasks In Progress**: Added snapshot renderers and bounded action requests for Workflows, TasksKnowledge, Plugins, AgentsMesh, and Settings, with synthetic TestBackend tests. Shell rendering, keyboard input, host snapshot delivery and dispatch, and host-authoritative policy enforcement remain outstanding; these components alone do not provide operational views. Verification evidence is under `target/IMPL-07/evidence/P7-TUI4/`.

**Review repair**: Grouped tasks in Kanban status order and rendered parent-child hierarchy with safe handling of orphaned and cyclic links. Expanded synthetic coverage for workflow and plugin filters, missing notes, kill-switch backpressure, and action requests. TUI4 remains in progress pending host integration and policy enforcement.

### Session: 2026-12-06 (TUI5)
**Tasks In Progress**: Added a handoff coordinator with fenced turns, redacted typed canonical input, live delta and fresh-session transitions, capability narrowing, mock harnesses, and an ACP v1 adapter for pre-negotiated sandboxed clients. Drone inspector tails now require scrubbed text. Host-owned thread, sandbox attestation, serve lifecycle and ACP v2 integration remain outstanding; package verification evidence is under `target/IMPL-07/evidence/P7-TUI5/`.

**Review repair**: Calculate each target's effective capabilities from the host/topic ceiling and target policy, allowing restoration within the ceiling. Added regression coverage for restoration, host/topic clamping, empty reuse, and fresh session allocation. TUI5 remains in progress pending integration.

### Session: 2026-12-06 (TUI6)
**Tasks In Progress**: Added CLI help and mode validation with an explicit unavailable transport error; shell control fixes and injectable snapshot rendering for views 1–3; bounded plugin output, workflow diff rendering, and delegator cancellation, redaction and failed-session tracking. These are partial: actual serve transports, production host snapshots and dispatch, host-enforced policies, remaining views and end-to-end coverage are still required. Drone content provenance also remains unenforced. Verification evidence is under `target/IMPL-07/evidence/P7-TUI6/`.

**TUI6 review repair (2026-12-06)**: Preserved the selected CLI backend mode, added loopback validation cases, exposed an authenticated drone-store snapshot operation, added inspector action guards and discovery deadlines/details, and tested ACP reference forwarding. TUI6 remains in progress: the CLI does not launch a TUI, transports and host control/snapshot integration are incomplete, typed domain fields and host policy enforcement remain incomplete, and D26 provenance and W10 end-to-end coverage remain outstanding. Verification results are recorded under `target/IMPL-07/evidence/P7-TUI6/`.

**TUI6 second review repair (2026-12-06)**: Added an authenticated local-socket probe and terminal startup with an explicit unavailable-snapshots/control notice; embedded and remote modes remain unavailable. Added queue poison, countdown, and control-channel tests, and corrected command inventory and isolated serve-test setup. Host data and control integration, policy enforcement, typed fields, provenance isolation and end-to-end tests remain incomplete. Verification evidence is under `target/IMPL-07/evidence/P7-TUI6/`; TUI6 remains in progress.

**TUI6 third review repair (2026-12-06)**: Added embedded serve startup and authenticated local drone snapshot refresh, expanded shell view rendering and scrolling, a shared nonblocking submission helper, bounded plugin search pages, and a late-secret truncation test. TUI6 remains in progress: remote transport, full live snapshots and control dispatch, host-authoritative policies, typed fields, provenance enforcement, and the requested end-to-end coverage remain outstanding. The surface catalog entry is pending with its concurrently edited owning slice. Verification evidence is under `target/IMPL-07/evidence/P7-TUI6/`.

**TUI6 fourth review repair (2026-12-06)**: Added typed task and connection fields, a sandbox ceiling representation, plugin search and paging controls, a restricted canonical text constructor, URL userinfo validation, and a UUID drone cancellation path through the authenticated local host control service. TUI6 remains in progress: the production host must supply canonical text; remote transport, the other deterministic controls, live snapshots, policy enforcement, and the TUI/ACP and W10 end-to-end paths remain outstanding. The planned sandbox policy type still needs a dedicated implementation. Verification evidence is under `target/IMPL-07/evidence/P7-TUI6/`.

**TUI6 fifth review repair (2026-12-06)**: Added a dedicated sandbox binary policy type, authenticated host HTTP control route, and answer/approval dispatch through embedded and socket workers. TUI6 remains in progress: remote client transport, remaining controls and snapshots, host policy enforcement, canonical producer, and end-to-end coverage remain outstanding. Verification evidence is under `target/IMPL-07/evidence/P7-TUI6/`.

**TUI6 sixth review repair (2026-12-06)**: Added an authenticated remote transport and mock-host coverage, task snapshot polling, host plugin request dispatch for supported lifecycle operations, and HTTP unknown-operation validation. TUI6 remains in progress: workflow/plugin/settings snapshots, complete control and policy enforcement, the host canonical-thread producer, and the TUI/ACP and W10 end-to-end checks remain outstanding. Cargo.lock was regenerated offline and includes concurrent workspace resolver changes requiring review. Verification results are recorded under `target/IMPL-07/evidence/P7-TUI6/`.

**TUI6 seventh review repair (2026-12-06)**: Preserved remote URL path prefixes and added a mock-host test for both forms of the base URL. Added a running-app test showing UI control reaches a synthetic host while a simulated turn remains in flight; production control bypass is still unproven. TUI6 remains in progress: full host controls, policy enforcement, live snapshots and task metadata, production canonical-thread/ACP handoff, and W10 end-to-end coverage remain outstanding. Production BD9 wiring is assigned to P7-BD9-WIRE-R by the architect decision. Verification evidence is recorded under `target/IMPL-07/evidence/P7-TUI6/`.

**TUI6 eighth review repair (2026-12-06)**: Added partial workflow catalog snapshots and a read-only monitor authority snapshot using the running serve's configured session store. The embedded bridge and transport regression tests passed in `monitor-focused-final2.log`. TUI6 remains in progress: project workflow coverage and diffs, plugin and settings snapshots, task metadata, monitor rendering and intervention, production control and policy enforcement, ACP handoff and provenance, and the busy-turn and BD8 end-to-end checks remain outstanding. BD9 remains assigned to P7-BD9-WIRE-R.

**Eighth repair verification**: Locked offline nextest ran 940 tests, with 938 passing and the two surface-catalog tests failing (`repair9-final2-nextest.log`, exit 100). Strict Clippy and formatting passed (`repair9-final2-clippy.log`, `repair9-final2-fmt.log`, exit 0); isolated-HOME help passed (`repair9-help.log`, exit 0). The later edit after help was test-only.

**Verification**: The locked offline nextest run completed with 934 passed, two surface-catalog failures, and seven skipped (`repair7-nextest-fixed.log`, exit 100). Strict Clippy and isolated-HOME help passed (`repair7-clippy.log`, `repair7-help.log`, exit 0). A running-app mock ACP test passes but invokes handoff directly from a mock host; production handoff wiring and the W10 bridge check remain incomplete.

**TUI6 ninth review repair (2026-12-06)**: Corrected workflow catalog lookup to use the serve project root and added project-scope coverage; retained and rendered monitor snapshots; added embedded-host cancellation coverage while a simulated model future is blocked. TUI6 remains in progress: the simulated future does not exercise the production ACP path; monitor intervention, workflow diffs, task metadata and plugin/settings snapshots, remaining controls and host policy enforcement, canonical-thread provenance and production ACP handoff, and BD8 end-to-end coverage remain incomplete. BD9 production wiring remains assigned to P7-BD9-WIRE-R. Verification evidence is recorded under `target/IMPL-07/evidence/P7-TUI6/`.

### Session: 2026-12-06 (TUI6 R2)
**Status**: TUI1–TUI6 remain in progress. R1 delivered host control and monitor paths, task metadata, and transport snapshots; R2 addresses workflow diffs, host policy, handoff, and remaining snapshot and transport follow-ups. Acceptance depends on the production handoff, host authority, and the required verification gates. BD9 production wiring remains assigned separately.

**R2 implementation note**: Added host workflow history diffs and rendering, stale snapshot retention, profile selection through the host, and task-approval zone input. D26 production handoff and canonical-thread provenance, plugin installation/pinned execution and sandbox enforcement, monitor interval authority, and host-supplied approval zones remain incomplete. The required tests and gates must pass before any task is marked complete.

**R2 verification**: `repair7-nextest.log` records 463 passing TUI, app-core, orchestrator and plugin tests. `repair9-nextest-noko.log` records 30 passing focused host tests; `repair9-fmt.log` and `repair9-clippy.log` record passing formatting and strict Clippy checks. These results predate subsequent changes and do not close the unresolved production integration work.

**R2 package rerun**: The orchestrator/plugin run passed 356 of 357 tests; one orchestrator timeout passed on an isolated retry. The full run therefore remains failed. See `nextest-orchestrator-plugin-final.log` and `nextest-orchestrator-retry.log` in the R2 evidence directory.

**R2 review repair**: Corrected the host settings profile key and added transport-to-App rendering coverage. Workflow selection now chooses the corresponding host diff. Added a persistent, monotonically narrowing plugin policy authority, but it is not connected to host dispatch or launch. D26 production handoff, plugin installation and pinned execution under enforced policy, and live monitor interval changes remain incomplete. TUI1–TUI6 remain in progress.

**R2 subsequent review repair**: Reconciled TUI handoff output references with the host UUID type. Production ACP client ownership and the canonical-thread handoff remain incomplete. Plugin installation, pinned execution, and sandbox ceiling changes remain fail-closed because the launcher does not yet enforce the persisted policy. Monitor intervals are configured per workflow session and require lifecycle integration. TUI1–TUI6 remain in progress; final verification results are recorded in the R2 evidence directory.

**R2 latest review repair (2026-12-06)**: The policy authority now rejects attempted widening rather than silently intersecting it. Host sandbox changes remain fail-closed because plugin execution does not enforce the ceiling. Production ACP handoff remains incomplete: serve does not own a sandbox-attested ACP client. Monitor intervals remain per-session and captured by running monitors; a host-wide live setting requires lifecycle integration. TUI1–TUI6 remain in progress pending these integrations and verification.

**R2 monitor follow-up (2026-12-06)**: Host settings now persist a validated monitor interval override, report it in the settings snapshot, and use it for subsequently attached or resumed monitors. Existing running monitors retain their captured interval until reattachment. D26 production handoff, plugin installation and pinned execution, sandbox-ceiling enforcement, and host-populated approval zones remain incomplete. TUI1–TUI6 remain in progress pending production integration and final verification.

**R2 further review repair (2026-12-06)**: A host-side producer reads canonical turns from the durable research store and represents drone turns as opaque output references. The TUI delegator can consume this producer, but production dispatch, serve-owned ACP registration, and a real host handoff remain incomplete. Sandbox ceiling updates, installation, and pinned execution remain fail-closed: existing plugin launch paths do not enforce the persisted ceiling. Monitor discovery and resume now fall back to the per-instance interval if the override cannot be read. TUI1–TUI6 remain in progress; verification is recorded in the R2 evidence directory.

**R2 plugin dispatch follow-up (2026-12-06)**: Install and pinned execution return distinct typed internal fail-closed reasons through production dispatch; the verified source resolver and policy-enforced launcher remain missing. This does not close the plugin authority blocker.

**R2 handoff request follow-up (2026-12-06)**: The TUI can send a thread reference and target over socket and HTTP, and the host rejects the request until a confined ACP client is registered. Connecting the host producer, redactor, and serve-owned confined client and testing a successful production handoff remain outstanding. Plugin execution and sandbox updates remain fail-closed pending synchronized launch enforcement. TUI1–TUI6 remain in progress.

**R2 handoff verification**: `repair10-fmt.log` and `repair10-clippy.log` passed; `repair10-nextest-serial.log` passed 464 tests and `repair10-nextest-noko.log` passed 31 tests. The initial parallel `repair10-nextest.log` failed with launcher timeouts; the same tests passed in the serial run. All logs are under `target/IMPL-07/evidence/P7-TUI6-R2/`.

**R2 additional review repair (2026-12-06)**: Added a lock-held plugin admission permit and a launcher admission hook, plus canonical-thread provenance rejection coverage. These are integration foundations: the production launcher and dispatcher do not yet use the authority, and the serve-owned confined ACP handoff remains unwired. Install, pinned execution and ceiling changes remain fail-closed. TUI1–TUI6 remain in progress; running monitors retain their interval until reattachment. Final verification for this repair is recorded in the R2 evidence directory.

**R2 additional repair verification**: `repair11-fmt.log` and `repair11-clippy.log` passed, and `repair11-nextest.log` passed 465 tests. The focused host and canonical-thread run could not start because locked Cargo metadata required a lockfile update (`repair11-nextest-noko.log` and `repair11-nextest-noko-retry.log`, exit 102); concurrent manifest changes were preserved.

**R2 current review (2026-12-06)**: TUI1–TUI6 remain in progress. The plugin launcher has an admission hook, but production launch paths do not consistently supply it and plugin manifests do not define an authoritative binary tier; ceiling changes remain fail-closed until enforcement is end-to-end. Serve-owned confined ACP registration and a successful production handoff remain outstanding. Offline Cargo metadata refreshed the lockfile and locked metadata now succeeds; final checks must cover the resulting workspace state.

**R2 further review repair (2026-12-06)**: TUI dispatch and its HTTP caller are asynchronous. The TUI plugin dispatcher persists narrowing ceiling changes and routes pinned requests through an authorized launcher; absent a verified binary trust source, binaries are conservatively classified as Admin under the Read host tier, so pinned execution remains unavailable. Installation still rejects without a verified source, and other plugin launch paths do not yet enforce this authority. D26 still requires a lifecycle-owned confined ACP adapter and production handoff test. Monitor overrides apply when monitors attach or resume, not live. TUI1–TUI6 remain in progress pending these integrations, transport policy tests, and final gates.

**R2 further repair verification**: `repair13-fmt.log` and `repair13-clippy.log` passed (exit 0); `repair13-nextest.log` passed 465 four-package tests and `repair13-nextest-noko.log` passed 32 focused host tests (exit 0). Evidence is under `target/IMPL-07/evidence/P7-TUI6-R2/`; these gates do not resolve the remaining integration work above.

### Session: 2026-12-06 (TUI6 R3)
**Status**: TUI1–TUI6 remain IN_PROGRESS. Added a preliminary ACP registry and typed no-session rejection, local-path install routing, and production socket/HTTP-handler rendering tests. The registry is not connected to the confined executor or dispatcher and does not preserve delegator state. Catalog installation, record-bound digest and trust enforcement across every launch path, host approval-zone fallback, live monitor interval changes, and production transport policy tests remain incomplete. The HTTP rendering test invokes the authenticated handler directly rather than a live HTTP server. Final verification and the lifecycle hookup required by the owning slice are recorded under `target/IMPL-07/evidence/P7-TUI6-R3/`.

**R3 verification**: Final serialized locked offline nextest passed 1,336 tests with 7 skipped; package format and strict clippy checks passed. Complete command/output/exit logs are `final3-fmt.log`, `final3-clippy.log`, and `final3-nextest.log` under `target/IMPL-07/evidence/P7-TUI6-R3/`. An earlier parallel test run failed two plugin timeout tests. These checks do not resolve the integration gaps above.

**R3 review repair (2026-12-06)**: TUI1–TUI6 remain IN_PROGRESS. Added injectable host handoff dispatch, persistent session delegators with thread binding and deregistration cancellation, registry executable digests and trust metadata, TUI digest verification, conservative CLI policy admission, and socket/HTTP request-payload coverage. Lifecycle and confined executor hookup, successful ACP delivery coverage, catalog-source installation, authenticated tier provenance and full launch-path enforcement remain outstanding. Existing monitors do not refresh their captured interval, and approval-zone fallback still requires the owning host projection. The earlier parallel plugin timeout failures have not been diagnosed; the earlier serialized run passed. Current verification is recorded separately in the R3 evidence directory.

**R3 review repair verification**: Package formatting and strict clippy passed, and locked offline serialized nextest passed 1,341 tests with 7 skipped. Complete command and exit logs are `repair-final4-fmt.log`, `repair-final4-clippy.log`, and `repair-final4-nextest.log` under `target/IMPL-07/evidence/P7-TUI6-R3/`. These checks do not close the integration gaps above.

**R3 second review repair (2026-12-06)**: TUI1–TUI6 remain IN_PROGRESS. Added a dispatcher-level redacted handoff test, conservative plugin record tiers, shared CLI/TUI pinned launch policy, and owner-key-gated catalog installation with digest checks. Production ACP registration and lifecycle wiring remain pending across the executor and serve ownership boundary described in the R3 handoff evidence. Workflow-node, standalone serve, and GraphQL plugin launch policy enforcement remain pending with their owners. Approval-zone fallback and live monitor interval changes remain pending. Final verification for this repair is recorded in the R3 evidence directory.

**R3 second review repair verification**: Package formatting and strict Clippy passed (exit 0); locked offline serialized nextest passed 1,345 tests with 7 skipped (exit 0). Complete command and exit logs are `final-repair9-fmt.log`, `final-repair9-clippy.log`, and `final-repair9-nextest.log` under `target/IMPL-07/evidence/P7-TUI6-R3/`. The isolated build directory was removed. These checks do not close the production integration gaps above.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled every unchecked criterion. Code is identical to final HEAD 4931d43 (workspace nextest 8827/8827, D-FINAL-HEAD-NEXTEST; fmt, clippy, archtest, lake build EXIT 0, D-FINAL-HEAD-GATES). The earlier IN_PROGRESS session notes were superseded by P7-TUI6-R1/R2/R3, P7-BD9-H4 (D26 handoff registration) and P11-FX-AREAS-A.

- DONE (3): crate lint/env/dependency criterion; 8 keyboard-navigable views with bounded streams; control bypass, single-resolution card, ACP delta resume, expiry fallback, redaction rejection and D24 intersection tests.
- DEFERRED to 1.1 (1): Lean runtime-transition replay (W10 `pendingW10Replay` residuals).
- SUPERSEDED: 0. OPEN: 0.
