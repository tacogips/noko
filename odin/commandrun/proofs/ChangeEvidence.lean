import Std

namespace ChangeEvidence

def admitted (limit : Int) : Bool := decide (0 ≤ limit ∧ limit ≤ 10000)

theorem admitted_iff (limit : Int) :
    admitted limit = true ↔ 0 ≤ limit ∧ limit ≤ 10000 := by simp [admitted]

inductive Kind | added | modified | removed
  deriving DecidableEq

def classify [DecidableEq V] (before after : Option V) : Option Kind :=
  match before, after with
  | none, none => none
  | none, some _ => some .added
  | some _, none => some .removed
  | some x, some y => if x = y then none else some .modified

theorem unchanged_iff [DecidableEq V] (before after : Option V) :
    classify before after = none ↔ before = after := by
  cases before with
  | none => cases after <;> simp [classify]
  | some x =>
    cases after with
    | none => simp [classify]
    | some y => by_cases h : x = y <;> simp [classify, h]

-- The two cursors advance together when they name the same key.
def mergeKeys (before after : List Nat) : List Nat :=
  match before, after with
  | [], ys => ys
  | xs, [] => xs
  | x :: xs, y :: ys =>
    if x < y then x :: mergeKeys xs (y :: ys)
    else if y < x then y :: mergeKeys (x :: xs) ys
    else x :: mergeKeys xs ys
termination_by before.length + after.length

theorem mem_mergeKeys (key : Nat) (before after : List Nat) :
    key ∈ mergeKeys before after ↔ key ∈ before ∨ key ∈ after := by
  fun_induction mergeKeys before after with
  | case1 => simp
  | case2 => simp
  | case3 x xs y ys lt ih =>
    simp [ih, List.mem_cons, or_assoc]
  | case4 x xs y ys nlt lt ih =>
    simp [ih, List.mem_cons]
    simp [or_assoc, or_left_comm]
  | case5 x xs y ys nlt ngt ih =>
    have eq : x = y := by omega
    simp [eq, ih, List.mem_cons]
    simp [or_assoc, or_left_comm]

theorem sorted_mergeKeys (before after : List Nat)
    (hbefore : before.Pairwise (· < ·)) (hafter : after.Pairwise (· < ·)) :
    (mergeKeys before after).Pairwise (· < ·) := by
  fun_induction mergeKeys before after with
  | case1 => simpa using hafter
  | case2 => simpa using hbefore
  | case3 x xs y ys lt ih =>
    rw [List.pairwise_cons]
    refine ⟨?_, ih hbefore.tail hafter⟩
    intro k hk
    rcases (mem_mergeKeys k xs (y :: ys)).mp hk with hk | hk
    · exact (List.pairwise_cons.mp hbefore).1 k hk
    · rcases List.mem_cons.mp hk with rfl | hk
      · exact lt
      · exact Nat.lt_trans lt ((List.pairwise_cons.mp hafter).1 k hk)
  | case4 x xs y ys nlt lt ih =>
    rw [List.pairwise_cons]
    refine ⟨?_, ih hbefore hafter.tail⟩
    intro k hk
    rcases (mem_mergeKeys k (x :: xs) ys).mp hk with hk | hk
    · rcases List.mem_cons.mp hk with rfl | hk
      · exact lt
      · exact Nat.lt_trans lt ((List.pairwise_cons.mp hbefore).1 k hk)
    · exact (List.pairwise_cons.mp hafter).1 k hk
  | case5 x xs y ys nlt ngt ih =>
    rw [List.pairwise_cons]
    refine ⟨?_, ih hbefore.tail hafter.tail⟩
    intro k hk
    rcases (mem_mergeKeys k xs ys).mp hk with hk | hk
    · exact (List.pairwise_cons.mp hbefore).1 k hk
    · have eq : x = y := by omega
      exact eq ▸ (List.pairwise_cons.mp hafter).1 k hk

-- A finite support lists every key present in either snapshot. A strictly
-- increasing order on the support is the order used for the observations.
def changed [DecidableEq V] (keys : List Nat) (before after : Nat → Option V) :=
  keys.filter fun key => (classify (before key) (after key)).isSome

