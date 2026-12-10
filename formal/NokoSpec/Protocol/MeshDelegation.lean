import NokoSpec.Protocol.TailcatBotMesh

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


/-! ## Sub-side resolution, cancellation, admission and result commit -/
inductive AnswerOutcome where
  | resolved | alreadyResolved | conflict | notPending | staleAttempt
  deriving DecidableEq, Repr

structure SubAttempt where
  taskId : Nat
  attemptId : Nat
  requests : List (Nat × Option Nat)
  deriving DecidableEq, Repr

def applyDroneAnswer (a : SubAttempt) (attemptId requestId optionId : Nat) : AnswerOutcome × SubAttempt :=
  if attemptId != a.attemptId then (.staleAttempt, a)
  else match a.requests.lookup requestId with
    | none => (.notPending, a)
    | some (some o) => if o = optionId then (.alreadyResolved, a) else (.conflict, a)
    | some none => (.resolved, { a with requests := a.requests.map fun p =>
        if p.1 = requestId then (p.1, some optionId) else p })

theorem answer_lookup_map (xs : List (Nat × Option Nat)) (k v : Nat)
    (h : xs.lookup k = some none) :
    (xs.map fun p => if p.1 = k then (p.1, some v) else p).lookup k = some (some v) := by
  induction xs with
  | nil => simp at h
  | cons x xs ih =>
    rcases x with ⟨key, val⟩
    by_cases hk : key = k
    · subst key; simp
    · have hb : (k == key) = false := beq_false_of_ne (Ne.symm hk)
      simp [List.lookup, hk, hb] at h ⊢
      exact ih h

theorem answer_resolves_at_most_once (a b : SubAttempt) (attemptId requestId optionId other : Nat)
    (h : applyDroneAnswer a attemptId requestId optionId = (.resolved, b))
    (hne : other ≠ optionId) :
    applyDroneAnswer b attemptId requestId other = (.conflict, b) := by
  unfold applyDroneAnswer at h
  split at h
  · cases h
  · rename_i heq
    cases hl : a.requests.lookup requestId with
    | none => simp [hl] at h
    | some v =>
      cases v with
      | some o => simp [hl] at h; split at h <;> cases h
      | none =>
        simp [hl] at h
        subst b
        have ha : attemptId = a.attemptId := by simpa using heq
        simp [applyDroneAnswer, ha, answer_lookup_map _ _ _ hl, Ne.symm hne]

theorem answer_for_stale_attempt_rejected (a : SubAttempt) (attemptId requestId optionId : Nat)
    (h : attemptId ≠ a.attemptId) :
    applyDroneAnswer a attemptId requestId optionId = (.staleAttempt, a) := by
  simp [applyDroneAnswer, h]

inductive SubPhase where
  | queued | running | cancelling | terminal
  deriving DecidableEq, Repr
inductive CancelOutcome where
  | cancelAck | cancelPending | alreadyTerminal
  deriving DecidableEq, Repr

def applySubCancel (p : SubPhase) (teardownConfirmed : Bool) : CancelOutcome × SubPhase :=
  match p with
  | .queued => (.cancelAck, .terminal)
  | .running => (.cancelPending, .cancelling)
  | .cancelling => if teardownConfirmed then (.cancelAck, .terminal) else (.cancelPending, .cancelling)
  | .terminal => (.alreadyTerminal, .terminal)

theorem cancel_ack_only_when_queued_or_teardown_confirmed (p : SubPhase) (confirmed : Bool)
    (h : (applySubCancel p confirmed).1 = .cancelAck) : p = .queued ∨ confirmed = true := by
  cases p <;> cases confirmed <;> simp_all [applySubCancel]

inductive AdmitOutcome where
  | accepted | duplicateInFlight | replayTerminal | rejectedOverloaded
  deriving DecidableEq, Repr

def admitDelegate (active maxSlots : Nat) (known : List (Nat × Bool)) (taskId : Nat) : AdmitOutcome × Nat :=
  match known.lookup taskId with
  | some terminal => (if terminal then .replayTerminal else .duplicateInFlight, active)
  | none => if active < maxSlots then (.accepted, active + 1) else (.rejectedOverloaded, active)

theorem admission_never_exceeds_slots (active maxSlots : Nat) (known : List (Nat × Bool)) (taskId : Nat)
    (h : active ≤ maxSlots) : (admitDelegate active maxSlots known taskId).2 ≤ maxSlots := by
  unfold admitDelegate
  split <;> simp_all <;> split <;> simp_all <;> omega

