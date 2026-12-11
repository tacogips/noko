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

/-! ## D27: `serve`-Only Ephemeral Workflow-Instance Monitor & Handover Restart -/

/-- Execution mode distinguishing direct CLI runs (`noko run`) from long-lived daemon (`noko serve`). -/
inductive ExecutionMode where
  | directRun
  | serve
  deriving DecidableEq, Repr

/-- Role of a workflow instance in the supervision hierarchy (`D38`: 1 Bot per Noko instance). -/
inductive InstanceRole where
  | bot
  | drone
  | systemSupervisor
  deriving DecidableEq, Repr

/-- Configurable policy for an ephemeral Monitor Workflow Instance (default 15m = 900s). -/
structure MonitorConfig where
  checkIntervalSeconds : Nat
  maxInterventions : Nat
  maxInstanceRestarts : Nat
  deriving DecidableEq, Repr

/-- Capabilities of a Monitor Workflow Instance (must remain side-effect-free on workspace/external). -/
structure MonitorCapabilities where
  writesWorkspace : Bool
  writesExternal : Bool
  deriving DecidableEq, Repr

def isSideEffectFreeMonitor (c : MonitorCapabilities) : Bool :=
  !c.writesWorkspace && !c.writesExternal

/-- Admission predicate for attaching a Monitor Workflow Instance (`serve`-only, non-recursive, non-terminal). -/
def canAttachMonitorInstance (mode : ExecutionMode) (role : InstanceRole)
    (targetState : DroneState) (cfg : MonitorConfig) : Bool :=
  mode == .serve
    && role != .systemSupervisor
    && !isTerminal targetState
    && decide (cfg.checkIntervalSeconds > 0)

theorem direct_run_never_attaches_monitor
    (role : InstanceRole) (s : DroneState) (cfg : MonitorConfig) :
    canAttachMonitorInstance .directRun role s cfg = false := by
  simp [canAttachMonitorInstance]

theorem system_supervisor_never_monitored
    (mode : ExecutionMode) (s : DroneState) (cfg : MonitorConfig) :
    canAttachMonitorInstance mode .systemSupervisor s cfg = false := by
  simp [canAttachMonitorInstance]

theorem terminal_target_never_attaches_monitor
    (mode : ExecutionMode) (role : InstanceRole) (s : DroneState) (cfg : MonitorConfig) :
    isTerminal s = true → canAttachMonitorInstance mode role s cfg = false := by
  intro hTerm
  simp [canAttachMonitorInstance, hTerm]

/-- Target-owned durable supervision state so monitors hold zero authoritative local state. -/
structure TargetSupervisionRecord where
  targetEpoch : Nat
  state : DroneState
  teardownConfirmed : Bool
  interventionsUsed : Nat
  restartsUsed : Nat
  monitorEpoch : Nat
  hasMonitor : Bool
  deriving DecidableEq, Repr

/-- Redacted handover bundle transferred from a stalled workflow instance to its replacement. -/
structure HandoverBundle where
  sourceEpoch : Nat
  redacted : Bool
  includesSessionContext : Bool
  includesWorkflowLogs : Bool
  deriving DecidableEq, Repr

def isValidHandoverBundle (expectedEpoch : Nat) (b : HandoverBundle) : Bool :=
  b.redacted
    && b.sourceEpoch == expectedEpoch
    && b.includesSessionContext
    && b.includesWorkflowLogs

def reconcileMonitorOnTerminal (rec : TargetSupervisionRecord) : TargetSupervisionRecord :=
  if isTerminal rec.state then
    { rec with hasMonitor := false }
  else
    rec

theorem terminal_target_clears_monitor (rec : TargetSupervisionRecord) :
    isTerminal rec.state = true →
    (reconcileMonitorOnTerminal rec).hasMonitor = false := by
  intro hTerm
  simp [reconcileMonitorOnTerminal, hTerm]

