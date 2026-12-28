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
end TopicJobs
