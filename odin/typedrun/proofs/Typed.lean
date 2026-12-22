-- Proofs over the comparisons of odin/typedrun. They do not certify IO.
namespace Typed

inductive Refusal where
  | accept | validation | unsupported | resolver
  deriving DecidableEq

def decideExecute (nameEqual botBlank badObject badBudget unbound hasMax hasLocal maxEqual hasEntry entryEqual : Bool) : Refusal :=
  if botBlank || badObject || badBudget then .validation
  else if unbound || (hasMax && !hasLocal) then .unsupported
  else if !nameEqual || (hasMax && !maxEqual) || (hasEntry && !entryEqual) then .resolver
  else .accept

def decideRerun (workflow session step manager preserve badBudget hasMax hasLocal maxEqual : Bool) : Refusal :=
  if badBudget then .validation
  else if manager || preserve || (hasMax && !hasLocal) then .unsupported
  else if !workflow || !session || !step then .resolver
  else if hasLocal && (!hasMax || !maxEqual) then .resolver
  else .accept

theorem execute_accept_binds (n b o g u m l e h q : Bool)
    (ok : decideExecute n b o g u m l e h q = .accept) :
    n = true ∧ u = false ∧ (m = true → l = true ∧ e = true) ∧ (h = true → q = true) := by
  revert ok
  cases n <;> cases b <;> cases o <;> cases g <;> cases u <;> cases m <;> cases l <;> cases e <;> cases h <;> cases q <;> decide

theorem rerun_accept_binds (w s t a p g m l e : Bool)
    (ok : decideRerun w s t a p g m l e = .accept) :
    w = true ∧ s = true ∧ t = true ∧ a = false ∧ p = false ∧ m = l ∧ (l = true → e = true) := by
  revert ok
  cases w <;> cases s <;> cases t <;> cases a <;> cases p <;> cases g <;> cases m <;> cases l <;> cases e <;> decide

-- One measured JSONObject override. Parsing and measurement are assumed faithful.
structure Shape where
  present : Bool
  object : Bool
  members : Nat

def badShape (s : Shape) : Bool := s.present && !s.object

def unboundShape (s : Shape) : Bool := s.present && s.object && decide (0 < s.members)

def decideExecuteObjects (vars patch : Shape) (n b o g u m l e h q : Bool) : Refusal :=
  decideExecute n b (o || badShape vars || badShape patch) g (u || unboundShape vars || unboundShape patch) m l e h q

-- Omission and null, or a present empty object.
def emptyDefault (s : Shape) : Prop :=
  s.present = false ∨ (s.present = true ∧ s.object = true ∧ s.members = 0)

theorem default_shape_contributes_nothing (s : Shape) (held : emptyDefault s) :
    badShape s = false ∧ unboundShape s = false := by
  cases held with
  | inl absent => simp [badShape, unboundShape, absent]
  | inr empty => simp [badShape, unboundShape, empty.1, empty.2.1, empty.2.2]

theorem default_shapes_keep_the_decision (vars patch : Shape) (hv : emptyDefault vars) (hp : emptyDefault patch)
    (n b o g u m l e h q : Bool) :
    decideExecuteObjects vars patch n b o g u m l e h q = decideExecute n b o g u m l e h q := by
  unfold decideExecuteObjects
  rw [(default_shape_contributes_nothing vars hv).1, (default_shape_contributes_nothing vars hv).2,
    (default_shape_contributes_nothing patch hp).1, (default_shape_contributes_nothing patch hp).2]
  simp only [Bool.or_false]

theorem nonempty_is_never_admitted (vars patch : Shape) (n b o g u m l e h q : Bool)
    (full : unboundShape vars = true ∨ unboundShape patch = true) :
    decideExecuteObjects vars patch n b o g u m l e h q ≠ .accept := by
  intro ok
  unfold decideExecuteObjects at ok
  have unbound := (execute_accept_binds _ _ _ _ _ _ _ _ _ _ ok).2.1
  cases full with
  | inl hv => rw [hv] at unbound; simp at unbound
  | inr hp => rw [hp] at unbound; simp at unbound

theorem bad_shape_is_validation (vars patch : Shape) (n b o g u m l e h q : Bool)
    (full : badShape vars = true ∨ badShape patch = true) :
    decideExecuteObjects vars patch n b o g u m l e h q = .validation := by
  have held : (b || (o || badShape vars || badShape patch) || g) = true := by
    cases full with
    | inl hv => simp [hv]
    | inr hp => simp [hp]
  unfold decideExecuteObjects decideExecute
  split
  · rfl
  · rename_i other
    exact absurd held other

theorem nonempty_is_unsupported_unless_invalid (vars patch : Shape) (n b o g u m l e h q : Bool)
    (full : unboundShape vars = true ∨ unboundShape patch = true)
    (shape : (b || (o || badShape vars || badShape patch) || g) = false) :
    decideExecuteObjects vars patch n b o g u m l e h q = .unsupported := by
  have held : ((u || unboundShape vars || unboundShape patch) || (m && !l)) = true := by
    cases full with
    | inl hv => simp [hv]
    | inr hp => simp [hp]
  unfold decideExecuteObjects decideExecute
  split
  · rename_i invalid
    rw [shape] at invalid
    contradiction
  · rfl

example : unboundShape ⟨true, true, 0⟩ = false := by decide
example : unboundShape ⟨true, true, 1⟩ = true := by decide
example : unboundShape ⟨true, true, 9223372036854775807⟩ = true := by decide

def rerunLimit (requested parent base : Nat) : Option Nat :=
  if requested = 0 then some parent
  else if base ≥ requested ∨ requested > parent then none
  else some requested

theorem chosen_limit_is_strictly_above_base_and_within_parent (r p b v : Nat)
    (nonzero : r ≠ 0) (chosen : rerunLimit r p b = some v) : v = r ∧ b < v ∧ v ≤ p := by
  unfold rerunLimit at chosen
  split at chosen
  · exact absurd ‹r = 0› nonzero
  · split at chosen
    · cases chosen
    · injection chosen with same
      omega

example : rerunLimit 3 8 2 = some 3 := by decide
example : rerunLimit 8 8 2 = some 8 := by decide
example : rerunLimit 2 8 2 = none := by decide
example : rerunLimit 9 8 2 = none := by decide

inductive Terminal where
  | missing | succeeded | failed | cancelled | other
  deriving DecidableEq

def executeExit : Terminal → Option Nat
  | .succeeded => some 0
  | .cancelled => some 130
  | _ => none

theorem answered_execute_is_terminal (t : Terminal) (answered : executeExit t ≠ none) :
    t = .succeeded ∨ t = .cancelled := by
  revert answered
  cases t <;> decide

def publishable (confirmed identity lineage : Bool) : Bool := confirmed && identity && lineage

theorem publication_needs_all_evidence (c i l : Bool) (published : publishable c i l = true) :
    c = true ∧ i = true ∧ l = true := by
  revert published
  cases c <;> cases i <;> cases l <;> decide

-- One attempt. Every step consumes the right of the step before it.
structure Counts where
  attempts : Nat
  admissions : Nat
  starts : Nat
  terminals : Nat
  replies : Nat

def ordered (c : Counts) : Prop :=
  c.replies ≤ c.terminals ∧ c.terminals ≤ c.starts ∧ c.starts ≤ c.admissions ∧
    c.admissions ≤ c.attempts ∧ c.attempts ≤ 1

theorem at_most_one_reply (c : Counts) (held : ordered c) : c.replies ≤ 1 := by
  unfold ordered at held
  omega

end Typed
