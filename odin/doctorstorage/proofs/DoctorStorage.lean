-- Formal contract for the pure decisions of odin/doctorstorage.
--
-- Proved here with core Lean only and no added axioms:
--   * a visit is admitted iff the depth is at most 64 and visits remain, and
--     an admitted visit charges exactly one;
--   * checked addition succeeds iff the sum fits the bound;
--   * the ranking comparison (bytes descending, then path components, then
--     encounter ordinal) is irreflexive, transitive and total on distinct
--     ordinals;
--   * ranking keeps the sum of all rows, the total does not depend on top, and
--     the visible prefix has at most `top` and at most `count` rows.
-- Filesystem identity, native integer widths and decoding stay native
-- obligations covered by the Odin and process tests.

namespace DoctorStorage

def charge (depth remaining : Nat) : Option Nat :=
  if depth ≤ 64 ∧ 0 < remaining then some (remaining - 1) else none

theorem charge_admits (d r : Nat) : (charge d r).isSome = true ↔ d ≤ 64 ∧ 0 < r := by
  unfold charge
  split
  · rename_i h
    constructor
    · intro _
      exact h
    · intro _
      rfl
  · rename_i h
    constructor
    · intro k
      exact absurd k Bool.false_ne_true
    · intro k
      exact absurd k h

theorem charge_one (d r l : Nat) (h : charge d r = some l) : l + 1 = r := by
  unfold charge at h
  split at h
  · injection h with h
    omega
  · contradiction

example : charge 64 1 = some 0 := by decide
example : charge 65 1 = none := by decide
example : charge 0 0 = none := by decide

def addBytes (bound total more : Nat) : Option Nat :=
  if total + more ≤ bound then some (total + more) else none

theorem addBytes_exact (bound total more s : Nat) (h : addBytes bound total more = some s) :
    s = total + more ∧ s ≤ bound := by
  unfold addBytes at h
  split at h
  · injection h with h
    omega
  · contradiction

theorem addBytes_refuses (bound total more : Nat) (h : bound < total + more) :
    addBytes bound total more = none := by
  unfold addBytes
  split
  · omega
  · rfl

example : addBytes 10 9 1 = some 10 := by decide
example : addBytes 10 10 1 = none := by decide

-- A path is its ordered component ranks. A proper prefix sorts first.
def pathLt : List Nat → List Nat → Bool
  | [], [] => false
  | [], _ :: _ => true
  | _ :: _, [] => false
  | a :: as, b :: bs => decide (a < b) || (a == b && pathLt as bs)

theorem pathLt_irrefl (a : List Nat) : pathLt a a = false := by
  induction a with
  | nil => rfl
  | cons x xs ih => simp [pathLt, ih]

theorem pathLt_trans (a b c : List Nat) (h₁ : pathLt a b = true) (h₂ : pathLt b c = true) :
    pathLt a c = true := by
  induction a generalizing b c with
  | nil =>
    cases b with
    | nil => simp [pathLt] at h₁
    | cons y ys =>
      cases c with
      | nil => simp [pathLt] at h₂
      | cons z zs => rfl
  | cons x xs ih =>
    cases b with
    | nil => simp [pathLt] at h₁
    | cons y ys =>
      cases c with
      | nil => simp [pathLt] at h₂
      | cons z zs =>
        simp [pathLt] at h₁ h₂ ⊢
        cases h₁ with
        | inl p =>
          cases h₂ with
          | inl q => exact Or.inl (by omega)
          | inr q => exact Or.inl (by omega)
        | inr p =>
          cases h₂ with
          | inl q => exact Or.inl (by omega)
          | inr q => exact Or.inr ⟨by omega, ih ys zs p.2 q.2⟩

theorem pathLt_total (a b : List Nat) (h : a ≠ b) : pathLt a b = true ∨ pathLt b a = true := by
  induction a generalizing b with
  | nil =>
    cases b with
    | nil => exact absurd rfl h
    | cons y ys => exact Or.inl rfl
  | cons x xs ih =>
    cases b with
    | nil => exact Or.inr rfl
    | cons y ys =>
      simp [pathLt]
      by_cases hxy : x = y
      · subst hxy
        have hne : xs ≠ ys := fun e => h (by rw [e])
        cases ih ys hne with
        | inl p => exact Or.inl (Or.inr ⟨rfl, p⟩)
        | inr p => exact Or.inr (Or.inr ⟨rfl, p⟩)
      · have : x < y ∨ y < x := by omega
        cases this with
        | inl p => exact Or.inl (Or.inl p)
        | inr p => exact Or.inr (Or.inl p)

