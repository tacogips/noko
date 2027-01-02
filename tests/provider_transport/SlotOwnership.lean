/-!
Ownership of the one trust slot (docs/migration/noko-integrated-admission-repairs.md,
Repair 3). Every transition is one critical section of the production slot
mutex. Drains read the live PID inside that section, so a second drainer sees
no child. A job is released by its owner, or by the supervisor only after the
owner marked it retained. A missed bound or a lost child latches the violation.
The first detection of a stop is latched once, and no live drain precedes it.
-/
namespace SlotOwnership

inductive Job where
  | idle
  | running
  | finished
  deriving DecidableEq

/-- Result of one exact wait on an owned PID. -/
inductive Wait where
  | reaped
  | lost
  | alive (expired : Bool)

structure Slot where
  busy : Bool
  live : Bool
  retained : Bool
  poisoned : Bool
  violation : Bool
  jobRetained : Bool
  spawned : Bool
  job : Job
  reaps : Nat
  joins : Nat
  detected : Bool
  detectWrites : Nat

def count : Bool → Nat
  | true => 1
  | false => 0

def held : Job → Nat
  | .idle => 0
  | .running => 1
  | .finished => 1

/-- A drain of the live child. No child means no wait and no change. -/
def drain (s : Slot) (w : Wait) : Slot :=
  match s.live, w with
  | false, _ => s
  | true, .reaped => { s with live := false, reaps := s.reaps + 1 }
  | true, .lost => { s with live := false, poisoned := true, violation := true }
  | true, .alive true => { s with live := false, retained := true, violation := true }
  | true, .alive false => s

/-- The supervisor wait on a PID an earlier drain retained. -/
def drainRetained (s : Slot) (w : Wait) : Slot :=
  match s.retained, w with
  | false, _ => s
  | true, .reaped => { s with retained := false, reaps := s.reaps + 1 }
  | true, .lost => { s with retained := false, poisoned := true, violation := true }
  | true, .alive _ => s

/-- The first detection of a stop writes. A later one keeps it. -/
def latchDetect (s : Slot) : Slot :=
  match s.detected with
  | true => s
  | false => { s with detected := true, detectWrites := s.detectWrites + 1 }

inductive Step : Slot → Slot → Prop where
  | reserve {s : Slot} (free : s.busy = false) :
      Step s { s with busy := true, spawned := false, job := .running, reaps := 0, joins := 0,
                      detected := false, detectWrites := 0 }
  | spawn {s : Slot} (run : s.job = .running) (first : s.spawned = false) :
      Step s { s with spawned := true, live := true }
  | latch {s : Slot} : Step s (latchDetect s)
  | drainLive {s : Slot} (w : Wait) (seen : s.detected = true) : Step s (drain s w)
  | superviseReap {s : Slot} (w : Wait) : Step s (drainRetained s w)
  | finish {s : Slot} (run : s.job = .running) : Step s { s with job := .finished }
  | ownerRelease {s : Slot} (done : s.job = .finished) (mine : s.jobRetained = false) :
      Step s { s with job := .idle, joins := s.joins + 1 }
  | ownerMiss {s : Slot} (present : s.job ≠ .idle) :
      Step s { s with jobRetained := true, violation := true }
  | superviseRelease {s : Slot} (done : s.job = .finished) (marked : s.jobRetained = true) :
      Step s { s with job := .idle, jobRetained := false, joins := s.joins + 1 }
  | tryFree {s : Slot} (noRetained : s.retained = false) (noLive : s.live = false)
      (noJob : s.jobRetained = false) (clean : s.poisoned = false) (idle : s.job = .idle) :
      Step s { s with busy := false }

structure Safe (s : Slot) : Prop where
  jobBusy : s.job ≠ .idle → s.busy = true
  freeClean : s.busy = false →
    s.live = false ∧ s.retained = false ∧ s.jobRetained = false ∧ s.poisoned = false ∧ s.job = .idle
  reapOnce : s.reaps + count s.live + count s.retained ≤ count s.spawned
  joinOnce : s.joins + held s.job ≤ 1
  heldJob : s.jobRetained = true → s.job ≠ .idle
  latched : s.retained = true ∨ s.jobRetained = true ∨ s.poisoned = true → s.violation = true
  detectOnce : s.detectWrites ≤ count s.detected