theorem duplicate_delegate_never_reserves_slot (active maxSlots : Nat) (known : List (Nat × Bool))
    (taskId : Nat) (terminal : Bool) (h : known.lookup taskId = some terminal) :
    (admitDelegate active maxSlots known taskId).2 = active := by
  simp [admitDelegate, h]

inductive ResultAck where
  | committed | duplicate | rejectedDigest
  deriving DecidableEq, Repr

def acceptResult (committed : List (Nat × Nat)) (taskId attemptId : Nat) (digestOk : Bool) : ResultAck × List (Nat × Nat) :=
  if !digestOk then (.rejectedDigest, committed)
  else if committed.contains (taskId, attemptId) then (.duplicate, committed)
  else (.committed, (taskId, attemptId) :: committed)

theorem result_committed_at_most_once (committed : List (Nat × Nat)) (taskId attemptId : Nat)
    (h : (acceptResult committed taskId attemptId true).1 = .committed) :
    acceptResult (acceptResult committed taskId attemptId true).2 taskId attemptId true =
      (.duplicate, (acceptResult committed taskId attemptId true).2) := by
  simp only [acceptResult, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h ⊢
  split at h <;> simp_all

theorem bad_digest_never_committed (committed : List (Nat × Nat)) (taskId attemptId : Nat) :
    acceptResult committed taskId attemptId false = (.rejectedDigest, committed) := by
  rfl

inductive V2OutboxOp where
  | droneCancel | droneAnswer | droneEscalate | droneResult
  deriving DecidableEq, BEq, Repr
structure V2OutboxKey where
  target : Nat
  taskId : Nat
  attemptId : Nat
  requestId : Nat
  op : V2OutboxOp
  deriving DecidableEq, BEq, Repr
structure V2OutboxEntry where
  key : V2OutboxKey
  attempts : Nat
  maxAttempts : Nat
  deriving DecidableEq, Repr

def hasV2Key (q : List V2OutboxEntry) (k : V2OutboxKey) : Bool := q.any (fun e => e.key == k)
inductive V2EnqueueOutcome where
  | enqueued (q : List V2OutboxEntry) | duplicate | full
  deriving DecidableEq, Repr

def enqueueV2 (maxSize : Nat) (q : List V2OutboxEntry) (e : V2OutboxEntry) : V2EnqueueOutcome :=
  if hasV2Key q e.key then .duplicate
  else if q.length < maxSize then .enqueued (q ++ [e]) else .full

def ackV2 (q : List V2OutboxEntry) (k : V2OutboxKey) : List V2OutboxEntry :=
  q.filter (fun e => e.key != k)

def pruneV2 (q : List V2OutboxEntry) : List V2OutboxEntry × List V2OutboxEntry :=
  (q.filter (fun e => e.attempts < e.maxAttempts), q.filter (fun e => e.attempts ≥ e.maxAttempts))

theorem v2_outbox_capacity_invariant (maxSize : Nat) (q q' : List V2OutboxEntry) (e : V2OutboxEntry)
    (h : enqueueV2 maxSize q e = .enqueued q') : q'.length ≤ maxSize := by
  unfold enqueueV2 at h
  split at h
  · cases h
  · split at h
    · cases h; simp; omega
    · cases h

theorem v2_outbox_rejects_duplicate (maxSize : Nat) (q : List V2OutboxEntry) (e : V2OutboxEntry)
    (h : hasV2Key q e.key = true) : enqueueV2 maxSize q e = .duplicate := by
  simp [enqueueV2, h]

theorem v2_ack_reclaims_key (q : List V2OutboxEntry) (k : V2OutboxKey) :
    hasV2Key (ackV2 q k) k = false ∧ (ackV2 q k).length ≤ q.length := by
  constructor
  · simp only [hasV2Key, ackV2, List.any_eq_false, List.mem_filter, Bool.not_eq_true]
    intro x hx
    simpa [bne] using hx.2
  · exact List.length_filter_le _ _


/-! ## Executable protocol vectors -/
def vectorIngress : MeshV2Ingress := ⟨true, true, true, .main, .sub, .droneDelegate, .task, 0, 3, 3⟩
def vectorFence : MainFenceState := ⟨5, .unplaced⟩
def vectorPending : MainFenceState := stepMainFence vectorFence (.dispatchTo 9)
def vectorBinding : ArtifactBinding := ⟨1, 2, 3, 4, 5⟩
def vectorBundle : StagedBundle := ⟨vectorBinding, .main, 3, true, true, true⟩
def vectorAttempt : SubAttempt := ⟨1, 2, [(3, none), (4, some 5)]⟩

/-- Legacy submission is rejected. -/
theorem vector_md_01 : checkMeshV2Ingress { vectorIngress with method := .legacyTaskSubmit } = false := by decide
/-- A sub cannot delegate to a main. -/
theorem vector_md_02 : checkMeshV2Ingress { vectorIngress with senderRole := .sub, receiverRole := .main } = false := by decide
/-- A main can delegate at hop zero. -/
theorem vector_md_03 : checkMeshV2Ingress vectorIngress = true := by decide
/-- Delegation at hop one is rejected. -/
theorem vector_md_04 : checkMeshV2Ingress { vectorIngress with hopCount := 1 } = false := by decide
/-- The wrong stream is rejected. -/
theorem vector_md_05 : checkMeshV2Ingress { vectorIngress with streamClass := .control } = false := by decide
/-- A mismatched epoch is rejected. -/
theorem vector_md_06 : checkMeshV2Ingress { vectorIngress with msgEpoch := 2 } = false := by decide
/-- Progress from a main is rejected. -/
theorem vector_md_07 : checkMeshV2Ingress { vectorIngress with method := .droneProgress } = false := by decide
/-- Dispatch assigns and advances the attempt identifier. -/
theorem vector_md_08 : vectorPending = ⟨6, .pendingAck 9 5⟩ := by decide
/-- An acknowledgement timeout leaves the fence pending. -/
theorem vector_md_09 : stepMainFence vectorPending .ackTimeout = vectorPending := by decide
/-- A pending fence cannot dispatch elsewhere. -/
theorem vector_md_10 : stepMainFence vectorPending (.dispatchTo 10) = vectorPending := by decide
/-- Rejection releases the fence and redispatch uses a fresh identifier. -/
theorem vector_md_11 : stepMainFence vectorPending (.ackRejected 9 5) = ⟨6, .unplaced⟩ ∧
    stepMainFence (stepMainFence vectorPending (.ackRejected 9 5)) (.dispatchTo 10) = ⟨7, .pendingAck 10 6⟩ := by decide
/-- A delayed old acknowledgement cannot activate a new attempt. -/
theorem vector_md_12 : stepMainFence ⟨7, .pendingAck 10 6⟩ (.ackAccepted 9 5) = ⟨7, .pendingAck 10 6⟩ := by decide
/-- The sub's binary denial survives policy merging. -/
theorem vector_md_13 : allowsBinary (effectivePolicy ⟨.admin, [7]⟩ ⟨.admin, []⟩ ⟨.admin, []⟩) 7 .read = false := by decide
/-- Control frames precede data frames. -/
theorem vector_md_14 : (scheduleNextFrame ⟨1, 4⟩).1 = .control := by decide
/-- Bundle publication rejects the wrong sender. -/
theorem vector_md_15 : publishBundle { vectorBundle with senderRole := .sub } = none := by decide
/-- Bundle publication rejects a digest mismatch. -/
theorem vector_md_16 : publishBundle { vectorBundle with digestMatches := false } = none := by decide
/-- A valid bundle is published. -/
theorem vector_md_17 : publishBundle vectorBundle = some vectorBinding := by decide
/-- A pending answer resolves the request. -/
theorem vector_md_18 : (applyDroneAnswer vectorAttempt 2 3 8).1 = .resolved := by decide
/-- Repeating an answer is idempotent and changing it conflicts. -/
theorem vector_md_19 : (applyDroneAnswer vectorAttempt 2 4 5).1 = .alreadyResolved ∧
    (applyDroneAnswer vectorAttempt 2 4 6).1 = .conflict := by decide
/-- Unknown requests and stale attempts are rejected. -/
theorem vector_md_20 : (applyDroneAnswer vectorAttempt 2 9 5).1 = .notPending ∧
    (applyDroneAnswer vectorAttempt 1 3 5).1 = .staleAttempt := by decide
/-- Queued cancellation acknowledges immediately. -/
theorem vector_md_21 : applySubCancel .queued false = (.cancelAck, .terminal) := by decide
/-- Running cancellation waits for teardown. -/
theorem vector_md_22 : applySubCancel .running true = (.cancelPending, .cancelling) := by decide
/-- Cancelling waits for confirmation or acknowledges confirmed teardown. -/
theorem vector_md_23 : applySubCancel .cancelling false = (.cancelPending, .cancelling) ∧
    applySubCancel .cancelling true = (.cancelAck, .terminal) := by decide
/-- A terminal task remains terminal. -/
theorem vector_md_24 : applySubCancel .terminal false = (.alreadyTerminal, .terminal) := by decide
/-- Admission accepts available work and rejects overload. -/
theorem vector_md_25 : admitDelegate 0 1 [] 3 = (.accepted, 1) ∧
    admitDelegate 1 1 [] 3 = (.rejectedOverloaded, 1) := by decide
/-- Both in-flight and terminal duplicate tasks preserve slot usage. -/
theorem vector_md_26 : admitDelegate 1 1 [(3, false)] 3 = (.duplicateInFlight, 1) ∧
    admitDelegate 1 1 [(3, true)] 3 = (.replayTerminal, 1) := by decide
/-- Results commit once and reject invalid digests. -/
theorem vector_md_27 : acceptResult [] 1 2 true = (.committed, [(1, 2)]) ∧
    acceptResult [(1, 2)] 1 2 true = (.duplicate, [(1, 2)]) ∧
    acceptResult [] 1 2 false = (.rejectedDigest, []) := by decide


def vectorPeer : TailcatBotMesh.PeerBinding := ⟨1, 2, some 3, 4⟩
def vectorCfg : TailcatBotMesh.StreamConfig := ⟨1, 1, 10⟩
def vectorHeartbeat : TailcatBotMesh.HeartbeatState := ⟨.online 0, some 1⟩
def vectorTmKey : TailcatBotMesh.OutboxKey := ⟨1, (1, 2), .taskSubmit⟩
def vectorTmEntry : TailcatBotMesh.OutboxEntry := ⟨vectorTmKey, 1, 0, 3⟩
/-- Spoofed peers fail authentication. -/
theorem vector_tm_01 : (TailcatBotMesh.handleHello [2] [2] .unauthenticated 99 vectorPeer 1 3 4).2.2 = .authFailed := by decide
/-- Old epochs are rejected. -/
theorem vector_tm_02 : (TailcatBotMesh.handleHello [2] [2] .unauthenticated 2 vectorPeer 1 3 3).2.2 = .staleEpoch := by decide
/-- A different bot at the same epoch is rejected. -/
theorem vector_tm_03 : (TailcatBotMesh.handleHello [2] [2] .unauthenticated 2 vectorPeer 1 8 4).2.2 = .conflictingBotAtEpoch := by decide
/-- A newer epoch updates the active bot binding. -/
theorem vector_tm_04 : TailcatBotMesh.handleHello [2] [2] .unauthenticated 2 vectorPeer 1 8 5 =
    (.ready 2 1 8 5, ⟨1, 2, some 8, 5⟩, .accepted 2) := by decide
/-- Version selection requires an intersection. -/
theorem vector_tm_05 : TailcatBotMesh.selectVersion [2] [1] = none := by decide
/-- Four misses pass through online and suspected to offline. -/
theorem vector_tm_06 : let s1 := TailcatBotMesh.onHeartbeatMiss 2 4 vectorHeartbeat
    let s2 := TailcatBotMesh.onHeartbeatMiss 2 4 s1
    let s3 := TailcatBotMesh.onHeartbeatMiss 2 4 s2
    let s4 := TailcatBotMesh.onHeartbeatMiss 2 4 s3
    s1.health = .online 1 ∧ s2.health = .suspected 2 ∧ s3.health = .suspected 3 ∧ s4.health = .offline := by decide
/-- An acknowledgement does not resurrect an offline peer. -/
theorem vector_tm_07 : (TailcatBotMesh.onHeartbeatAck true 1 ⟨.offline, some 1⟩).health = .offline := by decide
/-- Oversized frames are rejected. -/
theorem vector_tm_08 : TailcatBotMesh.dispatchRpc vectorCfg vectorPeer .unauthenticated .control 11 .hello = .rejectedOversizedFrame := by decide
/-- Application RPCs before readiness are rejected. -/
theorem vector_tm_09 : TailcatBotMesh.dispatchRpc vectorCfg vectorPeer .unauthenticated .task 1 .taskSubmit = .rejectedPreReady := by decide
/-- A duplicate outbox key is rejected. -/
theorem vector_tm_10 : TailcatBotMesh.enqueueOutbox 3 [vectorTmEntry] vectorTmEntry = .duplicate := by decide

end NokoSpec.Protocol.MeshDelegation
