/-! SQLite supplies ascending BLOB keys under one read lock. Equality of the
snapshot scope is assumed to mean unchanged input. The argument below verifies
the page decisions over lists, leaving SQLite, hashing and IO outside the proof. -/
namespace NokoResearchPage

structure Row where
  owner : Nat
  key : Nat

def remaining (rows : List Row) (owner : Nat) (anchor : Option Nat) : List Row :=
  rows.filter fun row => row.owner == owner && (anchor.all fun key => key < row.key)

theorem ordered_prefix (rows : List Row) (owner n : Nat) (anchor : Option Nat)
    (sorted : rows.Pairwise (fun x y => x.key < y.key)) :
    let page := (remaining rows owner anchor).take n
    page.Pairwise (fun x y => x.key < y.key) ∧ page.length ≤ n ∧
      ∀ row ∈ page, row.owner = owner := by
  dsimp
  have ordered := sorted.filter (fun row => row.owner == owner && (anchor.all fun key => key < row.key))
  refine ⟨ordered.sublist (List.take_sublist _ _), by simp [Nat.min_le_left], ?_⟩
  intro row member
  have h := (List.mem_filter.mp (List.mem_of_mem_take member)).2
  simp only [Bool.and_eq_true, beq_iff_eq] at h
  exact h.1

theorem lookahead (xs : List Row) (n : Nat) :
    n < xs.length ↔ xs.drop n ≠ [] := by
  rw [← List.length_pos_iff, List.length_drop]
  omega

private theorem last_upper (head : List Row)
    (order : head.Pairwise (fun x y => x.key < y.key))
    (last row : Row) (hl : head.getLast? = some last) (hr : row ∈ head) :
    ¬ last.key < row.key := by
  induction head with
  | nil => simp at hr
  | cons x rest ih =>
    cases rest with
    | nil =>
      simp at hl hr
      subst last
      subst row
      omega
    | cons y ys =>
      simp only [List.getLast?_cons_cons] at hl
      rcases List.mem_cons.mp hr with eq | inside
      · subst row
        have lt := (List.pairwise_cons.mp order).1 last (List.mem_of_getLast? hl)
        omega
      · exact ih (List.pairwise_cons.mp order).2 hl inside

theorem resume (xs : List Row) (n : Nat)
    (sorted : xs.Pairwise (fun x y => x.key < y.key)) :
    ∀ last, (xs.take n).getLast? = some last →
      xs.filter (fun row => last.key < row.key) = xs.drop n := by
  intro last hl
  let head := xs.take n
  let tail := xs.drop n
  have joined : head ++ tail = xs := List.take_append_drop n xs
  have pair := List.pairwise_append.mp (joined ▸ sorted)
  have member : last ∈ head := List.mem_of_getLast? hl
  have small : ∀ row ∈ head, ¬ last.key < row.key :=
    fun row hr => last_upper head pair.1 last row hl hr
  have allTail : ∀ row ∈ tail, last.key < row.key := pair.2.2 last member
  change xs.filter _ = tail
  rw [← joined, List.filter_append]
  have a : head.filter (fun row => last.key < row.key) = [] := by
    rw [List.filter_eq_nil_iff]
    simpa using small
  have b : tail.filter (fun row => last.key < row.key) = tail := by
    rw [List.filter_eq_self]
    simpa using allTail
  simp [a, b]

/-- A live continuation has a last emitted key, and its next query sees exactly
the leftover rows. The previous anchor is redundant because the new key
already lies strictly after it. -/
theorem continuation (rows : List Row) (owner n : Nat) (anchor : Option Nat)
    (sorted : rows.Pairwise (fun x y => x.key < y.key))
    (positive : 0 < n) (more : n < (remaining rows owner anchor).length) :
    ∃ last, ((remaining rows owner anchor).take n).getLast? = some last ∧
      remaining rows owner (some last.key) = (remaining rows owner anchor).drop n := by
  let xs := remaining rows owner anchor
  let head := xs.take n
  have nonempty : head ≠ [] := by
    rw [← List.length_pos_iff, List.length_take]
    exact (by simpa [xs, Nat.min_eq_left (Nat.le_of_lt more)] using positive)
  let last := head.getLast nonempty
  have lastKey : head.getLast? = some last := List.getLast?_eq_some_getLast nonempty
  refine ⟨last, lastKey, ?_⟩
  have order : xs.Pairwise (fun x y => x.key < y.key) := sorted.filter _
  rw [← resume xs n order last lastKey]
  have inside := (List.mem_filter.mp (List.mem_of_mem_take (List.mem_of_getLast? lastKey))).2
  unfold xs remaining
  rw [List.filter_filter]
  apply List.filter_congr
  intro row _
  cases anchor with
  | none => simp [Bool.and_comm]
  | some previous =>
    simp only [Option.all_some, Bool.and_eq_true, decide_eq_true_eq] at inside ⊢
    have before := inside.2
    by_cases later : last.key < row.key
    · have transitive : previous < row.key := Nat.lt_trans before later
      simp [later, transitive]
    · simp [later]

def traverse (n : Nat) (positive : 0 < n) (xs : List Row) : List Row :=
  if xs.length = 0 then [] else xs.take n ++ traverse n positive (xs.drop n)
termination_by xs.length
decreasing_by
  simp only [List.length_drop]
  omega

theorem traverse_exact (xs : List Row) (n : Nat) (positive : 0 < n) :
    traverse n positive xs = xs := by
  rw [traverse]
  split
  · rename_i empty
    simpa using empty
  · rw [traverse_exact (xs.drop n) n positive, List.take_append_drop]
termination_by xs.length
decreasing_by
  simp only [List.length_drop]
  omega

def publish (scopeMatches : Bool) (rows : List Row) : Option (List Row) :=
  if scopeMatches then some rows else none

theorem scope_mismatch (rows : List Row) : publish false rows = none := rfl

end NokoResearchPage
