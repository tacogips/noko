# Wave 8 Child Plan: Phase 8 Plans for GPUI Shell, Navigation & Workflow/Watchdog Views

**Plan ID**: `wave8-p8-plans-shell-watchdog`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Depends On**: None
**Design References**: `design-docs/specs/design-gpui-desktop.md` (§1–§4.6, §6–§8), `design-docs/specs/design-verification-cutover.md` (§2.2.2, §2.6), `design-docs/specs/decisions.md` (D14, D17, D18, D19, D20, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, portable, idiomatic Rust Phase 8 implementation plan documents for the native GPUI desktop application (`crates/desktop/noko-desktop` and `bins/noko-app`) replacing Wails/WebView/Tauri/AppKit per `D17`/`D19`:
1. `impl-plans/active/p8-gpui-shell-navigation.md`
2. `impl-plans/active/p8-gpui-workflow-watchdog-views.md`

Both plans must capture every architectural invariant, crate/module boundary, type/trait signature, pitfall, test matrix, and Lean 4 traceability link established in `design-docs/specs/design-gpui-desktop.md` (including all resolved Step 3 design clarifications: `ProfileName` strict single-component contract, retained `p8-app-host-web` HTTP/GraphQL ownership vs replaced Wails `DesktopHandler()`, qualified `DesktopRoute` context, orthogonal `DesktopConnectionMode` vs `ActiveRemoteFilter`, owner-ready-scoped activation policy with deferred `pending_launch_route`, and runner-authoritative policy-bound `D18` manual watchdog controls).

### Reference Sources to Imitate / Trace (Read-Only)
- Plan style and conciseness: `impl-plans/active/p4-node-stall-recovery.md` and `impl-plans/active/p4-runner-core.md` (keep each plan under 400 lines; hard cap < 1,000 lines; pin signatures and data shapes only, NO full Rust function bodies).
- Accepted design specs: `design-docs/specs/design-gpui-desktop.md`, `design-docs/specs/design-verification-cutover.md`, `design-docs/specs/command.md` (§7).
- Read-only upstream references: `/Users/taco/gits/tacogips/vemna/impl-plans/active/p8-{app-host-core,app-host-web,app-instance-importer,desktop-shell,desktop-native,web-carryover}.md`, `/Users/taco/gits/tacogips/riela/web/src/routes.ts`, `/Users/taco/gits/tacogips/riela/Sources/RielaAppSupport/RielaAppProfileModels.swift`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or `crates/`, or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `impl-plans/SCHEDULE.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT reintroduce Wails, Tauri, WKWebView, WebKitGTK, stdio JSON/base64 bridges, AppKit legacy windows (`A9`/`A7`), or Kaiba readiness hooks (`A10`/`S10`).
- Write in English with zero emojis and zero private emails. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p8-gpui-shell-navigation.md`
Must specify subtasks (`S1`–`S6`), module tree under `crates/desktop/noko-desktop/` + `crates/app/noko-app-core/` + `bins/noko-app/`, exact Rust signatures/data shapes, invariants, pitfalls, test matrix, and verification commands covering:
1. **Workspace & Tokio-GPUI Async Bridge (`S1`)**:
   - `RuntimeBridge`, `HostCommand`, `HostEvent`, `HostUiError` (`ProfileConflict`, `StaleRevision`, `ChannelInsecure`, `InvalidProfileName`, etc.), bounded `mpsc::Sender<HostCommand>` (cap `256`) + `oneshot` replies, `watch`/`broadcast`/`mpsc` event streams coalesced at `16 ms`, ring-buffered viewers (`10_000` log lines, `500` bot activity events, `200` watchdog timeline entries).
   - Zero blocking I/O on GPUI main thread; every `Entity<T>` owns its `gpui::Task<()>` subscription handle so drop cancels cleanly.
   - `AppHostActor` single-owner state guarding `(active_profile: ProfileName, revision: u64)` with optimistic `(expected_profile, expected_revision)` enforcement.
2. **Two-Phase Owner Startup, Shutdown & Safe `ProfileName` Contract (`S2`)**:
   - `HostPhase` (`PhaseAInit | WaitingOwnerLock | ChannelInsecure | OwnerReady | ShuttingDown | Terminated`), `ActivationPolicy` (`Accessory | Regular`), `pending_launch_route: Option<DesktopRoute>` deferring `--open-desktop` / `--open-workflows` / `--open-worker-settings` / `--open-worker-status` until `OwnerReady`.
   - Pre-ownership `<app_root>/run` (`0700`, `O_NOFOLLOW`, owner EUID verified), socket path length check (`<= 103` macOS / `<= 107` Linux), `noko-flock` on `app.lock`, `control.sock` (`0600`, `LOCAL_PEERCRED`/`SO_PEERCRED`, operator-only `<app_root>/operator/control.secret`) separated from `plugin-api.sock` (`D20`).
   - Ordered 6-step shutdown (`OwnerReady -> ShuttingDown -> Terminated`) where `openWindow`/`hideWindow` are strict no-ops outside `OwnerReady`; second explicit `Quit` forces immediate exit.
   - Canonical single-component `noko-app-core::ProfileName`: `parse_strict` (ASCII `1..=64`, `[A-Za-z0-9._-]`, alphanumeric first & last byte; allows `"team.a"`, rejects `""`, `"."`, `".."`, `"/"`, `"\\"`, NUL, leading/trailing punctuation); CRUD (`createProfile`, `switchProfile`, `removeProfile`) and `expected_profile` use `parse_strict` with zero silent fallback to `"default"`; `resolve_launch_or_stored` (`--profile`, `active-profile.json`) rejects `/`, `\`, NUL upfront then trims whitespace and edge `[._-]` before `"default"` fallback; all profile directories opened via `noko-fsafe::Root::open_dir`.
3. **Retained `p8-app-host-web` HTTP/GraphQL Host & `p8-app-instance-importer` Ownership (`S3`)**:
   - Explicitly port retained `noko-app-core::host_web` + `noko-server` responsibilities: optional loopback HTTP listener (`127.0.0.1:19091`, `ServerController`, `ServerState`, `RestartRequired`), browser `Host`/`Origin`/constant-time `X-Noko-CSRF`/`X-Noko-Profile`/`409 stale_revision`/`profile_conflict`, machine-client API-key GraphQL (skipping `X-Noko-Profile`, enforcing `read|operate|admin` scopes + `touch` + 25s long-held `botActivity`/`askActivity`), synchronous `AssistantConfiguration` from bot store catalog + executor chain, disjoint `/api/v1` app-host routes (NOT mounting `/api/v1/pairing/redeem` or local API-key management on loopback TCP). Explicitly exclude replaced Wails `DesktopHandler()` WebView asset server and deleted workflow-chat generation routes.
   - Include `p8-app-instance-importer` managed workflow/package importers and GitHub source materializer (with Kaiba `A10` readiness gate removed), and enforce `design-docs/specs/design-gpui-desktop.md` §8 `C-P8-02`: clean default-profile initialization offering optional `D12`/`D14`/`D20`-compliant starter templates (`noko/*` workflow IDs, `NOKO_*` env names, zero `"gateway"` prose) ONLY when the operator explicitly requests onboarding starters (never unconditionally preinstalling legacy `riela-app` / `gmail-gateway-*` bootstrap packages).
4. **Native Tray Menu (`MenuController`), Window Fit (`fit_window`), Qualified `DesktopRoute` & `WorkspaceShell` (`S4`)**:
   - `MenuController` deferred rebuild while `menu_open == true`, warning rows capped at `3` + `overflow_count`.
   - Pure integer `fit_axis` / `fit_window` clamping strictly inside monitor work area (`1480x920` default, `320x240` min) while preserving already-contained windows.
   - Full qualified `DesktopRoute` (`Workflows`, `WorkflowDetail { source_id, configuration_id, tab }`, `WorkflowStudio { source_id, configuration_id }`, `Sessions`, `SessionDetail { session_id, remote, source_id, configuration_id }`, `OpsDeck`, `OpsRun { instance_id, session_id }`, `WatchdogMonitor`, `Bots`, `BotDetail { bot_id, remote }`, `TasksRoutines`, `Plugins`, `PluginDetail { plugin_id }`, `Models`, `Remotes`, `ServerLogin { endpoint }`, `Settings { tab }`), filtering `*` and `unverified` query params.
   - Orthogonal top-bar `DesktopConnectionMode` (`LocalHost` vs `DirectServer { origin, bearer_token }`) and `ActiveRemoteFilter` (`Local | Paired(RemoteName) | AllRemotes`), `Cmd/Ctrl+K` command palette, `Cmd/Ctrl+J` Ask drawer toggle, dark/light/system themes, and `bins/noko-app` CLI launch flag parser (`command.md` §7).
5. **Pitfalls, Test Matrix (`S5`) & Lean Traceability (`S6`)**:
   - Input -> expected outcome cases for: `ProfileName` (`"."`, `".."`, `"../prod"`, `"a/b"`, `"team.a"`, `""`, CRUD no-fallback vs launch trim), pre-ownership/shutdown `openWindow`/`hideWindow` blocked, `ownerReady` activation policy toggle, `MenuController` defer & warning cap (`0, 3, 5`), `fit_window` containment & idempotence, qualified route parsing (`#/runs/123?remote=team`, `#/workflows/s/configurations/c/runs/r`, `#/runs/123?remote=*`), `409` stale revision/profile conflict, loopback `host_web` CSRF/API-key/route disjointness, `C-P8-02` clean default-profile initialization (no unconditional legacy packages) and optional operator-requested starter template check (`noko/*` IDs, `NOKO_*` env names, zero `"gateway"` prose), and Lean cross-reference to `formal/NokoSpec/Desktop/GpuiStateMachine.lean`.

### Deliverable 2: `impl-plans/active/p8-gpui-workflow-watchdog-views.md`
Must specify subtasks (`W1`–`W5`), GPUI view/entity module paths under `crates/desktop/noko-desktop/src/views/`, exact Rust signatures/data shapes, invariants, pitfalls, test matrix, and verification commands covering:
1. **Workflows Catalog, DAG `WorkflowStudio` & Typed Run Launcher (`W1`)**:
   - `WorkflowsEntity`, catalog filters (`active|deactivated`, `mutable|immutable`, `project|user`), read-only/editable definitions, version history & diff/restore, live 3-boundary validation diagnostics.
   - Native GPUI `WorkflowStudio` DAG canvas (pan/zoom, topological layout, node/edge inspectors, branch condition editor, placement targets, per-node/step `StallRecoveryPolicy` overrides, Ask `draft` panel, optimistic revision guard).
   - Typed run launcher (`--variables` form + raw JSON, `--node-patch`, `--instance`, `--bot`, `--remote`, and full `D18` run-level `--stall-*` overrides).
2. **Command Deck (`OpsDeck`), Session Detail, Execution Graph & Streaming Logs (`W2`)**:
   - `SessionsEntity`, `OpsDeck` active/recent session overview, `OpsRun` detail, cycle-safe nested child-session tree (`noko-observe`), `RunTrace` waterfall, ring-buffered streaming stdout/stderr/ACP/loop-gate/SARIF viewer, operator actions (`Cancel` with reason, `Rerun from Step` + `--preserve-history`, `Resume`, `Handover`).
3. **Live Node Stall Watchdog Panel (`D18`) — Runner-Authoritative Controls (`W3`)**:
   - `WatchdogEntity`, split panel inside `SessionDetail` AND aggregated `WatchdogMonitor` route.
   - Per-step telemetry row (adapter kind, bound/unbound `backend_session_id`, `WatchdogBadge`, live threshold/grace progress bar, workspace fingerprint indicator, effective policy precedence popover `request > step > node > defaults > built-in`), recovery timeline, and `noko-redact`-redacted handover prompt preview.
   - **Strict Runner-Authoritative Manual Controls (Zero Cap Override, Matching `GpuiStateMachine.lean` & `NodeStallWatchdog.lean`)**:
     - `ManualWatchdogCommand` carries `(session_id, step_id, execution_id)` and revalidates live attempt identity and arbitration precedence (`parent_cancel > expired_supervisor_deadline > normal_completion > manual_recovery`) inside `noko-runner`.
     - `decide_manual_nudge`: requires `step_running && attempt_matches_live && !parent_cancelled && !deadline_expired && policy.enabled && policy.strategy == StallStrategy::Nudge && supports_follow_up && consecutive_nudges < max_nudges` (rejecting `max_nudges == 0`, exhausted nudges, and `StallStrategy::Rerun` with zero outbound prompt); admitted nudge shares runner `+1` `consecutive_nudges` accounting, pre-send progress baseline, grace timer, and `decide_delivery_failure_action` on failure.
     - `decide_manual_handover_restart`: requires `step_running && attempt_matches_live && !parent_cancelled && !deadline_expired && policy.enabled && handover_restarts < max_handover_restarts`; disabled and unconditionally rejected at/above cap (zero confirmation cap override); admitted restart drains active attempt, settles `FailureKind::Stalled`, charges `+1` against shared `handover_restarts` budget, and launches `SessionMode::New` with redacted handover prompt.
4. **Work Tasks, Routines, Event Sources & Daemon Instances Views (`W4`)**:
   - Work tasks table + inline `Accept`/`Reject`/`Rerun`/`Cancel` decisions & question answering; Routines 6-field cron + timezone + `OverlapPolicy` badges + enable/disable/complete; Event sources (`cron`, `file-change`, `telegram`, `discord`, `slack`, `matrix`, supervised `webhooky`) + receipt/replay viewer; Daemon instances lifecycle (`Start`/`Stop`/`Restart`/`Reload`/`Cancel`/`Enable at Launch`/`Reload Environment`) + `.env` readiness showing **key names and `set/unset` ONLY, never secret values**.
5. **Test Matrix & Lean Traceability (`W5`)**:
   - Input -> expected outcome cases for: manual nudge at `max_nudges = 0`, at `consecutive_nudges == max_nudges`, under `StallStrategy::Rerun`, with unbound session, stale `execution_id`, cancelled run, expired deadline, eligible below-cap nudge (+1 charge & delivery-failure progress reset); manual handover restart at `handover_restarts == max_handover_restarts` (rejected with zero override), eligible below-cap restart (+1 shared charge); redacted handover preview never leaking secrets; `.env` readiness masking all values; ring-buffer truncation counters; Lean cross-references to `Desktop.GpuiStateMachine` and `Core.NodeStallWatchdog`.

---

## Parallel Execution and Edit Safety Protocol
- Read the latest `design-docs/specs/design-gpui-desktop.md` and `design-docs/specs/design-verification-cutover.md` freshly before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/active/p8-gpui-shell-navigation.md`
  - `impl-plans/active/p8-gpui-workflow-watchdog-views.md`
  - `impl-plans/active/wave8-p8-plans-shell-watchdog.md`
- `sharedPaths`: `[]`, `artifactRoots`: `[]`.

---

## Verification Commands and Required Evidence

```bash
set -euo pipefail
test -s impl-plans/active/p8-gpui-shell-navigation.md
test -s impl-plans/active/p8-gpui-workflow-watchdog-views.md
for f in impl-plans/active/p8-gpui-shell-navigation.md impl-plans/active/p8-gpui-workflow-watchdog-views.md; do
  lines=$(wc -l < "$f")
  echo "$f: $lines lines"
  test "$lines" -lt 1000
done
rg -n 'ProfileName|parse_strict|host_web|C-P8-02|DesktopConnectionMode|ActiveRemoteFilter|fit_window|MenuController|pending_launch_route|GpuiStateMachine\.lean' impl-plans/active/p8-gpui-shell-navigation.md
rg -n 'decide_manual_nudge|decide_manual_handover_restart|nudgeEligible|max_nudges|handover_restarts|WorkflowStudio|WatchdogMonitor|NodeStallWatchdog\.lean|GpuiStateMachine\.lean' impl-plans/active/p8-gpui-workflow-watchdog-views.md
```
Expected evidence: both plan files exist and are non-empty, each `< 1000` lines (target `< 400` lines), and all `rg` contract checks exit `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p8-gpui-shell-navigation.md` written covering GPUI shell, Tokio `RuntimeBridge`, two-phase owner startup/shutdown, `ProfileName` strict contract, retained `host_web` + `p8-app-instance-importer`, `MenuController`, `fit_window`, qualified `DesktopRoute`, orthogonal `DesktopConnectionMode` vs `ActiveRemoteFilter`, test matrix, and Lean traceability.
- [x] `impl-plans/active/p8-gpui-workflow-watchdog-views.md` written covering Workflows/`WorkflowStudio`, `OpsDeck`/`Sessions`, policy-bound runner-authoritative `D18` Watchdog panel, Tasks/Routines/Events/Instances views, test matrix, and Lean traceability.
- [x] Verification commands pass with exit status `0` and both files under 1,000 lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Step 5 Plan Review Revision — W8-PLAN-REV-02)
**Tasks Completed**: Aligned S3 (`p8-app-instance-importer` starter bootstrap) and S5 test matrix with `design-docs/specs/design-gpui-desktop.md` §8 `C-P8-02` (clean default-profile initialization + optional operator-requested `D12`/`D14`/`D20`-compliant starter templates with `noko/*` IDs, `NOKO_*` env names, and zero `"gateway"` prose).
**Tasks In Progress**: Ready for Step 5 rereview and Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: Authored both Phase 8 plans, including lifecycle, retained host, importer, native views, runner-authoritative watchdog, test matrices and Lean traceability.
**Tasks In Progress**: Independent review and subsequent workflow finalization.
**Blockers**: None.
**Verification**: Required plan-local checks recorded under `tmp/plan-wave8-gpui-schedule-cutover/wave8-p8-plans-shell-watchdog/`.

### Session: 2026-11-28 (Step 7 Review Revisions)
**Tasks Completed**: W8-SHELL-01 corrected the optional DirectServer bearer and authentication-state seam. W8-SHELL-02 corrected qualified workflow detail fields, Instances and Logs routes, single-decoding order, and route regression matrix.
**Tasks In Progress**: Independent rereview and workflow finalization.
**Blockers**: None.
**Verification**: Final-source static checks and focused regression assertions recorded in the plan-local evidence directory.
