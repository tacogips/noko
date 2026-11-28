# Wave 5 Child Plan: Lean 4 Core Module Aggregation & Root Wiring

**Plan ID**: `wave5-lean-wiring`
**Status**: Completed
**Wave**: 2 (serial, depends on all 6 Wave 1 `wave5-lean-*` plans)
**Depends On**: `wave5-lean-workflow`, `wave5-lean-session-store`, `wave5-lean-loop`, `wave5-lean-runner-watchdog`, `wave5-lean-nested-distributed`, `wave5-lean-specialist`
**Design References**: `design-docs/specs/design-workflow-runner.md` (§11), `design-docs/specs/design-node-stall-recovery.md` (§11), `design-docs/specs/decisions.md` (D17, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Wire all 10 Wave 1 Lean 4 Core specification modules into the `NokoSpec` Lake library and execute the complete Wave 5 formal verification build gate:
1. Create `formal/NokoSpec/Core.lean` importing all 10 `NokoSpec.Core.*` modules.
2. Update `formal/NokoSpec.lean` to retain all 6 existing `NokoSpec.Common.*` imports and add `import NokoSpec.Core`.
3. Run the full serial `cd formal && lake build` (`-DwarningAsError=true` configured in `formal/lakefile.toml`) plus per-module import verification and zero `sorry`/`admit` scan across the entire `formal/NokoSpec` tree.

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, any of the 10 `formal/NokoSpec/Core/*.lean` files, `design-docs/`, `src/`, `Cargo.toml`, or any sibling plan file.
- If a compilation failure is discovered inside a `formal/NokoSpec/Core/*.lean` module, report it clearly as a blocker rather than editing outside `writePaths`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `formal/NokoSpec/Core.lean`
Exact 10 module imports (one per line, no extra unused declarations):
```lean
import NokoSpec.Core.WorkflowGraph
import NokoSpec.Core.WorkflowValidate
import NokoSpec.Core.SessionStore
import NokoSpec.Core.LoopPolicy
import NokoSpec.Core.LoopConvergence
import NokoSpec.Core.RunnerCore
import NokoSpec.Core.NodeStallWatchdog
import NokoSpec.Core.NestedFanout
import NokoSpec.Core.DistributedLeaseFence
import NokoSpec.Core.SpecialistStore
```

### Deliverable 2: `formal/NokoSpec.lean`
Retain all 6 existing `NokoSpec.Common.*` imports unchanged and add `import NokoSpec.Core`:
```lean
import NokoSpec.Common.AssocMap
import NokoSpec.Common.ListLemmas
import NokoSpec.Common.Rel
import NokoSpec.Common.WriteRetry
import NokoSpec.Common.GoogleTokenSource
import NokoSpec.Common.TomlSubset
import NokoSpec.Core
```

---

## Parallel Execution and Edit Safety Protocol
- Runs in Wave 2 strictly AFTER all 6 `wave5-lean-*` Wave 1 plans succeed.
- Read `formal/NokoSpec.lean` freshly before editing to confirm all 6 `NokoSpec.Common.*` imports are preserved verbatim.
- Touch ONLY this plan's declared `writePaths`:
  - `formal/NokoSpec/Core.lean` (tracked source path)
  - `formal/NokoSpec.lean` (tracked source path)
  - `formal/.lake/build` (authorized artifact root for generated `lake build` output; gitignored, never committed)
  - `impl-plans/active/wave5-lean-wiring.md` (tracked source path)

---

## Verification Commands and Required Evidence

```bash
rg -qx 'import NokoSpec\.Core' formal/NokoSpec.lean \
  && (for module in WorkflowGraph WorkflowValidate SessionStore LoopPolicy LoopConvergence RunnerCore NodeStallWatchdog NestedFanout DistributedLeaseFence SpecialistStore; do \
        rg -qx "import NokoSpec\.Core\.${module}" formal/NokoSpec/Core.lean || exit 1; \
      done) \
  && (cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean)
```
Expected evidence:
- All 10 `import NokoSpec.Core.<Module>` lines exist verbatim in `formal/NokoSpec/Core.lean`.
- `import NokoSpec.Core` and all 6 `NokoSpec.Common.*` imports exist in `formal/NokoSpec.lean`.
- `cd formal && lake build` succeeds cleanly with exit status `0` under `-DwarningAsError=true` (compiling all Common + Core modules).
- `grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean` finds zero matches (negated check exits `0`).

---

## Completion Criteria
- [x] `formal/NokoSpec/Core.lean` created with all 10 `NokoSpec.Core.*` imports.
- [x] `formal/NokoSpec.lean` updated retaining all 6 `NokoSpec.Common.*` imports and adding `import NokoSpec.Core`.
- [x] Full verification gate passes with exit status `0`, zero warnings, and zero `sorry`/`admit`.
- [x] Progress Log updated.

---

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Trigger**: Wave 4 `implementation-wave-outcome` (`tmp/gemini-neon-terra-waves/gemini-neon-terra-design-and-implement-review-loop-session-1/wave-004/wave-summary.json`, `reason: blocked-wave-scope-or-contract`, `previousCheckpointCommit: 1fc324467288f61feff08c47222fa1166876423e`).
- **Blocker Resolved**: Step 6 blocked on workflow admission because the previous checkpoint manifest (`impl-plans/active/plan-wave5-workflow-runner-watchdog-dispatch.json`) declared `"workflowMode": "design-and-implement"` rather than `"issue-resolution"`.
- **Additive Authority and Admission Contract**:
  - **Authorized Workflow Mode**: Amended checkpoint manifest `workflowMode` is set to `"issue-resolution"` for `PLAN-WAVE-5` under `gemini-neon-terra-design-and-implement-review-loop`.
  - **Scope vs. Mode Clarification**: The `"PLANNING + LEAN 4 SPECIFICATION PHASE ONLY"` constraint prohibits editing Rust production code in `src/` or `Cargo.toml` during Wave 5; it is a deliverable scope boundary, NOT a `planning-only` workflow mode that blocks Step 6 execution. All 6 Lean dependency plans (`wave5-lean-workflow`, `wave5-lean-session-store`, `wave5-lean-loop`, `wave5-lean-runner-watchdog`, `wave5-lean-nested-distributed`, `wave5-lean-specialist`) and 4 Phase 4 plan-authoring siblings have already been executed and accepted under `workflowMode: "issue-resolution"` and are recorded in `acceptedDependencies`.
  - **Step 6 Execution Authority**: Upon confirming `"workflowMode": "issue-resolution"` in `impl-plans/active/plan-wave5-workflow-runner-watchdog-dispatch.json`, Step 6 is authorized and required to create `formal/NokoSpec/Core.lean`, update `formal/NokoSpec.lean`, run the full serial Lean verification gate (`cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean`), and update this plan's Progress Log.
  - **Write Scope and Dependencies**: Unchanged (`dependsOn: ["wave5-lean-workflow", "wave5-lean-session-store", "wave5-lean-loop", "wave5-lean-runner-watchdog", "wave5-lean-nested-distributed", "wave5-lean-specialist"]`, all satisfied via `acceptedDependencies`; `writePaths: ["formal/NokoSpec/Core.lean", "formal/NokoSpec.lean", "impl-plans/active/wave5-lean-wiring.md"]`, `sharedPaths: []`, `artifactRoots: []`). Disjoint from the only other remaining pending plan (`wave5-p4-plans-workflow-memory`), which writes only markdown plans under `impl-plans/active/` and does not touch `formal/` or invoke `lake`.
  - **Design Impact**: None; `design-docs/specs/design-workflow-runner.md` and `design-docs/specs/design-node-stall-recovery.md` remain unchanged.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 2)