def initial : Slot :=
  ⟨false, false, false, false, false, false, false, .idle, 0, 0, false, 0⟩

theorem initial_safe : Safe initial :=
  ⟨fun h => absurd rfl h, fun _ => ⟨rfl, rfl, rfl, rfl, rfl⟩, Nat.le_refl 0, Nat.zero_le 1,
    fun h => Bool.noConfusion h,
    fun h => h.elim (fun x => Bool.noConfusion x)
      (fun y => y.elim (fun x => Bool.noConfusion x) (fun x => Bool.noConfusion x)),
    Nat.le_refl 0⟩

theorem drain_safe (s : Slot) (w : Wait) (safe : Safe s) : Safe (drain s w) := by
  obtain ⟨busy, live, retained, poisoned, violation, jobRetained, spawned, job, reaps, joins,
    detected, detectWrites⟩ := s
  obtain ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, detectOnce⟩ := safe
  cases live with
  | false => exact ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, detectOnce⟩
  | true =>
    have owned : busy = true := by
      cases busy with
      | true => rfl
      | false => exact Bool.noConfusion (freeClean rfl).1
    subst owned
    cases w with
    | reaped =>
      refine ⟨jobBusy, fun h => Bool.noConfusion h, ?_, joinOnce, heldJob, latched, detectOnce⟩
      change reaps + 1 + 0 + count retained ≤ count spawned
      change reaps + 1 + count retained ≤ count spawned at reapOnce
      omega
    | lost =>
      refine ⟨jobBusy, fun h => Bool.noConfusion h, ?_, joinOnce, heldJob, fun _ => rfl, detectOnce⟩
      change reaps + 0 + count retained ≤ count spawned
      change reaps + 1 + count retained ≤ count spawned at reapOnce
      omega
    | alive expired =>
      cases expired with
      | false => exact ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, detectOnce⟩
      | true =>
        refine ⟨jobBusy, fun h => Bool.noConfusion h, ?_, joinOnce, heldJob, fun _ => rfl, detectOnce⟩
        change reaps + 0 + 1 ≤ count spawned
        change reaps + 1 + count retained ≤ count spawned at reapOnce
        omega

theorem drainRetained_safe (s : Slot) (w : Wait) (safe : Safe s) : Safe (drainRetained s w) := by
  obtain ⟨busy, live, retained, poisoned, violation, jobRetained, spawned, job, reaps, joins,
    detected, detectWrites⟩ := s
  obtain ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, detectOnce⟩ := safe
  cases retained with
  | false => exact ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, detectOnce⟩
  | true =>
    have owned : busy = true := by
      cases busy with
      | true => rfl
      | false => exact Bool.noConfusion (freeClean rfl).2.1
    subst owned
    cases w with
    | reaped =>
      refine ⟨jobBusy, fun h => Bool.noConfusion h, ?_, joinOnce, heldJob,
        fun _ => latched (Or.inl rfl), detectOnce⟩
      change reaps + 1 + count live + 0 ≤ count spawned
      change reaps + count live + 1 ≤ count spawned at reapOnce
      omega
    | lost =>
      refine ⟨jobBusy, fun h => Bool.noConfusion h, ?_, joinOnce, heldJob, fun _ => rfl, detectOnce⟩
      change reaps + count live + 0 ≤ count spawned
      change reaps + count live + 1 ≤ count spawned at reapOnce
      omega
    | alive _ => exact ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, detectOnce⟩

theorem latchDetect_safe (s : Slot) (safe : Safe s) : Safe (latchDetect s) := by
  obtain ⟨busy, live, retained, poisoned, violation, jobRetained, spawned, job, reaps, joins,
    detected, detectWrites⟩ := s
  obtain ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, detectOnce⟩ := safe
  cases detected with
  | true => exact ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, detectOnce⟩
  | false =>
    refine ⟨jobBusy, freeClean, reapOnce, joinOnce, heldJob, latched, ?_⟩
    change detectWrites + 1 ≤ 1
    change detectWrites ≤ 0 at detectOnce
    omega

