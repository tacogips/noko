-- Proofs for the monotone invalidation epoch of `odin/memory` snapshots.
--   1. A step advances only the scope of its operation, by exactly one, and
--      only for a fresh invalidating commit that fits the checked maximum.
--   2. Rejected and replayed operations advance nothing.
--   3. For any finite sequence of fresh, rejected and replayed operations the
--      final epoch of a scope equals its initial epoch plus the count of fresh
--      invalidating commits of that scope, as long as the sum fits.
--   4. Epochs never decrease, a fresh commit strictly increases its own scope
--      and every other scope is preserved.
--   5. The signed 64 bit maximum is rejected without change.
-- Out of scope are SHA-256, SQLite durability, snapshot content and Odin
-- compilation. They are native obligations tested against real files.
-- This proves arithmetic and transition logic only. No holes and no new axioms.

namespace MemorySnapshot

/-- The checked signed 64 bit maximum. -/
def MAX : Nat := 9223372036854775807

inductive Out where
  | fresh
  | rejected
  | replayed
  deriving DecidableEq

structure Op where
  s : Nat
  o : Out

abbrev Ep := Nat → Nat

def set (e : Ep) (s v : Nat) : Ep := fun t => if t = s then v else e t

/-- Only a fresh invalidating commit below the maximum advances its scope. -/
def step (e : Ep) (op : Op) : Ep :=
  if op.o = Out.fresh ∧ e op.s < MAX then set e op.s (e op.s + 1) else e

def run : Ep → List Op → Ep
  | e, [] => e
  | e, op :: ops => run (step e op) ops

/-- Count of fresh invalidating commits of one scope. -/
def fresh (s : Nat) : List Op → Nat
  | [] => 0
  | op :: ops => (if op.s = s ∧ op.o = Out.fresh then 1 else 0) + fresh s ops

theorem step_other (e : Ep) (op : Op) (t : Nat) (h : t ≠ op.s) : step e op t = e t := by
  unfold step
  split
  · simp [set, h]
  · rfl

theorem step_fresh (e : Ep) (op : Op) (h1 : op.o = Out.fresh) (h2 : e op.s < MAX) :
    step e op op.s = e op.s + 1 := by
  unfold step
  simp [set, h1, h2]

theorem step_idle (e : Ep) (op : Op) (h : ¬ (op.o = Out.fresh ∧ e op.s < MAX)) :
    step e op = e := by
  unfold step
  split
  · next hc => exact absurd hc h
  · rfl

theorem rejected_keeps (e : Ep) (s : Nat) : step e ⟨s, Out.rejected⟩ = e := by
  apply step_idle
  intro h
  cases h.1

theorem replayed_keeps (e : Ep) (s : Nat) : step e ⟨s, Out.replayed⟩ = e := by
  apply step_idle
  intro h
  cases h.1

/-- The signed maximum is rejected without change. -/
theorem overflow_rejected (e : Ep) (op : Op) (h : e op.s = MAX) : step e op = e := by
  apply step_idle
  intro hh
  have := hh.2
  omega

/-- A fresh commit strictly increases its own scope. -/
theorem fresh_strict (e : Ep) (op : Op) (h1 : op.o = Out.fresh) (h2 : e op.s < MAX) :
    e op.s < step e op op.s := by
  rw [step_fresh e op h1 h2]
  omega

theorem step_mono (e : Ep) (op : Op) (t : Nat) : e t ≤ step e op t := by
  by_cases hs : t = op.s
  · by_cases hc : op.o = Out.fresh ∧ e op.s < MAX
    · rw [hs, step_fresh e op hc.1 hc.2]
      omega
    · simp [step_idle e op hc]
  · simp [step_other e op t hs]

theorem run_mono (ops : List Op) : ∀ (e : Ep) (t : Nat), e t ≤ run e ops t := by
  induction ops with
  | nil => intro e t; exact Nat.le_refl _
  | cons op ops ih =>
    intro e t
    exact Nat.le_trans (step_mono e op t) (ih (step e op) t)

/-- Operations on other scopes preserve a scope. -/
theorem run_foreign (ops : List Op) :
    ∀ (e : Ep) (t : Nat), (∀ op, op ∈ ops → op.s ≠ t) → run e ops t = e t := by
  induction ops with
  | nil => intro e t _; rfl
  | cons op ops ih =>
    intro e t h
    have h1 : t ≠ op.s := fun hh => h op (by simp) hh.symm
    have h2 : ∀ o, o ∈ ops → o.s ≠ t := fun o ho => h o (by simp [ho])
    show run (step e op) ops t = e t
    rw [ih (step e op) t h2, step_other e op t h1]

/-- The final epoch is the initial epoch plus the count of fresh commits. -/
theorem run_count (ops : List Op) :
    ∀ (e : Ep) (s : Nat), e s + fresh s ops ≤ MAX → run e ops s = e s + fresh s ops := by
  induction ops with
  | nil => intro e s _; rfl
  | cons op ops ih =>
    intro e s h
    have hfr : fresh s (op :: ops) = (if op.s = s ∧ op.o = Out.fresh then 1 else 0) + fresh s ops := rfl
    have hrun : run e (op :: ops) s = run (step e op) ops s := rfl
    rw [hfr] at h
    rw [hrun, hfr]
    by_cases hc : op.s = s ∧ op.o = Out.fresh
    · have e1 : (if op.s = s ∧ op.o = Out.fresh then 1 else 0) = 1 := by
        split <;> simp_all
      rw [e1] at h
      rw [e1]
      have hlt : e op.s < MAX := by
        rw [hc.1]
        omega
      have hstep : step e op s = e s + 1 := by
        have := step_fresh e op hc.2 hlt
        rw [hc.1] at this
        exact this
      have := ih (step e op) s (by rw [hstep]; omega)
      rw [this, hstep]
      omega
    · have e0 : (if op.s = s ∧ op.o = Out.fresh then 1 else 0) = 0 := by
        split <;> simp_all
      rw [e0] at h
      rw [e0]
      have hstep : step e op s = e s := by
        by_cases hs : op.s = s
        · have hnf : ¬ op.o = Out.fresh := fun h' => hc ⟨hs, h'⟩
          have hidle : step e op = e := step_idle e op (fun h' => hnf h'.1)
          rw [hidle]
        · exact step_other e op s (fun h' => hs h'.symm)
      have := ih (step e op) s (by rw [hstep]; omega)
      rw [this, hstep]
      omega

/-- A sequence with at least one fresh commit of the scope strictly increases it. -/
theorem run_strict (ops : List Op) (e : Ep) (s : Nat) (hfit : e s + fresh s ops ≤ MAX)
    (hpos : 0 < fresh s ops) : e s < run e ops s := by
  rw [run_count ops e s hfit]
  omega

#print axioms run_count
#print axioms run_mono
#print axioms run_foreign
#print axioms overflow_rejected

end MemorySnapshot
