# Wave 5 Child Plan: Lean 4 Core Specifications for WorkflowGraph & WorkflowValidate

**Plan ID**: `wave5-lean-workflow`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§3, §11), `design-docs/specs/design-node-stall-recovery.md` (§2, §3), `design-docs/specs/decisions.md` (D17, D18, D19, D20, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, sorry-free, warning-free Lean 4.36.0 specification and proof modules:
1. `formal/NokoSpec/Core/WorkflowGraph.lean` (namespace `NokoSpec.Core.WorkflowGraph`)
2. `formal/NokoSpec/Core/WorkflowValidate.lean` (namespace `NokoSpec.Core.WorkflowValidate`)

Both modules MUST be standalone over `NokoSpec.Common.*` (importing ONLY `NokoSpec.Common.{AssocMap, ListLemmas, Rel}` and Lean stdlib, NO cross-`NokoSpec.Core.*` imports) so they typecheck cleanly in Wave 1 via `lake env lean -DwarningAsError=true` with zero `.lake/build` write contention.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/AssocMap.lean` (`Map`, `lookup`, `Unique`, `ExtEq`)
- `formal/NokoSpec/Common/ListLemmas.lean` (`dedup`, `fold_invariant`, `bounded_length`)
- `formal/NokoSpec/Common/Rel.lean` (`Table`, `Txn`)
- `formal/NokoSpec/Common/WriteRetry.lean` (concise algebraic `inductive`, `decide`/`simp` proofs, zero warnings under `-DwarningAsError=true`)

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Core.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling `.lean` / `impl-plans/` file.
- Do NOT run `lake build` in Wave 1 (avoid parallel `.lake/build` lock contention; use `lake env lean -DwarningAsError=true` only — Wave 2 `wave5-lean-wiring` runs full `lake build`).
- Zero `sorry`, zero `admit`, zero vacuous `True` theorems, zero unused variables or warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Core/WorkflowGraph.lean`
- **Namespace**: `NokoSpec.Core.WorkflowGraph`
- **Modeled Data & Functions**:
  - Step/node graph with `TransitionTarget` (`localStep`, `crossWorkflow`, `dynamicWorkflow`, `fanout`) and `Transition` (`label : Option String`, `target : TransitionTarget`).
  - `Edge (g : WorkflowGraph) (u v : StepId) : Prop` and reflexive-transitive `Reachable (g : WorkflowGraph) (u v : StepId) : Prop`.
  - Acyclic `extends` inheritance relation (`ExtendsEdge`, `ExtendsAcyclic` / bounded ancestor depth).
  - Unconditional local label predicate `isUnconditionalLabel : Option String -> Bool` (`none | some "always" | some "true"`).
  - `nextUnconditionalLocal (g : WorkflowGraph) (s : StepId) : Option StepId` (unique single unconditional local outgoing transition).
  - `terminalCorridor (g : WorkflowGraph) (start : StepId) (fuel : Nat) : Option (List StepId)` returning the unique linear chain of distinct unconditional local steps terminating at a transition-less sink (`outEdges = []`).
  - `acyclicRemainingStepBound (g : WorkflowGraph) (s : StepId) : Nat` bounded by total step count.
- **Mandatory Substantive Theorems**:
  1. `reachable_refl`: `Reachable g u u`.
  2. `reachable_trans`: `Reachable g u v -> Reachable g v w -> Reachable g u w`.
  3. `corridor_nodup`: whenever `terminalCorridor g start fuel = some chain`, `chain.Nodup`.
  4. `corridor_sink_terminal`: whenever `terminalCorridor g start fuel = some chain`, the last step `sink` in `chain` has zero outgoing transitions (`outTransitions g sink = []`) and is reachable from `start`.
  5. `corridor_length_le_steps`: `chain.length ≤ g.steps.length` (or `≤ fuel + 1` with explicit step-count bound when `chain` is contained in `g.steps`).
  6. `extends_acyclic_irrefl`: an acyclic `extends` graph admits no self-inheritance cycle.

### Deliverable 2: `formal/NokoSpec/Core/WorkflowValidate.lean`
- **Namespace**: `NokoSpec.Core.WorkflowValidate`
- **Modeled Data & Functions**:
  - `NodeKind` (`agent | command | container | plugin | projection | sleep` — D20 `plugin` naming, zero `addon` naming).
  - `PluginAuthResult` (`builtinCatalog | uniqueEnabledManifest | rejectedMissing | rejectedDisabled | rejectedAmbiguous | rejectedIntegrityMismatch | rejectedExcludedKaibaOrApple`) modeling `ValidationContext` preflight resolution (W5-DES-04, D16, D20).
  - `PartialStallPolicy` / `ResolvedStallPolicy` (`enabled`, `checkIntervalSeconds`, `stallThresholdSeconds`, `nudgeGraceSeconds`, `maxNudges`, `maxHandoverRestarts`) and 4-layer `resolveStallPolicy` (`runReq > step > node > defaults > builtInDefaults`).
  - `MaterializedStep` (`stepId`, `nodeKind`, `hasSandbox`, `hasContainer`, `hasRemotePlacement`, `pluginAuth`, `resolvedStall`, `transitions`).
  - `validateWorkflow (wf : MaterializedWorkflow) : Bool` checking:
    1. Unique step IDs (`(wf.steps.map (·.stepId)).Nodup`),
    2. `entryStepId` exists in `wf.steps`,
    3. Every local `toStepId`, `resumeStepId`, and `joinStepId` exists in `wf.steps`,
    4. No `plugin` step combines `hasSandbox = true` and `hasContainer = true`,
    5. No `projection` step has `hasRemotePlacement = true`,
    6. Every `plugin` step has `pluginAuth = .builtinCatalog ∨ pluginAuth = .uniqueEnabledManifest` (rejecting missing, disabled, ambiguous, integrity-mismatched, `kaiba/*`, and Apple plugins),
    7. Every materialized step satisfies field-local bounds (`checkIntervalSeconds ≥ 5`, `stallThresholdSeconds ≥ 5`, `nudgeGraceSeconds ≥ 1`) AND resolved cross-field invariant `stallThresholdSeconds ≥ checkIntervalSeconds`.
- **Mandatory Substantive Theorems**:
  1. `valid_implies_unique_step_ids`: `validateWorkflow wf = true -> (wf.steps.map (·.stepId)).Nodup`.
  2. `valid_implies_entry_exists`: `validateWorkflow wf = true -> wf.entryStepId ∈ wf.steps.map (·.stepId)`.
  3. `valid_implies_targets_closed`: `validateWorkflow wf = true ->` every transition target (`toStepId`, `resumeStepId`, `joinStepId`) belongs to `wf.steps.map (·.stepId)`.
  4. `valid_implies_no_sandbox_container_conflict`: `validateWorkflow wf = true -> ∀ s ∈ wf.steps, s.nodeKind = .plugin -> ¬ (s.hasSandbox = true ∧ s.hasContainer = true)`.
  5. `valid_implies_no_remote_projection`: `validateWorkflow wf = true -> ∀ s ∈ wf.steps, s.nodeKind = .projection -> s.hasRemotePlacement = false`.
  6. `valid_implies_plugin_authorized`: `validateWorkflow wf = true -> ∀ s ∈ wf.steps, s.nodeKind = .plugin -> s.pluginAuth = .builtinCatalog ∨ s.pluginAuth = .uniqueEnabledManifest`.
  7. `valid_implies_resolved_stall_threshold_ge_interval`: `validateWorkflow wf = true -> ∀ s ∈ wf.steps, s.resolvedStall.stallThresholdSeconds ≥ s.resolvedStall.checkIntervalSeconds`.
  8. `resolveStallPolicy_precedence`: concrete lemmas proving `runReq` overrides `step`, `step` overrides `node`, `node` overrides `defaults`, and `defaults` overrides built-ins (including the pinned inheritance case `defaults.checkIntervalSeconds = 240` + `node.stallThresholdSeconds = 300` yielding `(240, 300)` valid vs. without override `(240, 180)` invalid).

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Core/WorkflowGraph.lean \
  && lake env lean -DwarningAsError=true NokoSpec/Core/WorkflowValidate.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Core/WorkflowGraph.lean NokoSpec/Core/WorkflowValidate.lean
```
Expected evidence: exit status `0`, zero warnings/errors from Lean 4.36.0, zero `sorry`/`admit` matches.

---

## Completion Criteria
- [x] `formal/NokoSpec/Core/WorkflowGraph.lean` authored with all mandatory definitions and theorems proved cleanly.
- [x] `formal/NokoSpec/Core/WorkflowValidate.lean` authored with all mandatory definitions and theorems proved cleanly.
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings and zero `sorry`/`admit`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored both standalone workflow specifications and their required proofs. The graph corridor derives sink reachability from its transitions; validation covers target closure, plugin authorization, and stall policy inheritance.
**Verification**: The prescribed standalone Lean and no-placeholder command passed with exit status 0; complete log: `tmp/plan-wave5-workflow-runner-watchdog/wave5-lean-workflow/verification.log`.
**Downstream**: Formal review and Wave 2 serial wiring remain with later workflow steps.
**Blockers**: None.