theorem step_safe {s t : Slot} (safe : Safe s) (step : Step s t) : Safe t := by
  cases step with
  | latch => exact latchDetect_safe s safe
  | drainLive w _ => exact drain_safe s w safe
  | superviseReap w => exact drainRetained_safe s w safe
  | reserve free =>
    obtain ⟨noLive, noRetained, _, _, _⟩ := safe.freeClean free
    refine ⟨fun _ => rfl, fun h => Bool.noConfusion h, ?_, Nat.le_refl 1,
      fun _ h => Job.noConfusion h, safe.latched, Nat.le_refl 0⟩
    change 0 + count s.live + count s.retained ≤ 0
    rw [noLive, noRetained]
    exact Nat.le_refl 0
  | spawn run first =>
    have owned : s.busy = true := safe.jobBusy (fun h => Job.noConfusion (run.symm.trans h))
    refine ⟨safe.jobBusy, fun h => Bool.noConfusion (owned.symm.trans h), ?_, safe.joinOnce,
      safe.heldJob, safe.latched, safe.detectOnce⟩
    have before := safe.reapOnce
    rw [first] at before
    change s.reaps + count s.live + count s.retained ≤ 0 at before
    change s.reaps + 1 + count s.retained ≤ 1
    omega
  | finish run =>
    have owned : s.busy = true := safe.jobBusy (fun h => Job.noConfusion (run.symm.trans h))
    refine ⟨fun _ => owned, fun h => Bool.noConfusion (owned.symm.trans h), safe.reapOnce, ?_,
      fun _ h => Job.noConfusion h, safe.latched, safe.detectOnce⟩
    have before := safe.joinOnce
    rw [run] at before
    exact before
  | ownerRelease done mine =>
    have owned : s.busy = true := safe.jobBusy (fun h => Job.noConfusion (done.symm.trans h))
    refine ⟨fun h => absurd rfl h, fun h => Bool.noConfusion (owned.symm.trans h), safe.reapOnce, ?_,
      fun h => Bool.noConfusion (mine.symm.trans h), safe.latched, safe.detectOnce⟩
    have before := safe.joinOnce
    rw [done] at before
    exact before
  | ownerMiss present =>
    have owned : s.busy = true := safe.jobBusy present
    exact ⟨safe.jobBusy, fun h => Bool.noConfusion (owned.symm.trans h), safe.reapOnce, safe.joinOnce,
      fun _ => present, fun _ => rfl, safe.detectOnce⟩
  | superviseRelease done marked =>
    have owned : s.busy = true := safe.jobBusy (fun h => Job.noConfusion (done.symm.trans h))
    refine ⟨fun h => absurd rfl h, fun h => Bool.noConfusion (owned.symm.trans h), safe.reapOnce, ?_,
      fun h => Bool.noConfusion h, fun _ => safe.latched (Or.inr (Or.inl marked)), safe.detectOnce⟩
    have before := safe.joinOnce
    rw [done] at before
    exact before
  | tryFree noRetained noLive noJob clean idle =>
    exact ⟨fun h => absurd idle h, fun _ => ⟨noLive, noRetained, noJob, clean, idle⟩,
      safe.reapOnce, safe.joinOnce, safe.heldJob, safe.latched, safe.detectOnce⟩

inductive Reachable : Slot → Prop where
  | start : Reachable initial
  | next {s t} : Reachable s → Step s t → Reachable t

theorem reachable_safe {s : Slot} (r : Reachable s) : Safe s := by
  induction r with
  | start => exact initial_safe
  | next _ step ih => exact step_safe ih step

/-- An owned PID is reaped at most once and a worker is joined at most once. -/
theorem reaped_and_joined_once {s : Slot} (r : Reachable s) : s.reaps ≤ 1 ∧ s.joins ≤ 1 := by
  have safe := reachable_safe r
  have reap := safe.reapOnce
  have join := safe.joinOnce
  have bound : count s.spawned ≤ 1 := by
    cases s.spawned
    · exact Nat.zero_le 1
    · exact Nat.le_refl 1
  exact ⟨by omega, by omega⟩

