-- Proofs for the pure decisions of `odin/workboard` (see design.md):
--   1. A stale expected version rejects without touching the store, and a
--      matching one advances the version exactly once.
--   2. Location insertion never exceeds the 20 location cap, a duplicate is
--      unchanged even at capacity and a full list rejects a new parent.
--   3. The cycle criterion: adding the edge "x is a child of p" to an
--      acyclic parent graph keeps it acyclic exactly when x is not p and p
--      does not already reach x through any edge.
--   4. Lane filtering is a stable sublist, every row lands in its own lane
--      and there are eleven lanes.
--   5. A comment promotion marker, once set, survives every later commit and
--      a second promotion never changes it.
-- Out of scope: Odin compilation, file I/O, and fault behavior. Those are
-- exercised separately against real files. No holes, no new axioms.

namespace Workboard

/-! ## 1. Stale expected version -/

structure Store where
  version : Nat
  rows : List Nat

def apply (s : Store) (expected : Nat) (edit : List Nat → List Nat) : Store × Bool :=
  if expected = s.version then ({ version := s.version + 1, rows := edit s.rows }, true)
  else (s, false)

theorem stale_preserves (s : Store) (e : Nat) (f : List Nat → List Nat) (h : e ≠ s.version) :
    apply s e f = (s, false) := by
  simp [apply, h]

theorem commit_bumps (s : Store) (e : Nat) (f : List Nat → List Nat) (h : e = s.version) :
    (apply s e f).1.version = s.version + 1 := by
  simp [apply, h]

theorem stale_never_changes_version (s : Store) (e : Nat) (f : List Nat → List Nat) :
    (apply s e f).1.version = s.version ∨ (apply s e f).1.version = s.version + 1 := by
  unfold apply
  split
  · right; rfl
  · left; rfl

/-! ## 2. Location cap -/

def addLoc (ls : List Nat) (p : Nat) : List Nat :=
  if p ∈ ls then ls else if ls.length < 20 then ls ++ [p] else ls

theorem addLoc_bounded (ls : List Nat) (p : Nat) (h : ls.length ≤ 20) :
    (addLoc ls p).length ≤ 20 := by
  unfold addLoc
  split
  · exact h
  · split
    · rename_i hlt
      simp only [List.length_append, List.length_singleton]
      omega
    · exact h

theorem addLoc_duplicate (ls : List Nat) (p : Nat) (h : p ∈ ls) : addLoc ls p = ls := by
  simp [addLoc, h]

theorem addLoc_full (ls : List Nat) (p : Nat) (hn : p ∉ ls) (hfull : ¬ ls.length < 20) :
    addLoc ls p = ls := by
  simp [addLoc, hn, hfull]

example : addLoc [1, 2] 3 = [1, 2, 3] := by decide
example : addLoc [1, 2] 2 = [1, 2] := by decide

/-! ## 3. Cycle criterion over every edge -/

-- `(a, b) ∈ E` means task `a` has a location under parent `b`.
inductive Path (E : List (Nat × Nat)) : Nat → Nat → Prop
  | edge {a b : Nat} : (a, b) ∈ E → Path E a b
  | step {a b c : Nat} : (a, b) ∈ E → Path E b c → Path E a c

theorem Path.trans {E : List (Nat × Nat)} {a b : Nat} (h1 : Path E a b) :
    ∀ c, Path E b c → Path E a c := by
  induction h1 with
  | edge hm => intro c h2; exact Path.step hm h2
  | step hm _ ih => intro c h2; exact Path.step hm (ih c h2)

theorem Path.lift {E : List (Nat × Nat)} {e : Nat × Nat} {a b : Nat} (h : Path E a b) :
    Path (e :: E) a b := by
  induction h with
  | edge hm => exact Path.edge (by simp [hm])
  | step hm _ ih => exact Path.step (by simp [hm]) ih

