# P11-REST dispositions

## Overview

These decisions implement D-P11-REST in `target/IMPL-07/p7-decisions.md`; source analysis is `target/IMPL-07/evidence/P11-REST-DESIGN/design.json`. Riela references below are read-only at 0.3.13 commit 1ef4e014. See [reference index](../references/README.md).

## Upstream-blocked surface cells

The following 44 blocked cells are excluded from Phase 11 because the upstream surface contract itself blocks them. P11-REST-BLOCKED-GUARD pins each cell and detects newly unaccounted cells. Evidence: Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175` (console, including desktop-app-owned rows at 140-175), `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225` (task mutation rows and defaults at 95-101), and `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485` (task and intent, work-runtime P1/P5); `Tests/RielaCoreTests/SurfaceCatalogTests.swift:52-90`. A cell is an operation and a surface, not an entire operation.

- CELL: `task.submit` — CLI; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.create` — CLI; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.list` — CLI; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.show` — CLI; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `console.workflow-sources` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-executions` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-execution-detail` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.execution-detail` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-create` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-action` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-environment` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-run` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-cancel-session` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-cancel` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `console.instance-reload` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:75-175`.
- CELL: `task.run` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.decide` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.handovers` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.reconcile` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.serve` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.submit` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `task.list` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `task.show` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.create` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.list` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.show` — GraphQL; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `task.run` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.decide` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.handover` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.takeover` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.answer` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.handovers` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.reconcile` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.serve` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.handover-query` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.awaiting-handover` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.heartbeat` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.report` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsCLI.swift:94-225`.
- CELL: `task.submit` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `task.list` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `task.show` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.create` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.list` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.
- CELL: `intent.show` — Library; Riela `Sources/RielaCore/SurfaceCatalog+RowsConsole.swift:440-485`.

## Dead code wiring

Wire rather than delete these existing components (D-P11-REST-DEADCODE):

- Instagram webhook: link the unused `crates/plugins/instagram/webhook` to reader and writer; gate subscription mutation behind the writer feature. Evidence: `impl-plans/active/p3b-04-plugin-instagram.md` and the read-only upstream Instagram CLI reference recorded in the analysis artifact.
- Web LLM: link `crates/plugins/web/llm` and implement the existing `LlmExtractor` integration through configuration, CLI and learning paths. Evidence: `crates/plugins/web/strategy` and `impl-plans/active/p3b-09-plugin-web.md`.
- Resend model: link `crates/plugins/resend/model` into the writer, preserve user maps and raw response passthrough. Evidence: `impl-plans/active/p3b-07-plugin-resend.md` and the currently unlinked model manifest.
- X stream: wire `crates/plugins/x/read/src/stream.rs` framing into bounded sample and filtered stream dispatch. Evidence: `impl-plans/active/p3b-03-plugin-x.md`.
- X upload: use `crates/plugins/x/write/src/upload.rs` as the shared chunked upload engine for attachments, media and OAuth1, including bounded status polling. The three paths currently duplicate INIT/APPEND/FINALIZE. Evidence: the same X plan and those source files.

## TikTok scope

D-P11-REST-TIKTOK-SCOPE fixes the writer scope at three status-update POST operations: `campaigns.status.update`, `adgroups.status.update`, and `ads.status.update`. The reader has six GET operations. Pin both catalogs in tests. Evidence: [p3b-06 §2.3](../../impl-plans/active/p3b-06-plugin-tiktok-business.md), read-only vemna `design-docs/specs/design-run13.md:165`, and `crates/plugins/tiktok-business/noko-plugin.toml`.

## Retention

Implement independent message-only retention and gc retention flags (D-P11-REST-RETENTION). Follow Riela `Sources/RielaCLI/TerminalRetentionExecutor.swift:95-260` and `Sources/RielaCore/TerminalRetentionPlan.swift`: select eligible terminal families and orphan message sets by age and byte cap, acquire locks, revalidate ownership and write message tombstones transactionally before deleting message rows; preserve session results, protect active families, and report dry-run, limits and remaining bytes. The gc command accepts scope, working directory, session store, dry-run, results/messages/logs maximum age and bytes, and text or JSON output. Defaults are results and logs older than 30 days, messages follow results, and no byte cap. Evidence: `crates/core/noko-retention/src/executor.rs`, `executor_family.rs`, `src/commands/maintenance/gc.rs`, and `testdata/parity/features/retention/surface-gc.toml`.

## Strict workflow keys

D-P11-REST-STRICT-KEYS retains strict unknown-key rejection as specified in [workflow runner design](design-workflow-runner.md) line 172. Enumerate and accept every key decoded by Riela 0.3.13, including nested authored objects, while retaining rejection of unknown keys; Riela's permissive Codable unknown-key behavior is an intentional difference. Fix diagnostics wording to accurately describe the offending key. Evidence: `crates/core/noko-workflow/src/validate.rs`, `validate/authored.rs`, and `testdata/parity/differences/workflow.toml`.
