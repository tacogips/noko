-- List laws of the confirmed session directory
-- (docs/migration/noko-session-directory.md). `after` is the exclusive cursor
-- continuation over an ordered list of distinct run ids. `pages` follows the
-- last id of each page. These are list laws only. Filtering, ordering and the
-- confirmed store reads are checked by the Odin, Quint and process gates.

namespace SessionDirectory

def after (cursor : Nat) : List Nat → List Nat
  | [] => []
  | x :: xs => if x = cursor then xs else after cursor xs

def pages (size : Nat) : Nat → List Nat → List Nat
  | 0, _ => []
  | fuel + 1, xs => xs.take size ++
      (if xs.drop size = [] then [] else pages size fuel (xs.drop size))

def latest (xs : List Nat) : Option Nat := xs.head?

theorem after_skips (cursor : Nat) (front back : List Nat) (h : cursor ∉ front) :
    after cursor (front ++ cursor :: back) = back := by
  induction front with
  | nil => simp [after]
  | cons x xs ih =>
    have hx : ¬ x = cursor := by
      intro e
      exact h (by simp [e])
    have hxs : cursor ∉ xs := by
      intro m
      exact h (List.mem_cons_of_mem _ m)
    simp only [List.cons_append, after, hx, ite_false]
    exact ih hxs

-- Continuing after the last id of a positive prefix gives exactly the rest.
theorem continuation_is_suffix (front back : List Nat) (last : Nat)
    (h : (front ++ last :: back).Nodup) :
    after last (front ++ last :: back) = back := by
  apply after_skips
  intro m
  have d := (List.nodup_append.mp h).2.2
  exact d last m last (by simp) rfl

theorem page_continuation (size : Nat) (xs front : List Nat) (last : Nat)
    (_positive : 0 < size) (distinct : xs.Nodup)
    (page : xs.take size = front ++ [last]) :
    after last xs = xs.drop size ∧ 0 < (xs.take size).length := by
  have split : xs = front ++ last :: xs.drop size := by
    have := (List.take_append_drop size xs).symm
    rw [page] at this
    simpa using this
  refine ⟨?_, ?_⟩
  · have d : (front ++ last :: xs.drop size).Nodup := split ▸ distinct
    have step := continuation_is_suffix front (xs.drop size) last d
    rw [← split] at step
    exact step
  · rw [page]
    simp

theorem pages_reconstruct (size : Nat) (positive : 0 < size) :
    ∀ (fuel : Nat) (xs : List Nat), xs.length < fuel → pages size fuel xs = xs := by
  intro fuel
  induction fuel with
  | zero => intro xs h; omega
  | succ fuel ih =>
    intro xs h
    by_cases rest : xs.drop size = []
    · have whole : xs.take size = xs := by
        have := List.take_append_drop size xs
        rw [rest] at this
        simpa using this
      simp only [pages, rest, ite_true, List.append_nil, whole]
    · have shorter : (xs.drop size).length < fuel := by
        have some : 0 < (xs.drop size).length := List.length_pos_iff.mpr rest
        rw [List.length_drop] at some ⊢
        omega
      simp only [pages, rest, ite_false]
      rw [ih _ shorter, List.take_append_drop]

theorem latest_is_head_of_first_page (size : Nat) (xs : List Nat) (positive : 0 < size) :
    latest xs = (xs.take size).head? := by
  cases size with
  | zero => omega
  | succ n => cases xs <;> simp [latest]

-- Boundary examples. The native vectors are checked by the Odin tests.
example : after 2 [2, 10, 3] = [10, 3] := by decide
example : after 3 [2, 10, 3] = [] := by decide
example : pages 1 4 [2, 10, 3] = [2, 10, 3] := by decide
example : pages 2 4 [2, 10, 3] = [2, 10, 3] := by decide
example : latest [2, 10] = some 2 := by decide
example : latest [] = none := by decide

#print axioms page_continuation
#print axioms pages_reconstruct
#print axioms latest_is_head_of_first_page

end SessionDirectory
