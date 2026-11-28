# Wave 5 Child Plan: Lean 4 Core Module Aggregation & Root Wiring

**Plan ID**: `wave5-lean-wiring`
**Status**: Ready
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
  - `formal/NokoSpec/Core.lean`
  - `formal/NokoSpec.lean`
  - `impl-plans/active/wave5-lean-wiring.md`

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
- [ ] `formal/NokoSpec/Core.lean` created with all 10 `NokoSpec.Core.*` imports.
- [ ] `formal/NokoSpec.lean` updated retaining all 6 `NokoSpec.Common.*` imports and adding `import NokoSpec.Core`.
- [ ] Full verification gate passes with exit status `0`, zero warnings, and zero `sorry`/`admit`.
- [ ] Progress Log updated.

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

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Waiting for Wave 1 Lean module plans.
**Blockers**: None.

### Session: 2026-11-28 (Checkpoint Amendment Round 1)
**Tasks Completed**: Added `Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)` establishing `workflowMode: "issue-resolution"` and confirming all 6 `wave5-lean-*` dependencies are accepted in `acceptedDependencies`.
**Tasks In Progress**: Ready for Step 5 review, amended checkpoint commit, and redispatch in parallel with `wave5-p4-plans-workflow-memory`.
**Blockers**: None.