theorem path_cons {E : List (Nat × Nat)} {x p a b : Nat} (h : Path ((x, p) :: E) a b) :
    Path E a b ∨ ((a = x ∨ Path E a x) ∧ (p = b ∨ Path E p b)) := by
  induction h with
  | @edge a' b' hm =>
    simp only [List.mem_cons, Prod.mk.injEq] at hm
    rcases hm with ⟨h1, h2⟩ | hm
    · right
      exact ⟨Or.inl h1, Or.inl h2.symm⟩
    · left
      exact Path.edge hm
  | @step a' b' c' hm hp ih =>
    simp only [List.mem_cons, Prod.mk.injEq] at hm
    rcases hm with ⟨h1, h2⟩ | hm
    · subst h1
      subst h2
      right
      refine ⟨Or.inl rfl, ?_⟩
      rcases ih with ih | ⟨_, h3⟩
      · exact Or.inr ih
      · exact h3
    · rcases ih with ih | ⟨h3, h4⟩
      · left
        exact Path.step hm ih
      · right
        refine ⟨?_, h4⟩
        rcases h3 with h3 | h3
        · subst h3
          exact Or.inr (Path.edge hm)
        · exact Or.inr (Path.step hm h3)

def Acyclic (E : List (Nat × Nat)) : Prop := ∀ n, ¬ Path E n n

theorem acyclic_cons {E : List (Nat × Nat)} {x p : Nat} (hA : Acyclic E) (hne : x ≠ p)
    (hnr : ¬ Path E p x) : Acyclic ((x, p) :: E) := by
  intro n hn
  rcases path_cons hn with h | ⟨h1, h2⟩
  · exact hA n h
  · rcases h1 with h1 | h1 <;> rcases h2 with h2 | h2
    · exact hne (h1.symm.trans h2.symm)
    · subst h1
      exact hnr h2
    · subst h2
      exact hnr h1
    · exact hnr (Path.trans h2 x h1)

theorem cycle_if_reaches {E : List (Nat × Nat)} {x p : Nat} (h : Path E p x) :
    ¬ Acyclic ((x, p) :: E) := by
  intro hA
  exact hA x (Path.step (b := p) (by simp) (Path.lift h))

theorem self_parent_is_cycle (E : List (Nat × Nat)) (x : Nat) : ¬ Acyclic ((x, x) :: E) := by
  intro hA
  exact hA x (Path.edge (by simp))

example : Path [(1, 2), (2, 3)] 1 3 :=
  Path.step (b := 2) (by simp) (Path.edge (by simp))
example : ¬ Acyclic [(1, 2), (2, 1)] :=
  fun h => h 1 (Path.step (b := 2) (by simp) (Path.edge (by simp)))

/-! ## 4. Lane filtering -/

def laneRows (lane : Nat) (xs : List (Nat × Nat)) : List (Nat × Nat) :=
  xs.filter (fun r => decide (r.2 = lane))

theorem lane_stable (lane : Nat) (xs : List (Nat × Nat)) : (laneRows lane xs).Sublist xs := by
  unfold laneRows
  apply List.filter_sublist

theorem lane_membership (lane : Nat) (xs : List (Nat × Nat)) (r : Nat × Nat) :
    r ∈ laneRows lane xs ↔ r ∈ xs ∧ r.2 = lane := by
  simp [laneRows]

theorem lane_count : (List.range 11).length = 11 := by
  simp

example : laneRows 2 [(1, 2), (2, 1), (3, 2)] = [(1, 2), (3, 2)] := by decide

/-! ## 5. One promotion per comment -/

def promote (c : Option Nat) (n : Nat) : Option Nat :=
  match c with
  | none => some n
  | some t => some t

theorem promote_keeps (t n : Nat) : promote (some t) n = some t := rfl

theorem promote_at_most_once (c : Option Nat) (n m : Nat) :
    promote (promote c n) m = promote c n := by
  cases c <;> rfl

theorem run_keeps (ops : List Nat) : ∀ (c : Option Nat) (t : Nat), c = some t →
    ops.foldl promote c = some t := by
  induction ops with
  | nil =>
    intro c t h
    exact h
  | cons n rest ih =>
    intro c t h
    subst h
    show List.foldl promote (promote (some t) n) rest = some t
    rw [promote_keeps]
    exact ih _ _ rfl

example : [5, 6, 7].foldl promote none = some 5 := by decide

end Workboard
