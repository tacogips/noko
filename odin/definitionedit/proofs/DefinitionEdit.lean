/- Abstract cursor transition of local definition edits. It covers the pure
decision only, not storage, compilation or authorization. -/
namespace DefinitionEdit

inductive Action where
  | update
  | undo
  | redo

structure State where
  branch : List Nat
  index : Nat
  revision : Nat

def maxEntries : Nat := 65536
def maxRevision : Nat := 2147483647

def move (s : State) (a : Action) (version revision : Nat) : Option State :=
  if revision = s.revision ∧ s.branch[s.index]? = some version then
    if s.revision < maxRevision then
      match a with
      | .update =>
        if s.index + 1 < maxEntries then
          some ⟨s.branch.take (s.index + 1) ++ [s.revision + 1], s.index + 1, s.revision + 1⟩
        else none
      | .undo =>
        if 0 < s.index then some ⟨s.branch, s.index - 1, s.revision + 1⟩ else none
      | .redo =>
        if s.index + 1 < s.branch.length then some ⟨s.branch, s.index + 1, s.revision + 1⟩ else none
    else none
  else none

def step (s : State) (a : Action) (version revision : Nat) : State :=
  (move s a version revision).getD s

theorem undo_adjacent (s t : State) (v r : Nat) (h : move s .undo v r = some t) :
    t.branch = s.branch ∧ t.index + 1 = s.index ∧ t.revision = s.revision + 1 := by
  simp only [move] at h
  split at h
  · split at h
    · split at h
      · rename_i hpos
        cases h
        refine ⟨rfl, ?_, rfl⟩
        show s.index - 1 + 1 = s.index
        omega
      · cases h
    · cases h
  · cases h

theorem redo_adjacent (s t : State) (v r : Nat) (h : move s .redo v r = some t) :
    t.branch = s.branch ∧ t.index = s.index + 1 ∧ t.index < s.branch.length ∧
      t.revision = s.revision + 1 := by
  simp only [move] at h
  split at h
  · split at h
    · split at h
      · rename_i hlt
        cases h
        exact ⟨rfl, rfl, hlt, rfl⟩
      · cases h
    · cases h
  · cases h

theorem rejected_preserves (s : State) (a : Action) (v r : Nat) (h : move s a v r = none) :
    step s a v r = s := by
  simp [step, h]

theorem stale_rejected (s : State) (a : Action) (v r : Nat) (h : r ≠ s.revision) :
    move s a v r = none := by
  simp [move, h]

theorem redo_at_end (t : State) (v r : Nat) (h : ¬ t.index + 1 < t.branch.length) :
    move t .redo v r = none := by
  simp [move, h]

theorem update_removes_redo (s t : State) (v r v' r' : Nat)
    (h : move s .update v r = some t) : move t .redo v' r' = none := by
  simp only [move] at h
  split at h
  · split at h
    · split at h
      · cases h
        apply redo_at_end
        show ¬ (s.index + 1 + 1 < (s.branch.take (s.index + 1) ++ [s.revision + 1]).length)
        rw [List.length_append, List.length_take]
        simp only [List.length_cons, List.length_nil]
        omega
      · cases h
    · cases h
  · cases h

-- Boundary vectors.
#guard (move ⟨[1, 2], 1, 2⟩ .undo 2 2).map (fun t => (t.index, t.revision)) = some (0, 3)
#guard (move ⟨[1, 2], 0, 3⟩ .undo 1 3).isNone
#guard (move ⟨[1, 2], 1, 2⟩ .redo 2 2).isNone
#guard (move ⟨[1], 0, maxRevision⟩ .update 1 maxRevision).isNone
#guard (move ⟨[1, 2, 3], 0, 5⟩ .update 1 5).map (fun t => t.branch) = some [1, 6]

end DefinitionEdit
