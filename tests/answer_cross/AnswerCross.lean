-- RC2 cross-channel answer consumption and join recovery.
--
-- One fixed park of one store and run. Induction over guarded history
-- prefixes. Either channel may answer, redisplay, lose its owner and reopen.
-- Proves for every finite history
--   * joins <= completions <= claims <= consumes <= 1 and starts <= claims,
--   * a consumed Boolean never changes,
--   * the completed sibling output never changes,
--   * an ambiguous reopen admits no new claim, start or join.
--
-- Assumes serialized durable append and faithful keys. Native process tests
-- establish both. Out of scope are Odin compilation, storage and hashing.
-- No admits and no new axioms.

namespace AnswerCross

inductive Channel where
  | cli
  | service
  deriving DecidableEq, Repr

structure S where
  answer : Option Bool
  consumes : Nat
  claims : Nat
  starts : Nat
  completions : Nat
  joins : Nat
  attempt : Nat
  sibling : Nat
  ambiguous : Bool
  deriving DecidableEq, Repr

def init (sibling : Nat) : S := ⟨none, 0, 0, 0, 0, 0, 3, sibling, false⟩

inductive Act where
  | redisplay (ch : Channel)
  | answer (ch : Channel) (value : Bool) (current : Bool)
  | dispatch
  | start
  | complete
  | join
  -- Owner loss followed by a verified reopen from one channel.
  | reopen (ch : Channel)
  deriving DecidableEq, Repr

def step (s : S) : Act → S
  | .redisplay _ => s
  | .answer _ v current =>
    if current = true ∧ s.consumes = 0 ∧ s.ambiguous = false then
      { s with answer := some v, consumes := 1 }
    else s
  | .dispatch =>
    if s.consumes = 1 ∧ s.claims = 0 ∧ s.ambiguous = false then { s with claims := 1 } else s
  | .start =>
    if s.claims = 1 ∧ s.starts = 0 ∧ s.ambiguous = false then { s with starts := 1 } else s
  | .complete =>
    if s.starts = 1 ∧ s.completions = 0 ∧ s.ambiguous = false then { s with completions := 1 } else s
  | .join =>
    if s.completions = 1 ∧ s.joins = 0 ∧ s.ambiguous = false then { s with joins := 1 } else s
  | .reopen _ =>
    if s.claims = 1 ∧ s.completions = 0 then { s with ambiguous := true }
    else if s.claims = 0 then { s with attempt := if s.consumes = 1 then s.attempt + 1 else s.attempt }
    else s

def run (s : S) : List Act → S
  | [] => s
  | a :: t => run (step s a) t

def Inv (s : S) : Prop :=
  s.joins ≤ s.completions ∧ s.completions ≤ s.starts ∧ s.starts ≤ s.claims ∧
  s.claims ≤ s.consumes ∧ s.consumes ≤ 1 ∧ (s.consumes = 0 ↔ s.answer = none)

theorem init_inv (n : Nat) : Inv (init n) := by
  simp [Inv, init]

theorem step_inv (s : S) (a : Act) (h : Inv s) : Inv (step s a) := by
  cases a with
  | redisplay _ => exact h
  | answer _ v _ =>
    simp only [step]
    split
    · simp only [Inv] at h ⊢
      refine ⟨by omega, by omega, by omega, by omega, by omega, by simp⟩
    · exact h
  | dispatch =>
    simp only [step]
    split
    · simp only [Inv] at h ⊢
      exact ⟨by omega, by omega, by omega, by omega, by omega, h.2.2.2.2.2⟩
    · exact h
  | start =>
    simp only [step]
    split
    · simp only [Inv] at h ⊢
      exact ⟨by omega, by omega, by omega, by omega, by omega, h.2.2.2.2.2⟩
    · exact h
  | complete =>
    simp only [step]
    split
    · simp only [Inv] at h ⊢
      exact ⟨by omega, by omega, by omega, by omega, by omega, h.2.2.2.2.2⟩
    · exact h
  | join =>
    simp only [step]
    split
    · simp only [Inv] at h ⊢
      exact ⟨by omega, by omega, by omega, by omega, by omega, h.2.2.2.2.2⟩
    · exact h
  | reopen _ =>
    simp only [step]
    split
    · exact h
    · split
      · exact h
      · exact h

theorem run_inv (t : List Act) : ∀ s, Inv s → Inv (run s t) := by
  induction t with
  | nil => intro s h; exact h
  | cons a t ih => intro s h; exact ih _ (step_inv s a h)

