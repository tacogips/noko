/-! Decisions of standalone node execution. They mirror `odin/noderun/decide.odin`.
This covers the decisions only, not storage or the runtime. -/

namespace NodeRun

structure Facts where
  supported : Bool
  bytes : Bool
  root : Bool
  noGrant : Bool
  owner : Bool
  runAbsent : Bool
  hostAbsent : Bool
  cancelled : Bool

structure Gate where
  spent : Bool
  creates : Nat

def admissible (f : Facts) : Bool :=
  f.supported && f.bytes && f.root && f.noGrant && f.owner && f.runAbsent && f.hostAbsent && !f.cancelled

def step (g : Gate) (f : Facts) : Gate :=
  if g.spent then g
  else { spent := true, creates := if admissible f then g.creates + 1 else g.creates }

def run (g : Gate) : List Facts → Gate
  | [] => g
  | f :: rest => run (step g f) rest

theorem spent_is_stable (g : Gate) (h : g.spent = true) (fs : List Facts) : run g fs = g := by
  induction fs with
  | nil => rfl
  | cons f rest ih =>
    have s : step g f = g := by simp [step, h]
    simp only [run, s]
    exact ih

theorem at_most_one_create (fs : List Facts) : (run ⟨false, 0⟩ fs).creates ≤ 1 := by
  cases fs with
  | nil => exact Nat.zero_le 1
  | cons f rest =>
    have hs : (step ⟨false, 0⟩ f).spent = true := by simp [step]
    simp only [run, spent_is_stable _ hs]
    cases h : admissible f <;> simp [step, h]

theorem create_needs_every_fact (g : Gate) (f : Facts) (h : (step g f).creates ≠ g.creates) :
    g.spent = false ∧ f.supported = true ∧ f.bytes = true ∧ f.root = true ∧ f.noGrant = true ∧
      f.owner = true ∧ f.runAbsent = true ∧ f.hostAbsent = true ∧ f.cancelled = false := by
  obtain ⟨spent, creates⟩ := g
  obtain ⟨a, b, c, d, e, x, y, z⟩ := f
  cases spent <;> cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases x <;> cases y <;> cases z <;>
    simp [step, admissible] at h ⊢

inductive Cause where
  | none | succeeded | failed | cancelled

inductive Outcome where
  | unconfirmed | completed | failed | cancelled
  deriving DecidableEq

structure Evidence where
  confirmed : Bool
  sameRun : Bool
  sameDefinition : Bool
  sameRevision : Bool
  sameTerminal : Bool
  cause : Cause
  outputVerified : Bool

def identity (e : Evidence) : Bool :=
  e.confirmed && e.sameRun && e.sameDefinition && e.sameRevision && e.sameTerminal

def project (e : Evidence) : Outcome :=
  if identity e then
    match e.cause with
    | .succeeded => if e.outputVerified then .completed else .unconfirmed
    | .failed => .failed
    | .cancelled => .cancelled
    | .none => .unconfirmed
  else .unconfirmed

theorem mismatch_is_rejected (e : Evidence) (h : identity e = false) : project e = .unconfirmed := by
  simp [project, h]

theorem success_needs_output (e : Evidence) (h : project e = .completed) :
    identity e = true ∧ e.outputVerified = true := by
  obtain ⟨a, b, c, d, f, cause, v⟩ := e
  cases a <;> cases b <;> cases c <;> cases d <;> cases f <;> cases cause <;> cases v <;>
    simp [project, identity] at h ⊢

-- Shared concrete vectors with the Odin tests.
example : (run ⟨false, 0⟩ [⟨true, true, true, true, true, true, true, false⟩,
    ⟨true, true, true, true, true, true, true, false⟩]).creates = 1 := by decide

example : (run ⟨false, 0⟩ [⟨true, true, true, true, true, true, true, true⟩,
    ⟨true, true, true, true, true, true, true, false⟩]).creates = 0 := by decide

example : project ⟨true, true, true, true, true, .succeeded, false⟩ = .unconfirmed := by decide

end NodeRun

namespace StandalonePlugin

/-- Facts measured under the store owner after checking both names. The
    session contract also requires a fresh seal on the approved target. -/
structure OwnerFacts where
  shape : Bool
  unchanged : Bool
  ownerAndAbsent : Bool
  pluginOnly : Bool
  freshSeal : Bool
  cancelled : Bool

def claimAllowed (f : OwnerFacts) : Bool :=
  f.shape && f.unchanged && f.ownerAndAbsent && f.pluginOnly && f.freshSeal && !f.cancelled

def claim (g : NodeRun.Gate) (f : OwnerFacts) : NodeRun.Gate :=
  if g.spent then g
  else ⟨true, if claimAllowed f then g.creates + 1 else g.creates⟩

theorem claim_requires_authority (g : NodeRun.Gate) (f : OwnerFacts)
    (h : (claim g f).creates ≠ g.creates) : g.spent = false ∧ claimAllowed f = true := by
  cases hs : g.spent <;> cases hf : claimAllowed f <;> simp [claim, hs, hf] at h ⊢

theorem first_decision_consumes (g : NodeRun.Gate) (f later : OwnerFacts) :
    claim (claim g f) later = claim g f := by
  cases hs : g.spent <;> simp [claim, hs]

theorem at_most_one_claim (f : OwnerFacts) : (claim ⟨false, 0⟩ f).creates ≤ 1 := by
  cases hf : claimAllowed f <;> simp [claim, hf]

def deadline (base : Nat) (request : Option Nat) : Nat :=
  match request with
  | none => base
  | some ms => min base ms

theorem timeout_never_widens (base request : Nat) :
    deadline base (some request) ≤ base ∧ deadline base (some request) ≤ request :=
  ⟨Nat.min_le_left _ _, Nat.min_le_right _ _⟩

def project (e : NodeRun.Evidence) (matchingSeal ambiguous : Bool) : NodeRun.Outcome :=
  if matchingSeal && !ambiguous then NodeRun.project e else .unconfirmed

theorem suppress_wrong_seal (e : NodeRun.Evidence) (ambiguous : Bool) :
    project e false ambiguous = .unconfirmed := by simp [project]

theorem suppress_ambiguous (e : NodeRun.Evidence) (matchingSeal : Bool) :
    project e matchingSeal true = .unconfirmed := by simp [project]

end StandalonePlugin
