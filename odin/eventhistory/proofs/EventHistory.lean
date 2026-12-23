/-
Comparisons of odin/eventhistory/policy. The definitions mirror the Odin
procedures: the bounded tail window of `window_push` and `window_newest`, the
reply ordering of `precedes` and the inclusive guard of `limit_ok`. Storage,
decoding and SQLite behaviour are native obligations and are not proved here.
-/
namespace EventHistory

/-- One record of the physical log, oldest first. A match enters the window and
a full window gives up its oldest entry. -/
def step {α : Type} (p : α → Bool) (cap : Nat) (window : List α) (record : α) : List α :=
  if p record then ((record :: window.reverse).take cap).reverse else window

def scan {α : Type} (p : α → Bool) (cap : Nat) (window records : List α) : List α :=
  records.foldl (step p cap) window

theorem step_length {α : Type} (p : α → Bool) (cap : Nat) (window : List α) (record : α)
    (bound : window.length ≤ cap) : (step p cap window record).length ≤ cap := by
  unfold step
  cases h : p record with
  | false => exact bound
  | true =>
    show (((record :: window.reverse).take cap).reverse).length ≤ cap
    rw [List.length_reverse, List.length_take]
    exact Nat.min_le_left _ _

theorem take_after_take {α : Type} (n : Nat) (a b : List α) :
    (a ++ b.take n).take n = (a ++ b).take n := by
  rw [List.take_append, List.take_append, List.take_take,
    Nat.min_eq_left (Nat.sub_le n a.length)]

theorem scan_reverse {α : Type} (p : α → Bool) (cap : Nat) (records : List α) :
    ∀ window : List α, window.length ≤ cap →
      (scan p cap window records).reverse =
        ((records.filter p).reverse ++ window.reverse).take cap := by
  induction records with
  | nil =>
    intro window bound
    have short : window.reverse.length ≤ cap := by
      rw [List.length_reverse]; exact bound
    exact (List.take_of_length_le short).symm
  | cons record rest ih =>
    intro window bound
    have unfolded : scan p cap window (record :: rest) =
        scan p cap (step p cap window record) rest := rfl
    rw [unfolded, ih _ (step_length p cap window record bound)]
    cases h : p record with
    | false =>
      have same : step p cap window record = window := by simp [step, h]
      rw [same, List.filter_cons_of_neg (p := p) (a := record) (by simp [h])]
    | true =>
      have pushed : (step p cap window record).reverse =
          (record :: window.reverse).take cap := by simp [step, h]
      rw [pushed, take_after_take, List.filter_cons_of_pos h, List.reverse_cons,
        List.append_assoc, List.singleton_append]

/-- The published rows are the last `cap` matches, newest first. -/
theorem window_selects {α : Type} (p : α → Bool) (cap : Nat) (records : List α) :
    (scan p cap [] records).reverse = (records.filter p).reverse.take cap := by
  have h := scan_reverse p cap records [] (Nat.zero_le cap)
  rw [List.reverse_nil, List.append_nil] at h
  exact h

def precedes (a b : Int × Int) : Bool :=
  decide (b.1 < a.1) || (decide (a.1 = b.1) && decide (b.2 < a.2))

theorem precedes_iff (a b : Int × Int) :
    precedes a b = true ↔ b.1 < a.1 ∨ (a.1 = b.1 ∧ b.2 < a.2) := by
  simp [precedes]

def limitOk (n : Nat) : Bool := decide (1 ≤ n) && decide (n ≤ 1000)

theorem limitOk_iff (n : Nat) : limitOk n = true ↔ 1 ≤ n ∧ n ≤ 1000 := by
  simp [limitOk]

example : (scan (fun n : Nat => n % 2 == 1) 2 [] [1, 2, 3, 4, 5]).reverse = [5, 3] := by decide
example : (scan (fun _ : Nat => true) 1 [] [1, 2, 3]).reverse = [3] := by decide
example : precedes (7, 2) (7, 1) = true := by decide
example : precedes (7, 1) (7, 2) = false := by decide
example : precedes (8, 1) (7, 9) = true := by decide
example : limitOk 0 = false ∧ limitOk 1 = true ∧ limitOk 1000 = true ∧ limitOk 1001 = false := by
  decide

end EventHistory
