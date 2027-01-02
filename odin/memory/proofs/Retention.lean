-- Proof of the collection invariant of R5 memory retention.
--   1. Invariant. Every digest of the complete root union resolves to a blob row.
--      The union holds every revision digest, every snapshot member digest
--      whether pinned or not and every active output digest.
--   2. Deleting any admitted batch keeps the invariant. An admitted batch
--      holds only existing blob rows that no root names.
--   3. A deletion keeps every revision, receipt, member and active output.
--   4. A stale plan, a token that differs from the replanned one, leaves the
--      whole state unchanged.
--   5. Empty, shared and mixed batches behave as stated.
-- Resolving immutable bytes and stable writer exclusion are the hypotheses
-- the native store establishes under BEGIN IMMEDIATE. SHA-256 correctness,
-- SQL completeness of the root queries, locking and recovery are native
-- obligations tested against real files. No holes and no new axioms.

namespace MemoryRetention

structure St where
  blobs : List Nat
  revs : List Nat
  members : List Nat
  active : List Nat
  receipts : List Nat
  gen : Nat

/-- The complete root union. -/
def roots (st : St) : List Nat := st.revs ++ st.members ++ st.active

/-- Every rooted digest resolves. -/
abbrev Inv (st : St) : Prop := ∀ d, d ∈ roots st → d ∈ st.blobs

/-- Only existing rows that no root names may be deleted. -/
abbrev Admitted (st : St) (B : List Nat) : Prop :=
  ∀ d, d ∈ B → d ∈ st.blobs ∧ d ∉ roots st

def del (st : St) (B : List Nat) : St :=
  { st with blobs := st.blobs.filter (fun d => decide (d ∉ B)), gen := st.gen + 1 }

theorem inv_del (st : St) (B : List Nat) (hinv : Inv st) (hadm : Admitted st B) :
    Inv (del st B) := by
  intro d hd
  have hb : d ∈ st.blobs := hinv d hd
  show d ∈ st.blobs.filter (fun d => decide (d ∉ B))
  rw [List.mem_filter]
  refine ⟨hb, ?_⟩
  simp only [decide_eq_true_eq]
  intro hB
  exact (hadm d hB).2 hd

theorem del_keeps_revisions (st : St) (B : List Nat) : (del st B).revs = st.revs := rfl

theorem del_keeps_members (st : St) (B : List Nat) : (del st B).members = st.members := rfl

theorem del_keeps_active (st : St) (B : List Nat) : (del st B).active = st.active := rfl

theorem del_keeps_receipts (st : St) (B : List Nat) : (del st B).receipts = st.receipts := rfl

/-- Every rooted lookup answers the same before and after. -/
theorem rooted_lookup_kept (st : St) (B : List Nat) (hinv : Inv st) (hadm : Admitted st B)
    (d : Nat) (hd : d ∈ roots st) : d ∈ (del st B).blobs :=
  inv_del st B hinv hadm d hd

/-- Deletion removes exactly the batch. -/
theorem deleted_gone (st : St) (B : List Nat) (d : Nat) (hd : d ∈ B) : d ∉ (del st B).blobs := by
  show d ∉ st.blobs.filter (fun d => decide (d ∉ B))
  rw [List.mem_filter]
  simp [hd]

/-- Apply admits only when the plan token equals the replanned one. -/
def applyPlan (planned current : Nat) (st : St) (B : List Nat) : St :=
  if planned = current then del st B else st

theorem stale_unchanged (planned current : Nat) (st : St) (B : List Nat) (h : planned ≠ current) :
    applyPlan planned current st B = st := by
  simp [applyPlan, h]

theorem apply_inv (planned current : Nat) (st : St) (B : List Nat) (hinv : Inv st)
    (hadm : Admitted st B) : Inv (applyPlan planned current st B) := by
  unfold applyPlan
  split
  · exact inv_del st B hinv hadm
  · exact hinv

theorem apply_keeps_records (planned current : Nat) (st : St) (B : List Nat) :
    (applyPlan planned current st B).revs = st.revs ∧ (applyPlan planned current st B).members = st.members ∧
      (applyPlan planned current st B).active = st.active ∧ (applyPlan planned current st B).receipts = st.receipts := by
  unfold applyPlan
  split <;> simp [del]

/-! ## Empty, shared and mixed batches -/

/-- Digest 1 is a head, 2 a pinned member of a superseded revision, 3 active
and shared across scopes, 4 and 5 unreferenced. -/
def sample : St :=
  { blobs := [1, 2, 3, 4, 5], revs := [1, 2, 3], members := [2], active := [3], receipts := [7, 8], gen := 0 }

example : Inv sample := by decide

example : Admitted sample [] := by decide

example : Admitted sample [4, 5] := by decide

example : Admitted sample [4] := by decide

/-- A shared or historical digest is never admitted. -/
example : ¬ Admitted sample [3] := by decide

example : ¬ Admitted sample [2, 4] := by decide

example : ¬ Admitted sample [1] := by decide

/-- A digest with no row is never admitted. -/
example : ¬ Admitted sample [9] := by decide

example : (del sample []).blobs = [1, 2, 3, 4, 5] := by decide

example : (del sample [4, 5]).blobs = [1, 2, 3] := by decide

example : (del sample [4]).blobs = [1, 2, 3, 5] := by decide

example : Inv (del sample [4, 5]) := inv_del sample [4, 5] (by decide) (by decide)

example : applyPlan 1 2 sample [4, 5] = sample := stale_unchanged 1 2 sample [4, 5] (by decide)

end MemoryRetention
