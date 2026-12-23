-- The pure placement decision of a public board move to root or unlocate of the
-- primary (`public_move` and `public_unlocate` with `elect`): remove one parent
-- and elect the least surviving placement by position, then parent. The other
-- parents survive exactly, stay distinct and bounded, and there is one primary
-- exactly when any placement survives. This covers the decision only, not Odin
-- compilation or storage. No holes, no new axioms.

namespace BoardOps

/-- Parent identifier and parent-local position. -/
abbrev Place := Nat × Nat

def Less (a b : Place) : Prop := a.2 < b.2 ∨ (a.2 = b.2 ∧ a.1 < b.1)

instance (a b : Place) : Decidable (Less a b) := by
  delta Less
  infer_instance

def least : List Place → Option Place
  | [] => none
  | x :: xs =>
    match least xs with
    | none => some x
    | some y => if Less y x then some y else some x

def survivors (ls : List Place) (gone : Nat) : List Place := ls.filter (fun l => l.1 != gone)

def elected (ls : List Place) : List (Place × Bool) :=
  ls.map (fun l => (l, match least ls with
    | some b => l.1 == b.1
    | none => false))

def removeElect (ls : List Place) (gone : Nat) : List (Place × Bool) := elected (survivors ls gone)

theorem least_none (ls : List Place) (h : least ls = none) : ls = [] := by
  cases ls with
  | nil => rfl
  | cons x xs =>
    unfold least at h
    split at h
    · cases h
    · split at h <;> cases h

theorem least_mem : ∀ (ls : List Place) (b : Place), least ls = some b → b ∈ ls
  | [], b, h => by cases h
  | x :: xs, b, h => by
    unfold least at h
    split at h
    · cases h
      simp
    · rename_i y hy
      split at h
      · cases h
        exact List.mem_cons_of_mem _ (least_mem xs _ hy)
      · cases h
        simp

/-- The elected placement is the least, including tied positions. -/
theorem least_minimal : ∀ (ls : List Place) (b : Place), least ls = some b → ∀ l ∈ ls, ¬ Less l b
  | [], _, _, l, hl => by cases hl
  | x :: xs, b, h, l, hl => by
    unfold least at h
    split at h
    · rename_i hn
      cases h
      have empty := least_none xs hn
      subst empty
      have same : l = x := by simpa using hl
      subst same
      unfold Less
      omega
    · rename_i y hy
      have rec_ := least_minimal xs y hy
      split at h
      · rename_i hyx
        cases h
        cases hl with
        | head =>
          unfold Less at *
          omega
        | tail _ t => exact rec_ l t
      · rename_i hyx
        cases h
        cases hl with
        | head =>
          unfold Less
          omega
        | tail _ t =>
          have low := rec_ l t
          unfold Less at *
          omega

theorem survivors_parents (ls : List Place) (gone : Nat) :
    (survivors ls gone).map (·.1) = (ls.map (·.1)).filter (· != gone) := by
  unfold survivors
  rw [List.filter_map]
  all_goals rfl

/-- Exactly the other parents remain, in their order. -/
theorem parents_exact (ls : List Place) (gone : Nat) :
    (removeElect ls gone).map (fun x => x.1.1) = (ls.map (·.1)).filter (· != gone) := by
  unfold removeElect elected
  rw [← survivors_parents, List.map_map]
  all_goals rfl

theorem parents_distinct (ls : List Place) (gone : Nat) (h : (ls.map (·.1)).Nodup) :
    ((removeElect ls gone).map (fun x => x.1.1)).Nodup := by
  rw [parents_exact]
  exact List.Pairwise.filter _ h

theorem cap_kept (ls : List Place) (gone : Nat) (h : ls.length ≤ 20) :
    (removeElect ls gone).length ≤ 20 := by
  unfold removeElect elected survivors
  rw [List.length_map]
  exact Nat.le_trans (List.length_filter_le _ _) h

theorem count_parent (xs : List Place) (b : Place) (hb : b ∈ xs) (hn : (xs.map (·.1)).Nodup) :
    xs.countP (fun l => l.1 == b.1) = 1 := by
  induction xs with
  | nil => cases hb
  | cons x xs ih =>
    rw [List.map_cons, List.nodup_cons] at hn
    by_cases h : x.1 = b.1
    · have hz : xs.countP (fun l => l.1 == b.1) = 0 := by
        rw [List.countP_eq_zero]
        intro a ha hab
        apply hn.1
        rw [h]
        have same : a.1 = b.1 := by simpa using hab
        exact List.mem_map.mpr ⟨a, ha, same⟩
      simp [h, hz]
    · have hb' : b ∈ xs := by
        cases hb with
        | head => exact absurd rfl h
        | tail _ t => exact t
      simp [h, ih hb' hn.2]

/-- One primary exactly when any placement survives, none otherwise. -/
theorem one_primary_iff_nonempty (ls : List Place) (gone : Nat) (hn : (ls.map (·.1)).Nodup) :
    (removeElect ls gone).countP (·.2) = if survivors ls gone = [] then 0 else 1 := by
  have hs : ((survivors ls gone).map (·.1)).Nodup := by
    rw [survivors_parents]
    exact List.Pairwise.filter _ hn
  unfold removeElect elected
  rw [List.countP_map]
  cases h : least (survivors ls gone) with
  | none =>
    have empty : survivors ls gone = [] := least_none _ h
    simp [empty]
  | some b =>
    have hb := least_mem _ _ h
    have filled : survivors ls gone ≠ [] := List.ne_nil_of_mem hb
    simp only [filled, ite_false]
    exact count_parent _ b hb hs

-- Empty, tied positions and a primary that was not listed first.
example : removeElect [] 3 = [] := by decide
example : removeElect [(3, 0)] 3 = [] := by decide
example : removeElect [(9, 0), (4, 1), (2, 1)] 9 = [((4, 1), false), ((2, 1), true)] := by decide
example : removeElect [(3, 0), (4, 1), (2, 0)] 3 = [((4, 1), false), ((2, 0), true)] := by decide

end BoardOps
