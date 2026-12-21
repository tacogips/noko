-- Durable boolean question (R2-F2 / RC2): trace induction over park, guarded
-- consume, takeover, dispatch, stop and stale steps.
--
-- Scope: the pure decision of `odin/runstate/wait.odin` for one parked key and
-- one fence (the park revision). Proves, for every finite trace from the
-- initial state:
--   * at most one park and at most one consume per fence,
--   * dispatches <= consumes <= parks <= 1,
--   * at most one reservation is eligible at once, and eligibility implies the
--     answer was consumed (no pending state has a launch right),
--   * a stale or foreign fence step leaves the state unchanged,
--   * takeover of a pending wait is inert and never rotates the attempt.
-- Reachable success and refusal vectors are checked by `decide`. A mutant whose
-- consume leaves the wait pending breaks the invariant (`bad_double_consume`).
--
-- Out of scope: Odin compilation, storage durability, process behavior and
-- hashing. Neither this proof nor the Quint replay establishes filesystem
-- durability. No admits, no sorry and no extra axioms.

namespace RunWait

-- phase: 0 none, 1 pending, 2 answered, 3 dispatched, 4 closed
structure S where
  phase : Nat
  fence : Nat
  parks : Nat
  consumes : Nat
  dispatches : Nat
  eligible : Nat
  deriving DecidableEq, Repr

def init : S := ⟨0, 0, 0, 0, 0, 0⟩

inductive Act where
  | park (rev : Nat)
  | answer (fence : Nat)
  | takeover
  | dispatch
  | stop
  deriving DecidableEq, Repr

def step (s : S) : Act → S
  | .park rev =>
    if s.phase = 0 ∧ rev ≠ 0 then { s with phase := 1, fence := rev, parks := s.parks + 1 } else s
  | .answer f =>
    -- MUTANT-ANCHOR answer
    if s.phase = 1 ∧ f = s.fence then
      { s with phase := 2, consumes := s.consumes + 1, eligible := s.eligible + 1 }
    else s
  | .takeover => s
  | .dispatch =>
    if s.phase = 2 ∧ s.eligible = 1 then
      { s with phase := 3, dispatches := s.dispatches + 1, eligible := 0 }
    else s
  | .stop => { s with phase := 4, eligible := 0 }

def Inv (s : S) : Prop :=
  s.parks ≤ 1 ∧ s.consumes ≤ s.parks ∧ s.dispatches ≤ s.consumes ∧
  s.eligible + s.dispatches ≤ s.consumes ∧
  (s.phase = 0 → s.parks = 0) ∧
  (s.phase = 1 → s.parks = 1 ∧ s.consumes = 0 ∧ s.eligible = 0) ∧
  (s.phase = 2 → s.consumes = 1 ∧ s.eligible = 1 ∧ s.dispatches = 0)

instance : DecidablePred Inv := fun s => by unfold Inv; infer_instance

theorem init_inv : Inv init := by
  simp [Inv, init]

theorem step_inv (s : S) (a : Act) (h : Inv s) : Inv (step s a) := by
  cases a with
  | park _ =>
    simp only [step]
    split <;> simp only [Inv] at h ⊢ <;> omega
  | answer _ =>
    simp only [step]
    split <;> simp only [Inv] at h ⊢ <;> omega
  | takeover =>
    simp only [step]
    exact h
  | dispatch =>
    simp only [step]
    split <;> simp only [Inv] at h ⊢ <;> omega
  | stop =>
    simp only [step]
    simp only [Inv] at h ⊢
    omega

def run (s : S) : List Act → S
  | [] => s
  | a :: t => run (step s a) t

theorem run_inv (t : List Act) : ∀ s, Inv s → Inv (run s t) := by
  induction t with
  | nil => intro s h; exact h
  | cons a t ih => intro s h; exact ih _ (step_inv s a h)

theorem reach_inv (t : List Act) : Inv (run init t) := run_inv t init init_inv

