import NokoSpec.Common.Rel

namespace NokoSpec.Core.WorkflowGraph

abbrev StepId := String
abbrev WorkflowId := String

inductive TransitionTarget where
  | localStep (step : StepId)
  | crossWorkflow (workflow : WorkflowId) (step : StepId)
  | dynamicWorkflow (name : String)
  | fanout (steps : List StepId)
  deriving DecidableEq, Repr

structure Transition where
  label : Option String
  target : TransitionTarget
  deriving DecidableEq, Repr

structure WorkflowGraph where
  steps : List StepId
  transitions : List (StepId × Transition)
  inheritance : List (WorkflowId × WorkflowId)
  deriving Repr

def outTransitions (g : WorkflowGraph) (s : StepId) : List Transition :=
  g.transitions.filterMap fun (source, transition) =>
    if source = s then some transition else none

def Edge (g : WorkflowGraph) (u v : StepId) : Prop :=
  ∃ t ∈ outTransitions g u, t.target = .localStep v

inductive Reachable (g : WorkflowGraph) : StepId → StepId → Prop where
  | refl (u) : Reachable g u u
  | step {u v w} : Edge g u v → Reachable g v w → Reachable g u w

theorem reachable_refl (g : WorkflowGraph) (u : StepId) : Reachable g u u := .refl u

