namespace NokoSpec.Protocol.MeshDelegation

/-- Node role in the unidirectional Main -> Sub delegation topology. -/
inductive NodeRole where
  | main
  | sub
  deriving DecidableEq, Repr

/-- Stream priority class on Yamux. -/
inductive StreamClass where
  | control
  | task
  | artifact
  deriving DecidableEq, Repr

/-- Complete wire method space including legacy `legacyTaskSubmit` rejected on `mesh/v2`. -/
inductive WireMethod where
  | agentHello
  | agentHeartbeat
  | agentGoodbye
  | nodeTelemetry
  | nodeWorkflowsList
  | workflowBundlePush
  | droneDelegate
  | droneCancel
  | droneProgress
  | droneEscalate
  | droneAnswer
  | droneResult
  | legacyTaskSubmit
  deriving DecidableEq, Repr

/-- Whether a method creates or mutates execution authority on the receiver. -/
def grantsExecutionAuthority : WireMethod → Bool
  | .workflowBundlePush => true
  | .droneDelegate => true
  | .droneCancel => true
  | .droneAnswer => true
  | .legacyTaskSubmit => true
  | _ => false

/-- Required Yamux stream class for each method. -/
def methodStreamClass : WireMethod → StreamClass
  | .agentHello => .control
  | .agentHeartbeat => .control
  | .agentGoodbye => .control
  | .nodeTelemetry => .control
  | .nodeWorkflowsList => .control
  | .droneCancel => .control
  | .droneEscalate => .control
  | .droneAnswer => .control
  | .workflowBundlePush => .task
  | .droneDelegate => .task
  | .droneProgress => .task
  | .droneResult => .task
  | .legacyTaskSubmit => .task

/-- Role authorization gate for negotiated `mesh/v2` (rejects `legacyTaskSubmit`). -/
def roleAllowedV2 (sender receiver : NodeRole) (m : WireMethod) : Bool :=
  match m with
  | .agentHello | .agentHeartbeat | .agentGoodbye => true
  | .nodeTelemetry => true
  | .nodeWorkflowsList => sender == .main && receiver == .sub
  | .workflowBundlePush => sender == .main && receiver == .sub
  | .droneDelegate => sender == .main && receiver == .sub
  | .droneCancel => sender == .main && receiver == .sub
  | .droneAnswer => sender == .main && receiver == .sub
  | .droneProgress => sender == .sub && receiver == .main
  | .droneEscalate => sender == .sub && receiver == .main
  | .droneResult => sender == .sub && receiver == .main
  | .legacyTaskSubmit => false

def maxHops : Nat := 1

/-- Authenticated ingress envelope for all `mesh/v2` RPCs. -/
structure MeshV2Ingress where
  peerAuthenticated : Bool
  sessionReady : Bool
  negotiatedV2 : Bool
  senderRole : NodeRole
  receiverRole : NodeRole
  method : WireMethod
  streamClass : StreamClass
  hopCount : Nat
  msgEpoch : Nat
  knownEpoch : Nat
  deriving DecidableEq, Repr

/-- Unified fail-closed ingress gate for all `mesh/v2` messages. -/
def checkMeshV2Ingress (req : MeshV2Ingress) : Bool :=
  req.peerAuthenticated
    && req.sessionReady
    && req.negotiatedV2
    && req.streamClass == methodStreamClass req.method
    && roleAllowedV2 req.senderRole req.receiverRole req.method
    && req.msgEpoch == req.knownEpoch
    && (req.method != .droneDelegate || req.hopCount < maxHops)

theorem legacy_task_submit_rejected_on_v2 (req : MeshV2Ingress) :
    req.method = .legacyTaskSubmit → checkMeshV2Ingress req = false := by
  intro hM
  simp [checkMeshV2Ingress, hM, roleAllowedV2]

theorem sub_cannot_grant_execution_authority (receiver : NodeRole) (m : WireMethod) :
    grantsExecutionAuthority m = true → roleAllowedV2 .sub receiver m = false := by
  cases m <;> cases receiver <;> simp [grantsExecutionAuthority, roleAllowedV2]

theorem main_never_receives_execution_authority (sender : NodeRole) (m : WireMethod) :
    grantsExecutionAuthority m = true → roleAllowedV2 sender .main m = false := by
  cases m <;> cases sender <;> simp [grantsExecutionAuthority, roleAllowedV2]

