import Std

namespace NokoSpec.Runtime.RemoteReport

structure Lease where
  digest : String
  fence : Nat
  expiresAt : Nat
  deriving DecidableEq, Repr

structure Report where
  digest : String
  fence : Nat
  payload : String
  now : Nat
  deriving DecidableEq, Repr

structure Receipt where
  lease : Lease
  payload : String
  deriving DecidableEq, Repr

structure State where
  liveLease : Option Lease
  receipt : Option Receipt
  reconciliationWrites : Nat
  deriving DecidableEq, Repr

inductive Outcome where
  | unauthorized | conflict | committed | replayed
  deriving DecidableEq, Repr

def matchesLive (lease : Lease) (report : Report) : Bool :=
  decide (report.digest = lease.digest ∧ report.fence = lease.fence ∧ report.now < lease.expiresAt)

-- Snapshot, continuation, cancellation and disposition validity is established
-- by the transaction before taking its write branch.
def reconcile (state : State) (report : Report) (validDisposition : Bool) : State × Outcome :=
  match state.receipt, state.liveLease with
  | some receipt, _ =>
      if !matchesLive receipt.lease report then (state, .unauthorized)
      else if report.payload = receipt.payload then (state, .replayed)
      else (state, .conflict)
  | none, none => (state, .unauthorized)
  | none, some lease =>
      if !matchesLive lease report then (state, .unauthorized)
      else if !validDisposition then (state, .conflict)
      else (⟨none, some ⟨lease, report.payload⟩, state.reconciliationWrites + 1⟩, .committed)

theorem exact_retry_preserves_state (state : State) (receipt : Receipt) (report : Report)
    (valid : Bool) (recorded : state.receipt = some receipt)
    (matching : matchesLive receipt.lease report = true) (payload : report.payload = receipt.payload) :
    reconcile state report valid = (state, .replayed) := by
  simp [reconcile, recorded, matching, payload]

theorem different_retry_preserves_state (state : State) (receipt : Receipt) (report : Report)
    (valid : Bool) (recorded : state.receipt = some receipt)
    (matching : matchesLive receipt.lease report = true) (payload : report.payload ≠ receipt.payload) :
    reconcile state report valid = (state, .conflict) := by
  simp [reconcile, recorded, matching, payload]

theorem expired_receipt_denies_retry (state : State) (receipt : Receipt) (report : Report)
    (valid : Bool) (recorded : state.receipt = some receipt) (elapsed : receipt.lease.expiresAt ≤ report.now) :
    reconcile state report valid = (state, .unauthorized) := by
  simp [reconcile, recorded, matchesLive, Nat.not_lt.mpr elapsed]

theorem unbound_live_report_has_no_effect (state : State) (lease : Lease) (report : Report)
    (valid : Bool) (unsettled : state.receipt = none) (live : state.liveLease = some lease)
    (unbound : matchesLive lease report = false) :
    reconcile state report valid = (state, .unauthorized) := by
  simp [reconcile, unsettled, live, unbound]

theorem commit_then_exact_retry_writes_once (state : State) (lease : Lease) (report : Report)
    (validRetry : Bool) (unsettled : state.receipt = none) (live : state.liveLease = some lease)
    (matching : matchesLive lease report = true) :
    let (committed, outcome) := reconcile state report true
    outcome = .committed ∧ committed.liveLease = none ∧
      committed.reconciliationWrites = state.reconciliationWrites + 1 ∧
      reconcile committed report validRetry = (committed, .replayed) := by
  simp [reconcile, unsettled, live, matching]

-- The report adapter requests runtime evidence only after checking the durable
-- lease and snapshot. An existing receipt always uses the replay/denial path.
def runtimeCallbacksAllowed (state : State) (report : Report) (validSnapshot : Bool) : Bool :=
  match state.receipt, state.liveLease with
  | none, some lease => matchesLive lease report && validSnapshot
  | _, _ => false

theorem receipt_never_invokes_runtime_callbacks (state : State) (receipt : Receipt)
    (report : Report) (validSnapshot : Bool) (recorded : state.receipt = some receipt) :
    runtimeCallbacksAllowed state report validSnapshot = false := by
  simp [runtimeCallbacksAllowed, recorded]

