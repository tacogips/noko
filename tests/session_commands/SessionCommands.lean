/-
The decision of `odin/sessioncli/decide.odin`
(docs/migration/noko-legacy-sessioncli-compatibility.md) and the effect of each
authorized mutation on one stored session. A finished-session reply and every
mutation need a found, locally owned, live and unlocked session. A mutation also
needs the revision the caller read.
-/
namespace SessionCommands

inductive Verb where
  | cont | progress | rerun | resume | stepRuns
  deriving DecidableEq

inductive Status where
  | created | running | suspended | completed | failed | cancelled
  deriving DecidableEq

inductive Owner where
  | unrecorded | localOwner | other
  deriving DecidableEq

inductive Retirement where
  | live | session | messages
  deriving DecidableEq

inductive Message where
  | absent | empty | nonempty
  deriving DecidableEq

structure Facts where
  verb : Verb
  found : Bool
  status : Status
  owner : Owner
  retirement : Retirement
  locked : Bool
  message : Message
  cancelInterrupted : Bool
  acknowledged : Bool
  revisionMatch : Bool
  hasWorkflow : Bool
  claimed : Bool
  workOwned : Bool
  fanoutChild : Bool
  unknownStep : Bool
  ackMatches : Bool
  pendingConflict : Bool
  sameContinuation : Bool
  supported : Bool
  targetValid : Bool

inductive Reply where
  | unavailable | showProgress | showStepRuns | completed | cancelled | undelivered
  | missing | retired | messagesRetired | isLocked | exclusive
  | cancelInterrupted | resumeSession | continueAppend | continueDedup | rerunSession
  | notInterrupted | staleRevision | ackRefused | continuePending | continueUnsupported
  | notSettled | unreachableStep
  deriving DecidableEq

def finished (s : Status) : Bool :=
  s == .completed || s == .cancelled

def report (s : Status) : Reply :=
  if s == .completed then .completed else .cancelled

def resume (f : Facts) : Reply :=
  if !f.hasWorkflow then .unavailable
  else if !f.revisionMatch then .staleRevision
  else if (f.acknowledged || f.unknownStep) && !f.ackMatches then .ackRefused
  else .resumeSession

def cancel (f : Facts) : Reply :=
  if f.acknowledged then .exclusive
  else if !f.revisionMatch then .staleRevision
  else if f.status != .running || !f.claimed || f.workOwned || f.fanoutChild then .notInterrupted
  else .cancelInterrupted

def deliver (f : Facts) : Reply :=
  if !f.hasWorkflow then .unavailable
  else if !f.revisionMatch then .staleRevision
  else if !(f.status == .suspended || (f.status == .running && !f.unknownStep)) then .continueUnsupported
  else if f.sameContinuation then .continueDedup
  else if f.pendingConflict then .continuePending
  else if !f.supported then .continueUnsupported
  else .continueAppend

def rerun (f : Facts) : Reply :=
  if !f.hasWorkflow then .unavailable
  else if !f.revisionMatch then .staleRevision
  else if f.status == .created || f.status == .running then .notSettled
  else if !f.targetValid then .unreachableStep
  else .rerunSession

def admitted (f : Facts) : Reply :=
  match f.verb with
  | .rerun => rerun f
  | .resume =>
    if f.cancelInterrupted then cancel f
    else if finished f.status then report f.status
    else resume f
  | .cont =>
    if finished f.status then
      (if f.message == .nonempty then .undelivered else report f.status)
    else if f.message == .nonempty then deliver f
    else resume f
  | .progress => .unavailable
  | .stepRuns => .unavailable

def admission (f : Facts) : Reply :=
  match f.retirement with
  | .session => .retired
  | .messages => .messagesRetired
  | .live => if f.locked then .isLocked else admitted f

def answer (f : Facts) : Reply :=
  if f.found == false || f.owner == .other then .missing
  else match f.verb with
  | .progress => .showProgress
  | .stepRuns => .showStepRuns
  | _ => if f.owner == .localOwner then admission f else .missing

def mutating : Reply → Bool
  | .cancelInterrupted | .resumeSession | .continueAppend | .continueDedup | .rerunSession => true
  | _ => false

def reporting : Reply → Bool
  | .completed | .cancelled | .undelivered => true
  | _ => false

def Admitted (f : Facts) : Prop :=
  f.found = true ∧ f.owner = .localOwner ∧ f.retirement = .live ∧ f.locked = false

/-- A reply that reports success or mutates was reached through admission. -/
theorem effect_needs_admission (f : Facts)
    (h : mutating (answer f) = true ∨ reporting (answer f) = true) :
    Admitted f ∧ answer f = admitted f := by
  obtain ⟨verb, found, status, owner, retirement, locked, message, cancelFlag, ack,
    revision, workflow, claimed, work, fanout, unknown, matched, conflict, same, supported, target⟩ := f
  cases found <;> cases owner <;> cases verb <;> cases retirement <;> cases locked <;>
    simp_all [answer, admission, Admitted, mutating, reporting]