theorem delegate_ingress_proves_full_auth_and_hop_zero (req : MeshV2Ingress) :
    req.method = .droneDelegate →
    checkMeshV2Ingress req = true →
    req.peerAuthenticated = true ∧
    req.sessionReady = true ∧
    req.senderRole = .main ∧
    req.receiverRole = .sub ∧
    req.hopCount = 0 ∧
    req.msgEpoch = req.knownEpoch := by
  intro hM h
  unfold checkMeshV2Ingress maxHops at h
  rw [hM] at h
  simp only [methodStreamClass, roleAllowedV2, bne_self_eq_false, Bool.false_or,
    Bool.and_eq_true, beq_iff_eq, decide_eq_true_eq] at h
  rcases h with ⟨⟨⟨⟨⟨⟨hAuth, hReady⟩, _⟩, _⟩, hSender, hRecv⟩, hEpoch⟩, hHop⟩
  refine ⟨hAuth, hReady, hSender, hRecv, ?_, hEpoch⟩
  omega

/-- Single-executor fence with monotonic fresh `attemptId` distinct from session `epoch`. -/
inductive AttemptPhase where
  | unplaced
  | pendingAck (node : Nat) (attemptId : Nat)
  | active (node : Nat) (attemptId : Nat)
  | cancelling (node : Nat) (attemptId : Nat)
  | terminal (node : Nat) (attemptId : Nat)
  deriving DecidableEq, Repr

structure MainFenceState where
  nextAttemptId : Nat
  phase : AttemptPhase
  deriving DecidableEq, Repr

inductive MainFenceEvent where
  | dispatchTo (node : Nat)
  | ackAccepted (node : Nat) (attemptId : Nat)
  | ackRejected (node : Nat) (attemptId : Nat)
  | ackTimeout
  | requestCancel
  | ackCancelled (node : Nat) (attemptId : Nat)
  | complete (node : Nat) (attemptId : Nat)
  deriving DecidableEq, Repr

/-- Transitions assign a strictly fresh `attemptId` on every dispatch, preventing delayed ACK replay. -/
def stepMainFence (st : MainFenceState) (ev : MainFenceEvent) : MainFenceState :=
  match st.phase, ev with
  | .unplaced, .dispatchTo n =>
      { nextAttemptId := st.nextAttemptId + 1, phase := .pendingAck n st.nextAttemptId }
  | .pendingAck n a, .ackAccepted n' a' =>
      if n == n' && a == a' then { st with phase := .active n a } else st
  | .pendingAck n a, .ackRejected n' a' =>
      if n == n' && a == a' then { st with phase := .unplaced } else st
  | .pendingAck _ _, .ackTimeout => st
  | .pendingAck n a, .requestCancel => { st with phase := .cancelling n a }
  | .pendingAck n a, .complete n' a' =>
      if n == n' && a == a' then { st with phase := .terminal n a } else st
  | .active n a, .requestCancel => { st with phase := .cancelling n a }
  | .active n a, .complete n' a' =>
      if n == n' && a == a' then { st with phase := .terminal n a } else st
  | .cancelling n a, .ackCancelled n' a' =>
      if n == n' && a == a' then { st with phase := .unplaced } else st
  | .cancelling n a, .complete n' a' =>
      if n == n' && a == a' then { st with phase := .terminal n a } else st
  | .terminal _ _, _ => st
  | _, _ => st

theorem redispatch_rejects_delayed_ack_from_cancelled_attempt (n a n2 : Nat) :
    let s1 := stepMainFence { nextAttemptId := a + 1, phase := .cancelling n a } (.ackCancelled n a)
    let s2 := stepMainFence s1 (.dispatchTo n2)
    let s3 := stepMainFence s2 (.ackAccepted n a)
    s3 = s2 := by
  have hNe : (a + 1 == a) = false := beq_false_of_ne (by omega)
  simp [stepMainFence, hNe]

theorem cannot_spillover_while_pending_or_cancelling (st : MainFenceState) (n a n2 : Nat) :
    (st.phase = .pendingAck n a ∨ st.phase = .cancelling n a) →
    stepMainFence st (.dispatchTo n2) = st := by
  intro h
  rcases h with hP | hC
  · simp [stepMainFence, hP]
  · simp [stepMainFence, hC]

