namespace NokoSpec.Services.BotDroneLifecycle

/-- Unified Drone lifecycle state separating cancel intent (`cancelling`) from confirmed teardown (`cancelled`). -/
inductive DroneState where
  | queued
  | starting
  | running
  | stalled
  | waitingUser
  | disconnected
  | cancelling
  | completed
  | failedStalled
  | failedError
  | cancelled
  deriving DecidableEq, Repr

def isTerminal : DroneState → Bool
  | .completed => true
  | .failedStalled => true
  | .failedError => true
  | .cancelled => true
  | _ => false

/-- D18 watchdog counter state driving exhaustion deterministically. -/
structure WatchdogBudget where
  nudgesUsed : Nat
  maxNudges : Nat
  restartsUsed : Nat
  maxRestarts : Nat
  deriving DecidableEq, Repr

def isWatchdogExhausted (w : WatchdogBudget) : Bool :=
  w.nudgesUsed ≥ w.maxNudges && w.restartsUsed ≥ w.maxRestarts

inductive DroneEvent where
  | placed
  | firstProgress
  | stallDetected
  | stallRecovered
  | watchdogTick (budget : WatchdogBudget)
  | escalationOpened
  | escalationAnswered
  | nodeLost
  | nodeReconnected
  | cancelRequested
  | cancelTeardownConfirmed
  | completeOk
  | failError
  deriving DecidableEq, Repr

def stepDrone (s : DroneState) (ev : DroneEvent) : DroneState :=
  if isTerminal s then s
  else
    match s, ev with
    | .queued, .placed => .starting
    | .starting, .firstProgress => .running
    | .running, .stallDetected => .stalled
    | .stalled, .stallRecovered => .running
    | .stalled, .watchdogTick w => if isWatchdogExhausted w then .failedStalled else .stalled
    | .running, .escalationOpened => .waitingUser
    | .waitingUser, .escalationAnswered => .running
    | .waitingUser, .nodeLost => .disconnected
    | .running, .nodeLost => .disconnected
    | .stalled, .nodeLost => .disconnected
    | .disconnected, .nodeReconnected => .running
    | .running, .completeOk => .completed
    | _, .cancelRequested => .cancelling
    | .cancelling, .cancelTeardownConfirmed => .cancelled
    | _, .failError => .failedError
    | st, _ => st

theorem terminal_drone_states_absorbing (s : DroneState) (ev : DroneEvent) :
    isTerminal s = true → stepDrone s ev = s := by
  intro h
  simp [stepDrone, h]

theorem watchdog_exhaustion_terminates_stalled_attempt (w : WatchdogBudget) :
    isWatchdogExhausted w = true →
    stepDrone .stalled (.watchdogTick w) = .failedStalled ∧
    isTerminal (stepDrone .stalled (.watchdogTick w)) = true := by
  intro hEx
  simp [stepDrone, isTerminal, hEx]

theorem waiting_user_transitions_to_disconnected_on_node_loss :
    stepDrone .waitingUser .nodeLost = .disconnected := by
  rfl

theorem cancel_requires_confirmed_teardown_before_terminal (s : DroneState) :
    isTerminal s = false →
    stepDrone s .cancelRequested = .cancelling ∧
    isTerminal (stepDrone s .cancelRequested) = false ∧
    stepDrone (stepDrone s .cancelRequested) .cancelTeardownConfirmed = .cancelled := by
  intro hNotTerm
  cases s <;> simp [isTerminal, stepDrone] at hNotTerm ⊢

/-- Atomic escalation store keyed by `(attemptId, requestId)` enforcing single resolution. -/
inductive EscalationStatus where
  | pending
  | answered (optionId : Nat)
  | cancelled
  deriving DecidableEq, Repr

structure EscalationRecord where
  attemptId : Nat
  requestId : Nat
  status : EscalationStatus
  deriving DecidableEq, Repr

def resolveEscalation (rec : EscalationRecord) (attemptId requestId optionId : Nat) :
    Option EscalationRecord :=
  if rec.status == .pending && rec.attemptId == attemptId && rec.requestId == requestId then
    some { rec with status := .answered optionId }
  else
    none

