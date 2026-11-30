import NokoSpec.Common.AssocMap
import NokoSpec.Common.ListLemmas

namespace NokoSpec.Protocol.TailcatBotMesh

open NokoSpec.Common

abbrev EnvId := Nat
abbrev BotId := Nat
abbrev PeerId := Nat
abbrev CapId := Nat
abbrev TaskId := EnvId × Nat

/-! ## 1. Peer Identity, Bilateral Handshake, and Representative-Bot Epoch Fencing -/

structure PeerBinding where
  envId : EnvId
  expectedPeer : PeerId
  activeBot : Option BotId
  knownEpoch : Nat
  deriving DecidableEq, Repr

inductive ConnPhase where
  | unauthenticated
  | ready (version : Nat) (peerEnv : EnvId) (peerBot : BotId) (peerEpoch : Nat)
  | closed
  deriving DecidableEq, Repr

inductive HandshakeOutcome where
  | accepted (version : Nat)
  | authFailed
  | staleEpoch
  | conflictingBotAtEpoch
  | unsupportedVersion
  | connectionClosed
  deriving DecidableEq, Repr

inductive RpcMethod where
  | hello
  | discover
  | capabilities
  | status
  | heartbeat
  | goodbye
  | taskSubmit
  | taskCancel
  | taskProgress
  | taskResult
  | contextQuery
  | permissionRequest
  | reviewRequest
  | artifactShare
  | eventSubscribe
  deriving DecidableEq, Repr

inductive StreamClass where
  | control
  | task
  | event
  | artifact
  deriving DecidableEq, Repr

def methodStreamClass : RpcMethod → StreamClass
  | .hello | .discover | .capabilities | .status | .heartbeat | .goodbye
  | .taskCancel | .permissionRequest => .control
  | .taskSubmit | .taskProgress | .taskResult | .contextQuery | .reviewRequest
  | .artifactShare => .task
  | .eventSubscribe => .event

structure StreamConfig where
  maxControlStreams : Nat
  maxDataStreams : Nat
  maxFrameBytes : Nat
  deriving DecidableEq, Repr

structure StreamUsage where
  activeControl : Nat
  activeData : Nat
  deriving DecidableEq, Repr

inductive RpcDispatch where
  | allowed
  | rejectedClosed
  | rejectedPreReady
  | rejectedStaleSession
  | rejectedWrongStreamClass
  | rejectedOversizedFrame
  deriving DecidableEq, Repr

/-- Exact version intersection: highest version present in both `hosted` and `offered`. -/
def selectVersion (hosted offered : List Nat) : Option Nat :=
  (hosted.filter (fun v => offered.contains v)).max?

def validateFrame (cfg : StreamConfig) (frameLen : Nat) : Bool :=
  decide (frameLen ≤ cfg.maxFrameBytes)

/-- Handshake only runs on an `.unauthenticated` connection.
    - Spoofed peer/env fails closed.
    - `epoch < binding.knownEpoch` fails closed as `.staleEpoch`.
    - `epoch == binding.knownEpoch` with a different `activeBot` fails closed as `.conflictingBotAtEpoch`.
    - Strictly higher `epoch > binding.knownEpoch` replaces `activeBot` and advances `knownEpoch`. -/
def handleHello (hosted offered : List Nat) (phase : ConnPhase) (authPeer : PeerId)
    (binding : PeerBinding) (claimedEnv : EnvId) (botId epoch : Nat) :
    ConnPhase × PeerBinding × HandshakeOutcome :=
  match phase with
  | .closed => (.closed, binding, .connectionClosed)
  | .ready _ _ _ _ => (.closed, binding, .connectionClosed)
  | .unauthenticated =>
    if claimedEnv != binding.envId || authPeer != binding.expectedPeer then
      (.closed, binding, .authFailed)
    else if epoch < binding.knownEpoch then
      (.closed, binding, .staleEpoch)
    else if epoch == binding.knownEpoch &&
        match binding.activeBot with
        | some existing => existing != botId
        | none => false then
      (.closed, binding, .conflictingBotAtEpoch)
    else
      match selectVersion hosted offered with
      | none => (.closed, binding, .unsupportedVersion)
      | some v =>
        (.ready v claimedEnv botId epoch,
         { binding with activeBot := some botId, knownEpoch := epoch },
         .accepted v)