theorem completion_accepted_in_pending_or_cancelling (st : MainFenceState) (n a : Nat) :
    (st.phase = .pendingAck n a ∨ st.phase = .cancelling n a) →
    (stepMainFence st (.complete n a)).phase = .terminal n a := by
  intro h
  rcases h with hP | hC
  · simp [stepMainFence, hP]
  · simp [stepMainFence, hC]

theorem terminal_fence_absorbing (next n a : Nat) (ev : MainFenceEvent) :
    stepMainFence { nextAttemptId := next, phase := .terminal n a } ev =
      { nextAttemptId := next, phase := .terminal n a } := by
  cases ev <;> rfl

/-- D24 binary-level + tier plugin policy (`deniedBins` always wins even inside allowed tier). -/
inductive PluginTier where
  | read
  | write
  | admin
  deriving DecidableEq, Repr

def tierRank : PluginTier → Nat
  | .read => 0
  | .write => 1
  | .admin => 2

def minTier (a b : PluginTier) : PluginTier :=
  if tierRank a ≤ tierRank b then a else b

structure D24BinaryPolicy where
  maxTier : PluginTier
  deniedBins : List Nat
  deriving DecidableEq, Repr

def mergePolicy (a b : D24BinaryPolicy) : D24BinaryPolicy :=
  { maxTier := minTier a.maxTier b.maxTier, deniedBins := a.deniedBins ++ b.deniedBins }

def effectivePolicy (subP topicP wfP : D24BinaryPolicy) : D24BinaryPolicy :=
  mergePolicy (mergePolicy subP topicP) wfP

def allowsBinary (p : D24BinaryPolicy) (binId : Nat) (binTier : PluginTier) : Bool :=
  tierRank binTier ≤ tierRank p.maxTier && !p.deniedBins.contains binId

theorem sub_denied_binary_never_allowed_even_within_tier
    (subP topicP wfP : D24BinaryPolicy) (binId : Nat) (binTier : PluginTier) :
    binId ∈ subP.deniedBins →
    allowsBinary (effectivePolicy subP topicP wfP) binId binTier = false := by
  intro hMem
  simp [allowsBinary, effectivePolicy, mergePolicy, hMem]

/-- Artifact binding from confined staging all the way to delegated spawn. -/
structure ArtifactBinding where
  digest : Nat
  peerId : Nat
  epoch : Nat
  topicId : Nat
  taskId : Nat
  deriving DecidableEq, Repr

structure StagedBundle where
  binding : ArtifactBinding
  senderRole : NodeRole
  knownEpoch : Nat
  digestMatches : Bool
  withinByteBudget : Bool
  sandboxValid : Bool
  deriving DecidableEq, Repr

def publishBundle (b : StagedBundle) : Option ArtifactBinding :=
  if b.senderRole == .main
      && b.binding.epoch == b.knownEpoch
      && b.digestMatches
      && b.withinByteBudget
      && b.sandboxValid then
    some b.binding
  else
    none

def canSpawnWithPublished (published expected : ArtifactBinding) : Bool :=
  published == expected

theorem swapped_artifact_cannot_spawn (b : StagedBundle) (pub expected : ArtifactBinding) :
    publishBundle b = some pub →
    pub ≠ expected →
    canSpawnWithPublished pub expected = false := by
  intro _ hNe
  exact beq_false_of_ne hNe

/-- Bounded priority scheduler: `controlPending` drains before `dataPending` in `≤ controlPending` steps. -/
structure MuxQueues where
  controlPending : Nat
  dataPending : Nat
  deriving DecidableEq, Repr

inductive DispatchedClass where
  | control
  | data
  | idle
  deriving DecidableEq, Repr

def scheduleNextFrame (q : MuxQueues) : DispatchedClass × MuxQueues :=
  if q.controlPending > 0 then
    (.control, { q with controlPending := q.controlPending - 1 })
  else if q.dataPending > 0 then
    (.data, { q with dataPending := q.dataPending - 1 })
  else
    (.idle, q)

theorem control_always_preempts_saturated_data (q : MuxQueues) (hc : q.controlPending > 0) :
    (scheduleNextFrame q).1 = .control ∧ (scheduleNextFrame q).2.controlPending = q.controlPending - 1 := by
  simp [scheduleNextFrame, hc]

end NokoSpec.Protocol.MeshDelegation
