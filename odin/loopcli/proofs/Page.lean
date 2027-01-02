/-
The abstract page law of the local loop reads. Selection over an ordered input
filters before it limits, and totals cover exactly the selected prefix with
every gate of each selected run. This says nothing about storage or I/O.
-/
namespace LoopPage

def select {α : Type} (p : α → Bool) : Nat → List α → List α
  | _, [] => []
  | 0, _ :: _ => []
  | n + 1, x :: xs => if p x then x :: select p n xs else select p (n + 1) xs

def totals {α : Type} (gates : α → Nat) : List α → Nat × Nat
  | [] => (0, 0)
  | x :: xs => ((totals gates xs).1 + 1, gates x + (totals gates xs).2)

theorem select_eq {α : Type} (p : α → Bool) (n : Nat) (xs : List α) :
    select p n xs = (xs.filter p).take n := by
  induction xs generalizing n with
  | nil => cases n <;> simp [select]
  | cons x xs ih =>
    cases n with
    | zero => simp [select]
    | succ n =>
      cases h : p x
      · simp [select, h, ih]
      · simp [select, h, ih]

theorem totals_eq {α : Type} (gates : α → Nat) (xs : List α) :
    totals gates xs = (xs.length, (xs.map gates).sum) := by
  induction xs with
  | nil => rfl
  | cons x xs ih => simp [totals, ih]

theorem page_law {α : Type} (p : α → Bool) (gates : α → Nat) (n : Nat) (xs : List α) :
    totals gates (select p n xs) =
      (((xs.filter p).take n).length, (((xs.filter p).take n).map gates).sum) := by
  rw [select_eq, totals_eq]

def isEven (x : Nat) : Bool := x % 2 == 0

example : select isEven 2 ([] : List Nat) = [] := rfl
example : select isEven 1 [1, 2, 4] = [2] := rfl
example : select isEven 0 [2] = [] := rfl
example : select isEven 3 [2, 4, 6] = [2, 4, 6] := rfl

/-- Limiting before filtering loses a match behind a skipped first element. -/
theorem take_first_is_wrong : ([1, 2].take 1).filter isEven ≠ select isEven 1 [1, 2] := by
  decide

end LoopPage
