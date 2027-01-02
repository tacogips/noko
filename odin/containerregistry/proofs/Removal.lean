/-!
Removal of a container profile. `removalAllowed` mirrors
`removal_allowed` in `odin/containerregistry/registry.odin`. The theorems assume
a valid snapshot and say nothing about IO durability.
-/

namespace ContainerRemoval

inductive Selected where
  | unset
  | named (name : Nat)
  | concrete (target : Nat)
  deriving DecidableEq

structure Registry where
  profiles : Nat → Option Nat
  selected : Selected

def Live (s : Registry) : Prop :=
  ∀ n, s.selected = .named n → (s.profiles n).isSome = true

def removalAllowed (member selected force : Bool) : Bool :=
  member && (!selected || force)

def decision (s : Registry) (n : Nat) (force : Bool) : Bool :=
  removalAllowed (s.profiles n).isSome (decide (s.selected = .named n)) force

def removeProfile (s : Registry) (n : Nat) (force : Bool) : Registry × Bool :=
  match decision s n force with
  | true =>
    ({ profiles := fun k => if k = n then none else s.profiles k,
       selected := if s.selected = .named n then .unset else s.selected }, true)
  | false => (s, false)

theorem status_is_decision (s : Registry) (n : Nat) (f : Bool) :
    (removeProfile s n f).2 = decision s n f := by
  unfold removeProfile
  cases decision s n f <;> rfl

theorem accept_iff (s : Registry) (n : Nat) (f : Bool) :
    (removeProfile s n f).2 = true ↔
      (s.profiles n).isSome = true ∧ (s.selected ≠ .named n ∨ f = true) := by
  rw [status_is_decision]
  unfold decision removalAllowed
  by_cases h : s.selected = .named n <;> cases f <;> simp [h]

theorem refusal_is_identity (s : Registry) (n : Nat) (f : Bool)
    (h : (removeProfile s n f).2 = false) : (removeProfile s n f).1 = s := by
  cases c : decision s n f with
  | true =>
    rw [status_is_decision, c] at h
    cases h
  | false => simp [removeProfile, c]

theorem success_erases_only_name (s : Registry) (n : Nat) (f : Bool)
    (h : (removeProfile s n f).2 = true) :
    (removeProfile s n f).1.profiles n = none ∧
      ∀ k, k ≠ n → (removeProfile s n f).1.profiles k = s.profiles k := by
  cases c : decision s n f with
  | true =>
    exact ⟨by simp [removeProfile, c], fun k hk => by simp [removeProfile, c, hk]⟩
  | false =>
    rw [status_is_decision, c] at h
    cases h

theorem success_clears_exactly_the_reference (s : Registry) (n : Nat) (f : Bool)
    (h : (removeProfile s n f).2 = true) :
    (removeProfile s n f).1.selected =
      if s.selected = .named n then .unset else s.selected := by
  cases c : decision s n f with
  | true => simp [removeProfile, c]
  | false =>
    rw [status_is_decision, c] at h
    cases h

theorem references_stay_live (s : Registry) (n : Nat) (f : Bool) (live : Live s) :
    Live (removeProfile s n f).1 := by
  intro k hk
  cases c : decision s n f with
  | true =>
    have hd : (removeProfile s n f).1.selected =
        if s.selected = .named n then .unset else s.selected := by
      simp [removeProfile, c]
    rw [hd] at hk
    by_cases h : s.selected = .named n
    · simp [h] at hk
    · simp [h] at hk
      have kn : k ≠ n := fun e => h (e ▸ hk)
      have hm : (removeProfile s n f).1.profiles k = s.profiles k := by
        simp [removeProfile, c, kn]
      rw [hm]
      exact live k hk
  | false =>
    have same : (removeProfile s n f).1 = s := by simp [removeProfile, c]
    rw [same] at hk ⊢
    exact live k hk

/-- Both sides of the guard are reachable. -/
def selectedOne : Registry := { profiles := fun _ => some 1, selected := .named 1 }

example : (removeProfile selectedOne 1 false).2 = false := by decide
example : (removeProfile selectedOne 1 true).2 = true := by decide
example : (removeProfile selectedOne 2 false).2 = true := by decide

end ContainerRemoval
