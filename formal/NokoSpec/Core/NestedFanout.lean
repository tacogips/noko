import NokoSpec.Common.ListLemmas

namespace NokoSpec.Core.NestedFanout

inductive JournalPhase where
  | prepared | childTerminal | delivered | recoveryRequired
  deriving DecidableEq, Repr

def phaseRank : JournalPhase → Nat
  | .prepared => 0 | .childTerminal => 1 | .delivered => 2 | .recoveryRequired => 3

structure ReservationRecord where
  digest : Nat
  phase : JournalPhase
  parentDelivered : Bool
  deriving DecidableEq, Repr

def reserve (existing : Option ReservationRecord) (incomingDigest : Nat) : Except Unit ReservationRecord :=
  match existing with
  | none => .ok ⟨incomingDigest, .prepared, false⟩
  | some rec => if incomingDigest = rec.digest then .ok rec else .error ()

def advancePhase (cur next : JournalPhase) : Option JournalPhase :=
  if phaseRank cur ≤ phaseRank next ∧ ¬ (cur = .delivered ∧ next = .recoveryRequired)
  then some next else none

def canRunChildEffect (phase : JournalPhase) : Bool :=
  phase != .recoveryRequired && phase != .delivered

def deliverParent (rec : ReservationRecord) : ReservationRecord × Nat :=
  if rec.parentDelivered then (rec, 0) else ({ rec with parentDelivered := true }, 1)

inductive BranchStatus where
  | created | running | suspended | completed | failedMaxSteps | failedOther | cancelled
  deriving DecidableEq, Repr
inductive BranchDisposition where
  | resumable | terminalCompleted | terminalFailed | activeRunning
  deriving DecidableEq, Repr

def classifyFanoutBranchState : BranchStatus → BranchDisposition
  | .suspended | .failedMaxSteps => .resumable
  | .completed => .terminalCompleted
  | .failedOther | .cancelled => .terminalFailed
  | .created | .running => .activeRunning

def canSettleLocalBoundary (atJoinStep : Bool) (innerHandoffsDelivered : List Bool) : Bool :=
  atJoinStep && innerHandoffsDelivered.all id

theorem phase_advance_monotone (cur next p : JournalPhase)
    (h : advancePhase cur next = some p) : phaseRank cur ≤ phaseRank p := by
  unfold advancePhase at h
  split at h <;> simp_all

theorem reserve_idempotent_same_digest (rec : ReservationRecord) :
    reserve (some rec) rec.digest = .ok rec := by simp [reserve]

theorem reserve_conflict_on_divergence (rec : ReservationRecord) (d : Nat)
    (h : d ≠ rec.digest) : reserve (some rec) d = .error () := by simp [reserve, h]

theorem parent_delivery_at_most_once (rec : ReservationRecord) (h : rec.parentDelivered = true) :
    (deliverParent rec).2 = 0 := by simp [deliverParent, h]

theorem repeated_delivery_emits_no_second_message (rec : ReservationRecord) :
    (deliverParent (deliverParent rec).1).2 = 0 := by
  cases h : rec.parentDelivered <;> simp [deliverParent, h]

theorem delivered_cannot_be_fenced : advancePhase .delivered .recoveryRequired = none := by rfl

theorem post_fence_excludes_child_effect : canRunChildEffect .recoveryRequired = false := by rfl

theorem resumable_fanout_never_terminalized :
    classifyFanoutBranchState .suspended = .resumable ∧
    classifyFanoutBranchState .failedMaxSteps = .resumable := by exact ⟨rfl, rfl⟩

theorem local_boundary_requires_all_inner_handoffs (atJoin : Bool) (hs : List Bool)
    (h : canSettleLocalBoundary atJoin hs = true) : ∀ b ∈ hs, b = true := by
  simp [canSettleLocalBoundary, List.all_eq_true] at h
  intro b hb
  cases b <;> simp_all

end NokoSpec.Core.NestedFanout
