-- Aggregation over independent normalized histories of the fourteen providers.
namespace Settlement

abbrev Provider := Fin 14
abbrev Measure := Fin 6

inductive Filter where
  | invalid
  | all
  | only (p : Provider)

def admits : Filter → Provider → Bool
  | .invalid, _ => false
  | .all, _ => true
  | .only q, p => decide (q = p)

theorem all_admits_every (p : Provider) : admits .all p = true := rfl

theorem invalid_admits_none (p : Provider) : admits .invalid p = false := rfl

theorem only_admits_iff (q p : Provider) : admits (.only q) p = true ↔ q = p := by
  simp [admits]

structure Row where
  serial : Nat
  provider : Provider
  value : Measure → Option Nat

def amount : Option Nat → Nat
  | none => 0
  | some v => v

def presence : Option Nat → Nat
  | none => 0
  | some _ => 1

def intervals (f : Filter) : List Row → Nat
  | [] => 0
  | r :: rs => (if admits f r.provider then 1 else 0) + intervals f rs

def known (f : Filter) (m : Measure) : List Row → Nat
  | [] => 0
  | r :: rs => (if admits f r.provider then presence (r.value m) else 0) + known f m rs

def summed (f : Filter) (m : Measure) : List Row → Nat
  | [] => 0
  | r :: rs => (if admits f r.provider then amount (r.value m) else 0) + summed f m rs

def holds (l : List Row) (s : Nat) : Bool := l.any (fun r => r.serial == s)

def eligible (s : Nat) : Bool := decide (1 ≤ s ∧ s ≤ 256)

def fresh (l : List Row) (r : Row) : Bool := eligible r.serial && !holds l r.serial

def accept (l : List Row) (r : Row) : List Row := if fresh l r then r :: l else l

theorem accept_yes (l : List Row) (r : Row) (h : fresh l r = true) : accept l r = r :: l := by
  simp [accept, h]

-- A refusal preserves the history, so it preserves every sum and count.
theorem accept_no (l : List Row) (r : Row) (h : fresh l r = false) : accept l r = l := by
  simp [accept, h]

-- Each accepted distinct serial adds its present values and coverage once.
theorem accept_adds_once (f : Filter) (m : Measure) (l : List Row) (r : Row) (h : fresh l r = true) :
    summed f m (accept l r) = summed f m l + (if admits f r.provider then amount (r.value m) else 0) ∧
    known f m (accept l r) = known f m l + (if admits f r.provider then presence (r.value m) else 0) ∧
    intervals f (accept l r) = intervals f l + (if admits f r.provider then 1 else 0) := by
  rw [accept_yes l r h]
  exact ⟨Nat.add_comm _ _, Nat.add_comm _ _, Nat.add_comm _ _⟩

theorem redelivery (l : List Row) (r : Row) : accept (accept l r) r = accept l r := by
  cases h : fresh l r with
  | false =>
    rw [accept_no l r h]
    exact accept_no l r h
  | true =>
    rw [accept_yes l r h]
    exact accept_no (r :: l) r (by simp [fresh, holds])

inductive Reorder : List Row → List Row → Prop where
  | refl (l : List Row) : Reorder l l
  | swap (a b : Row) (l : List Row) : Reorder (a :: b :: l) (b :: a :: l)
  | cons (a : Row) {l k : List Row} : Reorder l k → Reorder (a :: l) (a :: k)
  | trans {l k j : List Row} : Reorder l k → Reorder k j → Reorder l j

theorem order_irrelevant (f : Filter) (m : Measure) {l k : List Row} (h : Reorder l k) :
    summed f m l = summed f m k ∧ known f m l = known f m k ∧ intervals f l = intervals f k := by
  induction h with
  | refl => exact ⟨rfl, rfl, rfl⟩
  | swap a b l =>
    simp only [summed, known, intervals]
    exact ⟨Nat.add_left_comm _ _ _, Nat.add_left_comm _ _ _, Nat.add_left_comm _ _ _⟩
  | cons a _ ih =>
    simp only [summed, known, intervals]
    rw [ih.1, ih.2.1, ih.2.2]
    exact ⟨rfl, rfl, rfl⟩
  | trans _ _ first second =>
    exact ⟨first.1.trans second.1, first.2.1.trans second.2.1, first.2.2.trans second.2.2⟩