/-- Unified RPC ingress gate enforcing connection phase, live epoch/bot fencing against
    the current `PeerBinding`, frame size cap, and stream-class isolation. -/
def dispatchRpc (cfg : StreamConfig) (binding : PeerBinding) (phase : ConnPhase)
    (cls : StreamClass) (frameLen : Nat) (m : RpcMethod) : RpcDispatch :=
  if !validateFrame cfg frameLen then
    .rejectedOversizedFrame
  else if cls != methodStreamClass m then
    .rejectedWrongStreamClass
  else
    match phase with
    | .closed => .rejectedClosed
    | .unauthenticated =>
      if m == .hello then .allowed else .rejectedPreReady
    | .ready _ peerEnv peerBot peerEpoch =>
      if peerEnv == binding.envId &&
         binding.activeBot == some peerBot &&
         peerEpoch == binding.knownEpoch then
        .allowed
      else
        .rejectedStaleSession

theorem selectVersion_is_highest_common (hosted offered : List Nat) (v : Nat) :
    (selectVersion hosted offered = some v →
      v ∈ hosted ∧ v ∈ offered ∧ ∀ u ∈ hosted, u ∈ offered → u ≤ v) ∧
    (selectVersion hosted offered = none ↔ ∀ u ∈ hosted, u ∉ offered) := by
  constructor
  · intro h
    have hmax := List.max?_eq_some_iff.mp h
    have hv : v ∈ hosted ∧ offered.contains v = true := by simpa using hmax.1
    refine ⟨hv.1, List.contains_iff_mem.mp hv.2, ?_⟩
    intro u hu ho
    exact hmax.2 u (by simp [hu, ho])
  · simp [selectVersion, List.max?_eq_none_iff, List.filter_eq_nil_iff]

theorem spoofed_peer_rejected (hosted offered : List Nat) (authPeer : PeerId)
    (binding : PeerBinding) (claimedEnv : EnvId) (botId epoch : Nat)
    (h : claimedEnv ≠ binding.envId ∨ authPeer ≠ binding.expectedPeer) :
    handleHello hosted offered .unauthenticated authPeer binding claimedEnv botId epoch =
      (.closed, binding, .authFailed) := by
  rcases h with hEnv | hPeer
  · simp [handleHello, hEnv]
  · simp [handleHello, hPeer]

theorem stale_epoch_fenced (hosted offered : List Nat) (binding : PeerBinding)
    (botId epoch : Nat) (hStale : epoch < binding.knownEpoch) :
    handleHello hosted offered .unauthenticated binding.expectedPeer binding
      binding.envId botId epoch = (.closed, binding, .staleEpoch) := by
  simp [handleHello, hStale]

theorem same_epoch_different_bot_rejected (hosted offered : List Nat) (binding : PeerBinding)
    (existingBot newBot : BotId)
    (hActive : binding.activeBot = some existingBot)
    (hDiff : existingBot ≠ newBot) :
    handleHello hosted offered .unauthenticated binding.expectedPeer binding
      binding.envId newBot binding.knownEpoch = (.closed, binding, .conflictingBotAtEpoch) := by
  simp [handleHello, hActive, hDiff]