- **Trigger**: Wave 6 `implementation-wave-outcome` (`tmp/gemini-neon-terra-waves/gemini-neon-terra-design-and-implement-review-loop-session-1/wave-006/wave-summary.json`, `reason: blocked-wave-scope-or-contract`, `previousCheckpointCommit: 366366a8c26fbae5bbf0c70da316bf6e25356621`).
- **Blocker Resolved**: Step 6 could not run the required serial `cd formal && lake build` verification gate within authorized write scope because `artifactRoots` was empty while `lake build` writes generated build artifacts (`.olean`, `.ilean`, `.c`, `.trace`, `.hash`, `.setup.json`) under `formal/.lake/build`.
- **Additive Write Scope and Artifact Root Contract**:
  - **Authorized `writePaths`**: `["formal/NokoSpec/Core.lean", "formal/NokoSpec.lean", "formal/.lake/build", "impl-plans/active/wave5-lean-wiring.md"]`.
  - **Authorized `sharedPaths`**: `[]`.
  - **Authorized `artifactRoots`**: `["formal/.lake/build"]` (exact match to a `writePaths` entry, absent from `sharedPaths`, disjoint from all remaining source paths, leaving 3 tracked source paths).
  - **Artifact Tracking & Gitignore Rule**: `formal/.lake/` is gitignored in `.gitignore`. The native fanout runtime tracks `formal/.lake/build` strictly as a bounded digest/count artifact manifest, never as source content. Do NOT touch `formal/lakefile.toml`, `formal/lake-manifest.json`, `formal/NokoSpec/Common/*`, or `formal/NokoSpec/Core/*.lean`.
  - **Dependencies and Sibling Status**: All 6 Lean dependency plans (`wave5-lean-workflow`, `wave5-lean-session-store`, `wave5-lean-loop`, `wave5-lean-runner-watchdog`, `wave5-lean-nested-distributed`, `wave5-lean-specialist`) plus all 5 Phase 4 plan-authoring plans (including `wave5-p4-plans-workflow-memory`, accepted in Wave 5) are recorded in `acceptedDependencies`. `wave5-lean-wiring` is the sole remaining pending plan in `impl-plans/active/plan-wave5-workflow-runner-watchdog-dispatch.json`.
  - **Step 6 Execution & Readback Instructions**: Freshly read `formal/NokoSpec/Core.lean` and `formal/NokoSpec.lean` (already written in the prior blocked run) to confirm all 10 `NokoSpec.Core.*` imports and all 6 `NokoSpec.Common.*` imports plus `import NokoSpec.Core` are present verbatim; execute the exact full verification gate in the foreground (`rg -qx 'import NokoSpec\.Core' formal/NokoSpec.lean && (for module in WorkflowGraph WorkflowValidate SessionStore LoopPolicy LoopConvergence RunnerCore NodeStallWatchdog NestedFanout DistributedLeaseFence SpecialistStore; do rg -qx "import NokoSpec\.Core\.${module}" formal/NokoSpec/Core.lean || exit 1; done) && (cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean)`) capturing complete output to a log under `tmp/plan-wave5-workflow-runner-watchdog/wave5-lean-wiring/`; check off the remaining Completion Criteria checkbox and update the Progress Log. If `lake build` reports a diagnostic inside any `formal/NokoSpec/Core/*.lean` module, report it as a blocker without editing outside `writePaths`.
  - **Design Impact**: None; `design-docs/specs/design-workflow-runner.md` and `design-docs/specs/design-node-stall-recovery.md` remain unchanged.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Waiting for Wave 1 Lean module plans.