/-- Deleting and recreating a disposable monitor preserves all durable target counters and epochs. -/
def deleteAndRecreateMonitor (mode : ExecutionMode) (role : InstanceRole) (cfg : MonitorConfig)
    (rec : TargetSupervisionRecord) : TargetSupervisionRecord :=
  let deleted := { rec with hasMonitor := false }
  { deleted with
    hasMonitor := canAttachMonitorInstance mode role deleted.state cfg
    monitorEpoch := deleted.monitorEpoch + 1 }

theorem monitor_delete_recreate_preserves_durable_counters
    (mode : ExecutionMode) (role : InstanceRole) (cfg : MonitorConfig)
    (rec : TargetSupervisionRecord) :
    let rec' := deleteAndRecreateMonitor mode role cfg rec
    rec'.interventionsUsed = rec.interventionsUsed ∧
    rec'.restartsUsed = rec.restartsUsed ∧
    rec'.targetEpoch = rec.targetEpoch ∧
    rec'.monitorEpoch = rec.monitorEpoch + 1 := by
  simp [deleteAndRecreateMonitor]

/-- Forced resume/continuation of a completed workflow session under `serve` recreates a fresh monitor. -/
def forcedResumeTarget (mode : ExecutionMode) (role : InstanceRole) (cfg : MonitorConfig)
    (rec : TargetSupervisionRecord) : TargetSupervisionRecord :=
  if mode == .serve && isTerminal rec.state then
    { rec with
      state := .running
      targetEpoch := rec.targetEpoch + 1
      teardownConfirmed := false
      hasMonitor := canAttachMonitorInstance mode role .running cfg
      monitorEpoch := rec.monitorEpoch + 1 }
  else
    rec

theorem forced_resume_in_serve_reattaches_monitor
    (role : InstanceRole) (cfg : MonitorConfig) (rec : TargetSupervisionRecord) :
    role ≠ .systemSupervisor →
    cfg.checkIntervalSeconds > 0 →
    isTerminal rec.state = true →
    let rec' := forcedResumeTarget .serve role cfg rec
    rec'.state = .running ∧
    rec'.hasMonitor = true ∧
    rec'.targetEpoch = rec.targetEpoch + 1 := by
  intro hRole hInterval hTerm
  have hRoleNe : (role != .systemSupervisor) = true := by
    cases role <;> simp at hRole ⊢
  dsimp only [forcedResumeTarget]
  rw [hTerm]
  simp [canAttachMonitorInstance, isTerminal, hRoleNe, hInterval]

inductive MonitorAction where
  | noop
  | cleanupMonitor
  | interveneSession
  | requestTeardownBeforeRestart
  | handoverRestart (newEpoch : Nat)
  | escalateOperator
  deriving DecidableEq, Repr

/-- Helper: terminal states that never trigger instance-level handover restart. -/
def isCleanTerminal : DroneState → Bool
  | .completed => true
  | .failedError => true
  | .cancelled => true
  | _ => false

/-- Admission gate for monitor-driven recovery ticks (`serve`-only, non-recursive, positive interval, side-effect-free). -/
def isEligibleMonitorTick (mode : ExecutionMode) (role : InstanceRole)
    (cfg : MonitorConfig) (caps : MonitorCapabilities) : Bool :=
  mode == .serve
    && role != .systemSupervisor
    && decide (cfg.checkIntervalSeconds > 0)
    && isSideEffectFreeMonitor caps

