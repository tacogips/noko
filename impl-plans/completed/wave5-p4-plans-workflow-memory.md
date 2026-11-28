# Wave 5 Child Plan: Phase 4 Plans for Workflow Model/Validation & Memory/History

**Plan ID**: `wave5-p4-plans-workflow-memory`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§1, §2, §3, §4, §12, §13), `design-docs/specs/design-node-stall-recovery.md` (§2, §3), `design-docs/specs/decisions.md` (D1–D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, idiomatic Rust Phase 4 implementation plan documents covering `noko-workflow` and `noko-memory`:
1. `impl-plans/active/p4-workflow-model-validate.md`
2. `impl-plans/active/p4-memory-history.md`

These plans translate the accepted Wave 5 design specifications into concrete, executable Rust implementation blueprints (traits, algebraic enums, newtypes, validation boundaries, storage schemas, test matrices, and verification commands) achieving 100% capability coverage of `vemna` and `riela` while applying D12 (no `"gateway"` in user-facing surface), D15/D19 (idiomatic Rust, no Swift/Go quirks), D16 (Apple commands excluded from workflow plugins), D18 (Node Stall Watchdog policy & 3-boundary validation), D20 (rename `addon` -> `plugin`, `herdr`-style manifest actions), and D21 (upstream defect remediation).

### Reference Sources to Imitate / Trace (Read-Only)
- Plan format & template: `impl-plans/templates/plan-template.md`, `impl-plans/README.md` (keep each plan < 600 lines, hard cap < 1,000 lines, no full function bodies).
- `noko-workflow` upstream refs: `/Users/taco/gits/tacogips/vemna/internal/workflow/*`, `vemna/internal/diagnostics/*`, `vemna/internal/cron/*`, `vemna/internal/routine/overlap*`, `vemna/impl-plans/completed/p4-core-{model-workflow,model-contracts,model-evaluation,validate-raw,validate-semantic}.md`, and `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/WorkflowInstalledAddonRequirements.swift` + `riela/Sources/RielaAddons/*`.
- `noko-memory` upstream refs: `/Users/taco/gits/tacogips/vemna/internal/{memory,history,kvstore,cache,retention,routine}/*`, `vemna/impl-plans/completed/p4-memory-{store,history,evolution,kvcache}.md`, `vemna/impl-plans/completed/p4-core-schedule-retention.md`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT include full Rust function bodies or complete implementation code blocks; specify module trees, trait/struct/enum signatures, invariants, pitfalls, test matrices, and verification commands only.
- Write in English with zero emojis. Do NOT run git commits, branches, or worktrees.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p4-workflow-model-validate.md` (Crate: `noko-workflow`)
Must specify subtasks, module paths (`crates/noko-workflow/src/...`), key Rust signatures, invariants, and test matrices covering:
1. **Cycle-Free Leaf Types** (`placement.rs`, `loop_model.rs`, `loop_evidence.rs`, `handover.rs`, `review_finding.rs`): Owned by `noko-workflow` so the workspace crate DAG (`noko-workflow -> noko-session -> {noko-store-sqlite, noko-loop, noko-distributed} -> {noko-runner, noko-specialist, noko-observe}`) is strictly acyclic.
2. **Authored & Materialized Models** (`model/`):
   - Validated newtypes (`WorkflowId`, `NodeId`, `StepId`, `TransitionLabel`, `PluginId`).
   - `AuthoredWorkflow` (optional `steps` synthesized 1:1 from `nodes`, `extends`, `defaults`, `nodes[]`, `steps[]`, `transitions[]`, `loop`, `trigger_defaults`, `admission`) -> immutable `WorkflowDefinition`.
   - `NodeKind` algebraic enum (`Agent`, `Command`, `Container`, `Plugin` with `#[serde(alias = "addon")]`, `Projection`, `Sleep`) and `PluginContainerPolicy` (canonical `plugin` naming per D20; deserialization aliases for `"addon"`, `"addonId"`, `vemna/<name>`, `riela/<name>`; rejecting `kaiba/*` and standalone Apple commands per D16).
   - `TransitionTarget` algebraic enum (`Local`, `CrossWorkflow`, `DynamicWorkflow`, `Fanout`).
   - `StallRecoveryPolicy` (`Option<T>` override struct + `ResolvedStallPolicy`) with 4-layer precedence (`RunRequest > StepRef > NodeRef > Defaults > built-in defaults`) per `design-node-stall-recovery.md` §2.
3. **Three-Boundary Validation Pipeline** (`validate/`):
   - **Raw JSON (`validate_authored_bytes`)**: distinguishes missing vs. `null`, strict int vs. float, booleans, unknown keys inside strict objects including `stallRecovery`.
   - **Typed Authored (`validate_authored_typed`)**: field-local `stallRecovery` bounds (`check_interval_seconds >= 5`, `stall_threshold_seconds >= 5`, `nudge_grace_seconds >= 1`, `max_nudges >= 0`, `max_handover_restarts >= 0`, `strategy` in `nudge|rerun`, trimmed non-empty `nudge_prompt`, valid Rust-native `handover_prompt_template` syntax), typed fanout/overlap/session policy checks.
   - **Materialized Semantic (`DefaultValidator::validate` / `validate_with_payloads`)**:
     - Duplicate node/step IDs, reference closure (`entry_step_id`, manager refs, `to_step_id`, `resume_step_id`, `join_step_id`), mutual exclusions (`plugin.sandbox` vs. `plugin.container`, `projection` vs. remote `placement`, native structured output vs. incompatible session reuse).
     - Post-materialization `stall_threshold_seconds >= check_interval_seconds` per materialized step (including synthesized 1:1 steps; pinning all 4 inheritance cases from `design-node-stall-recovery.md` §3).
     - **Trusted Plugin & Manifest Action Validation (`ValidationContext`, W5-DES-04)**: admits either an allowed built-in/official catalog entry OR **exactly one** (`matches.len() == 1`) **enabled** pre-resolved `ResolvedPluginAction` (`canonical_id`, `package_id`, `action_name`, `version`, `integrity_digest`, `manifest_root`, `entrypoint`, `enabled`) from trusted host/runner resolution (no node-side registry discovery; no Swift native-bundle ABI; D16 Apple exclusion enforced), binding `AuthorizedPluginTarget` onto the validated step context for dispatch. Rejects missing, disabled, ambiguous (`matches.len() > 1`), version-mismatched, integrity-mismatched, `kaiba/*`, and Apple plugin refs before dispatch.
     - Output contract schema preflight (`jsonSchema` / `jsonSchemaFrom`, reserved `handover` key, conditional-label rules), literal plugin template dependency walk (stop set: `git-commit`, `git-push`, `git-publish-branch`), mutually exclusive entry mode (`fresh`, `resume`, `rerun`).
4. **Resolution & Evaluation Engines**: `inherit` (acyclic `extends`), `requirements` (`unsupported_features`), `expr` (lexer + recursive-descent branch evaluator), `inputfilter` (mention/channel + pluggable `JsEvaluator` trait), `retry` (deterministic jitter + `[rielaRetry ...]` suffix + template refs), `fanout` (RFC 6901 JSON Pointer `items_from`/`context_from`, `select_wave`, `ChangeEvidence`), `dynamic` / `resolve` / `instance`, `cron` (6-field cron, `PreviousOccurrence` up to 9-year lookback with DST, `MaximumCatchUpSeconds = 3600`, `ExpressionEvery`), `overlap` (`Skip | CancelRunning | Queue(max_queued) | Concurrent(max_concurrent)`), and `diagnostics`.
5. **Lean 4 Traceability**: Cross-reference `formal/NokoSpec/Core/WorkflowGraph.lean` and `formal/NokoSpec/Core/WorkflowValidate.lean`.

### Deliverable 2: `impl-plans/active/p4-memory-history.md` (Crate: `noko-memory`)
Must specify subtasks, module paths (`crates/noko-memory/src/...`), key Rust signatures, invariants, and test matrices covering:
1. **Per-ID SQLite Memory Record Store** (`store.rs`, `schema.rs`, `attachments.rs`): `<root>/<memory_id>.sqlite`, pragma profile (`busy_timeout = 5000`, `foreign_keys = ON`, `auto_vacuum = INCREMENTAL` on new DBs, non-WAL journal mode, schema version `7`, migrations `3->4->5->6->7`), access audit (`memory_entry_references` with shared `referenced_at`), missing DB reads returning empty without creating files/dirs, SHA-256 attachment integrity with symlink/hardlink refusal via `PinnedRoot`.
2. **Reusable Versioned History Engine** (`history.rs`, `snapshot.rs`): External head mode (live `memory_entries` row verified by SHA-256 & byte length) and stored head mode (reused by `noko-store-sqlite` definition store); canonical sorted-key JSON & SHA-256; commit/undo/redo/reconstruct/diff/import/retention (`apply_retention`, `retain_versions`), lazy legacy schema 4..6 reverse-delta conversion, irreversible retirement under `BEGIN EXCLUSIVE` + `busy_timeout = 0` + `PRAGMA locking_mode = EXCLUSIVE`, CAS snapshots (`MemorySnapshot`) with expiring retention pins.
3. **KV Store & Write-Intent Store** (`kvstore.rs`, `write_intent.rs`): Per-`store_id` SQLite (`busy_timeout = 5000`, non-WAL, `user_version = 0`), `(scope <= 512B, key <= 1024B)`, prefix scans, `BEGIN IMMEDIATE` `compare_exchange` (`expected == None` distinct from JSON `null`); two-slot alternating `WriteIntentStore` (`write-intents-v1`, payload `<= 16 MiB`, `owner_sha256`, 8-attempt CAS bound -> `IntentError::Contended`, canonical root + `0700`/`0600` single-link checks).
4. **Bounded Retrieval Cache** (`cache.rs`): `RICH` `application_id` (`user_version` in `0..=2`, else fail-closed `ForeignDatabase`), `journal_mode = DELETE`, `auto_vacuum = FULL`, `secure_delete = ON`, `0700`/`0600`, fixed TTL (`1..=31_536_000s`, default `86_400s`), shared byte cap (`1..=68_719_476_736`, default `256 MiB`) with LRU eviction, revision-checked delete/protect, protected-capacity guard, bounded maintenance, reserved `x-plugin-` cache ID detection (with legacy `x-gateway-` wire-compatibility recognition, never exposing `"gateway"` in user-facing diagnostics per D12/D20).
5. **Routine Store, Retention Planner & Data GC** (`routine.rs`, `retention.rs`, `gc.rs`): SQLite scheduled routines (`Active | Disabled | Completed`), overlap/event binding linkage, pure retention config parser, log & terminal session family retention planners respecting pins and active runs, safe GC over aged logs, handover artifacts, git refs, and task scratch directories via injected `Clock` and `PinnedRoot`.

---

## Pitfalls to Avoid
- Do NOT mirror Go `internal/` layout, `context.Context`, `swiftjson`, or `swiftstring` (D15/D19, `U-P4-08`).
- Do NOT use `"addon"` as the primary Rust type/CLI name or `"gateway"` in user-facing diagnostics (D12/D20); preserve wire aliases strictly via serde deserialization aliases.
- Do NOT allow node-side plugin registry discovery; `ValidationContext` receives pre-resolved `ResolvedPluginAction` entries from the host/runner.
- Keep each `p4-*.md` file under 600 lines (hard cap < 1,000 lines) with zero full Rust function implementations.

---

## Parallel Execution and Edit Safety Protocol
- Read the latest `design-docs/specs/design-workflow-runner.md` and `design-docs/specs/design-node-stall-recovery.md` before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/active/p4-workflow-model-validate.md`
  - `impl-plans/active/p4-memory-history.md`
  - `impl-plans/active/wave5-p4-plans-workflow-memory.md` (Progress Log & checkboxes only)

---

## Verification Commands and Required Evidence

```bash
test -s impl-plans/active/p4-workflow-model-validate.md \
  && test -s impl-plans/active/p4-memory-history.md \
  && wc -l impl-plans/active/p4-workflow-model-validate.md impl-plans/active/p4-memory-history.md \
  && rg -n 'AuthorizedPluginTarget|ResolvedPluginAction|StallRecoveryPolicy|WorkflowInstalledAddonRequirements|WorkflowGraph|WorkflowValidate' impl-plans/active/p4-workflow-model-validate.md \
  && rg -n 'HistoryEngine|WriteIntentStore|RetrievalCache|x-plugin-|RoutineStore|MemorySnapshot' impl-plans/active/p4-memory-history.md
```
Expected evidence: both files exist and are non-empty, each line count is `< 1000`, and both `rg` checks exit `0` confirming all required symbols and traceability references are present.

---

## Completion Criteria
- [x] `impl-plans/active/p4-workflow-model-validate.md` written with complete `noko-workflow` crate specs, D12/D16/D18/D19/D20/D21 compliance, `AuthorizedPluginTarget` contract, test matrix, and verification commands.
- [x] `impl-plans/active/p4-memory-history.md` written with complete `noko-memory` crate specs, schema/pragma profiles, `HistoryEngine`, `KvStore`, `WriteIntentStore`, `RetrievalCache`, `RoutineStore`, retention/GC, test matrix, and verification commands.
- [x] Verification command passes with exit status `0` and both files under 1,000 lines.
- [x] Progress Log below updated with session notes and verification output.

---

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Trigger**: Wave 4 `implementation-wave-outcome` (`tmp/gemini-neon-terra-waves/gemini-neon-terra-design-and-implement-review-loop-session-1/wave-004/wave-summary.json`, `reason: blocked-wave-scope-or-contract`, `previousCheckpointCommit: 1fc324467288f61feff08c47222fa1166876423e`).
- **Blocker Resolved**: Step 6 blocked on workflow admission because the previous checkpoint manifest (`impl-plans/active/plan-wave5-workflow-runner-watchdog-dispatch.json`) declared `"workflowMode": "design-and-implement"` rather than `"issue-resolution"`.
- **Additive Authority and Admission Contract**:
  - **Authorized Workflow Mode**: Amended checkpoint manifest `workflowMode` is set to `"issue-resolution"` for `PLAN-WAVE-5` under `gemini-neon-terra-design-and-implement-review-loop`.
  - **Scope vs. Mode Clarification**: The `"PLANNING + LEAN 4 SPECIFICATION PHASE ONLY"` constraint prohibits editing Rust production code in `src/` or `Cargo.toml` during Wave 5; it is a deliverable scope boundary, NOT a `planning-only` workflow mode that blocks Step 6 execution. All 10 sibling Wave 5 plans (`wave5-p4-plans-nested-distributed`, `wave5-lean-session-store`, `wave5-lean-specialist`, `wave5-p4-plans-session-loop`, `wave5-p4-plans-specialist-surface`, `wave5-lean-loop`, `wave5-lean-runner-watchdog`, `wave5-lean-nested-distributed`, `wave5-p4-plans-runner-watchdog`, `wave5-lean-workflow`) have already been executed and accepted under `workflowMode: "issue-resolution"`.
  - **Step 6 Execution Authority**: Upon confirming `"workflowMode": "issue-resolution"` in `impl-plans/active/plan-wave5-workflow-runner-watchdog-dispatch.json`, Step 6 is authorized and required to author `impl-plans/active/p4-workflow-model-validate.md` and `impl-plans/active/p4-memory-history.md`, run the declared verification command, and update this plan's Progress Log.
  - **Write Scope and Dependencies**: Unchanged (`dependsOn: []`, `writePaths: ["impl-plans/active/p4-workflow-model-validate.md", "impl-plans/active/p4-memory-history.md", "impl-plans/active/wave5-p4-plans-workflow-memory.md"]`, `sharedPaths: []`, `artifactRoots: []`). Disjoint from the only other remaining pending plan (`wave5-lean-wiring`).
  - **Design Impact**: None; `design-docs/specs/design-workflow-runner.md` and `design-docs/specs/design-node-stall-recovery.md` remain unchanged.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Checkpoint Amendment Round 1)
**Tasks Completed**: Added `Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)` establishing `workflowMode: "issue-resolution"` and clarifying that the Wave 5 `src/`/`Cargo.toml` restriction is a deliverable scope constraint rather than a Step 6 workflow-mode block.
**Tasks In Progress**: Ready for Step 5 review, amended checkpoint commit, and redispatch in parallel with `wave5-lean-wiring`.
**Blockers**: None.

### Session: 2026-11-28 (Workflow and Memory Plans)
**Tasks Completed**: Authored both scoped Phase 4 plans and their contracts, test matrices, and future implementation verification commands.
**Verification**: Assigned document gate exited 0; workflow plan 115 lines and memory plan 137 lines. Complete output: `tmp/plan-wave5-workflow-runner-watchdog/wave5-p4-plans-workflow-memory/verification-final.log`.
**Blockers**: None. Phase 4 Rust implementation and formal review are downstream.