structure Row where
  bytes : Nat
  path : List Nat
  ordinal : Nat
  deriving DecidableEq, Repr

def Before (a b : Row) : Prop :=
  b.bytes < a.bytes ∨
    (a.bytes = b.bytes ∧ (pathLt a.path b.path = true ∨ (a.path = b.path ∧ a.ordinal < b.ordinal)))

instance (a b : Row) : Decidable (Before a b) := by
  unfold Before
  infer_instance

theorem before_irrefl (a : Row) : ¬ Before a a := by
  intro h
  unfold Before at h
  rw [pathLt_irrefl] at h
  cases h with
  | inl p => omega
  | inr p =>
    cases p.2 with
    | inl q => contradiction
    | inr q => omega

theorem before_trans (a b c : Row) (h₁ : Before a b) (h₂ : Before b c) : Before a c := by
  unfold Before at *
  cases h₁ with
  | inl p =>
    cases h₂ with
    | inl q => exact Or.inl (by omega)
    | inr q => exact Or.inl (by omega)
  | inr p =>
    cases h₂ with
    | inl q => exact Or.inl (by omega)
    | inr q =>
      refine Or.inr ⟨by omega, ?_⟩
      cases p.2 with
      | inl x =>
        cases q.2 with
        | inl y => exact Or.inl (pathLt_trans _ _ _ x y)
        | inr y => exact Or.inl (by rw [← y.1]; exact x)
      | inr x =>
        cases q.2 with
        | inl y => exact Or.inl (by rw [x.1]; exact y)
        | inr y => exact Or.inr ⟨x.1.trans y.1, by omega⟩

theorem before_total (a b : Row) (h : a.ordinal ≠ b.ordinal) : Before a b ∨ Before b a := by
  unfold Before
  by_cases hb : a.bytes = b.bytes
  · by_cases hp : a.path = b.path
    · have : a.ordinal < b.ordinal ∨ b.ordinal < a.ordinal := by omega
      cases this with
      | inl p => exact Or.inl (Or.inr ⟨hb, Or.inr ⟨hp, p⟩⟩)
      | inr p => exact Or.inr (Or.inr ⟨hb.symm, Or.inr ⟨hp.symm, p⟩⟩)
    · cases pathLt_total _ _ hp with
      | inl p => exact Or.inl (Or.inr ⟨hb, Or.inl p⟩)
      | inr p => exact Or.inr (Or.inr ⟨hb.symm, Or.inl p⟩)
  · have : a.bytes < b.bytes ∨ b.bytes < a.bytes := by omega
    cases this with
    | inl p => exact Or.inr (Or.inl p)
    | inr p => exact Or.inl (Or.inl p)

def insertRow (x : Row) : List Row → List Row
  | [] => [x]
  | y :: ys => if Before x y then x :: y :: ys else y :: insertRow x ys

def rankRows : List Row → List Row
  | [] => []
  | x :: xs => insertRow x (rankRows xs)

def total : List Row → Nat
  | [] => 0
  | x :: xs => x.bytes + total xs

theorem total_insert (x : Row) (l : List Row) : total (insertRow x l) = x.bytes + total l := by
  induction l with
  | nil => rfl
  | cons y ys ih =>
    unfold insertRow
    split
    · rfl
    · simp only [total, ih]
      omega

theorem total_rank (l : List Row) : total (rankRows l) = total l := by
  induction l with
  | nil => rfl
  | cons x xs ih => simp only [rankRows, total_insert, total, ih]

-- The report sums every row and only then takes a prefix.
def report (top : Nat) (l : List Row) : Nat × List Row :=
  (total (rankRows l), (rankRows l).take top)

theorem report_total_independent (a b : Nat) (l : List Row) : (report a l).1 = (report b l).1 := rfl

theorem report_total_all (top : Nat) (l : List Row) : (report top l).1 = total l := total_rank l

theorem report_zero (l : List Row) : report 0 l = (total l, []) := by
  simp [report, total_rank]

theorem report_bounded (top : Nat) (l : List Row) :
    (report top l).2.length ≤ top ∧ (report top l).2.length ≤ (rankRows l).length := by
  refine ⟨?_, ?_⟩ <;> simp only [report, List.length_take] <;> omega

example : report 1 [⟨3, [1], 0⟩, ⟨20, [2], 1⟩] = (23, [⟨20, [2], 1⟩]) := by decide
example : report 2 [⟨5, [2], 0⟩, ⟨5, [1], 1⟩] = (10, [⟨5, [1], 1⟩, ⟨5, [2], 0⟩]) := by decide

end DoctorStorage