/-- Deterministic single-tick evaluation for a `serve`-only Monitor Workflow Instance. -/
def evaluateMonitorTick
    (mode : ExecutionMode) (role : InstanceRole) (cfg : MonitorConfig)
    (caps : MonitorCapabilities) (rec : TargetSupervisionRecord)
    (stalledOrExhausted : Bool) (bundle : HandoverBundle) :
    MonitorAction × TargetSupervisionRecord :=
  if isCleanTerminal rec.state then
    (.cleanupMonitor, { rec with hasMonitor := false })
  else if !isEligibleMonitorTick mode role cfg caps then
    (.noop, rec)
  else if rec.state == .failedStalled then
    if rec.restartsUsed < cfg.maxInstanceRestarts then
      if !rec.teardownConfirmed then
        (.requestTeardownBeforeRestart, rec)
      else if isValidHandoverBundle rec.targetEpoch bundle then
        let nextEpoch := rec.targetEpoch + 1
        (.handoverRestart nextEpoch,
          { rec with
            targetEpoch := nextEpoch
            state := .starting
            teardownConfirmed := false
            interventionsUsed := 0
            restartsUsed := rec.restartsUsed + 1 })
      else
        (.escalateOperator, { rec with hasMonitor := false })
    else
      (.escalateOperator, { rec with hasMonitor := false })
  else if !stalledOrExhausted then
    (.noop, rec)
  else if rec.interventionsUsed < cfg.maxInterventions then
    (.interveneSession, { rec with interventionsUsed := rec.interventionsUsed + 1 })
  else if rec.restartsUsed < cfg.maxInstanceRestarts then
    if !rec.teardownConfirmed then
      (.requestTeardownBeforeRestart, { rec with state := .cancelling })
    else if isValidHandoverBundle rec.targetEpoch bundle then
      let nextEpoch := rec.targetEpoch + 1
      (.handoverRestart nextEpoch,
        { rec with
          targetEpoch := nextEpoch
          state := .starting
          teardownConfirmed := false
          interventionsUsed := 0
          restartsUsed := rec.restartsUsed + 1 })
    else
      (.escalateOperator, rec)
  else
    (.escalateOperator, rec)

theorem completed_target_cleans_up_monitor
    (mode : ExecutionMode) (role : InstanceRole) (cfg : MonitorConfig)
    (caps : MonitorCapabilities) (rec : TargetSupervisionRecord)
    (stalled : Bool) (bundle : HandoverBundle) :
    rec.state = .completed →
    evaluateMonitorTick mode role cfg caps rec stalled bundle =
      (.cleanupMonitor, { rec with hasMonitor := false }) := by
  intro hComp
  simp [evaluateMonitorTick, isCleanTerminal, hComp]

theorem failed_stalled_triggers_handover_restart_within_budget
    (role : InstanceRole) (cfg : MonitorConfig)
    (caps : MonitorCapabilities) (rec : TargetSupervisionRecord)
    (bundle : HandoverBundle) :
    role ≠ .systemSupervisor →
    cfg.checkIntervalSeconds > 0 →
    isSideEffectFreeMonitor caps = true →
    rec.state = .failedStalled →
    rec.teardownConfirmed = true →
    rec.restartsUsed < cfg.maxInstanceRestarts →
    bundle.redacted = true →
    bundle.sourceEpoch = rec.targetEpoch →
    bundle.includesSessionContext = true →
    bundle.includesWorkflowLogs = true →
    (evaluateMonitorTick .serve role cfg caps rec false bundle).1 =
      .handoverRestart (rec.targetEpoch + 1) := by
  intro hRole hInt hFree hStalled hTd hBudget hRed hEp hSess hLogs
  have hRoleNe : (role != .systemSupervisor) = true := by
    cases role <;> simp at hRole ⊢
  simp [evaluateMonitorTick, isCleanTerminal, isEligibleMonitorTick, isValidHandoverBundle,
        hStalled, hRoleNe, hInt, hFree, hBudget, hTd, hRed, hEp, hSess, hLogs]

