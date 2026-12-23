-- Proofs for the update decision of `odin/memoryrecords`, over natural
-- counters bounded by the signed 64 bit maximum.
--   1. An accepted update has a version above every retained version bounded
--      by the high water mark, keeps the old selection as parent and increases
--      the revision once. The new version stays within the bound.
--   2. A refused update leaves the head unchanged.
--   3. An owner mismatch and counter exhaustion are refusals.
-- Out of scope are SQLite atomicity and Odin compilation. Native boundary
-- vectors test the Odin procedure. No holes and no new axioms.

namespace MemoryRecords

def cap : Nat := 9223372036854775807

structure Head where
  current : Nat
  last : Nat
  revision : Nat

structure Write where
  accepted : Bool
  head : Head
  parent : Nat

def ready (h : Head) (owned linked : Bool) : Bool :=
  owned && linked && decide (0 < h.current) && decide (h.current ≤ h.last) &&
    decide (0 < h.revision) && decide (h.last < cap) && decide (h.revision < cap)

def decideUpdate (h : Head) (owned linked : Bool) : Write :=
  match ready h owned linked with
  | true => ⟨true, ⟨h.last + 1, h.last + 1, h.revision + 1⟩, h.current⟩
  | false => ⟨false, h, 0⟩

theorem accepted_update (h : Head) (owned linked : Bool) (retained : List Nat)
    (bounded : ∀ v ∈ retained, v ≤ h.last)
    (accepted : (decideUpdate h owned linked).accepted = true) :
    (∀ v ∈ retained, v < (decideUpdate h owned linked).head.current) ∧
    (decideUpdate h owned linked).parent = h.current ∧
    (decideUpdate h owned linked).head.revision = h.revision + 1 ∧
    (decideUpdate h owned linked).head.current ≤ cap := by
  cases hr : ready h owned linked with
  | false =>
    unfold decideUpdate at accepted
    rw [hr] at accepted
    cases accepted
  | true =>
    have facts : owned = true ∧ linked = true ∧ 0 < h.current ∧ h.current ≤ h.last ∧
        0 < h.revision ∧ h.last < cap ∧ h.revision < cap := by
      simpa only [ready, Bool.and_eq_true, decide_eq_true_eq, and_assoc] using hr
    have result : decideUpdate h owned linked =
        ⟨true, ⟨h.last + 1, h.last + 1, h.revision + 1⟩, h.current⟩ := by
      simp only [decideUpdate, hr]
    rw [result]
    refine ⟨fun v member => ?_, rfl, rfl, ?_⟩
    · exact Nat.lt_succ_of_le (bounded v member)
    · exact Nat.succ_le_of_lt facts.2.2.2.2.2.1

theorem refused_update_unchanged (h : Head) (owned linked : Bool)
    (refused : (decideUpdate h owned linked).accepted = false) :
    (decideUpdate h owned linked).head = h := by
  cases hr : ready h owned linked with
  | false => simp only [decideUpdate, hr]
  | true =>
    unfold decideUpdate at refused
    rw [hr] at refused
    cases refused

theorem owner_mismatch_unchanged (h : Head) (linked : Bool) :
    decideUpdate h false linked = ⟨false, h, 0⟩ := by
  have hr : ready h false linked = false := by
    simp only [ready, Bool.false_and]
  simp only [decideUpdate, hr]

theorem exhausted_unchanged (h : Head) (owned linked : Bool)
    (full : h.last = cap ∨ h.revision = cap) :
    decideUpdate h owned linked = ⟨false, h, 0⟩ := by
  cases hr : ready h owned linked with
  | false => simp only [decideUpdate, hr]
  | true =>
    have facts : owned = true ∧ linked = true ∧ 0 < h.current ∧ h.current ≤ h.last ∧
        0 < h.revision ∧ h.last < cap ∧ h.revision < cap := by
      simpa only [ready, Bool.and_eq_true, decide_eq_true_eq, and_assoc] using hr
    have lastBelow : h.last < cap := facts.2.2.2.2.2.1
    have revisionBelow : h.revision < cap := facts.2.2.2.2.2.2
    exfalso
    omega

end MemoryRecords
