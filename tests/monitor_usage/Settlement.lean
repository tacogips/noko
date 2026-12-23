set_option linter.unusedSimpArgs false

namespace MonitorUsage

-- The bound of the nanodollar subtotal, the largest u64.
def bound : Nat := 18446744073709551615

-- A finite list of launched attempt keys with an optional settled cost.
-- `none` is pending. `some none` is unreported. `some (some u)` is reported.
abbrev Ledger := List (Nat × Option (Option Nat))

def contrib : Option (Option Nat) → Nat
  | some (some u) => u
  | _ => 0

def total : Ledger → Nat
  | [] => 0
  | p :: r => contrib p.2 + total r

-- Settle the first row of a key. A settled row never changes. An addition
-- that would pass the bound changes nothing.
def settle (k : Nat) (c : Option Nat) (room : Nat) : Ledger → Ledger
  | [] => []
  | p :: r =>
    if p.1 = k then
      match p.2 with
      | none => if contrib (some c) ≤ room then (p.1, some c) :: r else p :: r
      | some _ => p :: r
    else p :: settle k c room r

def charge (k : Nat) (c : Option Nat) (l : Ledger) : Ledger :=
  settle k c (bound - total l) l

def pendingAt (k : Nat) : Ledger → Bool
  | [] => false
  | p :: r => if p.1 = k then p.2.isNone else pendingAt k r

theorem settle_total (k : Nat) (c : Option Nat) (room : Nat) (l : Ledger) :
    total (settle k c room l) = total l ∨
      (contrib (some c) ≤ room ∧ total (settle k c room l) = total l + contrib (some c)) := by
  induction l with
  | nil => exact Or.inl rfl
  | cons p r ih =>
    obtain ⟨key, value⟩ := p
    by_cases h : key = k
    · cases value with
      | none =>
        by_cases fit : contrib (some c) ≤ room
        · refine Or.inr ⟨fit, ?_⟩
          simp only [settle, h, fit, ite_true, total]
          have z : contrib (none : Option (Option Nat)) = 0 := rfl
          omega
        · exact Or.inl (by simp [settle, h, fit])
      | some v => exact Or.inl (by simp [settle, h])
    · cases ih with
      | inl same => exact Or.inl (by simp [settle, h, total, same])
      | inr more =>
        refine Or.inr ⟨more.1, ?_⟩
        simp only [settle, h, ite_false, total, more.2]
        omega

theorem charge_bounded (k : Nat) (c : Option Nat) (l : Ledger) (h : total l ≤ bound) :
    total (charge k c l) ≤ bound := by
  cases settle_total k c (bound - total l) l with
  | inl same => unfold charge; omega
  | inr more => unfold charge; omega

-- Every reachable ledger of any report sequence stays within the bound.
def run (ops : List (Nat × Option Nat)) (l : Ledger) : Ledger :=
  ops.foldl (fun acc op => charge op.1 op.2 acc) l

theorem run_bounded (ops : List (Nat × Option Nat)) (l : Ledger) (h : total l ≤ bound) :
    total (run ops l) ≤ bound := by
  induction ops generalizing l with
  | nil => exact h
  | cons op rest ih => exact ih (charge op.1 op.2 l) (charge_bounded op.1 op.2 l h)

-- A fresh fitting settlement adds exactly its known contribution once.
theorem fresh_adds_once (k : Nat) (c : Option Nat) (room : Nat) (l : Ledger)
    (fresh : pendingAt k l = true) (fit : contrib (some c) ≤ room) :
    total (settle k c room l) = total l + contrib (some c) := by
  induction l with
  | nil => simp [pendingAt] at fresh
  | cons p r ih =>
    obtain ⟨key, value⟩ := p
    by_cases h : key = k
    · cases value with
      | none =>
        simp only [settle, h, fit, ite_true, total]
        have z : contrib (none : Option (Option Nat)) = 0 := rfl
        omega
      | some v => simp [pendingAt, h] at fresh
    · have rest : pendingAt k r = true := by simpa [pendingAt, h] using fresh
      simp only [settle, h, ite_false, total, ih rest]
      omega

-- A duplicate or a conflicting report preserves every charge.
theorem settled_unchanged (k : Nat) (c : Option Nat) (room : Nat) (l : Ledger)
    (old : pendingAt k l = false) : settle k c room l = l := by
  induction l with
  | nil => rfl
  | cons p r ih =>
    obtain ⟨key, value⟩ := p
    by_cases h : key = k
    · cases value with
      | none => simp [pendingAt, h] at old
      | some v => simp [settle, h]
    · have rest : pendingAt k r = false := by simpa [pendingAt, h] using old
      simp [settle, h, ih rest]

-- An overflowing report preserves every charge.
theorem overflow_unchanged (k : Nat) (c : Option Nat) (room : Nat) (l : Ledger)
    (big : ¬ contrib (some c) ≤ room) : settle k c room l = l := by
  induction l with
  | nil => rfl
  | cons p r ih =>
    obtain ⟨key, value⟩ := p
    by_cases h : key = k
    · cases value with
      | none => simp [settle, h, big]
      | some v => simp [settle, h]
    · simp [settle, h, ih]

theorem room_irrelevant (k : Nat) (c : Option Nat) (x y : Nat) (l : Ledger)
    (hx : contrib (some c) ≤ x) (hy : contrib (some c) ≤ y) : settle k c x l = settle k c y l := by
  induction l with
  | nil => rfl
  | cons p r ih =>
    obtain ⟨key, value⟩ := p
    by_cases h : key = k
    · cases value <;> simp [settle, h, hx, hy]
    · simp [settle, h, ih]

theorem settle_commute (i j : Nat) (a b : Option Nat) (room : Nat) (l : Ledger) (ne : i ≠ j) :
    settle i a room (settle j b room l) = settle j b room (settle i a room l) := by
  induction l with
  | nil => rfl
  | cons p r ih =>
    obtain ⟨key, value⟩ := p
    have ne' : j ≠ i := Ne.symm ne
    by_cases hi : key = i
    · subst hi
      by_cases fit : contrib (some a) ≤ room <;> cases value <;> simp [settle, ne, ne', fit]
    · by_cases hj : key = j
      · subst hj
        by_cases fit : contrib (some b) ≤ room <;> cases value <;> simp [settle, ne, ne', fit]
      · simp [settle, hi, hj, ih]

-- Distinct inserts commute when both fit under the bound.
theorem distinct_commute (i j : Nat) (a b : Option Nat) (l : Ledger) (ne : i ≠ j)
    (fit : total l + contrib (some a) + contrib (some b) ≤ bound) :
    charge i a (charge j b l) = charge j b (charge i a l) := by
  have ha : contrib (some a) ≤ bound - total l := by omega
  have hb : contrib (some b) ≤ bound - total l := by omega
  have ta : total (charge i a l) ≤ total l + contrib (some a) := by
    unfold charge
    cases settle_total i a (bound - total l) l with
    | inl same => omega
    | inr more => omega
  have tb : total (charge j b l) ≤ total l + contrib (some b) := by
    unfold charge
    cases settle_total j b (bound - total l) l with
    | inl same => omega
    | inr more => omega
  have ea : contrib (some a) ≤ bound - total (charge j b l) := by omega
  have eb : contrib (some b) ≤ bound - total (charge i a l) := by omega
  calc charge i a (charge j b l)
      = settle i a (bound - total l) (charge j b l) := room_irrelevant i a _ _ _ ea ha
    _ = settle j b (bound - total l) (charge i a l) := settle_commute i j a b _ l ne
    _ = charge j b (charge i a l) := room_irrelevant j b _ _ _ hb eb

end MonitorUsage
