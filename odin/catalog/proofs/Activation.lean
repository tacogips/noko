import Std

-- Launch admission over one committed head. An activation change touches only
-- the active bit, and a selection needs a live and active head.
namespace Activation

structure Head where
  authority : Nat
  workflow : Nat
  sequence : Nat
  live : Bool
  userOwned : Bool
  claimed : Bool
  active : Bool
  deriving DecidableEq

structure Expected where
  authority : Nat
  workflow : Nat
  sequence : Nat
  active : Bool

def identity (h : Head) : Nat × Nat × Nat × Bool × Bool × Bool :=
  (h.authority, h.workflow, h.sequence, h.live, h.userOwned, h.claimed)

def admits (h : Head) (e : Expected) (fenced : Bool) : Bool :=
  h.live && h.userOwned && !h.claimed && fenced &&
  decide (e.authority = h.authority) && decide (e.workflow = h.workflow) &&
  decide (e.sequence = h.sequence) && decide (e.active = h.active)

def setter (h : Head) (e : Expected) (desired fenced : Bool) : Option Head :=
  if admits h e fenced = true then some { h with active := desired } else none

def step (h : Head) (e : Expected) (desired fenced : Bool) : Head :=
  (setter h e desired fenced).getD h

def select (h : Head) : Bool := h.live && h.active

theorem selection_requires_live_active (h : Head) (ok : select h = true) :
    h.live = true ∧ h.active = true := by
  simpa [select] using ok

theorem setter_preserves_identity_and_sets_bit {h next : Head} {e : Expected}
    {desired fenced : Bool} (ok : setter h e desired fenced = some next) :
    identity next = identity h ∧ next.active = desired ∧ admits h e fenced = true := by
  unfold setter at ok
  split at ok
  next guard =>
    cases ok
    exact ⟨rfl, rfl, guard⟩
  next => contradiction

theorem refusal_preserves_state {h : Head} {e : Expected} {desired fenced : Bool}
    (refused : setter h e desired fenced = none) : step h e desired fenced = h := by
  simp [step, refused]

theorem stale_bit_refused (h : Head) (e : Expected) (desired fenced : Bool)
    (stale : e.active ≠ h.active) : setter h e desired fenced = none := by
  have bit : decide (e.active = h.active) = false := decide_eq_false stale
  have no : admits h e fenced = false := by
    simp only [admits, bit, Bool.and_false]
  simp [setter, no]

theorem deactivated_refuses_selection {h next : Head} {e : Expected} {fenced : Bool}
    (ok : setter h e false fenced = some next) : select next = false := by
  have bit := (setter_preserves_identity_and_sets_bit ok).2.1
  simp [select, bit]

def sample : Head := ⟨1, 2, 3, true, true, false, true⟩
def current : Expected := ⟨1, 2, 3, true⟩

theorem positive_deactivation :
    setter sample current false true = some { sample with active := false } := by rfl

theorem positive_reactivation_selects :
    select (step (step sample current false true) ⟨1, 2, 3, false⟩ true true) = true := by rfl

theorem pinned_keeps_selection : step sample current false false = sample := by rfl

end Activation
