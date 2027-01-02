/-!
The state between the ticks of one schedule: which second is selected, that a
second is decided once, and what the overlap rule may start or queue. The model
mirrors `latest_due`, `advance`, `promote` and `admit` of odin/schedulefire.
Time is a natural number and the calendar is an arbitrary predicate, because the
calendar is covered by odin/occurrence and odin/eventschedules.

The model advances the decided second on every tick. Production advances only
when the next match is reached. No second in between matches, so both select the
same seconds. Clocks, processes, files and locks are not modeled.
-/

namespace Schedules

def maxAge : Nat := 3600

def admissible (isMatch : Nat → Bool) (lastChecked now t : Nat) : Bool :=
  decide (lastChecked < t) && decide (now - maxAge ≤ t) && isMatch t

/-- The greatest admissible second at or below `n`. -/
def scan (isMatch : Nat → Bool) (lastChecked now : Nat) : Nat → Option Nat
  | 0 => if admissible isMatch lastChecked now 0 then some 0 else none
  | n + 1 =>
    if admissible isMatch lastChecked now (n + 1) then some (n + 1)
    else scan isMatch lastChecked now n

def latestDue (isMatch : Nat → Bool) (lastChecked now : Nat) : Option Nat :=
  scan isMatch lastChecked now now

def advance (lastChecked now : Nat) : Nat := max lastChecked now

theorem scan_some (isMatch : Nat → Bool) (lastChecked now n t : Nat)
    (h : scan isMatch lastChecked now n = some t) :
    admissible isMatch lastChecked now t = true ∧ t ≤ n := by
  induction n with
  | zero =>
    simp only [scan] at h
    split at h
    · rename_i ha
      cases h
      exact ⟨ha, Nat.le_refl 0⟩
    · cases h
  | succ n ih =>
    simp only [scan] at h
    split at h
    · rename_i ha
      cases h
      exact ⟨ha, Nat.le_refl _⟩
    · have found := ih h
      exact ⟨found.1, Nat.le_succ_of_le found.2⟩

theorem due_is_new (isMatch : Nat → Bool) (lastChecked now t : Nat)
    (h : latestDue isMatch lastChecked now = some t) :
    lastChecked < t ∧ t ≤ now ∧ now - maxAge ≤ t ∧ isMatch t = true := by
  have found := scan_some isMatch lastChecked now now t h
  have ha := found.1
  simp only [admissible, Bool.and_eq_true, decide_eq_true_eq] at ha
  exact ⟨ha.1.1, found.2, ha.1.2, ha.2⟩

theorem decided_once (isMatch : Nat → Bool) (lastChecked now1 now2 t1 t2 : Nat)
    (h1 : latestDue isMatch lastChecked now1 = some t1)
    (h2 : latestDue isMatch (advance lastChecked now1) now2 = some t2) :
    t1 ≤ advance lastChecked now1 ∧ t1 < t2 := by
  have first := (due_is_new isMatch lastChecked now1 t1 h1).2.1
  have later := (due_is_new isMatch (advance lastChecked now1) now2 t2 h2).1
  unfold advance at later ⊢
  refine ⟨?_, ?_⟩ <;> omega

theorem clock_back_is_quiet (isMatch : Nat → Bool) (lastChecked now : Nat) (h : now ≤ lastChecked) :
    latestDue isMatch lastChecked now = none ∧ advance lastChecked now = lastChecked := by
  refine ⟨?_, ?_⟩
  · cases hd : latestDue isMatch lastChecked now with
    | none => rfl
    | some t =>
      have a := due_is_new isMatch lastChecked now t hd
      have newer := a.1
      have past := a.2.1
      exact absurd newer (by omega)
  · unfold advance
    omega

inductive Policy where
  | skip
  | cancelRunning
  | queue
  | concurrent
deriving DecidableEq

inductive Decision where
  | start
  | skip
  | cancelAndStart
  | enqueue
  | full
deriving DecidableEq