/-- The detection time is written at most once per reservation. -/
theorem detected_at_most_once {s : Slot} (r : Reachable s) : s.detectWrites ≤ 1 := by
  have once := (reachable_safe r).detectOnce
  have bound : count s.detected ≤ 1 := by
    cases s.detected
    · exact Nat.zero_le 1
    · exact Nat.le_refl 1
  omega

/-- No step takes the live child away, by reap or retain, before detection. -/
theorem no_live_drain_before_detection {s t : Slot} (step : Step s t) (had : s.live = true)
    (emptied : t.live = false) : s.detected = true := by
  cases step with
  | drainLive _ seen => exact seen
  | latch =>
    have same : (latchDetect s).live = s.live := by
      unfold latchDetect
      split <;> rfl
    exact Bool.noConfusion ((same.symm.trans emptied).symm.trans had)
  | superviseReap w =>
    have same : (drainRetained s w).live = s.live := by
      unfold drainRetained
      split <;> rfl
    exact Bool.noConfusion ((same.symm.trans emptied).symm.trans had)
  | spawn _ _ => exact Bool.noConfusion emptied
  | _ => exact Bool.noConfusion (emptied.symm.trans had)

/-- A second drainer after the reap changes nothing, so it cannot poison. -/
theorem drain_without_child (s : Slot) (w : Wait) (empty : s.live = false) : drain s w = s := by
  obtain ⟨busy, live, retained, poisoned, violation, jobRetained, spawned, job, reaps, joins,
    detected, detectWrites⟩ := s
  change live = false at empty
  subst empty
  rfl

/-- A lost owned PID poisons the slot. -/
theorem lost_child_poisons (s : Slot) (owned : s.live = true) : (drain s .lost).poisoned = true := by
  obtain ⟨busy, live, retained, poisoned, violation, jobRetained, spawned, job, reaps, joins,
    detected, detectWrites⟩ := s
  change live = true at owned
  subst owned
  rfl

/-- A lost retained PID poisons the slot. -/
theorem lost_retained_poisons (s : Slot) (owned : s.retained = true) :
    (drainRetained s .lost).poisoned = true := by
  obtain ⟨busy, live, retained, poisoned, violation, jobRetained, spawned, job, reaps, joins,
    detected, detectWrites⟩ := s
  change retained = true at owned
  subst owned
  rfl

/-- Poison is permanent and keeps the slot busy. -/
theorem poison_is_permanent {s t : Slot} (safe : Safe s) (step : Step s t) (bad : s.poisoned = true) :
    t.poisoned = true ∧ t.busy = true := by
  have keeps : t.poisoned = true := by
    cases step with
    | latch =>
      unfold latchDetect
      split <;> exact bad
    | drainLive w _ =>
      unfold drain
      split <;> first | exact bad | rfl
    | superviseReap w =>
      unfold drainRetained
      split <;> first | exact bad | rfl
    | tryFree _ _ _ clean _ => exact Bool.noConfusion (clean.symm.trans bad)
    | _ => exact bad
  refine ⟨keeps, ?_⟩
  have after := step_safe safe step
  cases h : t.busy
  · exact Bool.noConfusion ((after.freeClean h).2.2.2.1.symm.trans keeps)
  · rfl

/-- In every reachable slot a retained PID or job, or a lost child, has latched. -/
theorem missed_bound_is_latched {s : Slot} (r : Reachable s) :
    s.retained = true ∨ s.jobRetained = true ∨ s.poisoned = true → s.violation = true :=
  (reachable_safe r).latched

/-- No step clears the violation. -/
theorem violation_is_sticky {s t : Slot} (step : Step s t) (bad : s.violation = true) :
    t.violation = true := by
  cases step with
  | latch =>
    unfold latchDetect
    split <;> exact bad
  | drainLive w _ =>
    unfold drain
    split <;> first | exact bad | rfl
  | superviseReap w =>
    unfold drainRetained
    split <;> first | exact bad | rfl
  | ownerMiss _ => rfl
  | _ => exact bad

end SlotOwnership