/-- A finished-session reply was reached through admission. -/
theorem success_admitted (f : Facts) (h : reporting (answer f) = true) : Admitted f :=
  (effect_needs_admission f (Or.inr h)).1

theorem report_never_mutates (s : Status) :
    reporting (report s) = true ∧ mutating (report s) = false := by
  cases s <;> exact ⟨rfl, rfl⟩

theorem resume_mutation_is_fenced (f : Facts) (h : mutating (resume f) = true) :
    f.revisionMatch = true ∧ f.hasWorkflow = true := by
  unfold resume at h
  cases hw : f.hasWorkflow <;> cases hr : f.revisionMatch <;> simp_all [mutating]

theorem cancel_mutation_is_fenced (f : Facts) (h : mutating (cancel f) = true) :
    f.revisionMatch = true ∧ f.status = .running := by
  unfold cancel at h
  cases ha : f.acknowledged <;> cases hr : f.revisionMatch <;> cases hs : f.status <;>
    simp_all [mutating]

theorem deliver_mutation_is_fenced (f : Facts) (h : mutating (deliver f) = true) :
    f.revisionMatch = true := by
  unfold deliver at h
  cases hw : f.hasWorkflow <;> cases hr : f.revisionMatch <;> simp_all [mutating]

theorem rerun_mutation_is_fenced (f : Facts) (h : mutating (rerun f) = true) :
    f.revisionMatch = true := by
  unfold rerun at h
  cases hw : f.hasWorkflow <;> cases hr : f.revisionMatch <;> simp_all [mutating]

theorem foreign_owner_is_missing (f : Facts) (h : f.owner = .other) : answer f = .missing := by
  unfold answer
  rw [h]
  cases f.found <;> rfl

theorem unrecorded_owner_never_mutates (f : Facts) (h : f.owner = .unrecorded) :
    mutating (answer f) = false := by
  unfold answer
  rw [h]
  cases f.found <;> cases hv : f.verb <;> rfl

/-- One stored session. `delivered` holds continuation commitments. -/
structure Stored where
  revision : Nat
  status : Status
  delivered : List Nat
  children : Nat
  sourceDigest : Nat

def commitReply (s : Stored) (reply : Reply) (commitment : Nat) : Stored :=
  match reply with
  | .cancelInterrupted => { s with revision := s.revision + 1, status := .cancelled }
  | .resumeSession => { s with revision := s.revision + 1 }
  | .continueAppend => { s with revision := s.revision + 1, delivered := commitment :: s.delivered }
  | .continueDedup => { s with revision := s.revision + 1 }
  | .rerunSession => { s with children := s.children + 1 }
  | _ => s

theorem refusal_preserves (s : Stored) (reply : Reply) (commitment : Nat)
    (h : mutating reply = false) : commitReply s reply commitment = s := by
  cases reply <;> first | rfl | cases h

theorem stale_revision_preserves (s : Stored) (commitment : Nat) :
    commitReply s .staleRevision commitment = s := rfl

theorem cancellation_is_terminal (s : Stored) (commitment : Nat) :
    (commitReply s .cancelInterrupted commitment).status = .cancelled := rfl

theorem cancelled_is_not_cancelled_again (f : Facts) (h : f.status = .cancelled) :
    cancel f ≠ .cancelInterrupted := by
  unfold cancel
  cases ha : f.acknowledged <;> cases hr : f.revisionMatch <;> simp [h]

theorem dedup_adds_no_delivery (s : Stored) (commitment : Nat) :
    (commitReply s .continueDedup commitment).delivered = s.delivered := rfl

theorem present_commitment_is_never_appended (f : Facts) (h : f.sameContinuation = true) :
    deliver f ≠ .continueAppend := by
  unfold deliver
  cases hw : f.hasWorkflow <;> cases hr : f.revisionMatch <;> cases hs : f.status <;>
    cases hu : f.unknownStep <;> simp [h]

theorem rerun_keeps_source (s : Stored) (commitment : Nat) :
    (commitReply s .rerunSession commitment).revision = s.revision ∧
    (commitReply s .rerunSession commitment).sourceDigest = s.sourceDigest ∧
    (commitReply s .rerunSession commitment).status = s.status ∧
    (commitReply s .rerunSession commitment).children = s.children + 1 := ⟨rfl, rfl, rfl, rfl⟩

theorem source_digest_is_never_changed (ops : List (Reply × Nat)) (s : Stored) :
    (ops.foldl (fun state op => commitReply state op.1 op.2) s).sourceDigest = s.sourceDigest := by
  induction ops generalizing s with
  | nil => rfl
  | cons op rest ih =>
    have one : (commitReply s op.1 op.2).sourceDigest = s.sourceDigest := by
      cases h : op.1 <;> rfl
    exact (ih (commitReply s op.1 op.2)).trans one

#print axioms effect_needs_admission
#print axioms source_digest_is_never_changed

end SessionCommands