theorem fresh_other (l : List Row) (x y : Row) (h : x.serial ≠ y.serial) : fresh (x :: l) y = fresh l y := by
  simp [fresh, holds, List.any_cons, beq_false_of_ne h]

-- Two distinct serials may arrive in either order.
theorem accept_commutes (l : List Row) (a b : Row) (h : a.serial ≠ b.serial) :
    Reorder (accept (accept l a) b) (accept (accept l b) a) := by
  cases pa : fresh l a <;> cases pb : fresh l b
  · rw [accept_no l a pa, accept_no l b pb, accept_no l a pa]
    exact .refl _
  · have h2 : fresh (b :: l) a = false := by
      rw [fresh_other l b a h.symm]
      exact pa
    rw [accept_no l a pa, accept_yes l b pb, accept_no (b :: l) a h2]
    exact .refl _
  · have h1 : fresh (a :: l) b = false := by
      rw [fresh_other l a b h]
      exact pb
    rw [accept_yes l a pa, accept_no l b pb, accept_no (a :: l) b h1, accept_yes l a pa]
    exact .refl _
  · have h1 : fresh (a :: l) b = true := by
      rw [fresh_other l a b h]
      exact pb
    have h2 : fresh (b :: l) a = true := by
      rw [fresh_other l b a h.symm]
      exact pa
    rw [accept_yes l a pa, accept_yes l b pb, accept_yes (a :: l) b h1, accept_yes (b :: l) a h2]
    exact .swap b a l

def complete (f : Filter) (m : Measure) (pending : Nat) (l : List Row) : Prop :=
  0 < intervals f l ∧ known f m l = intervals f l ∧ pending = 0

theorem complete_iff (f : Filter) (m : Measure) (pending : Nat) (l : List Row) :
    complete f m pending l ↔ 0 < intervals f l ∧ known f m l = intervals f l ∧ pending = 0 := Iff.rfl

theorem known_le (f : Filter) (m : Measure) (l : List Row) : known f m l ≤ intervals f l := by
  induction l with
  | nil => exact Nat.le_refl 0
  | cons r rs ih =>
    have one : presence (r.value m) ≤ 1 := by
      cases r.value m <;> simp [presence]
    cases h : admits f r.provider with
    | false =>
      simp [known, intervals, h]
      exact ih
    | true =>
      simp [known, intervals, h]
      omega

-- One admitted row without the measure makes it incomplete.
theorem missing_is_incomplete (f : Filter) (m : Measure) (p : Nat) (l : List Row) (r : Row)
    (h : admits f r.provider = true) (hv : r.value m = none) : ¬ complete f m p (r :: l) := by
  intro hc
  have hk := hc.2.1
  have le := known_le f m l
  simp [known, intervals, h, hv, presence] at hk
  omega

theorem sum_bounded (M : Nat) (vs : List Nat) (h : ∀ v, v ∈ vs → v ≤ M) :
    vs.foldr (· + ·) 0 ≤ vs.length * M := by
  induction vs with
  | nil => simp
  | cons x xs ih =>
    have hx := h x (by simp)
    have hr := ih (fun v hv => h v (List.mem_cons_of_mem _ hv))
    rw [List.foldr_cons, List.length_cons, Nat.add_mul, Nat.one_mul]
    omega

theorem width (vs : List Nat) (hn : vs.length ≤ 256 * (2 ^ 24 + 1)) (hv : ∀ v, v ∈ vs → v ≤ 2 ^ 64 - 1) :
    vs.foldr (· + ·) 0 < 2 ^ 97 :=
  Nat.lt_of_le_of_lt
    (Nat.le_trans (sum_bounded _ vs hv) (Nat.mul_le_mul hn (Nat.le_refl _)))
    (by decide)

end Settlement
