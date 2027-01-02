namespace TopicJobs

structure Pins where
  policy : Nat
  schedule : Nat
  generation : Nat
  memory : Nat
  deriving DecidableEq

def mayStart (active : Bool) (live queued : Pins) : Bool :=
  active && decide (live.policy = queued.policy) &&
    decide (live.schedule = queued.schedule) && decide (live.generation = queued.generation)

theorem start_requires_current (active : Bool) (live queued : Pins)
    (h : mayStart active live queued = true) :
    active = true ∧ live.policy = queued.policy ∧ live.schedule = queued.schedule ∧
      live.generation = queued.generation := by
  simpa [mayStart, Bool.and_eq_true, and_assoc] using h

inductive Choice where
  | pending | accepted | dismissed
  deriving DecidableEq

structure Review where
  schedule : Nat
  memory : Nat
  choice : Choice
  deriving DecidableEq

def resolve (s : Review) (base : Nat) (choice : Choice) : Review :=
  if s.choice = .pending ∧ s.schedule = base then
    { s with choice, schedule := s.schedule + if choice = .accepted then 1 else 0 }
  else s

theorem decision_is_terminal (s : Review) (base : Nat) (choice : Choice)
    (finished : s.choice ≠ .pending) : resolve s base choice = s := by
  simp [resolve, finished]

theorem accept_advances_schedule_once (s : Review) (pending : s.choice = .pending) :
    (resolve s s.schedule .accepted).schedule = s.schedule + 1 ∧
      resolve (resolve s s.schedule .accepted) (s.schedule + 1) .accepted =
        resolve s s.schedule .accepted := by
  simp [resolve, pending]

theorem dismissal_keeps_schedule (s : Review) (base : Nat) :
    (resolve s base .dismissed).schedule = s.schedule := by
  unfold resolve
  split <;> simp

theorem decision_keeps_memory (s : Review) (base : Nat) (choice : Choice) :
    (resolve s base choice).memory = s.memory := by
  unfold resolve
  split <;> rfl

#print axioms TopicJobs.start_requires_current
#print axioms TopicJobs.decision_is_terminal
#print axioms TopicJobs.accept_advances_schedule_once
#print axioms TopicJobs.dismissal_keeps_schedule
#print axioms TopicJobs.decision_keeps_memory

def debt (q c d : Nat) : Nat := 3 * q + 2 * c + d

def covered (cap e q c d : Nat) : Prop := e + debt q c d ≤ cap

theorem admit_queued_preserves_covered (cap e q c d : Nat)
    (room : e + debt q c d + 5 ≤ cap) :
    covered cap (e + 2) (q + 1) c d := by
  unfold covered
  simp only [debt] at room ⊢
  omega

theorem admit_skip_preserves_covered (cap e q c d : Nat)
    (room : e + debt q c d + 2 ≤ cap) :
    covered cap (e + 2) q c d := by
  unfold covered
  omega

theorem claim_current_preserves_covered (cap e q c d : Nat)
    (queued : 1 ≤ q) (room : covered cap e q c d) :
    covered cap (e + 1) (q - 1) (c + 1) d := by
  simp only [covered, debt] at room ⊢
  omega

theorem dispatch_preserves_covered (cap e q c d : Nat)
    (claimed : 1 ≤ c) (room : covered cap e q c d) :
    covered cap (e + 1) q (c - 1) (d + 1) := by
  simp only [covered, debt] at room ⊢
  omega

theorem finish_preserves_covered (cap e q c d : Nat)
    (dispatched : 1 ≤ d) (room : covered cap e q c d) :
    covered cap (e + 1) q c (d - 1) := by
  simp only [covered, debt] at room ⊢
  omega

-- The equality also holds for a legacy image with a deficit.
theorem bulk_fence_queued_reduces_total (e q c d k : Nat) (queued : k ≤ q) :
    (e + k) + debt (q - k) c d + 2 * k = e + debt q c d := by
  unfold debt
  omega

theorem fence_unoffered_or_refuse_reduces_total (e q c d : Nat) (claimed : 1 ≤ c) :
    (e + 1) + debt q (c - 1) d + 1 = e + debt q c d := by
  unfold debt
  omega

theorem checked_remaining_equiv (cap e reserved cost : Nat) :
    (e ≤ cap ∧ reserved ≤ cap - e ∧ cost ≤ (cap - e) - reserved) ↔
      e + reserved + cost ≤ cap := by
  constructor
  · rintro ⟨he, hr, hc⟩
    omega
  · intro h
    exact ⟨by omega, by omega, by omega⟩

theorem covered_implies_completion_room (cap e q c d : Nat)
    (room : covered cap e q c d) :
    (1 ≤ q → e + 3 ≤ cap) ∧ (1 ≤ c → e + 2 ≤ cap) ∧ (1 ≤ d → e + 1 ≤ cap) := by
  simp only [covered, debt] at room
  exact ⟨fun h => by omega, fun h => by omega, fun h => by omega⟩

#print axioms TopicJobs.admit_queued_preserves_covered
#print axioms TopicJobs.admit_skip_preserves_covered
#print axioms TopicJobs.claim_current_preserves_covered
#print axioms TopicJobs.dispatch_preserves_covered
#print axioms TopicJobs.finish_preserves_covered
#print axioms TopicJobs.bulk_fence_queued_reduces_total
#print axioms TopicJobs.fence_unoffered_or_refuse_reduces_total
#print axioms TopicJobs.checked_remaining_equiv
#print axioms TopicJobs.covered_implies_completion_room
end TopicJobs
