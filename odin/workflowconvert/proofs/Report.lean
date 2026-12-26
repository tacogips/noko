-- The space report_capacity (odin/workflowconvert/report.odin) reserves: each
-- result takes the larger of its two outcomes, so whatever each publication
-- does, the written report fits.
namespace ConvertReport

-- (published, refused) sizes of one result
def capacity : List (Nat × Nat) → Nat
  | [] => 0
  | (p, r) :: rest => max p r + capacity rest

def actual : List (Nat × Nat) → List Bool → Nat
  | (p, r) :: rest, o :: os => (if o then p else r) + actual rest os
  | _, _ => 0

theorem actual_le_capacity (sizes : List (Nat × Nat)) (outcomes : List Bool) :
    actual sizes outcomes ≤ capacity sizes := by
  induction sizes generalizing outcomes with
  | nil => simp [actual]
  | cons head rest ih =>
    obtain ⟨p, r⟩ := head
    cases outcomes with
    | nil => simp [actual]
    | cons o os =>
      have h := ih os
      cases o <;> simp [actual, capacity] <;> omega

-- The bound admits exactly the sizes up to the limit.
def admits (limit size : Nat) : Bool := size ≤ limit

theorem admits_boundary (limit : Nat) : admits limit limit = true ∧ admits limit (limit + 1) = false := by
  constructor
  · simp [admits]
  · simp [admits]

-- Separators. An entry is (bytes, refused array). JSON writes one comma before
-- an entry whose array already holds one; c and r say which arrays do.
def comma (populated : Bool) : Nat := if populated then 1 else 0

def entry (a : Nat × Bool) (c r : Bool) (k : Bool → Bool → Nat) : Nat :=
  if a.2 then comma r + a.1 + k c true else comma c + a.1 + k true r

def written : List (Nat × Bool) → Bool → Bool → Nat
  | [], _, _ => 0
  | a :: rest, c, r => entry a c r (written rest)

-- The two ways each result can end; a fixed result repeats one.
abbrev Alternatives := List ((Nat × Bool) × (Nat × Bool))

-- The longest report over all reachable outcomes from a state. report_capacity
-- computes it forwards, keeping the longest prefix of each of the four states.
def longest : Alternatives → Bool → Bool → Nat
  | [], _, _ => 0
  | (x, y) :: rest, c, r => max (entry x c r (longest rest)) (entry y c r (longest rest))

def chosen : Alternatives → List Bool → List (Nat × Bool)
  | (x, y) :: rest, o :: os => (if o then x else y) :: chosen rest os
  | _, _ => []

theorem one_comma_between_neighbours :
    written [(3, false), (4, false), (5, true)] false false = 13 := rfl

theorem entry_mono (a : Nat × Bool) (c r : Bool) (k k' : Bool → Bool → Nat)
    (h : ∀ c r, k c r ≤ k' c r) : entry a c r k ≤ entry a c r k' := by
  unfold entry
  split
  · exact Nat.add_le_add_left (h _ _) _
  · exact Nat.add_le_add_left (h _ _) _

theorem written_le_longest (results : Alternatives) (outcomes : List Bool) (c r : Bool) :
    written (chosen results outcomes) c r ≤ longest results c r := by
  induction results generalizing outcomes c r with
  | nil => simp [chosen, written]
  | cons head rest ih =>
    obtain ⟨x, y⟩ := head
    cases outcomes with
    | nil => simp [chosen, written]
    | cons o os =>
      have h : ∀ c r, written (chosen rest os) c r ≤ longest rest c r := fun c r => ih os c r
      cases o
      · show entry y c r (written (chosen rest os))
          ≤ max (entry x c r (longest rest)) (entry y c r (longest rest))
        exact Nat.le_trans (entry_mono y c r _ _ h) (Nat.le_max_right _ _)
      · show entry x c r (written (chosen rest os))
          ≤ max (entry x c r (longest rest)) (entry y c r (longest rest))
        exact Nat.le_trans (entry_mono x c r _ _ h) (Nat.le_max_left _ _)

-- The bound is reached, so nothing is reserved that no outcome can write.
theorem longest_is_written (results : Alternatives) (c r : Bool) :
    ∃ outcomes : List Bool, outcomes.length = results.length ∧
      written (chosen results outcomes) c r = longest results c r := by
  induction results generalizing c r with
  | nil => exact ⟨[], rfl, by simp [chosen, written, longest]⟩
  | cons head rest ih =>
    obtain ⟨x, y⟩ := head
    have key : ∀ a : Nat × Bool, ∃ os : List Bool, os.length = rest.length ∧
        entry a c r (written (chosen rest os)) = entry a c r (longest rest) := by
      intro ⟨n, g⟩
      cases g
      · obtain ⟨os, hl, he⟩ := ih true r
        exact ⟨os, hl, by simp [entry, he]⟩
      · obtain ⟨os, hl, he⟩ := ih c true
        exact ⟨os, hl, by simp [entry, he]⟩
    by_cases h : entry y c r (longest rest) ≤ entry x c r (longest rest)
    · obtain ⟨os, hl, he⟩ := key x
      refine ⟨true :: os, by simp [hl], ?_⟩
      show entry x c r (written (chosen rest os))
        = max (entry x c r (longest rest)) (entry y c r (longest rest))
      rw [he]
      exact (Nat.max_eq_left h).symm
    · obtain ⟨os, hl, he⟩ := key y
      refine ⟨false :: os, by simp [hl], ?_⟩
      show entry y c r (written (chosen rest os))
        = max (entry x c r (longest rest)) (entry y c r (longest rest))
      rw [he]
      exact (Nat.max_eq_right (by omega)).symm

-- The allowances of load.odin and derive.odin: a read of `size` bytes is kept
-- only when it fits what is left of the call, and a search of `len` bytes is
-- charged len + 1 before it runs.
def admitRead (limit used size : Nat) : Option Nat :=
  if size ≤ limit - used then some (used + size) else none

def admitSearch (limit used len : Nat) : Option Nat :=
  if len < limit - used then some (used + len + 1) else none

theorem read_conserves (limit used size used' : Nat) (h : used ≤ limit)
    (a : admitRead limit used size = some used') : used' = used + size ∧ used' ≤ limit := by
  unfold admitRead at a
  split at a
  · injection a with a
    omega
  · contradiction

theorem read_exact (limit used : Nat) (h : used ≤ limit) :
    admitRead limit used (limit - used) = some limit := by
  unfold admitRead
  rw [ite_eq_left (Nat.le_refl _)]
  congr 1
  omega

theorem read_over (limit used : Nat) : admitRead limit used (limit - used + 1) = none := by
  unfold admitRead
  rw [ite_eq_right (by omega)]

theorem search_conserves (limit used len used' : Nat)
    (a : admitSearch limit used len = some used') : used' = used + len + 1 ∧ used' ≤ limit := by
  unfold admitSearch at a
  split at a
  · injection a with a
    omega
  · contradiction

theorem search_refused_before_overflow (limit used len : Nat) (h : limit - used ≤ len) :
    admitSearch limit used len = none := by
  unfold admitSearch
  rw [ite_eq_right (by omega)]

end ConvertReport
