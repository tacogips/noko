import NokoSpec.Common.ListLemmas

namespace NokoSpec.Core.WorkflowValidate

abbrev StepId := String

inductive NodeKind where
  | agent | command | container | plugin | projection | sleep
  deriving DecidableEq, Repr

inductive PluginAuthResult where
  | builtinCatalog | uniqueEnabledManifest | rejectedMissing | rejectedDisabled
  | rejectedAmbiguous | rejectedIntegrityMismatch | rejectedExcludedKaibaOrApple
  deriving DecidableEq, Repr

structure PartialStallPolicy where
  enabled : Option Bool := none
  checkIntervalSeconds : Option Nat := none
  stallThresholdSeconds : Option Nat := none
  nudgeGraceSeconds : Option Nat := none
  maxNudges : Option Nat := none
  maxHandoverRestarts : Option Nat := none
  deriving Repr

structure ResolvedStallPolicy where
  enabled : Bool
  checkIntervalSeconds : Nat
  stallThresholdSeconds : Nat
  nudgeGraceSeconds : Nat
  maxNudges : Nat
  maxHandoverRestarts : Nat
  deriving DecidableEq, Repr

def builtInDefaults : ResolvedStallPolicy := ⟨false, 30, 180, 90, 2, 2⟩

theorem builtInDefaults_values :
    builtInDefaults = ⟨false, 30, 180, 90, 2, 2⟩ := rfl

def overlay (p : PartialStallPolicy) (base : ResolvedStallPolicy) : ResolvedStallPolicy :=
  ⟨p.enabled.getD base.enabled, p.checkIntervalSeconds.getD base.checkIntervalSeconds,
   p.stallThresholdSeconds.getD base.stallThresholdSeconds,
   p.nudgeGraceSeconds.getD base.nudgeGraceSeconds, p.maxNudges.getD base.maxNudges,
   p.maxHandoverRestarts.getD base.maxHandoverRestarts⟩

def resolveStallPolicy (runReq step node defaults : PartialStallPolicy) : ResolvedStallPolicy :=
  overlay runReq (overlay step (overlay node (overlay defaults builtInDefaults)))

structure Transition where
  toStepId : Option StepId := none
  resumeStepId : Option StepId := none
  joinStepId : Option StepId := none
  deriving Repr

structure MaterializedStep where
  stepId : StepId
  nodeKind : NodeKind
  hasSandbox : Bool
  hasContainer : Bool
  hasRemotePlacement : Bool
  pluginAuth : PluginAuthResult
  resolvedStall : ResolvedStallPolicy
  transitions : List Transition
  deriving Repr

structure MaterializedWorkflow where
  entryStepId : StepId
  steps : List MaterializedStep
  deriving Repr

def targetExists (ids : List StepId) (target : Option StepId) : Bool :=
  match target with
  | none => true
  | some id => id ∈ ids

def transitionValid (ids : List StepId) (t : Transition) : Bool :=
  targetExists ids t.toStepId && targetExists ids t.resumeStepId && targetExists ids t.joinStepId

def stepValid (ids : List StepId) (s : MaterializedStep) : Bool :=
  s.transitions.all (transitionValid ids) &&
  decide (s.nodeKind = .plugin → ¬ (s.hasSandbox = true ∧ s.hasContainer = true)) &&
  decide (s.nodeKind = .projection → s.hasRemotePlacement = false) &&
  decide (s.nodeKind = .plugin → s.pluginAuth = .builtinCatalog ∨ s.pluginAuth = .uniqueEnabledManifest) &&
  decide (5 ≤ s.resolvedStall.checkIntervalSeconds ∧ 5 ≤ s.resolvedStall.stallThresholdSeconds ∧
    1 ≤ s.resolvedStall.nudgeGraceSeconds ∧
    s.resolvedStall.checkIntervalSeconds ≤ s.resolvedStall.stallThresholdSeconds)