theorem escalation_resolved_at_most_once (rec rec' : EscalationRecord) (a r o1 o2 : Nat) :
    resolveEscalation rec a r o1 = some rec' →
    resolveEscalation rec' a r o2 = none := by
  intro h
  unfold resolveEscalation at h
  split at h
  · cases h
    simp [resolveEscalation]
  · cases h

/-- Strictly typed receipt delivered to Main Bot (includes terminal status; zero untrusted free text). -/
inductive DroneTerminalStatus where
  | completed
  | failedStalled
  | failedError
  | cancelled
  deriving DecidableEq, Repr

structure DroneCompletionReceipt where
  droneId : Nat
  topicId : Nat
  terminalStatus : DroneTerminalStatus
  exitCode : Option Int
  stepsCompleted : Nat
  artifactCount : Nat
  outputRefId : Nat
  deriving DecidableEq, Repr

/-- Canonical server-owned output store (never trusts caller-supplied Topic label). -/
structure StoredOutput where
  outputRefId : Nat
  canonicalTopicId : Nat
  deriving DecidableEq, Repr

def resolveAuthorizedOutput (store : List StoredOutput) (allowedTopics : List Nat) (refId : Nat) :
    Option StoredOutput :=
  match store.find? (fun o => o.outputRefId == refId) with
  | some out => if allowedTopics.contains out.canonicalTopicId then some out else none
  | none => none

theorem canonical_output_lookup_blocks_unauthorized_topic
    (store : List StoredOutput) (allowed : List Nat) (refId : Nat) (out : StoredOutput) :
    resolveAuthorizedOutput store allowed refId = some out →
    out.canonicalTopicId ∈ allowed := by
  intro h
  unfold resolveAuthorizedOutput at h
  cases hFind : store.find? (fun o => o.outputRefId == refId) with
  | none => simp [hFind] at h
  | some found =>
      simp [hFind] at h
      rcases h with ⟨hIn, hEq⟩
      subst hEq
      exact hIn

/-- Workflow capabilities derive mutability mechanically (cannot be spoofed by caller). -/
structure WorkflowCaps where
  writesWorkspace : Bool
  runsMutatingCommand : Bool
  mutatingPlugin : Bool
  deriving DecidableEq, Repr

def isMutatingWorkflow (c : WorkflowCaps) : Bool :=
  c.writesWorkspace || c.runsMutatingCommand || c.mutatingPlugin

inductive WorkflowOrigin where
  | registered
  | archetype
  | generated
  deriving DecidableEq, Repr

structure LaunchDigest where
  workflowDigest : Nat
  paramsDigest : Nat
  workspaceDigest : Nat
  executorId : Nat
  policyDigest : Nat
  deriving DecidableEq, Repr

structure ResolvedLaunch where
  origin : WorkflowOrigin
  caps : WorkflowCaps
  staticValid : Bool
  policySatisfied : Bool
  digest : LaunchDigest
  deriving DecidableEq, Repr

structure ApprovalToken where
  approvedDigest : LaunchDigest
  revoked : Bool
  deriving DecidableEq, Repr

def canExecuteLaunch (plan : ResolvedLaunch) (approval : Option ApprovalToken) : Bool :=
  plan.staticValid
    && plan.policySatisfied
    && (!isMutatingWorkflow plan.caps ||
        match approval with
        | some tok => !tok.revoked && tok.approvedDigest == plan.digest
        | none => false)

theorem mutating_launch_requires_exact_unrevoked_approval
    (plan : ResolvedLaunch) (approval : Option ApprovalToken) :
    isMutatingWorkflow plan.caps = true →
    canExecuteLaunch plan approval = true →
    ∃ tok, approval = some tok ∧ tok.revoked = false ∧ tok.approvedDigest = plan.digest := by
  intro hMut hExec
  unfold canExecuteLaunch at hExec
  cases approval with
  | none => simp [hMut] at hExec
  | some tok =>
      simp [hMut] at hExec
      rcases hExec with ⟨⟨_, _⟩, hRev, hDig⟩
      exact ⟨tok, rfl, hRev, hDig⟩

theorem drift_or_revocation_blocks_mutating_launch
    (plan : ResolvedLaunch) (tok : ApprovalToken) :
    isMutatingWorkflow plan.caps = true →
    (tok.revoked = true ∨ tok.approvedDigest ≠ plan.digest) →
    canExecuteLaunch plan (some tok) = false := by
  intro hMut hBad
  rcases hBad with hRev | hNe
  · simp [canExecuteLaunch, hMut, hRev]
  · have hBeq : (tok.approvedDigest == plan.digest) = false := beq_false_of_ne hNe
    simp [canExecuteLaunch, hMut, hBeq]

end NokoSpec.Services.BotDroneLifecycle
