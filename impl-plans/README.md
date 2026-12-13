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
| [d41-01-foundation-sqlitex-turso.md](active/d41-01-foundation-sqlitex-turso.md) | Ready (Wave 1) | `design-docs/specs/design-turso-storage.md` (§1–§4, §5.1, §6.2, §7), `D41` | 2026-12-14 |
| [d41-02-memory-turso.md](active/d41-02-memory-turso.md) | Ready (Wave 2) | `design-docs/specs/design-turso-storage.md` (§3–§4, §5.2, §6.2, §7), `D41` | 2026-12-14 |
| [d41-03-session-core-cluster.md](active/d41-03-session-core-cluster.md) | Ready (Wave 2) | `design-docs/specs/design-turso-storage.md` (§3–§4, §5.1, §5.3–§5.4, §6.1–§6.2, §7), `D41` | 2026-12-14 |
| [d41-04-knowledge-search-stores.md](active/d41-04-knowledge-search-stores.md) | Ready (Wave 2) | `design-docs/specs/design-turso-storage.md` (§3–§4, §5.1, §6.2, §7), `D40`, `D41` | 2026-12-14 |
| [d41-05-web-x-apple-plugins.md](active/d41-05-web-x-apple-plugins.md) | Ready (Wave 2) | `design-docs/specs/design-turso-storage.md` (§3, §5.1, §5.5, §6.1–§6.2, §7), `D41` | 2026-12-14 |
| [d41-06-tasks-store-and-snapshot.md](active/d41-06-tasks-store-and-snapshot.md) | Ready (Wave 3) | `design-docs/specs/design-turso-storage.md` (§3, §5.1, §6.1–§6.2, §7), `D41` | 2026-12-14 |
| [d41-07-bot-orchestrator-mesh.md](active/d41-07-bot-orchestrator-mesh.md) | Ready (Wave 3) | `design-docs/specs/design-turso-storage.md` (§3, §4.3, §5.5, §6.1–§6.2, §7), `D41` | 2026-12-14 |
| [d41-08-webhooky-plugin-and-harness.md](active/d41-08-webhooky-plugin-and-harness.md) | Ready (Wave 3) | `design-docs/specs/design-turso-storage.md` (§3, §6.1–§6.2, §7), `D41` | 2026-12-14 |
| [d41-09-promote-facade-and-remove-sqlite.md](active/d41-09-promote-facade-and-remove-sqlite.md) | Ready (Wave 4) | `design-docs/specs/design-turso-storage.md` (§1.4, §2, §5.1, §5.5, §6.2, §7), `D41` | 2026-12-14 |
| [d41-10a-clean-imports-core.md](active/d41-10a-clean-imports-core.md) | Ready (Wave 5) | `design-docs/specs/design-turso-storage.md` (§5.1, §6.2), `D41` | 2026-12-14 |
| [d41-10b-clean-imports-services-plugins.md](active/d41-10b-clean-imports-services-plugins.md) | Ready (Wave 5) | `design-docs/specs/design-turso-storage.md` (§5.1, §6.2), `D41` | 2026-12-14 |
| [d41-10c-clean-imports-root-and-harness.md](active/d41-10c-clean-imports-root-and-harness.md) | Ready (Wave 5) | `design-docs/specs/design-turso-storage.md` (§5.1, §6.2), `D41` | 2026-12-14 |
| [d41-11-final-integration-gate.md](active/d41-11-final-integration-gate.md) | Ready (Wave 6) | `design-docs/specs/design-turso-storage.md` (§1.4, §6.2, §7), `D41` | 2026-12-14 |
| [d40-01-sqlitex-fts5-removal.md](active/d40-01-sqlitex-fts5-removal.md) | Ready (Wave 1) | `design-docs/specs/design-search-tantivy.md` (§1, §6, §7), `D40` | 2026-12-13 |
| [d40-02-memory-changefeed-port.md](active/d40-02-memory-changefeed-port.md) | Ready (Wave 1) | `design-docs/specs/design-search-tantivy.md` (§2, §4.1–§4.4, §7), `D40` | 2026-12-13 |
| [d40-03-surface-catalog-search.md](active/d40-03-surface-catalog-search.md) | Ready (Wave 1) | `design-docs/specs/design-search-tantivy.md` (§5.1), `command.md` (§4.0), `D40` | 2026-12-13 |
| [d40-04-search-engine-tantivy.md](active/d40-04-search-engine-tantivy.md) | Ready (Wave 2) | `design-docs/specs/design-search-tantivy.md` (§3, §4.1–§4.4, §7), `D40` | 2026-12-13 |
| [d40-05-cli-search-commands.md](active/d40-05-cli-search-commands.md) | Ready (Wave 3) | `design-docs/specs/design-search-tantivy.md` (§4.4, §5, §7), `command.md` (§4.0), `D40` | 2026-12-13 |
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
| [p7-bots-pairing.md](completed/p7-bots-pairing.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | `design-docs/specs/design-bot-drone-orchestration.md` | 2026-12-04 |
| [p7-tasks-knowledge-stores.md](completed/p7-tasks-knowledge-stores.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | `design-docs/specs/design-bot-drone-orchestration.md` (§§1.1, 1.3, 4.4, 6.1) | 2026-12-01 |
| [p7-bot-drone-orchestration.md](completed/p7-bot-drone-orchestration.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | `design-docs/specs/design-bot-drone-orchestration.md` (§§1–6, 8, 10) | 2026-12-01 |
| [p7-tailcat-mesh-delegation.md](completed/p7-tailcat-mesh-delegation.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | `design-docs/specs/design-distributed-tailcat-p2p.md`, `design-docs/specs/design-bot-drone-orchestration.md` (§7–§8) | 2026-12-01 |
| [p8-gpui-shell-navigation.md](active/p8-gpui-shell-navigation.md) | Deferred (separate desktop project) | `design-docs/specs/design-gpui-desktop.md` (§2–§4.1, §6–§8), `design-docs/specs/design-verification-cutover.md` (§2.2.2, §2.6) | 2026-11-28 |
| [p8-gpui-workflow-watchdog-views.md](active/p8-gpui-workflow-watchdog-views.md) | Deferred (separate desktop project) | `design-docs/specs/design-gpui-desktop.md` (§4.2–§4.3, §4.6, §6–§8), `design-docs/specs/decisions.md` (D18) | 2026-11-28 |
| [p8-gpui-plugins-agents-packaging.md](active/p8-gpui-plugins-agents-packaging.md) | Deferred (separate desktop project) | `design-docs/specs/design-gpui-desktop.md` (§4.4–§4.5, §4.7–§4.8, §5–§8), `design-docs/specs/decisions.md` (D12, D14, D16, D20) | 2026-11-28 |
| [p9-lean-oracle-differential-tests.md](completed/p9-lean-oracle-differential-tests.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | `design-docs/specs/design-verification-cutover.md` (§4, §7), `design-docs/specs/design-lean-verification.md` | 2026-11-28 |
| [p10-cutover-verification.md](completed/p10-cutover-verification.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | `design-docs/specs/design-verification-cutover.md` (§3–§7), `design-docs/specs/decisions.md` (D12, D14–D21) | 2026-11-28 |
| [p11-plugin-pdf.md](completed/p11-plugin-pdf.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | `design-docs/specs/design-plugin-pdf.md` | 2026-12-03 |
| [p11-openrouter-decisions-agents.md](completed/p11-openrouter-decisions-agents.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | D33–D35; OpenCode ACP and pi RPC | 2026-12-03 |
| [p11-riela-e2e-parity.md](completed/p11-riela-e2e-parity.md) | Completed 2026-12-11 (see plan for 1.1 deferrals) | Verification and cutover (§§2, 4–6), Server and plugin host (§§2, 4–8) | 2026-12-01 |

## Completed Plans

| Plan | Completed | Design Reference |
|------|-----------|------------------|
| [cli-skills-01-root-and-workflow.md](completed/cli-skills-01-root-and-workflow.md) | 2026-12-13 | `design-docs/specs/design-cli-skills.md` (§1–§3), `design-docs/specs/command.md` (§1.1, §2–§4), `design-docs/specs/design-config-db-workflows.md` (§1–§5) |
| [cli-skills-02-services-and-catalog.md](completed/cli-skills-02-services-and-catalog.md) | 2026-12-13 | `design-docs/specs/design-cli-skills.md` (§2.2, §3), `design-docs/specs/command.md` (§1.1, §2–§4), `design-docs/specs/design-config-db-workflows.md` (§2, §4) |
| [cli-skills-03-maintenance-config-security.md](completed/cli-skills-03-maintenance-config-security.md) | 2026-12-13 | `design-docs/specs/design-cli-skills.md` (§2–§3), `design-docs/specs/design-config-db-workflows.md` (§2–§3), `design-docs/specs/command.md` (§1.1, §2–§4) |
| [cli-skills-04-extensions.md](completed/cli-skills-04-extensions.md) | 2026-12-13 | `design-docs/specs/design-cli-skills.md` (§2–§3), `design-docs/specs/command.md` (§1.1, §2–§4.0), `design-docs/specs/decisions.md` (`D12`, `D25`, `D38`, `D39`) |
| [cli-skills-05-embed-and-cli-dispatch.md](completed/cli-skills-05-embed-and-cli-dispatch.md) | 2026-12-13 | `design-docs/specs/design-cli-skills.md` (§4–§5, §6.1–§6.2, §7.1), `design-docs/specs/command.md` (§2) |
| [cli-skills-06-skill-integration-tests.md](completed/cli-skills-06-skill-integration-tests.md) | 2026-12-13 | `design-docs/specs/design-cli-skills.md` (§5, §7.2–§7.3) |
| [cli-skills-07-help-contract-and-docs-sync.md](completed/cli-skills-07-help-contract-and-docs-sync.md) | 2026-12-13 | `design-docs/specs/design-cli-skills.md` (§6.1, §6.3, §7.3) |
| [d39-13a-tests-workflow-package-run.md](completed/d39-13a-tests-workflow-package-run.md) | 2026-12-13 | `design-docs/specs/design-config-db-workflows.md` (§5.1–§5.4, §8), `design-docs/specs/decisions.md` (`D39`) |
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

## Complete plan file inventory

This inventory includes historical and dispatch files; their presence in `active` does not by itself imply current work.

### Active

- [.gitkeep](active/.gitkeep)
- [d22-synthetic-broker-engine.md](active/d22-synthetic-broker-engine.md)
- [d40-01-sqlitex-fts5-removal.md](active/d40-01-sqlitex-fts5-removal.md)
- [d40-02-memory-changefeed-port.md](active/d40-02-memory-changefeed-port.md)
- [d40-03-surface-catalog-search.md](active/d40-03-surface-catalog-search.md)
- [d40-04-search-engine-tantivy.md](active/d40-04-search-engine-tantivy.md)
- [d40-05-cli-search-commands.md](active/d40-05-cli-search-commands.md)
- [d41-01-foundation-sqlitex-turso.md](active/d41-01-foundation-sqlitex-turso.md)
- [d41-02-memory-turso.md](active/d41-02-memory-turso.md)
- [d41-03-session-core-cluster.md](active/d41-03-session-core-cluster.md)
- [d41-04-knowledge-search-stores.md](active/d41-04-knowledge-search-stores.md)
- [d41-05-web-x-apple-plugins.md](active/d41-05-web-x-apple-plugins.md)
- [d41-06-tasks-store-and-snapshot.md](active/d41-06-tasks-store-and-snapshot.md)
- [d41-07-bot-orchestrator-mesh.md](active/d41-07-bot-orchestrator-mesh.md)
- [d41-08-webhooky-plugin-and-harness.md](active/d41-08-webhooky-plugin-and-harness.md)
- [d41-09-promote-facade-and-remove-sqlite.md](active/d41-09-promote-facade-and-remove-sqlite.md)
- [d41-10a-clean-imports-core.md](active/d41-10a-clean-imports-core.md)
- [d41-10b-clean-imports-services-plugins.md](active/d41-10b-clean-imports-services-plugins.md)
- [d41-10c-clean-imports-root-and-harness.md](active/d41-10c-clean-imports-root-and-harness.md)
- [d41-11-final-integration-gate.md](active/d41-11-final-integration-gate.md)
- [external-api-test-policy.md](active/external-api-test-policy.md)
- [impl-00a-p0-foundation-part-a-dispatch.json](active/impl-00a-p0-foundation-part-a-dispatch.json)
- [impl-00b-p0-foundation-part-b-dispatch.json](active/impl-00b-p0-foundation-part-b-dispatch.json)
- [impl-01-p1-sdk-acp-kit-oauth-dispatch.json](active/impl-01-p1-sdk-acp-kit-oauth-dispatch.json)
- [impl-01b-p1-sdk-oauth-googleauth-dispatch.json](active/impl-01b-p1-sdk-oauth-googleauth-dispatch.json)
- [impl-02-cont-v2-p2-aiagents-dispatch.json](active/impl-02-cont-v2-p2-aiagents-dispatch.json)
- [impl-02-p2-aiagents-dispatch.json](active/impl-02-p2-aiagents-dispatch.json)
- [impl-03a-cont-final-3-google-plugins-dispatch.json](active/impl-03a-cont-final-3-google-plugins-dispatch.json)
- [impl-03a-p3a-plugins-google-productivity-dispatch.json](active/impl-03a-p3a-plugins-google-productivity-dispatch.json)
- [impl-03b-cont-s3-apple-dispatch.json](active/impl-03b-cont-s3-apple-dispatch.json)
- [impl-03b-p3b-plugins-social-web-apple-dispatch.json](active/impl-03b-p3b-plugins-social-web-apple-dispatch.json)
- [impl-04a-cont-session-store-loop-dispatch.json](active/impl-04a-cont-session-store-loop-dispatch.json)
- [impl-04a-p4a-core-crates-dispatch.json](active/impl-04a-p4a-core-crates-dispatch.json)
- [impl-04b-cont-specialist-runner-dispatch.json](active/impl-04b-cont-specialist-runner-dispatch.json)
- [impl-04b-p4b-core-crates-dispatch.json](active/impl-04b-p4b-core-crates-dispatch.json)
- [impl-05-cont-pkg-registry-dispatch.json](active/impl-05-cont-pkg-registry-dispatch.json)
- [impl-05-p5-work-dirtxn-retention-pkg-registry-dispatch.json](active/impl-05-p5-work-dirtxn-retention-pkg-registry-dispatch.json)
- [noko-cli-skills-dispatch.json](active/noko-cli-skills-dispatch.json)
- [noko-plan-wave-1-dispatch.json](active/noko-plan-wave-1-dispatch.json)
- [noko-plan-wave-3-dispatch.json](active/noko-plan-wave-3-dispatch.json)
- [noko-plan-wave-6-dispatch.json](active/noko-plan-wave-6-dispatch.json)
- [p0-08-workspace-deps-scaffolds.md](active/p0-08-workspace-deps-scaffolds.md)
- [p0-09-noko-sqlitex.md](active/p0-09-noko-sqlitex.md)
- [p0-10-noko-procrun.md](active/p0-10-noko-procrun.md)
- [p0-11-noko-cron.md](active/p0-11-noko-cron.md)
- [p0-12-noko-routine.md](active/p0-12-noko-routine.md)
- [p0-13-noko-cliargs.md](active/p0-13-noko-cliargs.md)
- [p0-14-noko-jsengine.md](active/p0-14-noko-jsengine.md)
- [p0-15-noko-regexpx.md](active/p0-15-noko-regexpx.md)
- [p0-16-noko-release-units.md](active/p0-16-noko-release-units.md)
- [p0-17-noko-kinko.md](active/p0-17-noko-kinko.md)
- [p0-foundation-cron-cliargs.md](active/p0-foundation-cron-cliargs.md)
- [p0-foundation-fs-flock.md](active/p0-foundation-fs-flock.md)
- [p0-foundation-http-retry.md](active/p0-foundation-http-retry.md)
- [p0-foundation-sqlite-process.md](active/p0-foundation-sqlite-process.md)
- [p0-foundation-workspace.md](active/p0-foundation-workspace.md)
- [p0-release-supply-chain.md](active/p0-release-supply-chain.md)
- [p1-01-workspace-sdk-scaffold.md](active/p1-01-workspace-sdk-scaffold.md)
- [p1-02-noko-acp.md](active/p1-02-noko-acp.md)
- [p1-03-noko-tool-kit.md](active/p1-03-noko-tool-kit.md)
- [p1-04-noko-oauth.md](active/p1-04-noko-oauth.md)
- [p1-04a-noko-fsafe-acl.md](active/p1-04a-noko-fsafe-acl.md)
- [p1-05-noko-google-auth.md](active/p1-05-noko-google-auth.md)
- [p1-acp-protocol.md](active/p1-acp-protocol.md)
- [p1-gatewaykit-graphql.md](active/p1-gatewaykit-graphql.md)
- [p1-oauth-googleauth.md](active/p1-oauth-googleauth.md)
- [p10-cutover-verification.md](completed/p10-cutover-verification.md)
- [p11-openrouter-decisions-agents.md](completed/p11-openrouter-decisions-agents.md)
- [p11-plugin-pdf.md](completed/p11-plugin-pdf.md)
- [p11-riela-e2e-parity.md](completed/p11-riela-e2e-parity.md)
- [p2-01-workspace-core-contracts.md](active/p2-01-workspace-core-contracts.md)
- [p2-02-routing-policy.md](active/p2-02-routing-policy.md)
- [p2-03-proc-lineexchange.md](active/p2-03-proc-lineexchange.md)
- [p2-04-httpturn-transport.md](active/p2-04-httpturn-transport.md)
- [p2-06-cli-drivers.md](active/p2-06-cli-drivers.md)
- [p2-07-http-vendors.md](active/p2-07-http-vendors.md)
- [p2-08-http-utilities.md](active/p2-08-http-utilities.md)
- [p2-aiagents-agent-cli-embed.md](active/p2-aiagents-agent-cli-embed.md)
- [p2-aiagents-codex-antigravity.md](active/p2-aiagents-codex-antigravity.md)
- [p2-aiagents-core-drivers.md](active/p2-aiagents-core-drivers.md)
- [p3-apple-macos.md](active/p3-apple-macos.md)
- [p3-plugin-ganalytics-gdocs-gcal.md](active/p3-plugin-ganalytics-gdocs-gcal.md)
- [p3-plugin-gmail.md](active/p3-plugin-gmail.md)
- [p3-plugin-gmarketing-gservice.md](active/p3-plugin-gmarketing-gservice.md)
- [p3-plugin-meta-tiktok.md](active/p3-plugin-meta-tiktok.md)
- [p3-plugin-notion-wrike.md](active/p3-plugin-notion-wrike.md)
- [p3-plugin-ocr-youtube.md](active/p3-plugin-ocr-youtube.md)
- [p3-plugin-resend-thread.md](active/p3-plugin-resend-thread.md)
- [p3-plugin-s3-anydoc.md](active/p3-plugin-s3-anydoc.md)
- [p3-plugin-web-webhooky.md](active/p3-plugin-web-webhooky.md)
- [p3-plugin-x-instagram.md](active/p3-plugin-x-instagram.md)
- [p3a-01a-units-and-release-units.md](active/p3a-01a-units-and-release-units.md)
- [p3a-01b-archtest-boundaries.md](active/p3a-01b-archtest-boundaries.md)
- [p3a-02-workspace-plugin-scaffold.md](active/p3a-02-workspace-plugin-scaffold.md)
- [p3a-03-google-auth-extensions.md](active/p3a-03-google-auth-extensions.md)
- [p3a-04-plugin-gmail.md](active/p3a-04-plugin-gmail.md)
- [p3a-05-plugin-google-analytics.md](active/p3a-05-plugin-google-analytics.md)
- [p3a-06-plugin-google-documents.md](active/p3a-06-plugin-google-documents.md)
- [p3a-07-plugin-google-calendar.md](active/p3a-07-plugin-google-calendar.md)
- [p3a-08-plugin-google-marketing.md](active/p3a-08-plugin-google-marketing.md)
- [p3a-09-plugin-google-service.md](active/p3a-09-plugin-google-service.md)
- [p3a-10-plugin-google-document-ocr.md](active/p3a-10-plugin-google-document-ocr.md)
- [p3a-11-plugin-youtube.md](active/p3a-11-plugin-youtube.md)
- [p3a-12-plugin-notion.md](active/p3a-12-plugin-notion.md)
- [p3a-13-plugin-wrike.md](active/p3a-13-plugin-wrike.md)
- [p3b-01-release-units-validation.md](active/p3b-01-release-units-validation.md)
- [p3b-02a-scaffold-social-messaging.md](active/p3b-02a-scaffold-social-messaging.md)
- [p3b-02b-scaffold-web-storage-apple.md](active/p3b-02b-scaffold-web-storage-apple.md)
- [p3b-03-plugin-x.md](active/p3b-03-plugin-x.md)
- [p3b-04-plugin-instagram.md](active/p3b-04-plugin-instagram.md)
- [p3b-05-plugin-meta-marketing.md](active/p3b-05-plugin-meta-marketing.md)
- [p3b-06-plugin-tiktok-business.md](active/p3b-06-plugin-tiktok-business.md)
- [p3b-07-plugin-resend.md](active/p3b-07-plugin-resend.md)
- [p3b-08-plugin-thread.md](active/p3b-08-plugin-thread.md)
- [p3b-09-plugin-web.md](active/p3b-09-plugin-web.md)
- [p3b-10-plugin-webhooky.md](active/p3b-10-plugin-webhooky.md)
- [p3b-11-plugin-s3.md](active/p3b-11-plugin-s3.md)
- [p3b-11a-s3-domain-security.md](active/p3b-11a-s3-domain-security.md)
- [p3b-11b-s3-backend-posix.md](active/p3b-11b-s3-backend-posix.md)
- [p3b-11c-s3-backends-remote.md](active/p3b-11c-s3-backends-remote.md)
- [p3b-11d-s3-app-server.md](active/p3b-11d-s3-app-server.md)
- [p3b-11e-s3-cli-manifest.md](active/p3b-11e-s3-cli-manifest.md)
- [p3b-12-plugin-anydoc.md](active/p3b-12-plugin-anydoc.md)
- [p3b-13-apple-macos.md](active/p3b-13-apple-macos.md)
- [p3b-13a-apple-foundation.md](active/p3b-13a-apple-foundation.md)
- [p3b-13b-apple-gql-schema-cli-core.md](active/p3b-13b-apple-gql-schema-cli-core.md)
- [p3b-13c-apple-permissions-calendar-phone.md](active/p3b-13c-apple-permissions-calendar-phone.md)
- [p3b-13d-apple-notes-mail-clock.md](active/p3b-13d-apple-notes-mail-clock.md)
- [p3b-13e-apple-notifications-bundle.md](active/p3b-13e-apple-notifications-bundle.md)
- [p3b-13f-apple-tiers-bins.md](active/p3b-13f-apple-tiers-bins.md)
- [p4-distributed-controller-worker.md](active/p4-distributed-controller-worker.md)
- [p4-loop-convergence.md](active/p4-loop-convergence.md)
- [p4-memory-history.md](active/p4-memory-history.md)
- [p4-node-stall-recovery.md](active/p4-node-stall-recovery.md)
- [p4-runner-core.md](active/p4-runner-core.md)
- [p4-runner-nested-fanout.md](active/p4-runner-nested-fanout.md)
- [p4-session-store.md](active/p4-session-store.md)
- [p4-specialist-surface-observe.md](active/p4-specialist-surface-observe.md)
- [p4-workflow-model-validate.md](active/p4-workflow-model-validate.md)
- [p4a-01-workspace-scaffolds-sqlitex.md](active/p4a-01-workspace-scaffolds-sqlitex.md)
- [p4a-02-noko-workflow.md](active/p4a-02-noko-workflow.md)
- [p4a-03-noko-memory.md](active/p4a-03-noko-memory.md)
- [p4a-04-noko-session.md](active/p4a-04-noko-session.md)
- [p4a-05-noko-store-sqlite.md](active/p4a-05-noko-store-sqlite.md)
- [p4a-06-noko-loop.md](active/p4a-06-noko-loop.md)
- [p4b-01-workspace-scaffolds-archtest.md](active/p4b-01-workspace-scaffolds-archtest.md)
- [p4b-02-noko-session-contracts.md](active/p4b-02-noko-session-contracts.md)
- [p4b-03-noko-store-sqlite-extensions.md](active/p4b-03-noko-store-sqlite-extensions.md)
- [p4b-04-noko-surface.md](active/p4b-04-noko-surface.md)
- [p4b-05-noko-observe.md](active/p4b-05-noko-observe.md)
- [p4b-06-noko-distributed.md](active/p4b-06-noko-distributed.md)
- [p4b-07-noko-specialist.md](active/p4b-07-noko-specialist.md)
- [p4b-08-noko-runner-core-watchdog.md](active/p4b-08-noko-runner-core-watchdog.md)
- [p4b-09-noko-runner-nested-fanout-e1.md](active/p4b-09-noko-runner-nested-fanout-e1.md)
- [p5-01-workspace-scaffolds-archtest.md](active/p5-01-workspace-scaffolds-archtest.md)
- [p5-02-noko-fsafe-ops.md](active/p5-02-noko-fsafe-ops.md)
- [p5-03-noko-work.md](active/p5-03-noko-work.md)
- [p5-04-noko-retention.md](active/p5-04-noko-retention.md)
- [p5-05-noko-dirtxn.md](active/p5-05-noko-dirtxn.md)
- [p5-dirtxn-retention.md](active/p5-dirtxn-retention.md)
- [p5-pkg-registry.md](active/p5-pkg-registry.md)
- [p5-work-runtime.md](active/p5-work-runtime.md)
- [p6-acp-agents-typed-providers.md](active/p6-acp-agents-typed-providers.md)
- [p6-closeout-ledger.md](active/p6-closeout-ledger.md)
- [p6-cursor-opencode-acp.md](active/p6-cursor-opencode-acp.md)
- [p6-media-http-tts.md](active/p6-media-http-tts.md)
- [p6-plugin-host-catalog.md](active/p6-plugin-host-catalog.md)
- [p6-sandbox-publicweb.md](active/p6-sandbox-publicweb.md)
- [p6-server-http-graphql.md](active/p6-server-http-graphql.md)
- [p7-ask-routing.md](active/p7-ask-routing.md)
- [p7-bot-drone-orchestration.md](completed/p7-bot-drone-orchestration.md)
- [p7-bots-pairing.md](completed/p7-bots-pairing.md)
- [p7-tailcat-mesh-delegation.md](completed/p7-tailcat-mesh-delegation.md)
- [p7-tasks-knowledge-stores.md](completed/p7-tasks-knowledge-stores.md)
- [p8-gpui-plugins-agents-packaging.md](active/p8-gpui-plugins-agents-packaging.md)
- [p8-gpui-shell-navigation.md](active/p8-gpui-shell-navigation.md)
- [p8-gpui-workflow-watchdog-views.md](active/p8-gpui-workflow-watchdog-views.md)
- [p9-lean-oracle-differential-tests.md](completed/p9-lean-oracle-differential-tests.md)
- [plan-wave-2-acp-tool-kit-aiagents-dispatch.json](active/plan-wave-2-acp-tool-kit-aiagents-dispatch.json)
- [plan-wave-4-plugins-social-web-apple-dispatch.json](active/plan-wave-4-plugins-social-web-apple-dispatch.json)
- [plan-wave5-workflow-runner-watchdog-dispatch.json](active/plan-wave5-workflow-runner-watchdog-dispatch.json)
- [plan-wave7-server-cli-bots-ask-dispatch.json](active/plan-wave7-server-cli-bots-ask-dispatch.json)
- [plan-wave8-gpui-schedule-cutover-dispatch.json](active/plan-wave8-gpui-schedule-cutover-dispatch.json)
- [w1-lean-cliargs.md](active/w1-lean-cliargs.md)
- [w1-lean-cron-routine.md](active/w1-lean-cron-routine.md)
- [w1-lean-foundation-hub.md](active/w1-lean-foundation-hub.md)
- [w1-lean-fsafe-flock.md](active/w1-lean-fsafe-flock.md)
- [w1-lean-httpx-retry.md](active/w1-lean-httpx-retry.md)
- [wave4-lean-s3-anydoc-apple.md](active/wave4-lean-s3-anydoc-apple.md)
- [wave4-lean-social-tier.md](active/wave4-lean-social-tier.md)
- [wave4-lean-web-guard.md](active/wave4-lean-web-guard.md)
- [wave4-lean-webhooky.md](active/wave4-lean-webhooky.md)
- [wave4-lean-wiring.md](active/wave4-lean-wiring.md)
- [wave4-plans-messaging-web.md](active/wave4-plans-messaging-web.md)
- [wave4-plans-social.md](active/wave4-plans-social.md)
- [wave4-plans-storage-apple.md](active/wave4-plans-storage-apple.md)
- [wave7-lean-ask-router.md](active/wave7-lean-ask-router.md)
- [wave7-lean-bot-pairing.md](active/wave7-lean-bot-pairing.md)
- [wave7-lean-plugin-system.md](active/wave7-lean-plugin-system.md)
- [wave7-lean-server-publicweb.md](active/wave7-lean-server-publicweb.md)
- [wave7-lean-wiring.md](active/wave7-lean-wiring.md)
- [wave7-plans-p6-plugin-p7-cli.md](active/wave7-plans-p6-plugin-p7-cli.md)
- [wave7-plans-p6-server-sandbox.md](active/wave7-plans-p6-server-sandbox.md)
- [wave7-plans-p7-bots-ask.md](active/wave7-plans-p7-bots-ask.md)

### Completed

- [.gitkeep](completed/.gitkeep)
- [cli-skills-01-root-and-workflow.md](completed/cli-skills-01-root-and-workflow.md)
- [cli-skills-02-services-and-catalog.md](completed/cli-skills-02-services-and-catalog.md)
- [cli-skills-03-maintenance-config-security.md](completed/cli-skills-03-maintenance-config-security.md)
- [cli-skills-04-extensions.md](completed/cli-skills-04-extensions.md)
- [cli-skills-05-embed-and-cli-dispatch.md](completed/cli-skills-05-embed-and-cli-dispatch.md)
- [cli-skills-06-skill-integration-tests.md](completed/cli-skills-06-skill-integration-tests.md)
- [cli-skills-07-help-contract-and-docs-sync.md](completed/cli-skills-07-help-contract-and-docs-sync.md)
- [d20-git-config-admission.md](completed/d20-git-config-admission.md)
- [d20-git-transport-no-effect.md](completed/d20-git-transport-no-effect.md)
- [d39-13a-tests-workflow-package-run.md](completed/d39-13a-tests-workflow-package-run.md)
- [p0-01-workspace-buildinfo-clock.md](completed/p0-01-workspace-buildinfo-clock.md)
- [p0-02-noko-redact.md](completed/p0-02-noko-redact.md)
- [p0-03-noko-fsafe.md](completed/p0-03-noko-fsafe.md)
- [p0-04-noko-flock.md](completed/p0-04-noko-flock.md)
- [p0-05-noko-httpx.md](completed/p0-05-noko-httpx.md)
- [p0-06-noko-retry.md](completed/p0-06-noko-retry.md)
- [p0-07-noko-archtest.md](completed/p0-07-noko-archtest.md)
- [p2-05-agent-inproc.md](completed/p2-05-agent-inproc.md)
- [p2-09-codex-driver.md](completed/p2-09-codex-driver.md)
- [p2-10-usage-dispatch-cli-bin.md](completed/p2-10-usage-dispatch-cli-bin.md)
- [p5-06-noko-registry.md](completed/p5-06-noko-registry.md)
- [p5-07-noko-pkg.md](completed/p5-07-noko-pkg.md)
- [p6-page-state.md](completed/p6-page-state.md)
- [p7-cli-noko-root.md](completed/p7-cli-noko-root.md)
- [w3-lean-google-docs-cal-mkt-svc.md](completed/w3-lean-google-docs-cal-mkt-svc.md)
- [w3-lean-google-gmail-oauth.md](completed/w3-lean-google-gmail-oauth.md)
- [w3-lean-productivity-notion-wrike.md](completed/w3-lean-productivity-notion-wrike.md)
- [w3-lean-productivity-ocr-yt-hubs.md](completed/w3-lean-productivity-ocr-yt-hubs.md)
- [w6-lean-dirtxn-atomicity.md](completed/w6-lean-dirtxn-atomicity.md)
- [w6-lean-pkg-registry-resolve.md](completed/w6-lean-pkg-registry-resolve.md)
- [w6-lean-retention-policy.md](completed/w6-lean-retention-policy.md)
- [w6-lean-runtime-hub.md](completed/w6-lean-runtime-hub.md)
- [w6-lean-work-runtime.md](completed/w6-lean-work-runtime.md)
- [wave2-lean-acp.md](completed/wave2-lean-acp.md)
- [wave2-lean-agent-driver-policy.md](completed/wave2-lean-agent-driver-policy.md)
- [wave2-lean-codex-isolated-resume.md](completed/wave2-lean-codex-isolated-resume.md)
- [wave2-lean-gatewaykit.md](completed/wave2-lean-gatewaykit.md)
- [wave2-lean-wiring.md](completed/wave2-lean-wiring.md)
- [wave2-plans-p1-acp-tool-kit.md](completed/wave2-plans-p1-acp-tool-kit.md)
- [wave2-plans-p1-oauth-p2-core.md](completed/wave2-plans-p1-oauth-p2-core.md)
- [wave2-plans-p2-codex-agent-cli.md](completed/wave2-plans-p2-codex-agent-cli.md)
- [wave5-lean-loop.md](completed/wave5-lean-loop.md)
- [wave5-lean-nested-distributed.md](completed/wave5-lean-nested-distributed.md)
- [wave5-lean-runner-watchdog.md](completed/wave5-lean-runner-watchdog.md)
- [wave5-lean-session-store.md](completed/wave5-lean-session-store.md)
- [wave5-lean-specialist.md](completed/wave5-lean-specialist.md)
- [wave5-lean-wiring.md](completed/wave5-lean-wiring.md)
- [wave5-lean-workflow.md](completed/wave5-lean-workflow.md)
- [wave5-p4-plans-nested-distributed.md](completed/wave5-p4-plans-nested-distributed.md)
- [wave5-p4-plans-runner-watchdog.md](completed/wave5-p4-plans-runner-watchdog.md)
- [wave5-p4-plans-session-loop.md](completed/wave5-p4-plans-session-loop.md)
- [wave5-p4-plans-specialist-surface.md](completed/wave5-p4-plans-specialist-surface.md)
- [wave5-p4-plans-workflow-memory.md](completed/wave5-p4-plans-workflow-memory.md)
- [wave8-lean-audit.md](completed/wave8-lean-audit.md)
- [wave8-lean-gpui.md](completed/wave8-lean-gpui.md)
- [wave8-lean-wiring.md](completed/wave8-lean-wiring.md)
- [wave8-p8-plans-plugins-packaging.md](completed/wave8-p8-plans-plugins-packaging.md)
- [wave8-p8-plans-shell-watchdog.md](completed/wave8-p8-plans-shell-watchdog.md)
- [wave8-p9-p10-plans-oracle-cutover.md](completed/wave8-p9-p10-plans-oracle-cutover.md)
- [wave8-schedule-master.md](completed/wave8-schedule-master.md)
