/- The storage contract is exclusive durable consumption. A consumed ID
   remains consumed after lost reply, revocation or a later reconciliation.
   This proof counts send attempts, not remote effects or filesystem behavior. -/
namespace GoogleService

inductive Phase where
  | ready
  | consumed
  | finished
  deriving DecidableEq

structure Intent where
  phase : Phase
  sends : Nat

inductive Event where
  | acquire (durable : Bool)
  | dispatch (live : Bool)
  | recover

def step (s : Intent) : Event → Intent
  | .acquire durable =>
    if s.phase = .ready ∧ durable then {s with phase := .consumed} else s
  | .dispatch live =>
    if s.phase = .consumed then
      ⟨.finished, if live then s.sends + 1 else s.sends⟩
    else s
  | .recover => s

def Safe (s : Intent) : Prop :=
  s.sends ≤ 1 ∧ (s.phase ≠ .finished → s.sends = 0)

theorem step_safe (s : Intent) (e : Event) (h : Safe s) : Safe (step s e) := by
  obtain ⟨phase, sends⟩ := s
  cases e with
  | acquire durable => cases phase <;> cases durable <;> simp_all [Safe, step]
  | dispatch live => cases phase <;> cases live <;> simp_all [Safe, step]
  | recover => exact h

theorem all_safe (events : List Event) (s : Intent) (h : Safe s) :
    Safe (events.foldl step s) := by
  induction events generalizing s with
  | nil => exact h
  | cons event rest ih => exact ih _ (step_safe s event h)

theorem revoked_cannot_send (s : Intent) :
    (step s (.dispatch false)).sends = s.sends := by
  simp [step]
  split <;> rfl

theorem one_attempt_from_ready (events : List Event) :
    (events.foldl step ⟨.ready, 0⟩).sends ≤ 1 :=
  (all_safe events _ (by simp [Safe])).1

end GoogleService