theorem epoch_upgrade_fences_old_session_and_hello (cfg : StreamConfig) (hosted offered : List Nat)
    (binding : PeerBinding) (bot1 bot2 oldEpoch newEpoch v frameLen : Nat) (m : RpcMethod)
    (hOld : oldEpoch < newEpoch)
    (hUp : binding.knownEpoch < newEpoch)
    (hVer : selectVersion hosted offered = some v)
    (hFrame : frameLen ≤ cfg.maxFrameBytes) :
    let (_, binding', outcome1) :=
      handleHello hosted offered .unauthenticated binding.expectedPeer binding
        binding.envId bot1 newEpoch
    let oldSession := ConnPhase.ready v binding.envId bot2 oldEpoch
    outcome1 = .accepted v ∧
    dispatchRpc cfg binding' oldSession (methodStreamClass m) frameLen m = .rejectedStaleSession ∧
    handleHello hosted offered .unauthenticated binding'.expectedPeer binding'
      binding'.envId bot2 oldEpoch = (.closed, binding', .staleEpoch) := by
  have hNotLt : ¬ newEpoch < binding.knownEpoch := by omega
  have hNe : newEpoch ≠ binding.knownEpoch := by omega
  have hOldNe : oldEpoch ≠ newEpoch := by omega
  simp [handleHello, dispatchRpc, validateFrame, hNotLt, hNe, hVer, hOld, hOldNe, hFrame]

theorem closed_connection_rejects_everything (cfg : StreamConfig) (binding : PeerBinding)
    (cls : StreamClass) (frameLen : Nat) (m : RpcMethod)
    (hFrame : frameLen ≤ cfg.maxFrameBytes) (hCls : cls = methodStreamClass m) :
    dispatchRpc cfg binding .closed cls frameLen m = .rejectedClosed := by
  simp [dispatchRpc, validateFrame, hFrame, hCls]

theorem pre_ready_rejects_app_messages (cfg : StreamConfig) (binding : PeerBinding)
    (frameLen : Nat) (m : RpcMethod)
    (hFrame : frameLen ≤ cfg.maxFrameBytes) (hm : m ≠ .hello) :
    dispatchRpc cfg binding .unauthenticated (methodStreamClass m) frameLen m =
      .rejectedPreReady := by
  simp [dispatchRpc, validateFrame, hFrame, hm]

theorem oversized_frame_rejected_at_dispatch (cfg : StreamConfig) (binding : PeerBinding)
    (phase : ConnPhase) (cls : StreamClass) (frameLen : Nat) (m : RpcMethod)
    (hOver : frameLen > cfg.maxFrameBytes) :
    dispatchRpc cfg binding phase cls frameLen m = .rejectedOversizedFrame := by
  have hNotLe : ¬ frameLen ≤ cfg.maxFrameBytes := by omega
  simp [dispatchRpc, validateFrame, hNotLe]

theorem wrong_stream_class_rejected_at_dispatch (cfg : StreamConfig) (binding : PeerBinding)
    (phase : ConnPhase) (cls : StreamClass) (frameLen : Nat) (m : RpcMethod)
    (hFrame : frameLen ≤ cfg.maxFrameBytes) (hWrong : cls ≠ methodStreamClass m) :
    dispatchRpc cfg binding phase cls frameLen m = .rejectedWrongStreamClass := by
  simp [dispatchRpc, validateFrame, hFrame, hWrong]

/-! ## 2. Yamux Stream Multiplexing, Control-Plane Isolation & Stream Release -/

def openStream (cfg : StreamConfig) (u : StreamUsage) (cls : StreamClass) : Option StreamUsage :=
  match cls with
  | .control =>
    if u.activeControl < cfg.maxControlStreams then
      some { u with activeControl := u.activeControl + 1 }
    else none
  | .task | .event | .artifact =>
    if u.activeData < cfg.maxDataStreams then
      some { u with activeData := u.activeData + 1 }
    else none

def closeStream (u : StreamUsage) (cls : StreamClass) : StreamUsage :=
  match cls with
  | .control => { u with activeControl := u.activeControl - 1 }
  | .task | .event | .artifact => { u with activeData := u.activeData - 1 }

theorem control_stream_never_starved_by_data (cfg : StreamConfig) (u : StreamUsage)
    (hDataFull : u.activeData = cfg.maxDataStreams)
    (hCtrlAvail : u.activeControl < cfg.maxControlStreams) :
    openStream cfg u .control = some { u with activeControl := u.activeControl + 1 } ∧
    openStream cfg u .artifact = none := by
  simp [openStream, hCtrlAvail, hDataFull]

