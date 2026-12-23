-- Parked rejection and one-use retry reservation of
-- `odin/runstate/prompt_retry.odin`: trace induction over dispatch, reject,
-- retry, takeover, complete, stop and stale steps of the single ticket.
--
-- For every finite trace from the first reservation:
--   * at most one park and at most one retry reservation,
--   * a parked ticket has no launch right and never rotates,
--   * the successor attempt is strictly newer and the parent key is fenced,
--   * a spent reservation never rotates, and a closed ticket stays closed.
--
-- Out of scope: Odin compilation, the rejection evidence, repair authority,
-- durability and process behavior. The Quint replay compares this shape with
-- the production kernel.

namespace PromptPark

-- phase: 0 reserved, 1 dispatched, 2 rejected, 3 closed
-- prompt: 0 none, 1 parked, 2 retried
structure S where
  phase : Nat
  prompt : Nat
  attempt : Nat
  high : Nat
  parent : Nat
  parks : Nat
  retries : Nat
  dispatches : Nat
  deriving DecidableEq, Repr

def init : S := ⟨0, 0, 1, 1, 0, 0, 0, 0⟩

inductive Act where
  | dispatch (key : Nat)
  | reject (key : Nat)
  | retry (key : Nat)
  | recover
  | complete (key : Nat)
  | stop
  deriving DecidableEq, Repr

def step (s : S) : Act → S
  | .dispatch k =>
    if s.phase = 0 ∧ k = s.attempt then { s with phase := 1, dispatches := s.dispatches + 1 } else s
  | .reject k =>
    if s.phase = 1 ∧ k = s.attempt ∧ s.prompt = 0 then
      { s with phase := 2, prompt := 1, parent := k, parks := s.parks + 1 }
    else s
  | .retry k =>
    if s.phase = 2 ∧ s.prompt = 1 ∧ k = s.parent then
      { s with phase := 0, prompt := 2, attempt := s.high + 1, high := s.high + 1, retries := s.retries + 1 }
    else s
  | .recover =>
    if s.phase = 1 then { s with phase := 3 }
    else if s.phase = 0 ∧ s.prompt = 0 then { s with attempt := s.high + 1, high := s.high + 1 }
    else s
  | .complete k =>
    if s.phase = 1 ∧ k = s.attempt then { s with phase := 3 } else s
  | .stop => { s with phase := 3 }

def Safe (s : S) : Prop :=
  s.retries ≤ s.parks ∧ s.parks ≤ 1 ∧ s.attempt ≤ s.high ∧
  (s.phase = 2 → s.prompt = 1) ∧
  (s.prompt = 0 → s.parks = 0 ∧ s.retries = 0) ∧
  (s.prompt = 1 → s.parks = 1 ∧ s.retries = 0 ∧ s.parent = s.attempt ∧ (s.phase = 2 ∨ s.phase = 3)) ∧
  (s.prompt = 2 → s.parks = 1 ∧ s.retries = 1 ∧ s.parent < s.attempt ∧ s.attempt = s.high ∧ s.phase ≠ 2) ∧
  s.prompt ≤ 2

instance : DecidablePred Safe := fun s => by unfold Safe; infer_instance

theorem init_safe : Safe init := by decide

theorem step_safe (s : S) (a : Act) (h : Safe s) : Safe (step s a) := by
  unfold Safe at h
  cases a <;> simp only [step] <;> (repeat' split) <;> unfold Safe <;>
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> (try dsimp only) <;> omega

def run (s : S) : List Act → S
  | [] => s
  | a :: t => run (step s a) t

theorem run_safe (t : List Act) : ∀ s, Safe s → Safe (run s t) := by
  induction t with
  | nil => intro s h; exact h
  | cons a t ih => intro s h; exact ih _ (step_safe s a h)

theorem reach_safe (t : List Act) : Safe (run init t) := run_safe t init init_safe

theorem at_most_one_retry (t : List Act) :
    (run init t).retries ≤ (run init t).parks ∧ (run init t).parks ≤ 1 := by
  have h := reach_safe t
  simp only [Safe] at h
  omega

theorem successor_is_strictly_newer (t : List Act) (r : (run init t).prompt = 2) :
    (run init t).parent < (run init t).attempt := by
  have h := reach_safe t
  simp only [Safe] at h
  omega

-- A parked ticket accepts no dispatch, completion, second rejection or takeover.
theorem parked_has_no_right (s : S) (p : s.phase = 2) (k : Nat) :
    step s (.dispatch k) = s ∧ step s (.complete k) = s ∧ step s (.reject k) = s ∧
    step s .recover = s := by
  refine ⟨?_, ?_, ?_, ?_⟩ <;> simp only [step] <;> (repeat' split) <;>
    first | rfl | (exfalso; omega)

theorem parent_key_is_fenced (s : S) (h : Safe s) (r : s.prompt = 2) :
    step s (.dispatch s.parent) = s ∧ step s (.complete s.parent) = s ∧
    step s (.reject s.parent) = s ∧ step s (.retry s.parent) = s := by
  have older : s.parent < s.attempt := by
    simp only [Safe] at h
    omega
  refine ⟨?_, ?_, ?_, ?_⟩ <;> simp only [step] <;> (repeat' split) <;>
    first | rfl | (exfalso; omega)

theorem spent_reservation_never_rotates (s : S) (r : s.prompt = 2) (p : s.phase = 0) :
    step s .recover = s := by
  simp only [step]
  (repeat' split) <;> first | rfl | (exfalso; omega)

theorem closed_is_absorbing (s : S) (p : s.phase = 3) (a : Act) : (step s a).phase = 3 := by
  cases a <;> simp only [step] <;> (repeat' split) <;> first | exact p | rfl | (exfalso; omega)

-- Executable witness: stale, repeated and premature steps change nothing.
def success_trace : List Act :=
  [.dispatch 1, .reject 1, .dispatch 1, .recover, .retry 1, .retry 1, .recover,
   .dispatch 1, .dispatch 2, .reject 2, .complete 1, .complete 2]

example : run init success_trace = ⟨3, 2, 2, 2, 1, 1, 1, 2⟩ := by decide

example : run init [.retry 1, .reject 1, .dispatch 2] = init := by decide

example : run init [.dispatch 1, .reject 1, .stop, .retry 1] = ⟨3, 1, 1, 1, 1, 1, 0, 1⟩ := by decide

-- Negative control: a reservation that leaves the ticket parked is rejected.
def bad_step (s : S) : Act → S
  | .retry k =>
    if s.phase = 2 ∧ s.prompt = 1 ∧ k = s.parent then
      { s with phase := 0, attempt := s.high + 1, high := s.high + 1, retries := s.retries + 1 }
    else s
  | a => step s a

def bad_run (s : S) : List Act → S
  | [] => s
  | a :: t => bad_run (bad_step s a) t

theorem bad_retry_keeps_the_park : ¬ Safe (bad_run init [.dispatch 1, .reject 1, .retry 1]) := by
  decide

end PromptPark
