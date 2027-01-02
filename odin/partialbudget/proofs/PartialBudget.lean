-- Proof for the RC5 charge bound and retry rule of odin/partialbudget.
-- `retryAllowed` mirrors the production `retry_allowed` condition by condition.
-- The machine abstracts `apply` to phases, charges, calls and knowledge. It
-- makes no claim about clocks, storage or operating system durability.

namespace PartialBudget

structure Facts where
  stopped : Bool
  joined : Bool
  notApplied : Bool
  applied : Nat
  spent : Nat
  limit : Nat
  delay : Nat
  remaining : Nat

def retryAllowed (f : Facts) : Bool :=
  !f.stopped && f.joined && f.notApplied && (f.applied == 0) &&
  decide (f.spent < f.limit) && decide (f.delay < f.remaining)

theorem retry_needs (f : Facts) (h : retryAllowed f = true) :
    f.stopped = false ∧ f.joined = true ∧ f.notApplied = true ∧ f.applied = 0 ∧
      f.spent < f.limit ∧ f.delay < f.remaining := by
  simp [retryAllowed, and_assoc] at h
  exact h

theorem equality_refused (f : Facts) (h : f.delay = f.remaining) : retryAllowed f = false := by
  simp [retryAllowed, h]

-- The same vectors run against Odin in budget_test.odin.
example : retryAllowed ⟨false, true, true, 0, 1, 2, 3000, 3000⟩ = false := by decide
example : retryAllowed ⟨false, true, true, 0, 1, 2, 3000, 2999⟩ = false := by decide
example : retryAllowed ⟨false, true, true, 0, 1, 2, 3000, 3001⟩ = true := by decide
example : retryAllowed ⟨false, true, true, 0, 2, 2, 3000, 3001⟩ = false := by decide

inductive Phase where
  | queued
  | dispatched
  | closed
  deriving DecidableEq

structure S where
  phase : Phase
  spent : Nat
  limit : Nat
  calls : Nat
  unknown : Bool
  stopped : Bool

def start (limit : Nat) : S := ⟨.queued, 0, limit, 0, false, false⟩

inductive Ev where
  | dispatch
  | call
  | stop
  | settle (notApplied : Bool) (applied delay remaining : Nat) (joined : Bool)
  | reopen

def facts (s : S) (notApplied joined : Bool) (applied delay remaining : Nat) : Facts :=
  ⟨s.stopped, joined, notApplied, applied, s.spent, s.limit, delay, remaining⟩

-- A joined whole negative receipt or a joined complete success is known.
def known (notApplied joined : Bool) (applied : Nat) : Bool :=
  joined && ((notApplied && applied == 0) || (!notApplied && applied == 2))

def step (s : S) : Ev → S
  | .dispatch =>
    if s.phase = .queued ∧ s.spent < s.limit then
      { s with phase := .dispatched, spent := s.spent + 1 }
    else s
  | .call =>
    if s.phase = .dispatched ∧ s.calls < s.spent then { s with calls := s.calls + 1 } else s
  | .stop => { s with stopped := true, phase := if s.phase = .queued then .closed else s.phase }
  | .settle na ap d r j =>
    if s.phase = .dispatched then
      if retryAllowed (facts s na j ap d r) then { s with phase := .queued }
      else { s with phase := .closed, unknown := !(known na j ap) }
    else s
  | .reopen =>
    if s.phase = .dispatched then { s with phase := .closed, unknown := true } else s

def Inv (s : S) : Prop :=
  s.spent ≤ s.limit ∧ s.calls ≤ s.spent ∧
  (s.phase = .queued → s.spent < s.limit ∧ s.unknown = false) ∧
  (s.phase = .dispatched → s.unknown = false)

theorem start_inv (limit : Nat) (h : 0 < limit) : Inv (start limit) :=
  ⟨Nat.zero_le _, Nat.le_refl _, fun _ => ⟨h, rfl⟩, fun hq => by cases hq⟩

theorem step_inv (s : S) (e : Ev) (h : Inv s) : Inv (step s e) := by
  obtain ⟨ph, sp, li, ca, un, st⟩ := s
  obtain ⟨h1, h2, h3, h4⟩ := h
  cases e with
  | dispatch =>
    simp only [step]
    split
    · rename_i hc
      have hu := (h3 hc.1).2
      refine ⟨hc.2, Nat.le_succ_of_le h2, ?_, ?_⟩
      · intro hq; cases hq
      · intro _; exact hu
    · exact ⟨h1, h2, h3, h4⟩
  | call =>
    simp only [step]
    split
    · rename_i hc
      exact ⟨h1, hc.2, h3, h4⟩
    · exact ⟨h1, h2, h3, h4⟩
  | stop =>
    refine ⟨h1, h2, ?_, ?_⟩
    · intro hq
      simp only [step] at hq
      split at hq
      · cases hq
      · rename_i hn; exact absurd hq hn
    · intro hd
      simp only [step] at hd
      split at hd
      · cases hd
      · exact h4 hd
  | settle na ap d r j =>
    simp only [step]
    split
    · rename_i hd
      have hu := h4 hd
      split
      · rename_i hr
        have hn := retry_needs _ hr
        refine ⟨h1, h2, ?_, ?_⟩
        · intro _; exact ⟨hn.2.2.2.2.1, hu⟩
        · intro hq; cases hq
      · refine ⟨h1, h2, ?_, ?_⟩
        · intro hq; cases hq
        · intro hq; cases hq
    · exact ⟨h1, h2, h3, h4⟩
  | reopen =>
    simp only [step]
    split
    · refine ⟨h1, h2, ?_, ?_⟩
      · intro hq; cases hq
      · intro hq; cases hq
    · exact ⟨h1, h2, h3, h4⟩

theorem run_inv (es : List Ev) : ∀ s, Inv s → Inv (es.foldl step s) := by
  induction es with
  | nil => intro s h; exact h
  | cons e es ih => intro s h; exact ih _ (step_inv s e h)

-- Every reachable prefix, including stops and reopens, keeps the charge bound.
theorem charge_bound (limit : Nat) (h : 0 < limit) (es : List Ev) :
    (es.foldl step (start limit)).calls ≤ (es.foldl step (start limit)).spent ∧
    (es.foldl step (start limit)).spent ≤ (es.foldl step (start limit)).limit :=
  have hi := run_inv es _ (start_inv limit h)
  ⟨hi.2.1, hi.1⟩

theorem unknown_never_queued (limit : Nat) (h : 0 < limit) (es : List Ev)
    (hu : (es.foldl step (start limit)).unknown = true) :
    (es.foldl step (start limit)).phase ≠ .queued := by
  intro hq
  have hk := (run_inv es _ (start_inv limit h)).2.2.1 hq
  rw [hk.2] at hu
  cases hu

theorem closed_stays (s : S) (e : Ev) (h : s.phase = .closed) : (step s e).phase = .closed := by
  cases e <;> simp [step, h]

theorem reopen_fences (s : S) (h : s.phase = .dispatched) :
    (step s .reopen).phase = .closed ∧ (step s .reopen).unknown = true := by
  simp [step, h]

end PartialBudget