theorem callbacks_require_fresh_authenticated_binding (state : State) (report : Report)
    (validSnapshot : Bool) (admitted : runtimeCallbacksAllowed state report validSnapshot = true) :
    state.receipt = none ∧ validSnapshot = true ∧
      ∃ lease, state.liveLease = some lease ∧ matchesLive lease report = true := by
  cases recorded : state.receipt with
  | some receipt =>
      rw [receipt_never_invokes_runtime_callbacks state receipt report validSnapshot recorded] at admitted
      contradiction
  | none =>
      cases live : state.liveLease with
      | none => simp [runtimeCallbacksAllowed, recorded, live] at admitted
      | some lease =>
          simp [runtimeCallbacksAllowed, recorded, live, Bool.and_eq_true] at admitted
          exact ⟨rfl, admitted.2, lease, rfl, admitted.1⟩

-- A durable suspension candidate is bound to the live fence and the exact
-- persisted snapshot. Reconciliation additionally requires the same packet.
structure SuspensionEvidence where
  fence : Nat
  snapshotDigest : String
  packetDigest : String

def suspendedReconciliationAllowed (state : State) (report : Report)
    (staged : Option SuspensionEvidence) (snapshotDigest packetDigest : String) : Bool :=
  match staged with
  | none => false
  | some evidence =>
      runtimeCallbacksAllowed state report
        (decide (evidence.fence = report.fence ∧ evidence.snapshotDigest = snapshotDigest)) &&
        decide (evidence.packetDigest = packetDigest)

theorem unstaged_suspension_cannot_reconcile (state : State) (report : Report)
    (snapshotDigest packetDigest : String) :
    suspendedReconciliationAllowed state report none snapshotDigest packetDigest = false := by
  rfl

theorem suspension_reconciliation_requires_exact_candidate
    (state : State) (report : Report) (staged : Option SuspensionEvidence)
    (snapshotDigest packetDigest : String)
    (admitted : suspendedReconciliationAllowed state report staged snapshotDigest packetDigest = true) :
    ∃ evidence, staged = some evidence ∧ evidence.fence = report.fence ∧
      evidence.snapshotDigest = snapshotDigest ∧ evidence.packetDigest = packetDigest := by
  cases bound : staged with
  | none => simp [suspendedReconciliationAllowed, bound] at admitted
  | some evidence =>
      simp [suspendedReconciliationAllowed, bound, Bool.and_eq_true] at admitted
      have matched := (callbacks_require_fresh_authenticated_binding state report _ admitted.1).2.1
      have identity : evidence.fence = report.fence ∧ evidence.snapshotDigest = snapshotDigest := by
        simpa using matched
      exact ⟨evidence, rfl, identity.1, identity.2, admitted.2⟩

-- The host can supersede an undeliverable immediate handover only after expiry.
structure HandoverOwnerBinding where
  task : String
  attempt : String
  session : String
  host : String
  fence : Nat
  request : String
  deriving DecidableEq, Repr

structure PendingOwnerLoss where
  binding : HandoverOwnerBinding
  expiresAt : Nat
  immediateHandoverPending : Bool
  deriving DecidableEq, Repr

inductive OwnerLossResult where
  | denied (pending : PendingOwnerLoss)
  | fenced (request : String) (newFence : Nat)
  deriving DecidableEq, Repr

-- This models admission and the committed outcome of the reconciliation
-- transaction. Storage failure retains the input just as a denial does.
def reconcileExpiredOwner (pending : PendingOwnerLoss) (expected : HandoverOwnerBinding)
    (now : Nat) (authorized durableCommit : Bool) : OwnerLossResult :=
  if authorized ∧ durableCommit ∧ pending.immediateHandoverPending ∧
      pending.binding = expected ∧ pending.expiresAt < now
  then .fenced pending.binding.request (pending.binding.fence + 1)
  else .denied pending

