-- Formal contract for the pure decisions of odin/storagecompact.
--
-- Proved here with core Lean only and no added axioms:
--   * an admitted estimate is exactly free pages times page size, is bounded by
--     the observed bytes and its product fits u64;
--   * every issued vacuum implies explicit apply, unchanged evidence and either
--     retained exclusive admission or explicit live permission;
--   * without apply nothing is ever issued;
--   * a terminal refusal prevents any further change.
-- Native observations, the SQLite ABI and lock retention stay obligations of
-- the native and process tests.

namespace StorageCompact

def U32 : Nat := 4294967295

def pageSizeOk (size : Nat) : Bool :=
  size == 512 || size == 1024 || size == 2048 || size == 4096 ||
  size == 8192 || size == 16384 || size == 32768 || size == 65536

def Admissible (bytes pages free size : Nat) : Prop :=
  0 < pages ∧ pages ≤ U32 ∧ free ≤ pages ∧ pageSizeOk size = true ∧ pages * size = bytes

instance (bytes pages free size : Nat) : Decidable (Admissible bytes pages free size) := by
  unfold Admissible
  infer_instance

def estimate (bytes pages free size : Nat) : Option Nat :=
  if Admissible bytes pages free size then some (free * size) else none

theorem estimate_exact (bytes pages free size r : Nat) (h : estimate bytes pages free size = some r) :
    r = free * size ∧ r ≤ bytes ∧ bytes = pages * size := by
  unfold estimate at h
  split at h
  · rename_i a
    injection h with h
    refine ⟨h.symm, ?_, a.2.2.2.2.symm⟩
    rw [← h, ← a.2.2.2.2]
    exact Nat.mul_le_mul_right size a.2.2.1
  · contradiction

theorem estimate_zero_free (bytes pages size : Nat) (h : Admissible bytes pages 0 size) :
    estimate bytes pages 0 size = some 0 := by
  unfold estimate
  split
  · simp
  · rename_i n
    exact absurd h n

theorem product_fits (pages size : Nat) (hp : pages ≤ U32) (hs : size ≤ 65536) :
    pages * size < 18446744073709551616 := by
  unfold U32 at hp
  have := Nat.mul_le_mul hp hs
  omega

example : estimate 512 1 1 512 = some 512 := by decide
example : estimate 65536 1 0 65536 = some 0 := by decide
example : estimate 513 1 0 513 = none := by decide
example : estimate 512 1 2 512 = none := by decide
example : estimate 0 0 0 512 = none := by decide
example : estimate 2199023255552 4294967296 0 512 = none := by decide

inductive Lock where
  | unheld | exclusive | busy
  deriving DecidableEq

inductive Phase where
  | measuring | ready | issuing | done | failed
  deriving DecidableEq

structure State where
  apply : Bool
  live : Bool
  phase : Phase
  measured : Nat
  issued : Nat
  completed : Nat

inductive Event where
  | measure (ok : Bool)
  | sealPlan
  | issue (unchanged : Bool) (lock : Lock)
  | complete (same : Bool)
  | fail

def admitted (s : State) (unchanged : Bool) (lock : Lock) : Bool :=
  s.apply && decide (s.phase = .ready) && unchanged && (s.live || decide (lock = .exclusive))

def step (s : State) : Event → State
  | .measure ok =>
    if s.phase = .measuring then
      if ok then { s with measured := s.measured + 1 } else { s with phase := .failed }
    else s
  | .sealPlan =>
    if s.phase = .measuring then
      { s with phase := if s.apply && decide (0 < s.measured) then .ready else .done }
    else s
  | .issue unchanged lock =>
    if admitted s unchanged lock then { s with phase := .issuing, issued := s.issued + 1 }
    else if s.apply = true ∧ s.phase = .ready then { s with phase := .failed }
    else s
  | .complete same =>
    if s.phase = .issuing then
      if same then
        { s with completed := s.completed + 1,
                 phase := if s.completed + 1 = s.measured then .done else .ready }
      else { s with phase := .failed }
    else s
  | .fail => if s.phase = .failed ∨ s.phase = .done then s else { s with phase := .failed }

def exec (s : State) : List Event → State
  | [] => s
  | e :: es => exec (step s e) es

theorem issue_requires (s : State) (e : Event) (h : (step s e).issued ≠ s.issued) :
    ∃ unchanged lock, e = .issue unchanged lock ∧ s.apply = true ∧ s.phase = .ready ∧
      unchanged = true ∧ (s.live = true ∨ lock = .exclusive) := by
  cases e with
  | measure ok =>
    simp only [step] at h
    repeat' split at h
    all_goals exact absurd rfl h
  | sealPlan =>
    simp only [step] at h
    repeat' split at h
    all_goals exact absurd rfl h
  | issue unchanged lock =>
    by_cases a : admitted s unchanged lock = true
    · refine ⟨unchanged, lock, rfl, ?_⟩
      simp only [admitted, Bool.and_eq_true, Bool.or_eq_true, decide_eq_true_eq] at a
      exact ⟨a.1.1.1, a.1.1.2, a.1.2, a.2⟩
    · exfalso
      apply h
      simp only [step]
      split
      · contradiction
      · split <;> rfl
  | complete same =>
    simp only [step] at h
    repeat' split at h
    all_goals exact absurd rfl h
  | fail =>
    simp only [step] at h
    repeat' split at h
    all_goals exact absurd rfl h

theorem step_apply (s : State) (e : Event) : (step s e).apply = s.apply := by
  cases e <;> simp only [step] <;> (repeat' split) <;> rfl

theorem exec_without_apply (es : List Event) (s : State) (h : s.apply = false) :
    (exec s es).issued = s.issued := by
  induction es generalizing s with
  | nil => rfl
  | cons e es ih =>
    have keep : (step s e).issued = s.issued := by
      apply Classical.byContradiction
      intro n
      obtain ⟨_, _, _, a, _⟩ := issue_requires s e n
      rw [h] at a
      contradiction
    have still : (step s e).apply = false := by
      rw [step_apply]
      exact h
    simp only [exec]
    rw [ih _ still, keep]

theorem step_failed (s : State) (e : Event) (h : s.phase = .failed) : step s e = s := by
  cases e <;> simp [step, admitted, h]

theorem exec_failed (es : List Event) (s : State) (h : s.phase = .failed) : exec s es = s := by
  induction es with
  | nil => rfl
  | cons e es ih =>
    simp only [exec, step_failed s e h]
    exact ih

end StorageCompact