-- Single consumption for a fixed fence.
theorem single_consumption (t : List Act) : (run init t).consumes ≤ 1 := by
  have h := reach_inv t
  simp only [Inv] at h
  omega

theorem single_park (t : List Act) : (run init t).parks ≤ 1 := by
  have h := reach_inv t
  simp only [Inv] at h
  omega

-- Simultaneous eligibility: at most one launchable reservation, and only
-- after the answer was consumed.
theorem single_eligibility (t : List Act) :
    (run init t).eligible ≤ 1 ∧ (run init t).eligible + (run init t).dispatches ≤ (run init t).consumes := by
  have h := reach_inv t
  simp only [Inv] at h
  omega

theorem dispatch_bounded (t : List Act) :
    (run init t).dispatches ≤ (run init t).consumes ∧ (run init t).consumes ≤ (run init t).parks := by
  have h := reach_inv t
  simp only [Inv] at h
  omega

-- No pending state has a launch right.
theorem pending_has_no_right (t : List Act) :
    (run init t).phase = 1 → (run init t).eligible = 0 ∧ (run init t).consumes = 0 := by
  have h := reach_inv t
  simp only [Inv] at h
  omega

-- Stale steps are inert: a wrong fence or a non-pending phase changes nothing.
theorem stale_answer_inert (s : S) (f : Nat) (h : s.phase ≠ 1 ∨ f ≠ s.fence) :
    step s (.answer f) = s := by
  simp only [step]
  split
  · exfalso
    omega
  · rfl

theorem premature_dispatch_inert (s : S) (h : s.phase ≠ 2 ∨ s.eligible ≠ 1) :
    step s .dispatch = s := by
  simp only [step]
  split
  · exfalso
    omega
  · rfl

theorem takeover_inert (s : S) : step s .takeover = s := rfl

-- A stop closes the wait and removes eligibility. Nothing restores it.
theorem stop_removes_eligibility (s : S) : (step s .stop).eligible = 0 ∧ (step s .stop).phase = 4 := by
  simp [step]

theorem closed_is_inert (s : S) (h : s.phase = 4) (a : Act) (hn : a ≠ .stop) : (step s a).phase = 4 := by
  cases a with
  | park _ => simp only [step]; split <;> first | omega | simp [h]
  | answer _ => simp only [step]; split <;> first | omega | simp [h]
  | takeover => simpa [step] using h
  | dispatch => simp only [step]; split <;> first | omega | simp [h]
  | stop => exact absurd rfl hn

-- Reachable success and refusal vectors (executable witnesses).
def success_trace : List Act := [.park 5, .takeover, .answer 4, .answer 5, .answer 5, .dispatch, .dispatch]

example : run init success_trace = ⟨3, 5, 1, 1, 1, 0⟩ := by decide

def refused_trace : List Act := [.dispatch, .answer 5, .park 0, .takeover]

example : run init refused_trace = init := by decide

def stop_trace : List Act := [.park 5, .stop, .answer 5, .dispatch, .park 6]

example : run init stop_trace = ⟨4, 5, 1, 0, 0, 0⟩ := by decide

example : run init [.park 5, .answer 5, .takeover, .dispatch] = ⟨3, 5, 1, 1, 1, 0⟩ := by decide

-- Negative control: consumption that leaves the wait pending is not accepted
-- by the invariant, so the induction above cannot hold for such a step.
def bad_step (s : S) : Act → S
  | .answer f =>
    if s.phase = 1 ∧ f = s.fence then
      { s with consumes := s.consumes + 1, eligible := s.eligible + 1 }
    else s
  | a => step s a

def bad_run (s : S) : List Act → S
  | [] => s
  | a :: t => bad_run (bad_step s a) t

theorem bad_double_consume : ¬ Inv (bad_run init [.park 5, .answer 5, .answer 5]) := by decide

end RunWait
