/- Decisions of odin/specialist. SQL atomicity and integer bounds are checked
   by the native and process tests, not here. -/

namespace Specialist

inductive TaskState where
  | queued
  | running
  | needsClarification
  | cancelRequested
  | completed
  | failed
  | cancelled
  deriving DecidableEq

def cancelAdmit : TaskState → Bool
  | .queued => true
  | .running => true
  | .needsClarification => true
  | _ => false

def cancelStep (s : TaskState) : TaskState :=
  if cancelAdmit s then .cancelRequested else s

theorem cancel_consumes_eligibility (s : TaskState) :
    cancelAdmit (cancelStep s) = false := by
  cases s <;> rfl

/-- A job with at most one accepted reconciliation. -/
structure Job where
  state : TaskState
  receipt : Option Nat
  effects : Nat

def reconcile (job : Job) (tuple : Nat) : Job :=
  match job.receipt with
  | some _ => job
  | none => { state := .failed, receipt := some tuple, effects := job.effects + 1 }

def reconcileAll (job : Job) : List Nat → Job
  | [] => job
  | tuple :: rest => reconcileAll (reconcile job tuple) rest

theorem settled_is_stable (job : Job) (old : Nat) (h : job.receipt = some old)
    (requests : List Nat) : reconcileAll job requests = job := by
  induction requests with
  | nil => rfl
  | cons tuple rest ih =>
    have same : reconcile job tuple = job := by
      simp only [reconcile, h]
    show reconcileAll (reconcile job tuple) rest = job
    rw [same]
    exact ih

theorem at_most_one_effect (job : Job) (h : job.receipt = none) (tuple : Nat)
    (rest : List Nat) : (reconcileAll job (tuple :: rest)).effects = job.effects + 1 := by
  have first : reconcile job tuple =
      { state := .failed, receipt := some tuple, effects := job.effects + 1 } := by
    simp only [reconcile, h]
  show (reconcileAll (reconcile job tuple) rest).effects = job.effects + 1
  rw [first]
  rw [settled_is_stable { state := .failed, receipt := some tuple, effects := job.effects + 1 } tuple rfl rest]

inductive DispatchState where
  | prepared
  | running
  | completed
  | recoveryRequired
  deriving DecidableEq

inductive LaunchPhase where
  | preflighted
  | launchAuthorized
  | monitorBound
  | nodeStarted
  deriving DecidableEq

/-- One claimed task with at most one dispatch. -/
structure Attempt where
  state : TaskState
  version : Nat
  dispatch : Option DispatchState
  phase : LaunchPhase

def launchAdmit (a : Attempt) : Bool :=
  decide (a.state = .queued) && (decide (a.dispatch = none) || decide (a.dispatch = some .prepared))

def launchStep (a : Attempt) : Attempt :=
  if launchAdmit a then
    { state := .running, version := a.version + 1, dispatch := some .running, phase := .nodeStarted }
  else a

def cancelAttempt (a : Attempt) : Attempt :=
  if cancelAdmit a.state then { a with state := .cancelRequested, version := a.version + 1 } else a

def finishAdmit (a : Attempt) (expected : Nat) : Bool :=
  decide (a.state = .running) && decide (a.version = expected) && decide (a.dispatch = some .running)

def finishStep (a : Attempt) (expected : Nat) (succeeded : Bool) : Attempt :=
  if finishAdmit a expected then
    { a with
      state := if succeeded then .completed else .failed
      version := a.version + 1
      dispatch := some (if succeeded then .completed else .recoveryRequired) }
  else a

theorem launch_consumes_eligibility (a : Attempt) (h : launchAdmit a = true) :
    launchAdmit (launchStep a) = false := by
  have ran : launchStep a =
      { state := .running, version := a.version + 1, dispatch := some .running, phase := .nodeStarted } := by
    simp [launchStep, h]
  exact (congrArg launchAdmit ran).trans rfl

theorem stale_finish_rejected_after_cancel (a : Attempt) (h : a.state = .running)
    (succeeded : Bool) :
    finishAdmit (cancelAttempt a) a.version = false ∧
      finishStep (cancelAttempt a) a.version succeeded = cancelAttempt a := by
  have stopped : cancelAttempt a =
      { a with state := .cancelRequested, version := a.version + 1 } := by
    simp [cancelAttempt, cancelAdmit, h]
  have refused : finishAdmit (cancelAttempt a) a.version = false :=
    (congrArg (fun x => finishAdmit x a.version) stopped).trans rfl
  refine ⟨refused, ?_⟩
  simp [finishStep, refused]

/-- A cancel is settled only while no dispatch has started. -/
def settleAdmit (a : Attempt) : Bool :=
  decide (a.state = .cancelRequested) && (decide (a.dispatch = none) || decide (a.dispatch = some .prepared))

def settleStep (a : Attempt) : Attempt :=
  if settleAdmit a then
    { a with
      state := .cancelled
      version := a.version + 1
      dispatch := if a.dispatch = some .prepared then some .completed else a.dispatch }
  else a

theorem settle_never_relaunches (a : Attempt) (h : settleAdmit a = true) :
    launchAdmit (settleStep a) = false := by
  have moved : settleStep a =
      { a with
        state := .cancelled
        version := a.version + 1
        dispatch := if a.dispatch = some .prepared then some .completed else a.dispatch } := by
    simp [settleStep, h]
  exact (congrArg launchAdmit moved).trans rfl

theorem started_cancel_is_not_settled (a : Attempt) (h : launchAdmit a = true) :
    settleStep (cancelAttempt (launchStep a)) = cancelAttempt (launchStep a) := by
  have ran : launchStep a =
      { state := .running, version := a.version + 1, dispatch := some .running, phase := .nodeStarted } := by
    simp [launchStep, h]
  rw [ran] <;> rfl

#print axioms Specialist.settle_never_relaunches
#print axioms Specialist.started_cancel_is_not_settled
#print axioms Specialist.launch_consumes_eligibility
#print axioms Specialist.stale_finish_rejected_after_cancel
#print axioms Specialist.cancel_consumes_eligibility
#print axioms Specialist.settled_is_stable
#print axioms Specialist.at_most_one_effect

end Specialist
