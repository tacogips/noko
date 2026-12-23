-- The start, settlement, cancellation, abort and recovery relations of
-- `noko task run`. They cover guards, version and fence only, not SQLite
-- atomicity or evidence reads.
namespace TaskRun

-- The largest counter that fits the signed database columns.
def maxCounter : Nat := 9223372036854775807

inductive Phase where
  | idle
  | running
  | settled
  | needsDecision
  | cancelled
deriving DecidableEq

structure State where
  phase : Phase
  version : Nat
  expected : Nat
  fence : Nat
  preflighted : Bool
  blocked : Bool
  leaseHeld : Bool
  finished : Bool
  cancelPending : Bool
  -- an external reconcile fenced the owner and left the task running
  orphaned : Bool
  prior : Bool
  scheduled : Bool
  -- the prior attempt is latest, reconciled, superseded at this fence, has
  -- generation room and was authorized by a human full rerun
  priorClean : Bool
deriving DecidableEq

structure MayStart (s : State) : Prop where
  waiting : s.phase = .idle
  preflighted : s.preflighted = true
  version : s.version = s.expected
  unblocked : s.blocked = false
  uncancelled : s.cancelPending = false
  history : s.prior = true → s.scheduled = true ∧ s.priorClean = true
  room : s.version + 2 ≤ maxCounter
  fenceRoom : s.fence + 2 ≤ maxCounter

instance (s : State) : Decidable (MayStart s) :=
  decidable_of_iff
    (s.phase = .idle ∧ s.preflighted = true ∧ s.version = s.expected ∧ s.blocked = false ∧
      s.cancelPending = false ∧ (s.prior = true → s.scheduled = true ∧ s.priorClean = true) ∧
      s.version + 2 ≤ maxCounter ∧ s.fence + 2 ≤ maxCounter)
    ⟨fun ⟨a, b, c, d, e, f, g, h⟩ => ⟨a, b, c, d, e, f, g, h⟩,
     fun x => ⟨x.waiting, x.preflighted, x.version, x.unblocked, x.uncancelled, x.history, x.room,
       x.fenceRoom⟩⟩

structure MaySettle (s : State) : Prop where
  running : s.phase = .running
  lease : s.leaseHeld = true
  finished : s.finished = true
  uncancelled : s.cancelPending = false

instance (s : State) : Decidable (MaySettle s) :=
  decidable_of_iff
    (s.phase = .running ∧ s.leaseHeld = true ∧ s.finished = true ∧ s.cancelPending = false)
    ⟨fun ⟨a, b, c, d⟩ => ⟨a, b, c, d⟩,
     fun h => ⟨h.running, h.lease, h.finished, h.uncancelled⟩⟩

structure MayCancel (s : State) : Prop where
  running : s.phase = .running
  lease : s.leaseHeld = true
  asked : s.cancelPending = true

instance (s : State) : Decidable (MayCancel s) :=
  decidable_of_iff (s.phase = .running ∧ s.leaseHeld = true ∧ s.cancelPending = true)
    ⟨fun ⟨a, b, c⟩ => ⟨a, b, c⟩, fun h => ⟨h.running, h.lease, h.asked⟩⟩

structure MayAbort (s : State) : Prop where
  running : s.phase = .running
  lease : s.leaseHeld = true
  uncancelled : s.cancelPending = false

instance (s : State) : Decidable (MayAbort s) :=
  decidable_of_iff (s.phase = .running ∧ s.leaseHeld = true ∧ s.cancelPending = false)
    ⟨fun ⟨a, b, c⟩ => ⟨a, b, c⟩, fun h => ⟨h.running, h.lease, h.uncancelled⟩⟩

structure MayRecover (s : State) : Prop where
  running : s.phase = .running
  unleased : s.leaseHeld = false
  fenced : s.orphaned = true
  uncancelled : s.cancelPending = false

instance (s : State) : Decidable (MayRecover s) :=
  decidable_of_iff
    (s.phase = .running ∧ s.leaseHeld = false ∧ s.orphaned = true ∧ s.cancelPending = false)
    ⟨fun ⟨a, b, c, d⟩ => ⟨a, b, c, d⟩,
     fun h => ⟨h.running, h.unleased, h.fenced, h.uncancelled⟩⟩