theorem owner_loss_requires_expiry (pending : PendingOwnerLoss)
    (expected : HandoverOwnerBinding) (now : Nat) (authorized durableCommit : Bool)
    (early : now ≤ pending.expiresAt) :
    reconcileExpiredOwner pending expected now authorized durableCommit = .denied pending := by
  simp [reconcileExpiredOwner, Nat.not_lt.mpr early]

theorem unmatched_owner_loss_preserves_request (pending : PendingOwnerLoss)
    (expected : HandoverOwnerBinding) (now : Nat) (authorized durableCommit : Bool)
    (mismatch : pending.binding ≠ expected) :
    reconcileExpiredOwner pending expected now authorized durableCommit = .denied pending := by
  simp [reconcileExpiredOwner, mismatch]

theorem owner_loss_rollback_preserves_request (pending : PendingOwnerLoss)
    (expected : HandoverOwnerBinding) (now : Nat) (authorized : Bool) :
    reconcileExpiredOwner pending expected now authorized false = .denied pending := by
  simp [reconcileExpiredOwner]

theorem owner_loss_commit_advances_exact_fence (pending : PendingOwnerLoss) (now : Nat)
    (requested : pending.immediateHandoverPending = true) (expired : pending.expiresAt < now) :
    reconcileExpiredOwner pending pending.binding now true true =
      .fenced pending.binding.request (pending.binding.fence + 1) := by
  simp [reconcileExpiredOwner, requested, expired]

-- Operations under the same attempt gate observe the last committed owner.
structure HandoverGateState where
  owner : Option HandoverOwnerBinding
  delivered : Nat
  deriving DecidableEq, Repr

def deliverAtGate (state : HandoverGateState) (expected : HandoverOwnerBinding)
    (admitted : Bool) : HandoverGateState :=
  if state.owner = some expected ∧ admitted then
    { state with delivered := state.delivered + 1 }
  else state

def fenceAtGate (state : HandoverGateState) (expected : HandoverOwnerBinding)
    (commit : Bool) : HandoverGateState :=
  if state.owner = some expected ∧ commit then
    { state with owner := none }
  else state

theorem delivery_after_committed_fence_has_no_effect (state : HandoverGateState)
    (expected : HandoverOwnerBinding) (admitted : Bool) (owns : state.owner = some expected) :
    deliverAtGate (fenceAtGate state expected true) expected admitted =
      fenceAtGate state expected true := by
  simp [deliverAtGate, fenceAtGate, owns]

theorem fence_after_admitted_delivery_retains_one_signal (state : HandoverGateState)
    (expected : HandoverOwnerBinding) (owns : state.owner = some expected) :
    let settled := fenceAtGate (deliverAtGate state expected true) expected true
    settled.owner = none ∧ settled.delivered = state.delivered + 1 := by
  simp [deliverAtGate, fenceAtGate, owns]

-- A task operation can own one task gate before entering SQLite. A report
-- may inspect runtime state from SQLite. Neither path waits for another lock
-- while holding the global runtime-state mutex.
inductive HandoverLock where
  | taskGate
  | sqlite
  | runtimeState
  deriving DecidableEq

def HandoverLock.rank : HandoverLock → Nat
  | .taskGate => 0
  | .sqlite => 1
  | .runtimeState => 2

def mayWaitFor (held next : HandoverLock) : Prop :=
  held.rank < next.rank

theorem runtime_state_never_waits_on_a_second_lock (next : HandoverLock) :
    ¬ mayWaitFor .runtimeState next := by
  cases next <;> simp [mayWaitFor, HandoverLock.rank]

theorem handover_lock_waits_cannot_cycle (first last : HandoverLock)
    (forward : mayWaitFor first last) : ¬ mayWaitFor last first := by
  exact Nat.not_lt_of_ge (Nat.le_of_lt forward)

theorem handover_lock_wait_order_is_transitive (first middle last : HandoverLock)
    (forward : mayWaitFor first middle) (onward : mayWaitFor middle last) :
    mayWaitFor first last := by
  exact Nat.lt_trans forward onward

end NokoSpec.Runtime.RemoteReport
