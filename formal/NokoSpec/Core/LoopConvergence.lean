import Std

namespace NokoSpec.Core.LoopConvergence

inductive GateDecision where
  | accepted | rejected | needsWork | skipped
  deriving DecidableEq, Repr
inductive ConvergenceViolation where
  | none | gateVisitsExceeded | repeatedFindingsStall
  deriving DecidableEq, Repr
structure TrackerState where
  blockingVisitCount : Nat
  repeatedRounds : Nat
  lastRejectedFingerprints : Option (List String)
  deriving Repr

def sameSet (a b : List String) : Bool :=
  a.all (fun x => b.contains x) && b.all (fun x => a.contains x)

def recordGateVisit (maxVisits maxRepeated : Nat) (st : TrackerState)
    (decision : GateDecision) (fingerprints : List String) : TrackerState × ConvergenceViolation :=
  match decision with
  | .accepted => ({ st with repeatedRounds := 0, lastRejectedFingerprints := none }, .none)
  | .skipped => (st, .none)
  | .rejected | .needsWork =>
    let visits := st.blockingVisitCount + 1
    let rounds := match st.lastRejectedFingerprints with
      | some prev => if sameSet prev fingerprints then st.repeatedRounds + 1 else 1
      | none => 1
    let next := { st with blockingVisitCount := visits, repeatedRounds := rounds,
                          lastRejectedFingerprints := some fingerprints }
    let violation := if visits ≥ maxVisits then ConvergenceViolation.gateVisitsExceeded
      else if rounds ≥ maxRepeated then .repeatedFindingsStall else .none
    (next, violation)

theorem accepted_never_consumes_blocking_visits (mv mr : Nat) (st : TrackerState)
    (fps : List String) :
    (recordGateVisit mv mr st .accepted fps).1.blockingVisitCount = st.blockingVisitCount ∧
    (recordGateVisit mv mr st .accepted fps).1.repeatedRounds = 0 ∧
    (recordGateVisit mv mr st .accepted fps).2 = .none := by
  simp [recordGateVisit]

theorem repeated_rejected_fingerprints_detect_stall (mv mr : Nat) (st : TrackerState)
    (fps prev : List String) (hp : st.lastRejectedFingerprints = some prev)
    (hs : sameSet prev fps = true) (hv : st.blockingVisitCount + 1 < mv)
    (hr : st.repeatedRounds + 1 ≥ mr) :
    (recordGateVisit mv mr st .rejected fps).2 = .repeatedFindingsStall := by
  simp [recordGateVisit, hp, hs, Nat.not_le_of_gt hv, hr]

theorem blocking_visits_exceeded_detected (mv mr : Nat) (st : TrackerState)
    (fps : List String) (d : GateDecision) (hd : d = .rejected ∨ d = .needsWork)
    (h : st.blockingVisitCount + 1 ≥ mv) :
    (recordGateVisit mv mr st d fps).2 ≠ .none := by
  rcases hd with rfl | rfl <;> simp [recordGateVisit, h]

structure RoutingFlags where
  always : Bool
  needsWork : Bool
  needsReplan : Bool
  accepted : Bool
  deriving Repr

def reconcileRouting (decision : GateDecision) (needsReplan : Bool) (flags : RoutingFlags) : RoutingFlags :=
  if decision == .needsWork || needsReplan then { flags with always := false } else flags

theorem reconcile_suppresses_always_on_needs_work_or_replan (decision : GateDecision)
    (needsReplan : Bool) (flags : RoutingFlags)
    (h : decision = .needsWork ∨ needsReplan = true) :
    (reconcileRouting decision needsReplan flags).always = false := by
  rcases h with rfl | h
  · simp [reconcileRouting]
  · simp [reconcileRouting, h]

def terminalReserve (corridorLen : Nat) : Nat := max 3 corridorLen

def shouldRedirectToReserve (remainingBudget corridorLen : Nat) : Bool :=
  remainingBudget ≤ terminalReserve corridorLen

theorem terminal_reserve_at_least_three_and_corridor (corridorLen remainingBudget : Nat) :
    3 ≤ terminalReserve corridorLen ∧ corridorLen ≤ terminalReserve corridorLen ∧
    (remainingBudget ≤ corridorLen → shouldRedirectToReserve remainingBudget corridorLen = true) := by
  refine ⟨Nat.le_max_left .., Nat.le_max_right .., ?_⟩
  intro h
  simp [shouldRedirectToReserve, terminalReserve, Nat.le_trans h (Nat.le_max_right 3 corridorLen)]

end NokoSpec.Core.LoopConvergence