theorem handover_restart_requires_teardown_fence_redaction_and_budget
    (mode : ExecutionMode) (role : InstanceRole) (cfg : MonitorConfig)
    (caps : MonitorCapabilities) (rec rec' : TargetSupervisionRecord)
    (stalled : Bool) (bundle : HandoverBundle) (newEpoch : Nat) :
    evaluateMonitorTick mode role cfg caps rec stalled bundle =
      (.handoverRestart newEpoch, rec') →
    mode = .serve ∧
    role ≠ .systemSupervisor ∧
    isSideEffectFreeMonitor caps = true ∧
    rec.teardownConfirmed = true ∧
    bundle.redacted = true ∧
    bundle.sourceEpoch = rec.targetEpoch ∧
    bundle.includesSessionContext = true ∧
    bundle.includesWorkflowLogs = true ∧
    rec.restartsUsed < cfg.maxInstanceRestarts ∧
    newEpoch = rec.targetEpoch + 1 ∧
    rec'.targetEpoch = rec.targetEpoch + 1 ∧
    rec'.restartsUsed = rec.restartsUsed + 1 := by
  intro h
  unfold evaluateMonitorTick at h
  split at h
  · cases h
  · split at h
    · cases h
    · rename_i _ hGuard
      have hElig : isEligibleMonitorTick mode role cfg caps = true := by
        cases hE : isEligibleMonitorTick mode role cfg caps <;> simp [hE] at hGuard
        rfl
      have hMode : mode = .serve := by
        cases mode <;> simp [isEligibleMonitorTick] at hElig
        rfl
      have hRole : role ≠ .systemSupervisor := by
        intro hEq
        subst hEq
        simp [isEligibleMonitorTick] at hElig
      have hFree : isSideEffectFreeMonitor caps = true := by
        cases hF : isSideEffectFreeMonitor caps <;> simp [isEligibleMonitorTick, hF] at hElig
        rfl
      split at h
      · split at h
        · split at h
          · cases h
          · split at h
            · rename_i _ hBudget hTdNeg hBundle
              cases h
              have hTd : rec.teardownConfirmed = true := by
                cases hT : rec.teardownConfirmed <;> simp [hT] at hTdNeg
                rfl
              simp [isValidHandoverBundle] at hBundle
              rcases hBundle with ⟨⟨⟨hRed, hEp⟩, hSess⟩, hLogs⟩
              exact ⟨hMode, hRole, hFree, hTd, hRed, hEp, hSess, hLogs, hBudget, rfl, rfl, rfl⟩
            · cases h
        · cases h
      · split at h
        · cases h
        · split at h
          · cases h
          · split at h
            · split at h
              · cases h
              · split at h
                · rename_i _ _ _ hBudget hTdNeg hBundle
                  cases h
                  have hTd : rec.teardownConfirmed = true := by
                    cases hT : rec.teardownConfirmed <;> simp [hT] at hTdNeg
                    rfl
                  simp [isValidHandoverBundle] at hBundle
                  rcases hBundle with ⟨⟨⟨hRed, hEp⟩, hSess⟩, hLogs⟩
                  exact ⟨hMode, hRole, hFree, hTd, hRed, hEp, hSess, hLogs, hBudget, rfl, rfl, rfl⟩
                · cases h
            · cases h

theorem exhausted_restarts_never_handover_restart
    (mode : ExecutionMode) (role : InstanceRole) (cfg : MonitorConfig)
    (caps : MonitorCapabilities) (rec : TargetSupervisionRecord)
    (bundle : HandoverBundle) :
    isCleanTerminal rec.state = false →
    isEligibleMonitorTick mode role cfg caps = true →
    rec.interventionsUsed ≥ cfg.maxInterventions →
    rec.restartsUsed ≥ cfg.maxInstanceRestarts →
    (evaluateMonitorTick mode role cfg caps rec true bundle).1 = .escalateOperator := by
  intro hNotClean hElig hInt hRes
  have hNotInt : ¬ (rec.interventionsUsed < cfg.maxInterventions) := Nat.not_lt.mpr hInt
  have hNotRes : ¬ (rec.restartsUsed < cfg.maxInstanceRestarts) := Nat.not_lt.mpr hRes
  cases hSt : rec.state <;> simp [evaluateMonitorTick, isCleanTerminal, hElig, hNotInt, hNotRes, hSt] at hNotClean ⊢

inductive ApprovalIssuer where
  | human
  | policy
  deriving DecidableEq, Repr

def issuerAdmissible (origin : WorkflowOrigin) (caps : WorkflowCaps) (issuer : ApprovalIssuer) : Bool :=
  !(origin == .generated && isMutatingWorkflow caps) || issuer == .human

def canExecuteLaunchIssued (plan : ResolvedLaunch) (approval : Option ApprovalToken)
    (issuer : ApprovalIssuer) : Bool :=
  canExecuteLaunch plan approval && issuerAdmissible plan.origin plan.caps issuer

theorem generated_mutation_requires_human_issuer (plan : ResolvedLaunch) (tok : ApprovalToken)
    (issuer : ApprovalIssuer) : plan.origin = .generated → isMutatingWorkflow plan.caps = true →
    canExecuteLaunchIssued plan (some tok) issuer = true → issuer = .human := by
  intro ho hm h
  simp [canExecuteLaunchIssued, issuerAdmissible, ho, hm] at h
  exact h.2

structure OutputSlot where
  refId : Nat
  committed : Bool
  deriving DecidableEq, Repr

def issueReceipt (issued : List (Nat × Nat)) (droneId attemptId : Nat) (slot : OutputSlot) :
    Option (List (Nat × Nat)) :=
  if slot.committed && !issued.contains (droneId, attemptId) then
    some ((droneId, attemptId) :: issued) else none

theorem receipt_requires_committed_output (issued issued' : List (Nat × Nat))
    (d a : Nat) (slot : OutputSlot) :
    issueReceipt issued d a slot = some issued' → slot.committed = true := by
  intro h
  unfold issueReceipt at h
  split at h
  · rename_i hcond
    simp only [Bool.and_eq_true] at hcond
    exact hcond.1
  · cases h

theorem receipt_issued_at_most_once (issued issued' : List (Nat × Nat))
    (d a : Nat) (s s' : OutputSlot) :
    issueReceipt issued d a s = some issued' → issueReceipt issued' d a s' = none := by
  intro h
  unfold issueReceipt at h
  split at h
  · cases h
    simp [issueReceipt]
  · cases h

def authorizeFollowups (store : List StoredOutput) (allowed : List Nat) :
    List Nat → Option (List StoredOutput)
  | [] => some []
  | ref :: refs =>
      match resolveAuthorizedOutput store allowed ref, authorizeFollowups store allowed refs with
      | some out, some outs => some (out :: outs)
      | _, _ => none

theorem followup_refs_all_authorized (store : List StoredOutput) (allowed refs : List Nat)
    (outs : List StoredOutput) : authorizeFollowups store allowed refs = some outs →
    ∀ o ∈ outs, o.canonicalTopicId ∈ allowed := by
  induction refs generalizing outs with
  | nil =>
      intro h
      simp [authorizeFollowups] at h
      subst outs
      simp
  | cons ref refs ih =>
      intro h
      simp only [authorizeFollowups] at h
      cases hr : resolveAuthorizedOutput store allowed ref with
      | none => simp [hr] at h
      | some out =>
          cases ht : authorizeFollowups store allowed refs with
          | none => simp [hr, ht] at h
          | some tail =>
              simp [hr, ht] at h
              subst outs
              intro o ho
              simp only [List.mem_cons] at ho
              rcases ho with rfl | ho
              · exact canonical_output_lookup_blocks_unauthorized_topic store allowed ref o hr
              · exact ih tail ht o ho

/-- vector_bd_01: concrete lifecycle rule. -/
theorem vector_bd_01 : stepDrone .queued .placed = .starting := by decide

/-- vector_bd_02: concrete lifecycle rule. -/
theorem vector_bd_02 : stepDrone .starting .firstProgress = .running := by decide

/-- vector_bd_03: concrete lifecycle rule. -/
theorem vector_bd_03 : stepDrone .running .escalationOpened = .waitingUser := by decide

/-- vector_bd_04: concrete lifecycle rule. -/
theorem vector_bd_04 : stepDrone .waitingUser .nodeLost = .disconnected := by decide

/-- vector_bd_05: concrete lifecycle rule. -/
theorem vector_bd_05 : stepDrone .stalled (.watchdogTick ⟨3, 3, 1, 1⟩) = .failedStalled := by decide

/-- vector_bd_06: concrete lifecycle rule. -/
theorem vector_bd_06 : stepDrone .stalled (.watchdogTick ⟨1, 3, 0, 1⟩) = .stalled := by decide

/-- vector_bd_07: concrete lifecycle rule. -/
theorem vector_bd_07 : stepDrone .completed .failError = .completed := by decide

/-- vector_bd_08: concrete lifecycle rule. -/
theorem vector_bd_08 : stepDrone .running .cancelRequested = .cancelling := by decide

/-- vector_bd_09: concrete lifecycle rule. -/
theorem vector_bd_09 : stepDrone .cancelling .completeOk = .cancelling := by decide

/-- vector_bd_10: concrete lifecycle rule. -/
theorem vector_bd_10 : stepDrone .disconnected .nodeReconnected = .running := by decide

/-- vector_bd_11: concrete lifecycle rule. -/
theorem vector_bd_11 : (resolveEscalation ⟨1, 2, .pending⟩ 1 2 3).bind (fun r => resolveEscalation r 1 2 4) = none ∧ resolveEscalation ⟨1, 2, .pending⟩ 1 2 3 = some ⟨1, 2, .answered 3⟩ := by decide

/-- vector_bd_12: concrete lifecycle rule. -/
theorem vector_bd_12 : canExecuteLaunch ⟨.generated, ⟨true, false, false⟩, true, true, ⟨1, 2, 3, 4, 5⟩⟩ none = false := by decide

/-- vector_bd_13: concrete lifecycle rule. -/
theorem vector_bd_13 : canExecuteLaunch ⟨.generated, ⟨true, false, false⟩, true, true, ⟨1, 2, 3, 4, 5⟩⟩ (some ⟨⟨1, 2, 3, 4, 5⟩, false⟩) = true := by decide

/-- vector_bd_14: concrete lifecycle rule. -/
theorem vector_bd_14 : canExecuteLaunch ⟨.generated, ⟨true, false, false⟩, true, true, ⟨1, 2, 3, 4, 5⟩⟩ (some ⟨⟨9, 2, 3, 4, 5⟩, false⟩) = false := by decide

/-- vector_bd_15: concrete lifecycle rule. -/
theorem vector_bd_15 : canExecuteLaunch ⟨.registered, ⟨false, false, false⟩, true, true, ⟨1, 2, 3, 4, 5⟩⟩ none = true := by decide

/-- vector_bd_16: concrete lifecycle rule. -/
theorem vector_bd_16 : resolveAuthorizedOutput [⟨1, 2⟩] [3] 1 = none := by decide

/-- vector_bd_17: concrete lifecycle rule. -/
theorem vector_bd_17 : resolveAuthorizedOutput [⟨1, 2⟩] [2] 1 = some ⟨1, 2⟩ := by decide

/-- vector_bd_18: concrete lifecycle rule. -/
theorem vector_bd_18 : issueReceipt [] 1 2 ⟨3, false⟩ = none := by decide

/-- vector_bd_19: concrete lifecycle rule. -/
theorem vector_bd_19 : (issueReceipt [] 1 2 ⟨3, true⟩).bind (fun issued => issueReceipt issued 1 2 ⟨3, true⟩) = none := by decide

/-- vector_bd_20: concrete lifecycle rule. -/
theorem vector_bd_20 : canExecuteLaunchIssued ⟨.generated, ⟨true, false, false⟩, true, true, ⟨1, 2, 3, 4, 5⟩⟩ (some ⟨⟨1, 2, 3, 4, 5⟩, false⟩) .policy = false := by decide

end NokoSpec.Services.BotDroneLifecycle