theorem reachable_trans {g : WorkflowGraph} {u v w : StepId}
    (h : Reachable g u v) (h' : Reachable g v w) : Reachable g u w := by
  induction h generalizing w with
  | refl => exact h'
  | step edge _ ih => exact .step edge (ih h')

def ExtendsEdge (g : WorkflowGraph) (u v : WorkflowId) : Prop := (u, v) ∈ g.inheritance

inductive ExtendsPath (g : WorkflowGraph) : WorkflowId → WorkflowId → Prop where
  | single {u v} : ExtendsEdge g u v → ExtendsPath g u v
  | cons {u v w} : ExtendsEdge g u v → ExtendsPath g v w → ExtendsPath g u w

def ExtendsAcyclic (g : WorkflowGraph) : Prop := ∀ u, ¬ ExtendsPath g u u

theorem extends_acyclic_irrefl {g : WorkflowGraph} (h : ExtendsAcyclic g)
    (u : WorkflowId) : ¬ ExtendsPath g u u := h u

def isUnconditionalLabel : Option String → Bool
  | none => true
  | some s => s == "always" || s == "true"

def nextUnconditionalLocal (g : WorkflowGraph) (s : StepId) : Option StepId :=
  match outTransitions g s with
  | [t] => if isUnconditionalLabel t.label then
      match t.target with
      | .localStep next => some next
      | _ => none
    else none
  | _ => none

theorem next_sound {g : WorkflowGraph} {s n : StepId}
    (h : nextUnconditionalLocal g s = some n) : Edge g s n := by
  unfold nextUnconditionalLocal at h
  cases hs : outTransitions g s with
  | nil => simp [hs] at h
  | cons t ts =>
    cases ts with
    | nil =>
      simp only [hs] at h
      split at h
      next ht =>
        cases htarg : t.target <;> simp_all [Edge]
      next => simp_all
    | cons t' ts => simp [hs] at h

/-- The candidate stops only at a transition-less sink, never at a branching step. -/
def corridorCandidate (g : WorkflowGraph) (start : StepId) : Nat → Option (List StepId)
  | 0 => if outTransitions g start == [] then some [start] else none
  | fuel + 1 =>
    if outTransitions g start == [] then some [start]
    else match nextUnconditionalLocal g start with
      | none => none
      | some next => (corridorCandidate g next fuel).map (start :: ·)

theorem candidate_sink {g : WorkflowGraph} {start : StepId} {fuel : Nat}
    {chain : List StepId} (h : corridorCandidate g start fuel = some chain) :
    ∃ sink, chain.getLast? = some sink ∧ outTransitions g sink = [] ∧
      Reachable g start sink := by
  induction fuel generalizing start chain with
  | zero =>
    simp only [corridorCandidate] at h
    split at h
    next hs =>
      simp only [Option.some.injEq] at h
      subst chain
      simp only [beq_iff_eq] at hs
      exact ⟨start, rfl, hs, .refl start⟩
    next => simp at h
  | succ fuel ih =>
    simp only [corridorCandidate] at h
    split at h
    next hs =>
      simp only [Option.some.injEq] at h
      subst chain
      simp only [beq_iff_eq] at hs
      exact ⟨start, rfl, hs, .refl start⟩
    next =>
      cases hn : nextUnconditionalLocal g start with
      | none => simp [hn] at h
      | some next =>
        simp only [hn] at h
        cases hc : corridorCandidate g next fuel with
        | none => simp [hc] at h
        | some tail =>
          simp only [hc, Option.map, Option.some.injEq] at h
          subst chain
          obtain ⟨sink, hlast, hsink, hreach⟩ := ih hc
          have hnonempty : tail ≠ [] := by
            intro he
            subst tail
            simp at hlast
          have hlast' : (start :: tail).getLast? = some sink := by
            cases tail with
            | nil => contradiction
            | cons x xs => simpa using hlast
          exact ⟨sink, hlast', hsink, .step (next_sound hn) hreach⟩

/-- Validate the finite candidate before returning it, including cycle and step membership checks. -/
def terminalCorridor (g : WorkflowGraph) (start : StepId)
    (fuel : Nat) : Option (List StepId) :=
  match corridorCandidate g start fuel with
    | none => none
    | some chain =>
      if chain.Nodup ∧ chain.all (fun s => g.steps.contains s) then some chain else none

def acyclicRemainingStepBound (g : WorkflowGraph) (_s : StepId) : Nat := g.steps.length

private theorem corridor_properties {g : WorkflowGraph} {start : StepId} {fuel : Nat}
    {chain : List StepId} (h : terminalCorridor g start fuel = some chain) :
    chain.Nodup ∧ (∀ s ∈ chain, s ∈ g.steps) ∧
      (∃ sink, chain.getLast? = some sink ∧ outTransitions g sink = [] ∧
        Reachable g start sink) := by
  unfold terminalCorridor at h
  cases hc : corridorCandidate g start fuel with
  | none => simp [hc] at h
  | some c =>
    simp only [hc] at h
    split at h
    next hp =>
      simp only [Option.some.injEq] at h
      subst c
      exact ⟨hp.1, (by simpa using List.all_eq_true.mp hp.2), candidate_sink hc⟩
    next => simp at h

theorem corridor_nodup {g : WorkflowGraph} {start : StepId} {fuel : Nat}
    {chain : List StepId} (h : terminalCorridor g start fuel = some chain) : chain.Nodup :=
  (corridor_properties h).1

theorem corridor_sink_terminal {g : WorkflowGraph} {start : StepId} {fuel : Nat}
    {chain : List StepId} (h : terminalCorridor g start fuel = some chain) :
    ∃ sink, chain.getLast? = some sink ∧ outTransitions g sink = [] ∧ Reachable g start sink :=
  (corridor_properties h).2.2

theorem corridor_length_le_steps {g : WorkflowGraph} {start : StepId} {fuel : Nat}
    {chain : List StepId} (h : terminalCorridor g start fuel = some chain) :
    chain.length ≤ g.steps.length := by
  exact List.Nodup.length_le_of_subset (corridor_nodup h) (corridor_properties h).2.1

theorem singleton_sink_corridor :
    terminalCorridor ⟨["sink"], [], []⟩ "sink" 0 = some ["sink"] := by
  classical
  simp [terminalCorridor, corridorCandidate, outTransitions]

theorem acyclicRemainingStepBound_le_steps (g : WorkflowGraph) (s : StepId) :
    acyclicRemainingStepBound g s ≤ g.steps.length := Nat.le_refl _

theorem two_step_corridor :
    terminalCorridor ⟨["start", "sink"],
      [("start", ⟨none, .localStep "sink"⟩)], []⟩ "start" 1 =
        some ["start", "sink"] := by decide

end NokoSpec.Core.WorkflowGraph
