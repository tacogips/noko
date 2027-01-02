-- Contract of the enabled-state transition of `odin/pluginregistry`.
-- A scoped map from (project scope flag, identifier) to a record. Proved here:
-- an accepted request leaves the target at the requested value, every unequal
-- key is preserved, a refusal is the identity, and a repeated success changes
-- nothing including the time. `other` stands for every preserved field.
-- Filesystem durability is not modelled here.

namespace Pluginregistry

structure Record where
  enabled : Bool
  updated : Nat
  other : Nat
  deriving DecidableEq

abbrev Key := Bool × Nat
abbrev Store := Key → Option Record

inductive Outcome where
  | changed
  | unchanged
  | absent
  | stale
  deriving DecidableEq

def place (s : Store) (k : Key) (r : Record) : Store :=
  fun j => if j = k then some r else s j

def toggle (s : Store) (k : Key) (want : Bool) (now : Nat) : Store × Outcome :=
  match s k with
  | none => (s, .absent)
  | some r =>
    if r.enabled = want then (s, .unchanged)
    else if now < r.updated then (s, .stale)
    else (place s k { r with enabled := want, updated := now }, .changed)

theorem toggle_absent (s : Store) (k : Key) (want : Bool) (now : Nat) (h : s k = none) :
    toggle s k want now = (s, .absent) := by
  simp [toggle, h]

theorem toggle_unchanged (s : Store) (k : Key) (want : Bool) (now : Nat) (r : Record)
    (h : s k = some r) (he : r.enabled = want) :
    toggle s k want now = (s, .unchanged) := by
  simp [toggle, h, he]

theorem toggle_stale (s : Store) (k : Key) (want : Bool) (now : Nat) (r : Record)
    (h : s k = some r) (he : ¬ r.enabled = want) (ht : now < r.updated) :
    toggle s k want now = (s, .stale) := by
  simp [toggle, h, he, ht]

theorem toggle_changed (s : Store) (k : Key) (want : Bool) (now : Nat) (r : Record)
    (h : s k = some r) (he : ¬ r.enabled = want) (ht : ¬ now < r.updated) :
    toggle s k want now = (place s k { r with enabled := want, updated := now }, .changed) := by
  simp [toggle, h, he, ht]

theorem target_value (s : Store) (k : Key) (want : Bool) (now : Nat)
    (h : (toggle s k want now).2 = .changed ∨ (toggle s k want now).2 = .unchanged) :
    ∃ r, (toggle s k want now).1 k = some r ∧ r.enabled = want := by
  cases hs : s k with
  | none =>
    rw [toggle_absent s k want now hs] at h
    simp at h
  | some r =>
    by_cases he : r.enabled = want
    · rw [toggle_unchanged s k want now r hs he]
      exact ⟨r, hs, he⟩
    · by_cases ht : now < r.updated
      · rw [toggle_stale s k want now r hs he ht] at h
        simp at h
      · rw [toggle_changed s k want now r hs he ht]
        exact ⟨{ r with enabled := want, updated := now }, by simp [place], rfl⟩

theorem other_keys_preserved (s : Store) (k j : Key) (want : Bool) (now : Nat) (hj : j ≠ k) :
    (toggle s k want now).1 j = s j := by
  cases hs : s k with
  | none => rw [toggle_absent s k want now hs]
  | some r =>
    by_cases he : r.enabled = want
    · rw [toggle_unchanged s k want now r hs he]
    · by_cases ht : now < r.updated
      · rw [toggle_stale s k want now r hs he ht]
      · rw [toggle_changed s k want now r hs he ht]
        simp [place, hj]

theorem refusal_identity (s : Store) (k : Key) (want : Bool) (now : Nat)
    (h : (toggle s k want now).2 = .absent ∨ (toggle s k want now).2 = .stale) :
    (toggle s k want now).1 = s := by
  cases hs : s k with
  | none => rw [toggle_absent s k want now hs]
  | some r =>
    by_cases he : r.enabled = want
    · rw [toggle_unchanged s k want now r hs he]
    · by_cases ht : now < r.updated
      · rw [toggle_stale s k want now r hs he ht]
      · rw [toggle_changed s k want now r hs he ht] at h
        simp at h

theorem repeat_is_identity (s : Store) (k : Key) (want : Bool) (now later : Nat)
    (h : (toggle s k want now).2 = .changed ∨ (toggle s k want now).2 = .unchanged) :
    toggle (toggle s k want now).1 k want later = ((toggle s k want now).1, .unchanged) := by
  obtain ⟨r, hr, he⟩ := target_value s k want now h
  exact toggle_unchanged _ k want later r hr he

end Pluginregistry
