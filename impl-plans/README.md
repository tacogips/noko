# Implementation Plans

This directory contains implementation plans that translate design documents into actionable implementation specifications.

## Purpose

Implementation plans bridge design documents (what to build) and actual code (how to build). They provide:
- Clear deliverables without code
- Trait and function specifications
- Dependency mapping for concurrent execution
- Progress tracking across sessions

## Directory Structure

```
impl-plans/
├── README.md              # This file
├── SCHEDULE.md            # Master Rust implementation schedule (GATE-0 + IMPL-00..IMPL-10)
├── active/                # Currently active implementation plans
│   └── <feature>.md       # One file per feature being implemented
├── completed/             # Completed implementation plans (archive)
│   └── <feature>.md       # Completed plans for reference
└── templates/             # Plan templates
    └── plan-template.md   # Standard plan template
```

## File Size Limits

**IMPORTANT**: Implementation plan files must stay under 400 lines to prevent OOM errors.

| Metric | Limit |
|--------|-------|
| Line count | MAX 1000 lines |
| Modules per plan | MAX 8 modules |
| Tasks per plan | MAX 10 tasks |

Large features are split into multiple related plans with cross-references.

## Active Plans

| Plan | Status | Design Reference | Last Updated |
|------|--------|------------------|--------------|
| [p6-closeout-ledger.md](active/p6-closeout-ledger.md) | In Progress | `design-docs/specs/design-verification-cutover.md`, D25 | 2026-12-02 |
| [p6-server-http-graphql.md](active/p6-server-http-graphql.md) | In Progress: recovery integration | Phase 6 closeout ledger | 2026-12-02 |
| [p6-sandbox-publicweb.md](active/p6-sandbox-publicweb.md) | In Progress: browser lifecycle evidence | Phase 6 closeout ledger | 2026-12-02 |
| [p6-plugin-host-catalog.md](active/p6-plugin-host-catalog.md) | In Progress: owner adjudication | Phase 6 closeout ledger | 2026-12-02 |
| [p6-media-http-tts.md](active/p6-media-http-tts.md) | Completed for Phase 6; deferred items in ledger | Phase 6 closeout ledger | 2026-12-02 |
| [p6-acp-agents-typed-providers.md](active/p6-acp-agents-typed-providers.md) | Completed for Phase 6; deferred items in ledger | Phase 6 closeout ledger | 2026-12-02 |
| [w1-lean-fsafe-flock.md](active/w1-lean-fsafe-flock.md) | Ready (Wave 1 Lean 4 Executable) | `design-docs/specs/design-lean-verification.md` (#4.1, #4.4) | 2026-11-28 |
| [w1-lean-httpx-retry.md](active/w1-lean-httpx-retry.md) | Ready (Wave 1 Lean 4 Executable) | `design-docs/specs/design-lean-verification.md` (#4.2, #4.3) | 2026-11-28 |
| [w1-lean-cron-routine.md](active/w1-lean-cron-routine.md) | Ready (Wave 1 Lean 4 Executable) | `design-docs/specs/design-lean-verification.md` (#4.5, #4.6) | 2026-11-28 |
| [w1-lean-cliargs.md](active/w1-lean-cliargs.md) | Ready (Wave 1 Lean 4 Executable) | `design-docs/specs/design-lean-verification.md` (#4.7) | 2026-11-28 |
| [w1-lean-foundation-hub.md](active/w1-lean-foundation-hub.md) | Ready (Wave 2 Lean 4 Executable) | `design-docs/specs/design-lean-verification.md` (#3, #4) | 2026-11-28 |
| [p0-foundation-workspace.md](active/p0-foundation-workspace.md) | In Progress (IMPL-00A child plans completed; D17/GATE-0 and Linux parity pending) | `design-docs/specs/architecture.md` (#2, #3.1, #3.8, #7.1) | 2026-11-28 |
| [p0-foundation-fs-flock.md](active/p0-foundation-fs-flock.md) | In Progress (IMPL-00A child plans completed; D17/GATE-0 and Linux parity pending) | `design-docs/specs/architecture.md` (#3.1), `design-lean-verification.md` (#4.1, #4.4) | 2026-11-28 |
| [p0-foundation-http-retry.md](active/p0-foundation-http-retry.md) | In Progress (IMPL-00A child plans completed; D17/GATE-0 and Linux parity pending) | `design-docs/specs/architecture.md` (#3.1, #5.2), `design-lean-verification.md` (#4.2, #4.3) | 2026-11-28 |
| [p0-foundation-sqlite-process.md](active/p0-foundation-sqlite-process.md) | Planning (Gated by D17 & D21) | `design-docs/specs/architecture.md` (#3.1), `dependencies.md` (#2) | 2026-11-28 |
| [p0-foundation-cron-cliargs.md](active/p0-foundation-cron-cliargs.md) | Planning (Gated by D17 & D21) | `design-docs/specs/architecture.md` (#3.1), `design-lean-verification.md` (#4.5-#4.7) | 2026-11-28 |
| [p0-release-supply-chain.md](active/p0-release-supply-chain.md) | Planning (Gated by D17 & D21) | `design-docs/specs/architecture.md` (#3.8, #6), `command.md` (#5), `dependencies.md` (#3) | 2026-11-28 |
| [p3-plugin-gmail.md](active/p3-plugin-gmail.md) | Planning (Gated by D17 & D21) | `design-docs/specs/design-plugins-google-productivity.md` (#1, #2, #3.1, #5, #6.2) | 2026-11-28 |
| [p3-plugin-ganalytics-gdocs-gcal.md](active/p3-plugin-ganalytics-gdocs-gcal.md) | Planning (Gated by D17 & D21) | `design-docs/specs/design-plugins-google-productivity.md` (#3.2, #3.3, #3.4, #5, #6.2) | 2026-11-28 |
| [p3-plugin-gmarketing-gservice.md](active/p3-plugin-gmarketing-gservice.md) | Planning (Gated by D17 & D21) | `design-docs/specs/design-plugins-google-productivity.md` (#2, #3.5, #3.6, #5, #6.2) | 2026-11-28 |
| [p3-plugin-ocr-youtube.md](active/p3-plugin-ocr-youtube.md) | Planning (Gated by D17, D21 & W3-AMEND-01) | `design-docs/specs/design-plugins-google-productivity.md` (#3.7, #4.3, #5, #6.2, #8) | 2026-11-28 |
| [p3-plugin-notion-wrike.md](active/p3-plugin-notion-wrike.md) | Planning (Gated by D17 & D21) | `design-docs/specs/design-plugins-google-productivity.md` (#4.1, #4.2, #5, #6.2) | 2026-11-28 |
| [p4-workflow-model-validate.md](active/p4-workflow-model-validate.md) | Ready | `design-docs/specs/design-workflow-runner.md` (§1–§3), `design-docs/specs/design-node-stall-recovery.md` (§2–§3) | 2026-11-28 |
| [p4-memory-history.md](active/p4-memory-history.md) | Ready | `design-docs/specs/design-workflow-runner.md` (§4) | 2026-11-28 |
| [p4-session-store.md](active/p4-session-store.md) | Ready | `design-docs/specs/design-workflow-runner.md` (§5) | 2026-11-28 |
| [p4-loop-convergence.md](active/p4-loop-convergence.md) | Ready | `design-docs/specs/design-workflow-runner.md` (§6) | 2026-11-28 |
| [p4-runner-core.md](active/p4-runner-core.md) | Ready | `design-docs/specs/design-workflow-runner.md` (§7) | 2026-11-28 |
| [p4-node-stall-recovery.md](active/p4-node-stall-recovery.md) | Ready | `design-docs/specs/design-node-stall-recovery.md` (§1–§11), `design-docs/specs/decisions.md` (D18) | 2026-11-28 |
| [p4-runner-nested-fanout.md](active/p4-runner-nested-fanout.md) | Ready | `design-docs/specs/design-workflow-runner.md` (§8) | 2026-11-28 |
| [p4-distributed-controller-worker.md](active/p4-distributed-controller-worker.md) | Ready | `design-docs/specs/design-workflow-runner.md` (§9) | 2026-11-28 |
| [p4-specialist-surface-observe.md](active/p4-specialist-surface-observe.md) | Ready | `design-docs/specs/design-workflow-runner.md` (§10) | 2026-11-28 |
| [p5-work-runtime.md](active/p5-work-runtime.md) | Planning (Gated by D17 & D21) | `design-docs/specs/design-work-pkg-registry.md` (#2, #7.1) | 2026-11-28 |
| [p5-dirtxn-retention.md](active/p5-dirtxn-retention.md) | Planning (Gated by D17 & D21) | `design-docs/specs/design-work-pkg-registry.md` (#3, #4, #7.2, #7.3) | 2026-11-28 |
| [p5-pkg-registry.md](active/p5-pkg-registry.md) | Planning (Gated by D17 & D21) | `design-docs/specs/design-work-pkg-registry.md` (#5, #6, #7.4) | 2026-11-28 |
| [p7-tasks-knowledge-stores.md](active/p7-tasks-knowledge-stores.md) | Planning (Phase 7 `IMPL-07` extension waves) | `design-docs/specs/design-bot-drone-orchestration.md` (§§1.1, 1.3, 4.4, 6.1) | 2026-12-01 |
| [p7-bot-drone-orchestration.md](active/p7-bot-drone-orchestration.md) | Planning (Phase 7 `IMPL-07` extension waves) | `design-docs/specs/design-bot-drone-orchestration.md` (§§1–6, 8, 10) | 2026-12-01 |
| [p7-tailcat-mesh-delegation.md](active/p7-tailcat-mesh-delegation.md) | Planning (Phase 7 `IMPL-07` extension waves) | `design-docs/specs/design-distributed-tailcat-p2p.md`, `design-docs/specs/design-bot-drone-orchestration.md` (§7–§8) | 2026-12-01 |
| [p8-gpui-shell-navigation.md](active/p8-gpui-shell-navigation.md) | Deferred (separate desktop project) | `design-docs/specs/design-gpui-desktop.md` (§2–§4.1, §6–§8), `design-docs/specs/design-verification-cutover.md` (§2.2.2, §2.6) | 2026-11-28 |
| [p8-gpui-workflow-watchdog-views.md](active/p8-gpui-workflow-watchdog-views.md) | Deferred (separate desktop project) | `design-docs/specs/design-gpui-desktop.md` (§4.2–§4.3, §4.6, §6–§8), `design-docs/specs/decisions.md` (D18) | 2026-11-28 |
| [p8-gpui-plugins-agents-packaging.md](active/p8-gpui-plugins-agents-packaging.md) | Deferred (separate desktop project) | `design-docs/specs/design-gpui-desktop.md` (§4.4–§4.5, §4.7–§4.8, §5–§8), `design-docs/specs/decisions.md` (D12, D14, D16, D20) | 2026-11-28 |
| [p9-lean-oracle-differential-tests.md](active/p9-lean-oracle-differential-tests.md) | Ready (Gated by GATE-0) | `design-docs/specs/design-verification-cutover.md` (§4, §7), `design-docs/specs/design-lean-verification.md` | 2026-11-28 |
| [p10-cutover-verification.md](active/p10-cutover-verification.md) | Ready (Gated by GATE-0) | `design-docs/specs/design-verification-cutover.md` (§3–§7), `design-docs/specs/decisions.md` (D12, D14–D21) | 2026-11-28 |
| [p11-riela-e2e-parity.md](active/p11-riela-e2e-parity.md) | Planning (after CLI/plugin closeout and applicable Phases 9–10) | Verification and cutover (§§2, 4–6), Server and plugin host (§§2, 4–8) | 2026-12-01 |

## Completed Plans

| Plan | Completed | Design Reference |
|------|-----------|------------------|
| [d20-git-transport-no-effect.md](completed/d20-git-transport-no-effect.md) | 2026-12-01 | `design-docs/specs/design-server-cli-bots-ask.md`, `design-docs/specs/design-workflow-runner.md` |
| [w3-lean-google-gmail-oauth.md](completed/w3-lean-google-gmail-oauth.md) | 2026-11-28 | `design-docs/specs/design-plugins-google-productivity.md` (#3.1, #5, #6) |
| [w3-lean-google-docs-cal-mkt-svc.md](completed/w3-lean-google-docs-cal-mkt-svc.md) | 2026-11-28 | `design-docs/specs/design-plugins-google-productivity.md` (#3.2-#3.6, #6.2) |
| [w3-lean-productivity-notion-wrike.md](completed/w3-lean-productivity-notion-wrike.md) | 2026-11-28 | `design-docs/specs/design-plugins-google-productivity.md` (#4.1, #4.2, #5, #6.2) |
| [w3-lean-productivity-ocr-yt-hubs.md](completed/w3-lean-productivity-ocr-yt-hubs.md) | 2026-11-28 | `design-docs/specs/design-plugins-google-productivity.md` (#3.7, #4.3, #6, #8) |
| [wave5-p4-plans-workflow-memory.md](completed/wave5-p4-plans-workflow-memory.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§1–§4, §12–§13), `design-docs/specs/design-node-stall-recovery.md` (§2–§3) |
| [wave5-p4-plans-session-loop.md](completed/wave5-p4-plans-session-loop.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§2, §5–§6, §11–§13) |
| [wave5-p4-plans-runner-watchdog.md](completed/wave5-p4-plans-runner-watchdog.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§2, §7, §11–§13), `design-docs/specs/design-node-stall-recovery.md` (§1–§11) |
| [wave5-p4-plans-nested-distributed.md](completed/wave5-p4-plans-nested-distributed.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§2, §8–§9, §11–§13) |
| [wave5-p4-plans-specialist-surface.md](completed/wave5-p4-plans-specialist-surface.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§2, §10–§13) |
| [wave5-lean-workflow.md](completed/wave5-lean-workflow.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§3, §11), `design-docs/specs/design-node-stall-recovery.md` (§2–§3) |
| [wave5-lean-session-store.md](completed/wave5-lean-session-store.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§5.2, §11–§12) |
| [wave5-lean-loop.md](completed/wave5-lean-loop.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§6, §8.4, §11) |
| [wave5-lean-runner-watchdog.md](completed/wave5-lean-runner-watchdog.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§7, §11–§12), `design-docs/specs/design-node-stall-recovery.md` (§4–§7, §10–§11) |
| [wave5-lean-nested-distributed.md](completed/wave5-lean-nested-distributed.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§8–§9, §11) |
| [wave5-lean-specialist.md](completed/wave5-lean-specialist.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§10.1, §11) |
| [wave5-lean-wiring.md](completed/wave5-lean-wiring.md) | 2026-11-28 | `design-docs/specs/design-workflow-runner.md` (§11), `formal/NokoSpec.lean`, `formal/NokoSpec/Core.lean` |
| [w6-lean-work-runtime.md](completed/w6-lean-work-runtime.md) | 2026-11-28 | `design-docs/specs/design-work-pkg-registry.md` (#2, #7.1) |
| [w6-lean-dirtxn-atomicity.md](completed/w6-lean-dirtxn-atomicity.md) | 2026-11-28 | `design-docs/specs/design-work-pkg-registry.md` (#3.2, #6.3, #6.4, #7.2) |
| [w6-lean-retention-policy.md](completed/w6-lean-retention-policy.md) | 2026-11-28 | `design-docs/specs/design-work-pkg-registry.md` (#4, #7.3) |
| [w6-lean-pkg-registry-resolve.md](completed/w6-lean-pkg-registry-resolve.md) | 2026-11-28 | `design-docs/specs/design-work-pkg-registry.md` (#5.2, #6.4, #7.4) |
| [w6-lean-runtime-hub.md](completed/w6-lean-runtime-hub.md) | 2026-11-28 | `design-docs/specs/design-work-pkg-registry.md` (#7, #7.5) |
| [wave8-p8-plans-shell-watchdog.md](completed/wave8-p8-plans-shell-watchdog.md) | 2026-11-28 | `design-docs/specs/design-gpui-desktop.md` (§1–§4.6, §6–§8), `design-docs/specs/design-verification-cutover.md` (§2.2.2, §2.6) |
| [wave8-p8-plans-plugins-packaging.md](completed/wave8-p8-plans-plugins-packaging.md) | 2026-11-28 | `design-docs/specs/design-gpui-desktop.md` (§4.4–§4.5, §4.7–§4.8, §5–§8), `design-docs/specs/design-verification-cutover.md` (§2.2.2, §2.5–§2.6) |
| [wave8-p9-p10-plans-oracle-cutover.md](completed/wave8-p9-p10-plans-oracle-cutover.md) | 2026-11-28 | `design-docs/specs/design-verification-cutover.md` (§1–§8), `design-docs/specs/design-lean-verification.md` |
| [wave8-lean-gpui.md](completed/wave8-lean-gpui.md) | 2026-11-28 | `design-docs/specs/design-gpui-desktop.md` (§3, §4.1, §4.3, §4.7–§4.8, §6.1–§6.2) |
| [wave8-lean-audit.md](completed/wave8-lean-audit.md) | 2026-11-28 | `design-docs/specs/design-verification-cutover.md` (§5.1, §6.1–§6.2) |
| [wave8-schedule-master.md](completed/wave8-schedule-master.md) | 2026-11-28 | `design-docs/specs/design-verification-cutover.md` (§1, §2.2, §2.5, §2.7, §7–§8), `impl-plans/SCHEDULE.md` |
| [wave8-lean-wiring.md](completed/wave8-lean-wiring.md) | 2026-11-28 | `design-docs/specs/design-gpui-desktop.md` (§6), `design-docs/specs/design-verification-cutover.md` (§6, §7 `GATE-0`, §8 `W8-REC-06`), `formal/NokoSpec.lean` |
| [p0-01-workspace-buildinfo-clock.md](completed/p0-01-workspace-buildinfo-clock.md) | 2026-11-28 | `design-docs/specs/architecture.md` (§§1.2, 2, 3.1, 3.8, 7.1–7.2), `design-docs/specs/dependencies.md` (§§1–2), `design-docs/specs/decisions.md` (`D12`, `D14`, `D15`, `D19`) |
| [p0-02-noko-redact.md](completed/p0-02-noko-redact.md) | 2026-11-28 | `design-docs/specs/architecture.md` (§§3.1, 5.2), `design-docs/specs/decisions.md` (`D1`–`D13`, `D19`) |
| [p0-03-noko-fsafe.md](completed/p0-03-noko-fsafe.md) | 2026-11-28 | `design-docs/specs/architecture.md` (§§3.1, 5.2), `design-docs/specs/dependencies.md` (§§1, 2.2), `design-docs/specs/design-lean-verification.md` (§4.1), `formal/NokoSpec/Foundation/Fsafe.lean` |
| [p0-04-noko-flock.md](completed/p0-04-noko-flock.md) | 2026-11-28 | `design-docs/specs/architecture.md` (§§3.1, 5.2), `design-docs/specs/dependencies.md` (§§1, 2.2), `design-docs/specs/design-lean-verification.md` (§4.4), `formal/NokoSpec/Foundation/Flock.lean` |
| [p0-05-noko-httpx.md](completed/p0-05-noko-httpx.md) | 2026-11-28 | `design-docs/specs/architecture.md` (§§3.1, 5.2), `design-docs/specs/dependencies.md` (§2.3), `design-docs/specs/design-lean-verification.md` (§4.2), `formal/NokoSpec/Foundation/Httpx.lean`, `formal/NokoSpec/Common/WriteRetry.lean` |
| [p0-06-noko-retry.md](completed/p0-06-noko-retry.md) | 2026-11-28 | `design-docs/specs/architecture.md` (§3.1), `design-docs/specs/design-lean-verification.md` (§4.3), `formal/NokoSpec/Foundation/Retry.lean` |
| [p0-07-noko-archtest.md](completed/p0-07-noko-archtest.md) | 2026-11-28 | `design-docs/specs/architecture.md` (§§1.2, 2, 3.8), `design-docs/specs/dependencies.md` (§1), `design-docs/specs/decisions.md` (`D12`, `D19`, `D20`) |
| [p2-05-agent-inproc.md](completed/p2-05-agent-inproc.md) | 2026-11-29 | `design-docs/specs/design-aiagents-acp.md` (§§1.1, 2.2, 2.5, 5.1, 5.5, 7.2, 8.1), `formal/NokoSpec/Protocol/AcpStateMachine.lean`, `formal/NokoSpec/Agents/AgentDriverPolicy.lean` |
| [p2-09-codex-driver.md](completed/p2-09-codex-driver.md) | 2026-11-29 | `design-docs/specs/design-aiagents-acp.md` (§§1.1, 5.3, 6, 7.2, 8.1–8.2), `formal/NokoSpec/Agents/CodexIsolatedResume.lean` |
| [p2-10-usage-dispatch-cli-bin.md](completed/p2-10-usage-dispatch-cli-bin.md) | 2026-11-29 | `design-docs/specs/design-aiagents-acp.md` (§§1.1–1.2, 5.5, 6, 7.2, 8.1), `design-docs/specs/command.md` (§5), `formal/NokoSpec/Agents/AgentDriverPolicy.lean` |

## Phase Dependencies (for impl-exec-auto)

Use the [execution schedule and D25 merge gate](SCHEDULE.md#d25-scope-and-merge-gate) for current Phase 6 onward dispatch. Older Wave 7 inputs and the Phase 8 desktop plans are historical where superseded.

**IMPORTANT**: This section is used by impl-exec-auto to determine which plans to load.
Only plans from eligible phases should be read to minimize context loading.

### Phase Status

| Phase | Status | Depends On |
|-------|--------|------------|
| 1 | NOT_STARTED | - |
| 2 | BLOCKED | Phase 1 |
| 3 | BLOCKED | Phase 2 |

### Phase to Plans Mapping

```
PHASE_TO_PLANS = {
  1: [
    # Add Phase 1 plan files here
  ],
  2: [
    # Add Phase 2 plan files here
  ],
  3: [
    # Add Phase 3 plan files here
  ]
}
```

## Workflow

### Creating a New Plan

1. Use the `/impl-plan` command with a design document reference
2. Or manually create a plan using `templates/plan-template.md`
3. Save to `active/<feature-name>.md`
4. Update this README with the new plan entry
5. **IMPORTANT**: If plan exceeds 400 lines, split into multiple files

### Working on a Plan

1. Read the active plan
2. Select a subtask to work on (consider parallelization)
3. Implement following the deliverable specifications
4. Update task status and progress log
5. Mark completion criteria as done

### Completing a Plan

1. Verify all completion criteria are met
2. Update status to "Completed"
3. Move file from `active/` to `completed/`
4. Update this README

## Guidelines

- Plans contain NO implementation code
- Plans specify traits, functions, and file structures
- Subtasks should be as independent as possible for parallel execution
- Always update progress log after each session
- **Keep each plan file under 400 lines** - split if necessary
