set_option linter.unusedSimpArgs false

namespace RootResult

-- The release decision of odin/rootresult over evidence, the declared Ref,
-- candidate bytes and an abstract digest. Native IO, the real hash and the
-- collection of evidence stay separate test obligations.

def maxBytes : Nat := 196633

structure Ref where
  size : Nat
  hash : Nat

structure Evidence where
  confirmed : Bool
  succeeded : Bool
  present : Bool
  declared : Ref
  finalOk : Bool

def authorizes (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat) : Bool :=
  ev.confirmed && ev.succeeded && ev.present && decide (bs.length ≤ maxBytes) &&
    decide (bs.length = ev.declared.size) && decide (digest bs = ev.declared.hash) && ev.finalOk

-- A release is the length of the verified bytes. A denial is none, which is
-- not the same value as an authorized empty result.
def release (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat) : Option Nat :=
  if authorizes digest ev bs then some bs.length else none

-- What the writer sees.
def emitted (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat) : List Nat :=
  if authorizes digest ev bs then bs else []

theorem release_sound (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat)
    (h : authorizes digest ev bs = true) :
    ev.confirmed = true ∧ ev.succeeded = true ∧ ev.present = true ∧ bs.length ≤ maxBytes ∧
      bs.length = ev.declared.size ∧ digest bs = ev.declared.hash ∧ ev.finalOk = true := by
  unfold authorizes at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  obtain ⟨⟨⟨⟨⟨⟨a, b⟩, c⟩, d⟩, e⟩, f⟩, g⟩ := h
  exact ⟨a, b, c, d, e, f, g⟩

theorem release_complete (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat)
    (a : ev.confirmed = true) (b : ev.succeeded = true) (c : ev.present = true)
    (d : bs.length ≤ maxBytes) (e : bs.length = ev.declared.size)
    (f : digest bs = ev.declared.hash) (g : ev.finalOk = true) :
    authorizes digest ev bs = true := by
  unfold authorizes
  simp only [Bool.and_eq_true, decide_eq_true_eq]
  exact ⟨⟨⟨⟨⟨⟨a, b⟩, c⟩, d⟩, e⟩, f⟩, g⟩

-- Denial emits nothing.
theorem denial_emits_nothing (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat)
    (h : authorizes digest ev bs = false) : emitted digest ev bs = [] ∧ release digest ev bs = none := by
  unfold emitted release
  simp [h]

-- Each missing fact denies, so no single check is redundant.
theorem unconfirmed_denies (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat)
    (h : ev.confirmed = false) : authorizes digest ev bs = false := by
  unfold authorizes
  simp [h]

theorem digest_mismatch_denies (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat)
    (h : digest bs ≠ ev.declared.hash) : authorizes digest ev bs = false := by
  unfold authorizes
  simp [h]

theorem late_invalidation_denies (digest : List Nat → Nat) (ev : Evidence) (bs : List Nat)
    (h : ev.finalOk = false) : authorizes digest ev bs = false := by
  unfold authorizes
  simp [h]

-- An authorized empty result differs from a denial.
theorem empty_differs_from_denial (digest : List Nat → Nat) (ev : Evidence)
    (h : authorizes digest ev [] = true) : release digest ev [] = some 0 ∧ release digest ev [] ≠ none := by
  unfold release
  simp [h]

-- Read steps preserve the store.
abbrev Store := List Nat

inductive Step where
  | pin | confirm | replay | stage | recheck

def stepStore (s : Store) (_ : Step) : Store := s

theorem steps_preserve_store (steps : List Step) (s : Store) : steps.foldl stepStore s = s := by
  induction steps with
  | nil => rfl
  | cons x xs ih => simpa [List.foldl, stepStore] using ih

-- Positive and negative vectors exclude a constant denial and a constant release.
def addAll (l : List Nat) : Nat := l.foldl (· + ·) 0

def good : Evidence := ⟨true, true, true, ⟨3, 6⟩, true⟩

example : authorizes addAll good [1, 2, 3] = true := by decide
example : emitted addAll good [1, 2, 3] = [1, 2, 3] := by decide
example : authorizes addAll good [1, 2, 4] = false := by decide
example : authorizes addAll { good with succeeded := false } [1, 2, 3] = false := by decide
example : authorizes addAll { good with finalOk := false } [1, 2, 3] = false := by decide
example : authorizes addAll ⟨true, true, true, ⟨0, 0⟩, true⟩ [] = true := by decide
example : release addAll ⟨true, true, true, ⟨0, 0⟩, true⟩ [] = some 0 := by decide
example : release addAll ⟨true, true, false, ⟨0, 0⟩, true⟩ [] = none := by decide

end RootResult
