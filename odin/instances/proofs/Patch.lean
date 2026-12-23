-- Partial update obligations of one named instance
-- (docs/migration/noko-instance-console-authority.md, "Acceptance before merge").
--
-- A valid update with the full key and the current revision below the maximum
-- advances once and keeps every omitted member. A mismatch produces no record.
-- These statements exclude persistence and transport.

namespace InstancePatch

abbrev Env := Nat → Option Nat

def merge (prior patch : Env) : Env := fun name =>
  match patch name with
  | some value => some value
  | none => prior name

structure Row where
  key : Nat
  revision : Nat
  label : Nat
  env : Env

def update (top : Nat) (r : Row) (key expected : Nat) (label : Option Nat) (patch : Env) : Option Row :=
  if key = r.key ∧ expected = r.revision ∧ r.revision < top then
    some ⟨r.key, r.revision + 1, label.getD r.label, merge r.env patch⟩
  else none

theorem valid_update_accepted (top : Nat) (r : Row) (label : Option Nat) (patch : Env)
    (h : r.revision < top) :
    update top r r.key r.revision label patch
      = some ⟨r.key, r.revision + 1, label.getD r.label, merge r.env patch⟩ := by
  unfold update
  simp [h]

theorem accepted_advances_once (top : Nat) (r n : Row) (key expected : Nat) (label : Option Nat)
    (patch : Env) (h : update top r key expected label patch = some n) :
    key = r.key ∧ expected = r.revision ∧ n.revision = r.revision + 1
      ∧ n.label = label.getD r.label ∧ n.env = merge r.env patch := by
  unfold update at h
  split at h
  next g =>
    cases h
    exact ⟨g.1, g.2.1, rfl, rfl, rfl⟩
  next => cases h

theorem mismatch_refused (top : Nat) (r : Row) (key expected : Nat) (label : Option Nat) (patch : Env)
    (h : ¬(key = r.key ∧ expected = r.revision)) :
    update top r key expected label patch = none := by
  unfold update
  split
  next g => exact absurd ⟨g.1, g.2.1⟩ h
  next => rfl

theorem omitted_name_preserved (prior patch : Env) (name : Nat) (h : patch name = none) :
    merge prior patch name = prior name := by
  simp [merge, h]

theorem patched_name_replaced (prior patch : Env) (name value : Nat) (h : patch name = some value) :
    merge prior patch name = some value := by
  simp [merge, h]

-- Zero, equality and maximum boundaries.
def empty : Env := fun _ => none

example : (update 0 ⟨1, 0, 0, empty⟩ 1 0 none empty).isSome = false := by decide
example : (update 2 ⟨1, 1, 0, empty⟩ 1 1 none empty).isSome = true := by decide
example : (update 2 ⟨1, 2, 0, empty⟩ 1 2 none empty).isSome = false := by decide
example : (update 2 ⟨1, 1, 0, empty⟩ 2 1 none empty).isSome = false := by decide

end InstancePatch
