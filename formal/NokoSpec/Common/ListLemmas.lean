import Lean

/-! Reusable list predicates and bounded fold facts. -/
namespace NokoSpec.Common.ListLemmas

variable {α β : Type}

def Sorted (le : α → α → Prop) (xs : List α) : Prop := xs.Pairwise le

def StrictlySorted (lt : α → α → Prop) (xs : List α) : Prop := xs.Pairwise lt

def dedup [BEq α] (xs : List α) : List α := xs.eraseDups

/-- A stable merge sort when `le` chooses the left item on equal keys. -/
def stableSortBy (le : α → α → Bool) (xs : List α) : List α := xs.mergeSort le

def Prefix (xs ys : List α) : Prop := xs.IsPrefix ys

def Suffix (xs ys : List α) : Prop := xs.IsSuffix ys

def boundedFold (step : β → α → β) (initial : β) (limit : Nat) (xs : List α) : β :=
  (xs.take limit).foldl step initial

theorem bounded_length (limit : Nat) (xs : List α) : (xs.take limit).length ≤ limit :=
  List.length_take_le limit xs

theorem fold_invariant (step : β → α → β) (p : β → Prop) (xs : List α)
    (initial : β) (h : p initial) (preserve : ∀ s x, p s → p (step s x)) :
    p (xs.foldl step initial) := by
  induction xs generalizing initial with
  | nil => exact h
  | cons x xs ih => exact ih (step initial x) (preserve initial x h)

theorem bounded_fold_invariant (step : β → α → β) (p : β → Prop)
    (xs : List α) (limit : Nat) (initial : β) (h : p initial)
    (preserve : ∀ s x, p s → p (step s x)) :
    p (boundedFold step initial limit xs) := by
  exact fold_invariant step p (xs.take limit) initial h preserve

theorem fold_append (step : β → α → β) (initial : β) (xs ys : List α) :
    (xs ++ ys).foldl step initial = ys.foldl step (xs.foldl step initial) := by
  exact List.foldl_append

theorem take_is_prefix (n : Nat) (xs : List α) : Prefix (xs.take n) xs := by
  exact ⟨xs.drop n, List.take_append_drop n xs⟩

theorem drop_is_suffix (n : Nat) (xs : List α) : Suffix (xs.drop n) xs := by
  exact ⟨xs.take n, List.take_append_drop n xs⟩

end NokoSpec.Common.ListLemmas