theorem open_then_close_restores_usage (cfg : StreamConfig) (u u' : StreamUsage)
    (cls : StreamClass) (hOpen : openStream cfg u cls = some u') :
    closeStream u' cls = u := by
  cases cls <;> simp [openStream] at hOpen <;> rcases hOpen with ⟨_, rfl⟩ <;>
    simp [closeStream]

theorem stream_capacity_preserved (cfg : StreamConfig) (u u' : StreamUsage) (cls : StreamClass)
    (hInv : u.activeControl ≤ cfg.maxControlStreams ∧ u.activeData ≤ cfg.maxDataStreams)
    (hOpen : openStream cfg u cls = some u') :
    u'.activeControl ≤ cfg.maxControlStreams ∧ u'.activeData ≤ cfg.maxDataStreams := by
  cases cls <;> simp [openStream] at hOpen
  · rcases hOpen with ⟨hLt, rfl⟩
    exact ⟨by dsimp; omega, hInv.2⟩
  · rcases hOpen with ⟨hLt, rfl⟩
    exact ⟨hInv.1, by dsimp; omega⟩
  · rcases hOpen with ⟨hLt, rfl⟩
    exact ⟨hInv.1, by dsimp; omega⟩
  · rcases hOpen with ⟨hLt, rfl⟩
    exact ⟨hInv.1, by dsimp; omega⟩

/-! ## 3. Task Lifecycle, Ownership-Checked Deduplication & Bound Permission Grants -/

inductive TaskState where
  | queued
  | dispatched
  | running
  | succeeded (resultHash : Nat)
  | failed (errCode : Nat)
  | cancelled (acked : Bool)
  deriving DecidableEq, Repr

def isTerminal : TaskState → Bool
  | .succeeded _ | .failed _ | .cancelled _ => true
  | .queued | .dispatched | .running => false

structure TaskRequest where
  taskId : TaskId
  requiredCaps : List CapId
  hopCount : Nat
  deriving DecidableEq, Repr

def supportsAllCaps (supported required : List CapId) : Bool :=
  required.all (fun c => supported.contains c)

inductive SubmitDecision where
  | accepted
  | duplicateInFlight
  | replayTerminal (st : TaskState)
  | unauthorizedOrigin
  | staleEpoch
  | unsupportedCapability
  | hopLimitExceeded
  deriving DecidableEq, Repr

/-- Task admission enforces:
    1. Exact active epoch (`msgEpoch == knownEpoch`),
    2. Authenticated sender ownership (`req.taskId.1 == senderEnv`) BEFORE lookup so peers
       cannot probe or hijack another environment's TaskIds,
    3. Idempotent deduplication against `tasks`,
    4. Hop-count loop bound and capability gating. -/
def handleTaskSubmit (maxHops knownEpoch msgEpoch : Nat) (senderEnv : EnvId)
    (supportedCaps : List CapId) (tasks : AssocMap.Map TaskId TaskState) (req : TaskRequest) :
    AssocMap.Map TaskId TaskState × SubmitDecision :=
  if msgEpoch != knownEpoch then
    (tasks, .staleEpoch)
  else if req.taskId.1 != senderEnv then
    (tasks, .unauthorizedOrigin)
  else
    match AssocMap.lookup req.taskId tasks with
    | some st =>
      if isTerminal st then (tasks, .replayTerminal st)
      else (tasks, .duplicateInFlight)
    | none =>
      if req.hopCount ≥ maxHops then
        (tasks, .hopLimitExceeded)
      else if !supportsAllCaps supportedCaps req.requiredCaps then
        (tasks, .unsupportedCapability)
      else
        (AssocMap.insert req.taskId .queued tasks, .accepted)

/-- Results finalize ONLY `.running` tasks and require both authorized executor
    (`senderEnv == executorEnv`) and exact `msgEpoch == knownEpoch`. -/
def applyTaskResult (executorEnv senderEnv : EnvId) (knownEpoch msgEpoch : Nat)
    (st : TaskState) (ok : Bool) (payload : Nat) : TaskState :=
  if senderEnv != executorEnv || msgEpoch != knownEpoch then st
  else match st with
  | .running => if ok then .succeeded payload else .failed payload
  | _ => st

/-- Cancellation requires both authorized origin (`senderEnv == originEnv`) and exact
    `msgEpoch == knownEpoch`. -/
def applyTaskCancel (originEnv senderEnv : EnvId) (knownEpoch msgEpoch : Nat)
    (st : TaskState) : TaskState :=
  if senderEnv != originEnv || msgEpoch != knownEpoch then st
  else match st with
  | .queued => .cancelled true
  | .dispatched | .running => .cancelled false
  | _ => st

/-- Cancel acknowledgment requires both authorized executor (`senderEnv == executorEnv`)
    and exact `msgEpoch == knownEpoch`. -/
def applyCancelAck (executorEnv senderEnv : EnvId) (knownEpoch msgEpoch : Nat)
    (st : TaskState) : TaskState :=
  if senderEnv != executorEnv || msgEpoch != knownEpoch then st
  else match st with
  | .cancelled false => .cancelled true
  | _ => st

structure PendingPermission where
  requestId : Nat
  taskId : TaskId
  approverEnv : EnvId
  createdEpoch : Nat
  deriving DecidableEq, Repr

inductive PermOutcome where
  | granted
  | denied
  deriving DecidableEq, Repr

/-- Permission resolution is composed with task state, exact epoch fencing (both message
    epoch AND pending-request creation epoch), and pending request correlation: it grants
    ONLY when the task is `.running`, `(requestId, taskId, approverEnv)` matches,
    `p.createdEpoch == knownEpoch`, `msgEpoch == knownEpoch`, and the request is neither
    timed out nor revoked and is explicitly approved. -/
def resolvePermission (knownEpoch msgEpoch : Nat) (tasks : AssocMap.Map TaskId TaskState)
    (pending : Option PendingPermission) (reqId : Nat) (taskId : TaskId) (approverEnv : EnvId)
    (timedOut revoked approved : Bool) : PermOutcome :=
  if msgEpoch != knownEpoch || timedOut || revoked || !approved then
    .denied
  else
    match pending, AssocMap.lookup taskId tasks with
    | some p, some .running =>
      if p.requestId == reqId && p.taskId == taskId &&
         p.approverEnv == approverEnv && p.createdEpoch == knownEpoch then
        .granted
      else
        .denied
    | _, _ => .denied

theorem cross_origin_task_id_rejected (maxHops knownEpoch : Nat) (senderEnv : EnvId)
    (supportedCaps : List CapId) (tasks : AssocMap.Map TaskId TaskState) (req : TaskRequest)
    (hSpoof : req.taskId.1 ≠ senderEnv) :
    handleTaskSubmit maxHops knownEpoch knownEpoch senderEnv supportedCaps tasks req =
      (tasks, .unauthorizedOrigin) := by
  simp [handleTaskSubmit, hSpoof]

theorem duplicate_task_never_reexecutes (maxHops knownEpoch : Nat)
    (supportedCaps : List CapId) (tasks : AssocMap.Map TaskId TaskState) (req : TaskRequest)
    (st : TaskState) (hSeen : AssocMap.lookup req.taskId tasks = some st) :
    let (tasks', decision) :=
      handleTaskSubmit maxHops knownEpoch knownEpoch req.taskId.1 supportedCaps tasks req
    tasks' = tasks ∧ decision ≠ .accepted := by
  cases hTerm : isTerminal st <;> simp [handleTaskSubmit, hSeen, hTerm]

theorem result_only_finalizes_running (executorEnv senderEnv : EnvId)
    (knownEpoch msgEpoch payload : Nat) (ok : Bool)
    (st : TaskState) (hNotRunning : st ≠ .running) :
    applyTaskResult executorEnv senderEnv knownEpoch msgEpoch st ok payload = st := by
  cases st <;> by_cases hS : senderEnv = executorEnv <;> by_cases hEq : msgEpoch = knownEpoch <;>
    simp_all [applyTaskResult]

theorem terminal_task_states_absorbing (ownerEnv senderEnv : EnvId)
    (knownEpoch msgEpoch payload : Nat) (ok : Bool)
    (st : TaskState) (hTerm : isTerminal st = true) :
    applyTaskResult ownerEnv senderEnv knownEpoch msgEpoch st ok payload = st ∧
    applyTaskCancel ownerEnv senderEnv knownEpoch msgEpoch st = st := by
  cases st <;> simp [isTerminal] at hTerm <;>
    by_cases hS : senderEnv = ownerEnv <;> by_cases hEq : msgEpoch = knownEpoch <;>
    simp [applyTaskResult, applyTaskCancel, hS, hEq]

theorem unauthorized_or_mismatched_epoch_cannot_mutate_task (ownerEnv senderEnv : EnvId)
    (knownEpoch msgEpoch payload : Nat) (ok : Bool)
    (st : TaskState) (hBlock : senderEnv ≠ ownerEnv ∨ msgEpoch ≠ knownEpoch) :
    applyTaskResult ownerEnv senderEnv knownEpoch msgEpoch st ok payload = st ∧
    applyTaskCancel ownerEnv senderEnv knownEpoch msgEpoch st = st ∧
    applyCancelAck ownerEnv senderEnv knownEpoch msgEpoch st = st := by
  rcases hBlock with hS | hNe
  · simp [applyTaskResult, applyTaskCancel, applyCancelAck, hS]
  · simp [applyTaskResult, applyTaskCancel, applyCancelAck, hNe]

theorem permission_requires_running_task_and_matching_request (knownEpoch msgEpoch : Nat)
    (tasks : AssocMap.Map TaskId TaskState) (pending : Option PendingPermission)
    (reqId : Nat) (taskId : TaskId) (approverEnv : EnvId)
    (timedOut revoked approved : Bool)
    (hGranted : resolvePermission knownEpoch msgEpoch tasks pending reqId taskId approverEnv
      timedOut revoked approved = .granted) :
    msgEpoch = knownEpoch ∧
    timedOut = false ∧
    revoked = false ∧
    approved = true ∧
    AssocMap.lookup taskId tasks = some .running ∧
    pending = some ⟨reqId, taskId, approverEnv, knownEpoch⟩ := by
  unfold resolvePermission at hGranted
  by_cases hCond : (msgEpoch != knownEpoch || timedOut || revoked || !approved) = true
  · simp [hCond] at hGranted
  · simp only [hCond, Bool.false_eq_true, ↓reduceIte] at hGranted
    simp only [Bool.or_eq_true, bne_iff_ne, Bool.not_eq_true', not_or] at hCond
    rcases hCond with ⟨⟨⟨hEp, hTo⟩, hRev⟩, hApp⟩
    have hEpEq : msgEpoch = knownEpoch := Classical.byContradiction hEp
    have hToF : timedOut = false := Bool.eq_false_iff.mpr hTo
    have hRevF : revoked = false := Bool.eq_false_iff.mpr hRev
    have hAppT : approved = true := by cases approved <;> simp_all
    cases hPend : pending with
    | none => simp [hPend] at hGranted
    | some p =>
      cases hTask : AssocMap.lookup taskId tasks with
      | none => simp [hPend, hTask] at hGranted
      | some st =>
        cases st <;> simp [hPend, hTask] at hGranted
        rcases hGranted with ⟨⟨⟨h1, h2⟩, h3⟩, h4⟩
        cases p
        simp_all

/-! ## 4. Offline Outbox Queue, Deduplication & Capacity Reclamation -/

inductive OutboxOp where
  | taskSubmit
  | taskCancel
  deriving DecidableEq, BEq, Repr

structure OutboxKey where
  targetEnv : EnvId
  taskId : TaskId
  op : OutboxOp
  deriving DecidableEq, BEq, Repr

structure OutboxEntry where
  key : OutboxKey
  epoch : Nat
  attempts : Nat
  maxAttempts : Nat
  deriving DecidableEq, Repr

def canRetry (e : OutboxEntry) : Bool :=
  decide (e.attempts < e.maxAttempts)

def recordRetry (e : OutboxEntry) : OutboxEntry :=
  if canRetry e then { e with attempts := e.attempts + 1 } else e

def hasKey (q : List OutboxEntry) (k : OutboxKey) : Bool :=
  q.any (fun e => e.key == k)

inductive EnqueueOutcome where
  | enqueued (q' : List OutboxEntry)
  | duplicate
  | full
  deriving DecidableEq, Repr

/-- Enqueue rejects duplicates by `OutboxKey` and fails closed when at `maxSize`. -/
def enqueueOutbox (maxSize : Nat) (q : List OutboxEntry) (e : OutboxEntry) : EnqueueOutcome :=
  if hasKey q e.key then .duplicate
  else if q.length < maxSize then .enqueued (q ++ [e])
  else .full

/-- Acknowledging an entry removes it from the active outbox, reclaiming capacity. -/
def ackOutbox (q : List OutboxEntry) (k : OutboxKey) : List OutboxEntry :=
  q.filter (fun e => e.key != k)

/-- Pruning dead-lettered entries removes exhausted items (`attempts >= maxAttempts`),
    reclaiming capacity so exhausted entries cannot permanently leak outbox slots. -/
def pruneDeadLetters (q : List OutboxEntry) : List OutboxEntry × List OutboxEntry :=
  (q.filter canRetry, q.filter (fun e => !canRetry e))

theorem outbox_capacity_invariant (maxSize : Nat) (q q' : List OutboxEntry) (e : OutboxEntry)
    (hEnq : enqueueOutbox maxSize q e = .enqueued q') :
    q'.length ≤ maxSize := by
  unfold enqueueOutbox at hEnq
  split at hEnq
  · cases hEnq
  · split at hEnq
    · cases hEnq
      simp
      omega
    · cases hEnq

theorem outbox_rejects_duplicate (maxSize : Nat) (q : List OutboxEntry) (e : OutboxEntry)
    (hDup : hasKey q e.key = true) :
    enqueueOutbox maxSize q e = .duplicate := by
  simp [enqueueOutbox, hDup]

theorem ack_reclaims_key (q : List OutboxEntry) (k : OutboxKey) :
    hasKey (ackOutbox q k) k = false ∧ (ackOutbox q k).length ≤ q.length := by
  constructor
  · simp only [hasKey, ackOutbox, List.any_eq_false, List.mem_filter, Bool.not_eq_true]
    intro x hx
    simpa [bne] using hx.2
  · exact List.length_filter_le _ _

theorem prune_removes_exhausted_entries (q : List OutboxEntry) :
    (∀ e ∈ (pruneDeadLetters q).1, e.attempts < e.maxAttempts) ∧
    (pruneDeadLetters q).1.length ≤ q.length := by
  constructor
  · intro e he
    simp [pruneDeadLetters, canRetry] at he
    exact he.2
  · exact List.length_filter_le _ _

theorem retry_bounded_by_max_attempts (e : OutboxEntry) (h : e.attempts ≤ e.maxAttempts) :
    (recordRetry e).attempts ≤ e.maxAttempts := by
  by_cases hRetry : canRetry e = true
  · simp [recordRetry, hRetry]
    simp [canRetry] at hRetry
    omega
  · simp [recordRetry, hRetry, h]

/-! ## 5. Heartbeat Liveness Watchdog (One-Shot Sequence-Bound ACK & Monotonic Thresholds) -/

inductive PeerHealth where
  | online (missed : Nat)
  | suspected (missed : Nat)
  | offline
  deriving DecidableEq, Repr

structure HeartbeatState where
  health : PeerHealth
  pendingSeq : Option Nat
  deriving DecidableEq, Repr

def validThresholds (suspectThreshold offlineThreshold : Nat) : Prop :=
  0 < suspectThreshold ∧ suspectThreshold < offlineThreshold

/-- Heartbeat ACK restores `.online 0` AND consumes `pendingSeq := none` ONLY on an active
    (non-offline) session whose outstanding probe matches `ackSeq`. Offline peers require
    a fresh authenticated handshake to return online, and consumed ACKs cannot be replayed. -/
def onHeartbeatAck (sessionReady : Bool) (ackSeq : Nat) (s : HeartbeatState) : HeartbeatState :=
  match s.health, s.pendingSeq with
  | .offline, _ => { s with pendingSeq := none }
  | .online _, some expected | .suspected _, some expected =>
    if sessionReady && ackSeq == expected then
      { health := .online 0, pendingSeq := none }
    else s
  | _, none => s

/-- Missed heartbeat ticks advance monotonically: `.suspected` never regresses to `.online`. -/
def onHeartbeatMiss (suspectThreshold offlineThreshold : Nat) (s : HeartbeatState) :
    HeartbeatState :=
  let nextHealth :=
    match s.health with
    | .offline => .offline
    | .online m =>
      let next := m + 1
      if next ≥ offlineThreshold then .offline
      else if next ≥ suspectThreshold then .suspected next
      else .online next
    | .suspected m =>
      let next := m + 1
      if next ≥ offlineThreshold then .offline
      else .suspected next
  { s with health := nextHealth }

theorem offline_not_resurrected_by_heartbeat_ack (sessionReady : Bool)
    (ackSeq : Nat) (pending : Option Nat) :
    (onHeartbeatAck sessionReady ackSeq ⟨.offline, pending⟩).health = .offline := rfl

theorem valid_ack_restores_online_and_consumes_probe (seq : Nat) (h : PeerHealth)
    (hNotOff : h ≠ .offline) :
    onHeartbeatAck true seq ⟨h, some seq⟩ = ⟨.online 0, none⟩ := by
  cases h <;> simp_all [onHeartbeatAck]

theorem replayed_heartbeat_ack_ignored (suspectThreshold offlineThreshold seq : Nat)
    (h : PeerHealth) (hNotOff : h ≠ .offline) :
    let s1 := onHeartbeatAck true seq ⟨h, some seq⟩
    let s2 := onHeartbeatMiss suspectThreshold offlineThreshold s1
    onHeartbeatAck true seq s2 = s2 := by
  cases h <;> simp_all [onHeartbeatAck, onHeartbeatMiss] <;>
    (by_cases h1 : 1 ≥ offlineThreshold <;> by_cases h2 : 1 ≥ suspectThreshold <;>
      simp [h1, h2])

theorem wrong_seq_ack_ignored (sessionReady : Bool) (expectedSeq ackSeq : Nat) (h : PeerHealth)
    (hNotOff : h ≠ .offline) (hNe : ackSeq ≠ expectedSeq) :
    onHeartbeatAck sessionReady ackSeq ⟨h, some expectedSeq⟩ = ⟨h, some expectedSeq⟩ := by
  cases h <;> simp_all [onHeartbeatAck]

theorem suspected_never_regresses_to_online_on_miss (suspectThreshold offlineThreshold m : Nat)
    (pending : Option Nat) :
    ∀ k, (onHeartbeatMiss suspectThreshold offlineThreshold ⟨.suspected m, pending⟩).health ≠
      .online k := by
  intro k
  by_cases hOff : m + 1 ≥ offlineThreshold <;> simp [onHeartbeatMiss, hOff]

theorem missed_heartbeats_reach_offline (suspectThreshold offlineThreshold m : Nat)
    (pending : Option Nat) (hReach : m + 1 ≥ offlineThreshold) :
    (onHeartbeatMiss suspectThreshold offlineThreshold ⟨.online m, pending⟩).health = .offline ∧
    (onHeartbeatMiss suspectThreshold offlineThreshold ⟨.suspected m, pending⟩).health = .offline := by
  simp [onHeartbeatMiss, hReach]

theorem offline_absorbs_further_misses (suspectThreshold offlineThreshold : Nat)
    (pending : Option Nat) :
    (onHeartbeatMiss suspectThreshold offlineThreshold ⟨.offline, pending⟩).health = .offline := rfl

end NokoSpec.Protocol.TailcatBotMesh