def started (s : State) : State :=
  { s with phase := .running, version := s.version + 1, fence := s.fence + 1, leaseHeld := true }

def closed (s : State) : State :=
  { s with phase := .settled, version := s.version + 1, fence := s.fence + 1, leaseHeld := false }

def cancelled (s : State) : State :=
  { s with
    phase := .cancelled, cancelPending := false, version := s.version + 1, fence := s.fence + 1,
    leaseHeld := false }

def aborted (s : State) : State :=
  { s with
    phase := .needsDecision, version := s.version + 1, fence := s.fence + 1, leaseHeld := false }

def recovered (s : State) : State := { s with phase := .needsDecision, orphaned := false }

def startRun (s : State) : State := if MayStart s then started s else s

def settleRun (s : State) : State := if MaySettle s then closed s else s

def cancelRun (s : State) : State := if MayCancel s then cancelled s else s

def abortRun (s : State) : State := if MayAbort s then aborted s else s

def recoverRun (s : State) : State := if MayRecover s then recovered s else s

theorem start_iff (s : State) : startRun s ≠ s ↔ MayStart s := by
  unfold startRun
  constructor
  · intro changed
    split at changed
    next h => exact h
    next => exact absurd rfl changed
  · intro h same
    simp only [h, ite_true] at same
    have phase := congrArg State.phase same
    simp only [started] at phase
    rw [h.waiting] at phase
    cases phase

theorem no_premature_settlement (s : State) : settleRun s ≠ s ↔ MaySettle s := by
  unfold settleRun
  constructor
  · intro changed
    split at changed
    next h => exact h
    next => exact absurd rfl changed
  · intro h same
    simp only [h, ite_true] at same
    have phase := congrArg State.phase same
    simp only [closed] at phase
    rw [h.running] at phase
    cases phase

theorem start_advances_once {s : State} (h : MayStart s) :
    (startRun s).phase = .running ∧ (startRun s).version = s.version + 1 ∧
      (startRun s).fence = s.fence + 1 := by
  unfold startRun
  simp only [h, ite_true]
  exact ⟨rfl, rfl, rfl⟩

theorem second_start_refused {s : State} (h : MayStart s) : startRun (startRun s) = startRun s := by
  have running := (start_advances_once h).1
  have gone : ¬ MayStart (startRun s) := by
    intro again
    have waiting := again.waiting
    rw [running] at waiting
    cases waiting
  generalize startRun s = n at gone ⊢
  unfold startRun
  split
  next again => exact absurd again gone
  next => rfl

theorem no_second_settlement {s : State} (h : MaySettle s) :
    settleRun (settleRun s) = settleRun s := by
  have ended : (settleRun s).phase = .settled := by
    simp only [settleRun, h, ite_true, closed]
  have gone : ¬ MaySettle (settleRun s) := by
    intro again
    have running := again.running
    rw [ended] at running
    cases running
  generalize settleRun s = n at gone ⊢
  unfold settleRun
  split
  next again => exact absurd again gone
  next => rfl

theorem cancel_closes {s : State} (h : MayCancel s) :
    (cancelRun s).phase = .cancelled ∧ (cancelRun s).leaseHeld = false ∧
      (cancelRun s).cancelPending = false := by
  unfold cancelRun
  simp only [h, ite_true]
  exact ⟨rfl, rfl, rfl⟩

theorem abort_leaves_a_decision {s : State} (h : MayAbort s) :
    (abortRun s).phase = .needsDecision ∧ (abortRun s).leaseHeld = false := by
  unfold abortRun
  simp only [h, ite_true]
  exact ⟨rfl, rfl⟩

theorem recovery_leaves_a_decision {s : State} (h : MayRecover s) :
    (recoverRun s).phase = .needsDecision ∧ (recoverRun s).version = s.version ∧
      (recoverRun s).fence = s.fence := by
  unfold recoverRun
  simp only [h, ite_true]
  exact ⟨rfl, rfl, rfl⟩

-- Whatever the cancellation flag says, the owner of a running task can close it.
theorem owner_is_never_stuck {s : State} (running : s.phase = .running)
    (lease : s.leaseHeld = true) : MayCancel s ∨ MayAbort s := by
  cases asked : s.cancelPending
  · exact Or.inr ⟨running, lease, asked⟩
  · exact Or.inl ⟨running, lease, asked⟩

end TaskRun
