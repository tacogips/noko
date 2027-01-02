set_option linter.unusedSimpArgs false

namespace WorkflowUsage

-- One additive field of the accepted rows. `none` is a missing value and
-- `some v` is a reported value, which may be an explicit zero. The fold returns
-- the sum of reported values and the number of rows that reported one.
def fold : List (Option Nat) → Nat × Nat
  | [] => (0, 0)
  | none :: r => fold r
  | some v :: r => ((fold r).1 + v, (fold r).2 + 1)

def contrib : Option Nat → Nat
  | none => 0
  | some v => v

def known : Option Nat → Nat
  | none => 0
  | some _ => 1

theorem fold_cons (x : Option Nat) (r : List (Option Nat)) :
    fold (x :: r) = ((fold r).1 + contrib x, (fold r).2 + known x) := by
  cases x <;> rfl

-- A known count is one exactly when the value is present.
theorem known_iff_present (x : Option Nat) : known x = 1 ↔ x.isSome = true := by
  cases x <;> simp [known]

theorem missing_adds_nothing (r : List (Option Nat)) : fold (none :: r) = fold r := rfl

-- An explicit zero adds one known count and no value.
theorem zero_is_known (r : List (Option Nat)) :
    fold (some 0 :: r) = ((fold r).1, (fold r).2 + 1) := rfl

-- The keyed ledger of accepted attempts. A serial is accepted at most once.
abbrev Ledger := List (Nat × Option Nat)

def vals (l : Ledger) : List (Option Nat) := l.map Prod.snd

def has (l : Ledger) (s : Nat) : Bool := l.any (fun p => p.1 == s)

def accept (l : Ledger) (s : Nat) (x : Option Nat) : Ledger :=
  if has l s then l else (s, x) :: l

-- Replay of an accepted serial, or a rejected conflicting reuse, preserves the fold.
theorem accept_replay (l : Ledger) (s : Nat) (x : Option Nat) (h : has l s = true) :
    fold (vals (accept l s x)) = fold (vals l) := by
  simp [accept, h]

-- Inserting a fresh accepted serial adds exactly one contribution and one
-- known count iff the value is present.
theorem accept_fresh (l : Ledger) (s : Nat) (x : Option Nat) (h : has l s = false) :
    fold (vals (accept l s x)) = ((fold (vals l)).1 + contrib x, (fold (vals l)).2 + known x) := by
  have e : accept l s x = (s, x) :: l := by simp [accept, h]
  rw [e]
  exact fold_cons x (vals l)

theorem accept_fresh_known_iff (l : Ledger) (s : Nat) (x : Option Nat) (h : has l s = false) :
    (fold (vals (accept l s x))).2 = (fold (vals l)).2 + 1 ↔ x.isSome = true := by
  rw [accept_fresh l s x h]
  have k := known_iff_present x
  cases x <;> simp [known]

-- Distinct inserts commute, so completion order never changes the totals.
theorem insert_commutes (x y : Option Nat) (r : List (Option Nat)) :
    fold (x :: y :: r) = fold (y :: x :: r) := by
  simp only [fold_cons, Prod.mk.injEq]
  constructor <;> omega

-- Every sum of accepted rows is bounded by the row count times the bound.
theorem sum_bounded (M : Nat) (rows : List (Option Nat))
    (h : ∀ x, x ∈ rows → ∀ v, x = some v → v ≤ M) :
    (fold rows).1 ≤ rows.length * M := by
  induction rows with
  | nil => simp [fold]
  | cons x r ih =>
    have hr := ih (fun y hy v hv => h y (List.mem_cons_of_mem _ hy) v hv)
    have e : (r.length + 1) * M = r.length * M + M := by rw [Nat.add_mul, Nat.one_mul]
    rw [List.length_cons, e]
    cases x with
    | none =>
      exact Nat.le_trans hr (Nat.le_add_right _ _)
    | some v =>
      have hv := h (some v) (List.mem_cons_self ..) v rfl
      show (fold r).1 + v ≤ r.length * M + M
      exact Nat.add_le_add hr hv

-- At most 256 serials of u64 values fit in a u128.
theorem bound_fits : 256 * (2 ^ 64 - 1) < 2 ^ 128 := by decide

theorem fits_u128 (rows : List (Option Nat)) (hlen : rows.length ≤ 256)
    (h : ∀ x, x ∈ rows → ∀ v, x = some v → v ≤ 2 ^ 64 - 1) :
    (fold rows).1 < 2 ^ 128 := by
  have a := sum_bounded (2 ^ 64 - 1) rows h
  have b : rows.length * (2 ^ 64 - 1) ≤ 256 * (2 ^ 64 - 1) := Nat.mul_le_mul_right _ hlen
  exact Nat.lt_of_le_of_lt (Nat.le_trans a b) bound_fits

-- Two maximum u64 inputs sum exactly.
theorem two_max_inputs :
    (fold [some (2 ^ 64 - 1), some (2 ^ 64 - 1)]).1 = 36893488147419103230 := by decide

end WorkflowUsage
