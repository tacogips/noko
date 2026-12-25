/-!
The choice of a run number (odin/runhome/runhome.odin, `fold` and `next`), over
`Nat` with an explicit bound `M` standing for max(u64). `seen` is the list of
numbers already taken.
-/

namespace RunNumber

def fold (seen : List Nat) : Nat := seen.foldl max 0

def next (M : Nat) (seen : List Nat) : Option Nat :=
  if fold seen < M then some (fold seen + 1) else none

theorem le_foldl (seen : List Nat) : ∀ start : Nat, start ≤ seen.foldl max start := by
  induction seen with
  | nil => intro start; exact Nat.le_refl _
  | cons head tail ih =>
    intro start
    simp only [List.foldl_cons]
    exact Nat.le_trans (Nat.le_max_left start head) (ih (max start head))

theorem mem_le_foldl (seen : List Nat) : ∀ start n : Nat, n ∈ seen → n ≤ seen.foldl max start := by
  induction seen with
  | nil => intro start n h; simp at h
  | cons head tail ih =>
    intro start n h
    simp only [List.foldl_cons]
    rcases List.mem_cons.mp h with rfl | h'
    · exact Nat.le_trans (Nat.le_max_right start n) (le_foldl tail _)
    · exact ih (max start head) n h'

/-- Every seen number is at most the fold result. -/
theorem fold_ge (seen : List Nat) (n : Nat) (h : n ∈ seen) : n ≤ fold seen :=
  mem_le_foldl seen 0 n h

/-- A chosen number is positive and has not been seen. -/
theorem next_fresh (M : Nat) (seen : List Nat) (n : Nat) (h : next M seen = some n) :
    n ∉ seen ∧ 0 < n := by
  unfold next at h
  split at h
  · injection h with h
    subst h
    refine ⟨fun member => ?_, Nat.succ_pos _⟩
    exact Nat.not_succ_le_self _ (fold_ge seen _ member)
  · contradiction

/-- A chosen number never exceeds the bound. -/
theorem next_bounded (M : Nat) (seen : List Nat) (n : Nat) (h : next M seen = some n) : n ≤ M := by
  unfold next at h
  split at h
  · injection h with h
    subst h
    omega
  · contradiction

/-- When the bound is taken the choice refuses instead of wrapping. -/
theorem next_full (M : Nat) (seen : List Nat) (h : M ∈ seen) : next M seen = none := by
  have := fold_ge seen M h
  unfold next
  split
  · omega
  · rfl

end RunNumber