theorem counts (n : Nat) (t : List Act) :
    (run (init n) t).joins ≤ (run (init n) t).completions ∧
    (run (init n) t).completions ≤ (run (init n) t).claims ∧
    (run (init n) t).claims ≤ (run (init n) t).consumes ∧
    (run (init n) t).consumes ≤ 1 ∧
    (run (init n) t).starts ≤ (run (init n) t).claims := by
  have h := run_inv t (init n) (init_inv n)
  simp only [Inv] at h
  omega

theorem step_consumed (s : S) (a : Act) (v : Bool) (h : Inv s) (ha : s.answer = some v) :
    (step s a).answer = some v := by
  have used : s.consumes ≠ 0 := by
    intro zero
    simp only [Inv] at h
    have gone := h.2.2.2.2.2.mp zero
    rw [ha] at gone
    cases gone
  cases a with
  | answer _ _ _ =>
    simp only [step]
    split
    · rename_i g
      exact absurd g.2.1 used
    · exact ha
  | redisplay _ => exact ha
  | dispatch => simp only [step]; split <;> exact ha
  | start => simp only [step]; split <;> exact ha
  | complete => simp only [step]; split <;> exact ha
  | join => simp only [step]; split <;> exact ha
  | reopen _ => simp only [step]; split <;> (try split) <;> exact ha

theorem consumed_is_immutable (t : List Act) :
    ∀ s v, Inv s → s.answer = some v → (run s t).answer = some v := by
  induction t with
  | nil => intro s v _ ha; exact ha
  | cons a t ih => intro s v h ha; exact ih _ v (step_inv s a h) (step_consumed s a v h ha)

theorem step_sibling (s : S) (a : Act) : (step s a).sibling = s.sibling := by
  cases a <;> simp only [step] <;> (try split) <;> (try split) <;> rfl

theorem sibling_preserved (t : List Act) : ∀ s, (run s t).sibling = s.sibling := by
  induction t with
  | nil => intro s; rfl
  | cons a t ih => intro s; exact (ih (step s a)).trans (step_sibling s a)

theorem ambiguous_is_final (s : S) (a : Act) (h : s.ambiguous = true) :
    (step s a).ambiguous = true ∧ (step s a).claims = s.claims ∧
    (step s a).starts = s.starts ∧ (step s a).joins = s.joins ∧
    (step s a).attempt = s.attempt ∨ (∃ ch, a = .reopen ch ∧ s.claims = 0) := by
  cases a with
  | redisplay _ => exact Or.inl ⟨h, rfl, rfl, rfl, rfl⟩
  | answer _ _ _ => left; simp [step, h]
  | dispatch => left; simp [step, h]
  | start => left; simp [step, h]
  | complete => left; simp [step, h]
  | join => left; simp [step, h]
  | reopen ch =>
    by_cases zero : s.claims = 0
    · exact Or.inr ⟨ch, rfl, zero⟩
    · left
      simp only [step]
      split
      · exact ⟨rfl, rfl, rfl, rfl, rfl⟩
      · exact ⟨h, rfl, rfl, rfl, rfl⟩

-- Concrete successful histories for both values across both channels.
example : run (init 7) [.redisplay .service, .answer .cli true true, .answer .service true true,
    .dispatch, .start, .complete, .join] = ⟨some true, 1, 1, 1, 1, 1, 3, 7, false⟩ := by decide

example : run (init 7) [.redisplay .cli, .answer .service false true, .reopen .cli,
    .answer .cli true true, .dispatch, .start, .complete, .join]
    = ⟨some false, 1, 1, 1, 1, 1, 4, 7, false⟩ := by decide

-- A second consume is rejected and a stale submission consumes nothing.
example : step (run (init 7) [.answer .cli true true]) (.answer .service false true)
    = run (init 7) [.answer .cli true true] := by decide

example : run (init 7) [.answer .cli true false] = init 7 := by decide

-- Loss after a claim or after a start never dispatches again.
example : run (init 7) [.answer .cli true true, .dispatch, .reopen .service, .dispatch, .start, .join]
    = ⟨some true, 1, 1, 0, 0, 0, 3, 7, true⟩ := by decide

example : run (init 7) [.answer .service true true, .dispatch, .start, .reopen .cli, .complete, .join]
    = ⟨some true, 1, 1, 1, 0, 0, 3, 7, true⟩ := by decide

end AnswerCross