def decision (p : Policy) (maxQueued maxConcurrent busy queued : Nat) : Decision :=
  match p with
  | .concurrent => if maxConcurrent ≠ 0 ∧ maxConcurrent ≤ busy then .skip else .start
  | .cancelRunning => if busy = 0 then .start else .cancelAndStart
  | .skip => if busy = 0 then .start else .skip
  | .queue => if busy = 0 then .start else if queued < maxQueued then .enqueue else .full

structure State where
  lastChecked : Nat
  queue : List Nat
  current : Option Nat

def busyOf (s : State) (active : Nat) : Nat := active + (if s.current.isSome then 1 else 0)

def admit (p : Policy) (maxQueued maxConcurrent : Nat) (s : State) (t active : Nat) : State :=
  match decision p maxQueued maxConcurrent (busyOf s active) s.queue.length with
  | .start => { s with current := some t }
  | .cancelAndStart => { s with current := some t }
  | .enqueue => { s with queue := s.queue ++ [t] }
  | .skip => s
  | .full => s

def promote (s : State) (active : Nat) : State :=
  if s.current = none ∧ active = 0 then { s with current := s.queue.head?, queue := s.queue.tail } else s

def moved (s : State) (now : Nat) : State := { s with lastChecked := advance s.lastChecked now }

def tick (p : Policy) (maxQueued maxConcurrent : Nat) (isMatch : Nat → Bool) (s : State) (now active : Nat) : State :=
  match latestDue isMatch (promote s active).lastChecked now with
  | some t => admit p maxQueued maxConcurrent (moved (promote s active) now) t active
  | none => moved (promote s active) now

theorem skip_starts_idle (maxQueued maxConcurrent active : Nat) (s : State)
    (h : decision .skip maxQueued maxConcurrent (busyOf s active) s.queue.length = .start ∨
      decision .skip maxQueued maxConcurrent (busyOf s active) s.queue.length = .cancelAndStart) :
    active = 0 ∧ s.current = none := by
  by_cases hb : busyOf s active = 0
  · unfold busyOf at hb
    cases hc : s.current with
    | none =>
      simp [hc] at hb
      exact ⟨by omega, rfl⟩
    | some x =>
      simp [hc] at hb
  · simp [decision, hb] at h

theorem enqueue_room (p : Policy) (maxQueued maxConcurrent busy queued : Nat)
    (h : decision p maxQueued maxConcurrent busy queued = .enqueue) : queued < maxQueued := by
  cases p <;> simp only [decision] at h <;> (repeat' split at h) <;> first | contradiction | assumption

theorem admit_queue_le (p : Policy) (maxQueued maxConcurrent t active : Nat) (s : State)
    (h : s.queue.length ≤ maxQueued) :
    (admit p maxQueued maxConcurrent s t active).queue.length ≤ maxQueued := by
  unfold admit
  cases hd : decision p maxQueued maxConcurrent (busyOf s active) s.queue.length with
  | start => exact h
  | skip => exact h
  | cancelAndStart => exact h
  | full => exact h
  | enqueue =>
    have room := enqueue_room _ _ _ _ _ hd
    show (s.queue ++ [t]).length ≤ maxQueued
    simp only [List.length_append, List.length_cons, List.length_nil]
    omega

theorem promote_queue_le (s : State) (active : Nat) : (promote s active).queue.length ≤ s.queue.length := by
  unfold promote
  split
  · simp only [List.length_tail]
    omega
  · omega

theorem queue_within_cap (p : Policy) (maxQueued maxConcurrent : Nat) (isMatch : Nat → Bool) (s : State)
    (now active : Nat) (h : s.queue.length ≤ maxQueued) :
    (tick p maxQueued maxConcurrent isMatch s now active).queue.length ≤ maxQueued := by
  have promoted : (promote s active).queue.length ≤ maxQueued :=
    Nat.le_trans (promote_queue_le s active) h
  unfold tick
  split
  · exact admit_queue_le _ _ _ _ _ _ promoted
  · exact promoted

end Schedules

#print axioms Schedules.due_is_new
#print axioms Schedules.decided_once
#print axioms Schedules.clock_back_is_quiet
#print axioms Schedules.skip_starts_idle
#print axioms Schedules.queue_within_cap