def validateWorkflow (wf : MaterializedWorkflow) : Bool :=
  let ids := wf.steps.map (·.stepId)
  decide ids.Nodup && decide (wf.entryStepId ∈ ids) && wf.steps.all (stepValid ids)

theorem valid_parts {wf : MaterializedWorkflow} (h : validateWorkflow wf = true) :
    (wf.steps.map (·.stepId)).Nodup ∧ wf.entryStepId ∈ wf.steps.map (·.stepId) ∧
    ∀ s ∈ wf.steps, stepValid (wf.steps.map (·.stepId)) s = true := by
  simp only [validateWorkflow, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at h
  exact ⟨h.1.1, h.1.2, h.2⟩

theorem valid_implies_unique_step_ids {wf : MaterializedWorkflow} (h : validateWorkflow wf = true) :
    (wf.steps.map (·.stepId)).Nodup := (valid_parts h).1

theorem valid_implies_entry_exists {wf : MaterializedWorkflow} (h : validateWorkflow wf = true) :
    wf.entryStepId ∈ wf.steps.map (·.stepId) := (valid_parts h).2.1

theorem valid_step_parts {wf : MaterializedWorkflow} (h : validateWorkflow wf = true)
    {s : MaterializedStep} (hs : s ∈ wf.steps) :
    (∀ t ∈ s.transitions, transitionValid (wf.steps.map (·.stepId)) t = true) ∧
    (s.nodeKind = .plugin → ¬ (s.hasSandbox = true ∧ s.hasContainer = true)) ∧
    (s.nodeKind = .projection → s.hasRemotePlacement = false) ∧
    (s.nodeKind = .plugin → s.pluginAuth = .builtinCatalog ∨ s.pluginAuth = .uniqueEnabledManifest) ∧
    (5 ≤ s.resolvedStall.checkIntervalSeconds ∧ 5 ≤ s.resolvedStall.stallThresholdSeconds ∧
     1 ≤ s.resolvedStall.nudgeGraceSeconds ∧
     s.resolvedStall.checkIntervalSeconds ≤ s.resolvedStall.stallThresholdSeconds) := by
  have hv := (valid_parts h).2.2 s hs
  simp only [stepValid, Bool.and_eq_true, decide_eq_true_eq, List.all_eq_true] at hv
  exact ⟨hv.1.1.1.1, hv.1.1.1.2, hv.1.1.2, hv.1.2, hv.2⟩

theorem valid_implies_targets_closed {wf : MaterializedWorkflow} (h : validateWorkflow wf = true)
    {s : MaterializedStep} (hs : s ∈ wf.steps) {t : Transition} (ht : t ∈ s.transitions) :
    targetExists (wf.steps.map (·.stepId)) t.toStepId = true ∧
    targetExists (wf.steps.map (·.stepId)) t.resumeStepId = true ∧
    targetExists (wf.steps.map (·.stepId)) t.joinStepId = true := by
  have hv := (valid_step_parts h hs).1 t ht
  simp only [transitionValid, Bool.and_eq_true] at hv
  exact ⟨hv.1.1, hv.1.2, hv.2⟩

theorem targetExists_sound {ids : List StepId} {target : Option StepId} {id : StepId}
    (h : targetExists ids target = true) (heq : target = some id) : id ∈ ids := by
  subst target
  simpa [targetExists] using h

theorem valid_implies_present_targets_closed {wf : MaterializedWorkflow}
    (h : validateWorkflow wf = true) {s : MaterializedStep} (hs : s ∈ wf.steps)
    {t : Transition} (ht : t ∈ s.transitions) :
    (∀ id, t.toStepId = some id → id ∈ wf.steps.map (·.stepId)) ∧
    (∀ id, t.resumeStepId = some id → id ∈ wf.steps.map (·.stepId)) ∧
    (∀ id, t.joinStepId = some id → id ∈ wf.steps.map (·.stepId)) := by
  have hv := valid_implies_targets_closed h hs ht
  exact ⟨fun _ he => targetExists_sound hv.1 he,
    fun _ he => targetExists_sound hv.2.1 he, fun _ he => targetExists_sound hv.2.2 he⟩

theorem valid_implies_no_sandbox_container_conflict {wf : MaterializedWorkflow}
    (h : validateWorkflow wf = true) {s : MaterializedStep} (hs : s ∈ wf.steps)
    (hp : s.nodeKind = .plugin) : ¬ (s.hasSandbox = true ∧ s.hasContainer = true) :=
  (valid_step_parts h hs).2.1 hp

theorem valid_implies_no_remote_projection {wf : MaterializedWorkflow}
    (h : validateWorkflow wf = true) {s : MaterializedStep} (hs : s ∈ wf.steps)
    (hp : s.nodeKind = .projection) : s.hasRemotePlacement = false :=
  (valid_step_parts h hs).2.2.1 hp

theorem valid_implies_plugin_authorized {wf : MaterializedWorkflow}
    (h : validateWorkflow wf = true) {s : MaterializedStep} (hs : s ∈ wf.steps)
    (hp : s.nodeKind = .plugin) :
    s.pluginAuth = .builtinCatalog ∨ s.pluginAuth = .uniqueEnabledManifest :=
  (valid_step_parts h hs).2.2.2.1 hp

theorem valid_implies_resolved_stall_threshold_ge_interval {wf : MaterializedWorkflow}
    (h : validateWorkflow wf = true) {s : MaterializedStep} (hs : s ∈ wf.steps) :
    s.resolvedStall.checkIntervalSeconds ≤ s.resolvedStall.stallThresholdSeconds :=
  (valid_step_parts h hs).2.2.2.2.2.2.2

-- Overlay is fieldwise; these arbitrary-value lemmas establish the entire precedence chain.
theorem runReq_precedence (r s n d : PartialStallPolicy) (v : Nat)
    (h : r.checkIntervalSeconds = some v) :
    (resolveStallPolicy r s n d).checkIntervalSeconds = v := by
  simp [resolveStallPolicy, overlay, h]

theorem step_precedence (r s n d : PartialStallPolicy) (v : Nat)
    (hr : r.checkIntervalSeconds = none) (hs : s.checkIntervalSeconds = some v) :
    (resolveStallPolicy r s n d).checkIntervalSeconds = v := by
  simp [resolveStallPolicy, overlay, hr, hs]

theorem node_precedence (r s n d : PartialStallPolicy) (v : Nat)
    (hr : r.checkIntervalSeconds = none) (hs : s.checkIntervalSeconds = none)
    (hn : n.checkIntervalSeconds = some v) :
    (resolveStallPolicy r s n d).checkIntervalSeconds = v := by
  simp [resolveStallPolicy, overlay, hr, hs, hn]

theorem defaults_precedence (r s n d : PartialStallPolicy) (v : Nat)
    (hr : r.checkIntervalSeconds = none) (hs : s.checkIntervalSeconds = none)
    (hn : n.checkIntervalSeconds = none) (hd : d.checkIntervalSeconds = some v) :
    (resolveStallPolicy r s n d).checkIntervalSeconds = v := by
  simp [resolveStallPolicy, overlay, hr, hs, hn, hd]

theorem resolveStallPolicy_precedence :
    let empty : PartialStallPolicy := {}
    let defaults : PartialStallPolicy := { checkIntervalSeconds := some 240 }
    let node : PartialStallPolicy := { stallThresholdSeconds := some 300 }
    let withNode := resolveStallPolicy empty empty node defaults
    let withoutNode := resolveStallPolicy empty empty empty defaults
    withNode.checkIntervalSeconds = 240 ∧ withNode.stallThresholdSeconds = 300 ∧
    withNode.checkIntervalSeconds ≤ withNode.stallThresholdSeconds ∧
    withoutNode.checkIntervalSeconds = 240 ∧ withoutNode.stallThresholdSeconds = 180 ∧
    ¬ withoutNode.checkIntervalSeconds ≤ withoutNode.stallThresholdSeconds := by
  decide

end NokoSpec.Core.WorkflowValidate
