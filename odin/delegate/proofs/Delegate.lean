/-! Contract of `odin/delegate`: the drone state table, the result of a turn and
the answer cut. Mirrors `delegate.odin`; unit tests tie the two together. -/

namespace Delegate

inductive State where
  | queued | starting | running | completed | truncated | failedError | cancelled | unknown
  deriving DecidableEq, Repr

inductive Event where
  | claim | withdraw | firstEvent | settle | ownerLost
  deriving DecidableEq, Repr

open State Event

def terminal : State → Bool
  | queued | starting | running => false
  | completed | truncated | failedError | cancelled | unknown => true

def settled : State → Bool := terminal

def step (s : State) (e : Event) (result : State) : State × Bool :=
  match e with
  | claim => if s = queued then (starting, true) else (s, false)
  | withdraw => if s = queued then (cancelled, true) else (s, false)
  | firstEvent => if s = starting then (running, true) else (s, false)
  | settle =>
    if (s = starting ∨ s = running) ∧ terminal result = true then (result, true) else (s, false)
  | ownerLost => if s = starting ∨ s = running then (unknown, true) else (s, false)

theorem terminal_absorbs (s : State) (e : Event) (r : State) (h : terminal s = true) :
    step s e r = (s, false) := by
  cases s <;> cases e <;> cases r <;> simp_all [terminal, step]

theorem claim_only_from_queued (s : State) (r : State) (h : (step s claim r).2 = true) : s = queued := by
  cases s <;> simp_all [step]

theorem never_requeued (s : State) (e : Event) (r : State) (h : (step s e r).2 = true) :
    (step s e r).1 ≠ queued := by
  cases s <;> cases e <;> cases r <;> simp_all [terminal, step]

theorem starting_only_from_queued (s : State) (e : Event) (r : State)
    (h : (step s e r).2 = true) (hs : (step s e r).1 = starting) : s = queued := by
  cases s <;> cases e <;> cases r <;> simp_all [terminal, step]

structure Facts where
  succeeded : Bool
  fullEvidence : Bool
  cancelled : Bool
  unknownOutcome : Bool
  cleanupFailed : Bool
  answerBytes : Nat

def limit : Nat := 1048576

def resultOf (f : Facts) : State :=
  if f.cleanupFailed then unknown
  else if f.succeeded && f.fullEvidence then
    if f.answerBytes ≤ limit then completed else truncated
  else if f.cancelled then State.cancelled
  else if f.unknownOutcome || f.succeeded then unknown
  else failedError

theorem completed_needs_whole_answer (f : Facts) (h : resultOf f = completed) :
    f.succeeded = true ∧ f.fullEvidence = true ∧ f.cleanupFailed = false ∧ f.answerBytes ≤ limit := by
  obtain ⟨s, e, c, u, k, n⟩ := f
  unfold resultOf at h
  cases k <;> cases s <;> cases e <;> cases c <;> cases u <;> simp_all <;>
    (split at h <;> simp_all)

/-- The cut point: back off over continuation bytes, at most `back` times. -/
def cutFrom (continuation : Nat → Bool) : Nat → Nat → Nat
  | 0, n => n
  | back + 1, n => if 0 < n ∧ continuation n = true then cutFrom continuation back (n - 1) else n

theorem cutFrom_bounds (continuation : Nat → Bool) (back n : Nat) :
    n - back ≤ cutFrom continuation back n ∧ cutFrom continuation back n ≤ n := by
  induction back generalizing n with
  | zero => simp [cutFrom]
  | succ k ih =>
    unfold cutFrom
    split
    · have := ih (n - 1)
      omega
    · omega

theorem cut_bounds (continuation : Nat → Bool) (lim : Nat) (_h : 3 ≤ lim) :
    lim - 3 ≤ cutFrom continuation 3 lim ∧ cutFrom continuation 3 lim ≤ lim :=
  cutFrom_bounds continuation 3 lim

end Delegate
