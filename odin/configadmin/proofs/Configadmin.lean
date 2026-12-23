-- The publication gate of `odin/configadmin` (`gate` in configadmin.odin),
-- see docs/migration/noko-graphql-admin-configuration.md.
--
-- The inputs stand for facts the host establishes: the principal, grant
-- coverage, the profile fence, base equality under the profile lock and patch
-- validation. Filesystem behaviour is assumed here and tested by processes.

namespace Configadmin

def capacity : Nat := 2147483647

structure Gate where
  principal : Bool
  covered : Bool
  profile : Bool
  expected : Int
  stored : Nat
  base : Bool
  valid : Bool

inductive Outcome where
  | admit
  | denied
  | conflict
  | exhausted
  | invalid
  deriving DecidableEq, Repr

def gate (g : Gate) : Outcome × Nat :=
  if g.principal = false ∨ g.covered = false then (Outcome.denied, g.stored)
  else if g.profile = false then (Outcome.conflict, g.stored)
  else if g.expected ≤ 0 ∨ g.expected ≠ (g.stored : Int) then (Outcome.conflict, g.stored)
  else if capacity ≤ g.stored then (Outcome.exhausted, g.stored)
  else if g.base = false then (Outcome.conflict, g.stored)
  else if g.valid = false then (Outcome.invalid, g.stored)
  else (Outcome.admit, g.stored + 1)

def Eligible (g : Gate) : Prop :=
  g.principal = true ∧ g.covered = true ∧ g.profile = true ∧ 0 < g.expected ∧
    g.expected = (g.stored : Int) ∧ g.stored < capacity ∧ g.base = true ∧ g.valid = true

theorem eligible_admits (g : Gate) (h : Eligible g) : gate g = (Outcome.admit, g.stored + 1) := by
  obtain ⟨hp, hc, hpr, h0, he, hcap, hb, hv⟩ := h
  have h1 : ¬ (g.principal = false ∨ g.covered = false) := by simp [hp, hc]
  have h2 : ¬ g.profile = false := by simp [hpr]
  have h3 : ¬ (g.expected ≤ 0 ∨ g.expected ≠ (g.stored : Int)) := by
    intro h
    cases h with
    | inl hle => omega
    | inr hne => exact hne he
  have h4 : ¬ capacity ≤ g.stored := by omega
  have h5 : ¬ g.base = false := by simp [hb]
  have h6 : ¬ g.valid = false := by simp [hv]
  unfold gate
  simp only [h1, h2, h3, h4, h5, h6, ite_false]
  -- The Bool fences leave `true = false` conditions behind.
  simp

theorem admit_only_eligible (g : Gate) (h : (gate g).1 = Outcome.admit) : Eligible g := by
  unfold gate at h
  split at h
  · simp at h
  split at h
  · simp at h
  split at h
  · simp at h
  split at h
  · simp at h
  split at h
  · simp at h
  split at h
  · simp at h
  rename_i h1 h2 h3 h4 h5 h6
  have hp : g.principal = true := by
    cases hx : g.principal
    · exact absurd (Or.inl hx) h1
    · rfl
  have hc : g.covered = true := by
    cases hx : g.covered
    · exact absurd (Or.inr hx) h1
    · rfl
  have hpr : g.profile = true := by
    cases hx : g.profile
    · exact absurd hx h2
    · rfl
  have h0 : 0 < g.expected := by
    by_cases hx : g.expected ≤ 0
    · exact absurd (Or.inl hx) h3
    · omega
  have he : g.expected = (g.stored : Int) := by
    by_cases hx : g.expected = (g.stored : Int)
    · exact hx
    · exact absurd (Or.inr hx) h3
  have hcap : g.stored < capacity := by omega
  have hb : g.base = true := by
    cases hx : g.base
    · exact absurd hx h5
    · rfl
  have hv : g.valid = true := by
    cases hx : g.valid
    · exact absurd hx h6
    · rfl
  exact ⟨hp, hc, hpr, h0, he, hcap, hb, hv⟩

theorem admit_iff (g : Gate) : (gate g).1 = Outcome.admit ↔ Eligible g :=
  ⟨admit_only_eligible g, fun h => by rw [eligible_admits g h]⟩

/-- An admitted revision is the strict successor and stays within capacity. -/
theorem successor_bounded (g : Gate) (h : (gate g).1 = Outcome.admit) :
    (gate g).2 = g.stored + 1 ∧ (gate g).2 ≤ capacity := by
  have he := admit_only_eligible g h
  rw [eligible_admits g he]
  obtain ⟨_, _, _, _, _, hcap, _, _⟩ := he
  exact ⟨rfl, by show g.stored + 1 ≤ capacity; omega⟩

/-- A refusal keeps the stored revision. -/
theorem refusal_keeps (g : Gate) (h : (gate g).1 ≠ Outcome.admit) : (gate g).2 = g.stored := by
  have shape : (gate g).1 = Outcome.admit ∨ (gate g).2 = g.stored := by
    unfold gate
    split
    · exact Or.inr rfl
    split
    · exact Or.inr rfl
    split
    · exact Or.inr rfl
    split
    · exact Or.inr rfl
    split
    · exact Or.inr rfl
    split
    · exact Or.inr rfl
    exact Or.inl rfl
  cases shape with
  | inl ha => exact absurd ha h
  | inr hs => exact hs

/-- A second writer holding the same expectation cannot also be admitted. -/
theorem stale_second_writer (winner loser : Gate) (h : (gate winner).1 = Outcome.admit)
    (hs : loser.stored = (gate winner).2) (he : loser.expected = winner.expected) :
    (gate loser).1 ≠ Outcome.admit := by
  intro again
  have a := admit_only_eligible winner h
  have b := admit_only_eligible loser again
  have moved := (successor_bounded winner h).1
  obtain ⟨_, _, _, _, ae, _, _, _⟩ := a
  obtain ⟨_, _, _, _, be, _, _, _⟩ := b
  omega

-- Boundary vectors, repeated against the Odin gate in configadmin_test.odin.
example : gate ⟨true, true, true, 1, 1, true, true⟩ = (Outcome.admit, 2) := by decide
example : gate ⟨true, true, true, 0, 1, true, true⟩ = (Outcome.conflict, 1) := by decide
example : gate ⟨true, true, true, 2147483646, 2147483646, true, true⟩ = (Outcome.admit, 2147483647) := by decide
example : gate ⟨true, true, true, 2147483647, 2147483647, true, true⟩ = (Outcome.exhausted, 2147483647) := by decide
example : gate ⟨true, false, true, 1, 1, true, true⟩ = (Outcome.denied, 1) := by decide
example : gate ⟨true, true, false, 1, 1, true, true⟩ = (Outcome.conflict, 1) := by decide
example : gate ⟨true, true, true, 1, 1, false, true⟩ = (Outcome.conflict, 1) := by decide
example : gate ⟨true, true, true, 1, 1, true, false⟩ = (Outcome.invalid, 1) := by decide

end Configadmin