**Blockers**: None.

### Session: 2026-11-28 (Checkpoint Amendment Round 1)
**Tasks Completed**: Added `Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)` establishing `workflowMode: "issue-resolution"` and confirming all 6 `wave5-lean-*` dependencies are accepted in `acceptedDependencies`.
**Tasks In Progress**: Ready for Step 5 review, amended checkpoint commit, and redispatch in parallel with `wave5-p4-plans-workflow-memory`.
**Blockers**: None.

### Session: 2026-11-28 (Wiring Implementation)
**Tasks Completed**: Added the ten Core imports and root Core import, preserving all six Common imports. The read-only import and proof scan passed (exit 0; `tmp/plan-wave5-workflow-runner-watchdog/wave5-lean-wiring/imports-and-proof-scan.log`).
**Tasks In Progress**: Full serial Lake build and verification gate.
**Blockers**: The build writes generated files under `formal/.lake/build`, but this dispatch declares no artifact roots. A checkpoint amendment authorizing that build output is required before running the exact gate.

### Session: 2026-11-28 (Checkpoint Amendment Round 2)
**Tasks Completed**: Added `Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 2)` authorizing `formal/.lake/build` in `writePaths` and `artifactRoots`, and moved Wave 5 accepted plan `wave5-p4-plans-workflow-memory` to `acceptedDependencies` in `impl-plans/active/plan-wave5-workflow-runner-watchdog-dispatch.json`.
**Tasks In Progress**: Ready for Step 5 review, amended checkpoint commit, and sole redispatch of `wave5-lean-wiring` to execute the full serial `cd formal && lake build` verification gate.
**Blockers**: None.

### Session: 2026-11-28 (Serial Verification)
**Tasks Completed**: The full serial import, Lake build, and proof-placeholder gate passed with exit status 0 and no warnings; complete output is in `tmp/plan-wave5-workflow-runner-watchdog/wave5-lean-wiring/full-gate-redispatch.log`. All six Common imports and ten Core imports remain present.
**Tasks In Progress**: Downstream review.
**Blockers**: None.