theorem merge_membership [DecidableEq V] (keys : List Nat)
    (before after : Nat → Option V) (key : Nat) :
    key ∈ changed keys before after ↔ key ∈ keys ∧ before key ≠ after key := by
  simp only [changed, List.mem_filter]
  cases h : classify (before key) (after key) with
  | none =>
    have heq := (unchanged_iff (before key) (after key)).mp h
    simp [heq]
  | some kind =>
    have hne : before key ≠ after key := by
      intro heq
      rw [(unchanged_iff (before key) (after key)).mpr heq] at h
      contradiction
    simp [hne]

theorem merge_sorted [DecidableEq V] (keys : List Nat)
    (before after : Nat → Option V) (h : keys.Pairwise (· < ·)) :
    (changed keys before after).Pairwise (· < ·) :=
  h.sublist (List.filter_sublist)

theorem merge_sound_complete [DecidableEq V] (oldKeys newKeys : List Nat)
    (before after : Nat → Option V) (key : Nat)
    (hbefore : key ∉ oldKeys → before key = none)
    (hafter : key ∉ newKeys → after key = none) :
    key ∈ changed (mergeKeys oldKeys newKeys) before after ↔ before key ≠ after key := by
  rw [merge_membership, mem_mergeKeys]
  constructor
  · exact And.right
  · intro h
    refine ⟨?_, h⟩
    apply Classical.byContradiction
    intro outside
    exact h ((hbefore fun hk => outside (.inl hk)).trans
      (hafter fun hk => outside (.inr hk)).symm)

theorem merge_strictly_sorted [DecidableEq V] (oldKeys newKeys : List Nat)
    (before after : Nat → Option V)
    (ho : oldKeys.Pairwise (· < ·)) (hn : newKeys.Pairwise (· < ·)) :
    (changed (mergeKeys oldKeys newKeys) before after).Pairwise (· < ·) :=
  merge_sorted _ _ _ (sorted_mergeKeys _ _ ho hn)

theorem complete_zero_iff [DecidableEq V] (keys : List Nat)
    (before after : Nat → Option V)
    (support : ∀ k, k ∉ keys → before k = none ∧ after k = none) :
    (changed keys before after).length = 0 ↔ before = after := by
  constructor
  · intro count
    have empty : changed keys before after = [] := List.length_eq_zero_iff.mp count
    funext key
    by_cases hk : key ∈ keys
    · apply Classical.byContradiction
      intro hne
      have member := (merge_membership keys before after key).mpr ⟨hk, hne⟩
      simp [empty] at member
    · exact (support key hk).1.trans (support key hk).2.symm
  · intro heq
    subst after
    have same : ∀ k, classify (before k) (before k) = none :=
      fun _ => (unchanged_iff _ _).mpr rfl
    simp [changed, same]

def countKind (kind : Kind) (kinds : List Kind) : Nat :=
  (kinds.filter (· == kind)).length

theorem counts_partition (kinds : List Kind) :
    countKind .added kinds + countKind .modified kinds + countKind .removed kinds =
      kinds.length := by
  induction kinds with
  | nil => rfl
  | cons kind rest ih =>
    cases kind <;> simp [countKind] at ih ⊢ <;> omega

theorem prefix_partition (total kept : Nat) (h : kept ≤ total) :
    kept + (total - kept) = total := by omega

inductive Capture | complete (total : Nat) | incomplete
  deriving DecidableEq

def verifiedEmpty : Capture → Bool
  | .complete total => total == 0
  | .incomplete => false

theorem incomplete_has_no_verified_empty : verifiedEmpty .incomplete = false := rfl

structure Report where
  legacy : String
  failed : Bool
  capture : Capture

def project (legacy : String) (failed : Bool) (capture : Capture) : Report :=
  ⟨legacy, failed, capture⟩

theorem project_preserves_disposition (legacy : String) (failed : Bool) (capture : Capture) :
    (project legacy failed capture).failed = failed := rfl

end ChangeEvidence
