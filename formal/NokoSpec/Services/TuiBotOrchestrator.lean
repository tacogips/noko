import NokoSpec.Services.BotDroneLifecycle

namespace NokoSpec.Services.TuiBotOrchestrator

open NokoSpec.Services.BotDroneLifecycle

/-! ## D28: `noko tui` Serve-Mode Binding, GUI-Parity Control Path, and T3-Style ACP Handoff -/

/-- Backend connection modes supported by `noko tui`. -/
inductive TuiBackendMode where
  | embeddedServe
  | localDaemon
  | remoteServe
  deriving DecidableEq, Repr

/-- Every `noko tui` backend mode binds to `ExecutionMode.serve` (never `directRun`). -/
def resolveExecutionMode : TuiBackendMode → ExecutionMode
  | .embeddedServe => .serve
  | .localDaemon => .serve
  | .remoteServe => .serve

theorem tui_always_binds_serve_mode (m : TuiBackendMode) :
    resolveExecutionMode m = .serve := by
  cases m <;> rfl

/-- All 8 primary views providing full GUI-to-TUI parity in an Orca/`herdr`-style shell. -/
inductive TuiView where
  | botChat
  | droneInspector
  | needsYouQueue
  | workflows
  | tasksKnowledge
  | plugins
  | agentsMesh
  | settings
  deriving DecidableEq, Repr

/-- Operator commands dispatched from `noko tui`. -/
inductive TuiCommand where
  | answerEscalation (droneId requestId optionId : Nat)
  | approveLaunch (proposalId : Nat)
  | cancelDrone (droneId : Nat)
  | triggerHandover (droneId : Nat)
  | manualWatchdog (droneId stepId : Nat)
  | sendPrompt (topicId : Nat)
  deriving DecidableEq, Repr

def isUrgentControlCommand : TuiCommand → Bool
  | .sendPrompt _ => false
  | _ => true

inductive DispatchResult where
  | executedImmediately
  | queuedBehindLlm
  deriving DecidableEq, Repr

/-- Deterministic zero-LLM control plane executes urgent operator commands even while LLM is busy. -/
def dispatchTuiCommand (llmBusy : Bool) (cmd : TuiCommand) : DispatchResult :=
  if isUrgentControlCommand cmd then
    .executedImmediately
  else if llmBusy then
    .queuedBehindLlm
  else
    .executedImmediately

theorem deterministic_control_bypasses_busy_llm (cmd : TuiCommand) :
    isUrgentControlCommand cmd = true →
    dispatchTuiCommand true cmd = .executedImmediately := by
  intro hUrgent
  simp [dispatchTuiCommand, hUrgent]

/-- Interactive TUI escalation/approval card enforcing atomic at-most-once resolution. -/
structure TuiEscalationCard where
  cardId : Nat
  attemptId : Nat
  resolved : Bool
  deriving DecidableEq, Repr

def submitTuiCardResolution (card : TuiEscalationCard) (attemptId : Nat) :
    Option TuiEscalationCard :=
  if !card.resolved && card.attemptId == attemptId then
    some { card with resolved := true }
  else
    none

theorem tui_escalation_card_single_resolution
    (card card' : TuiEscalationCard) (a1 a2 : Nat) :
    submitTuiCardResolution card a1 = some card' →
    submitTuiCardResolution card' a2 = none := by
  intro h
  unfold submitTuiCardResolution at h
  split at h
  · cases h
    simp [submitTuiCardResolution]
  · cases h

/-! ### T3-Style ACP Cross-Harness Delegation & Delta Context Handoff -/

/-- Native ACP-capable agent harnesses orchestrated by `noko`. -/
inductive AcpHarnessId where
  | claudeCode
  | codex
  | gemini
  | cursor
  | openCode
  deriving DecidableEq, Repr

/-- Per-harness native ACP session binding tracked on a logical orchestration thread. -/
structure HarnessSessionBinding where
  harness : AcpHarnessId
  acpSessionId : Nat
  syncedThroughTurn : Nat
  sessionAlive : Bool
  deriving DecidableEq, Repr

/-- Redacted handoff payload prepared when switching active ACP harnesses. -/
structure HandoffPayload where
  redacted : Bool
  fromTurnExclusive : Nat
  toTurnInclusive : Nat
  includesSummary : Bool
  deriving DecidableEq, Repr

/-- Monotonic D24 sandbox capability bitmask. -/
structure SandboxCaps where
  allowWorkspaceWrite : Bool
  allowNetwork : Bool
  allowMutatingPlugins : Bool
  deriving DecidableEq, Repr

def intersectCaps (ceiling requested : SandboxCaps) : SandboxCaps :=
  { allowWorkspaceWrite := ceiling.allowWorkspaceWrite && requested.allowWorkspaceWrite
    allowNetwork := ceiling.allowNetwork && requested.allowNetwork
    allowMutatingPlugins := ceiling.allowMutatingPlugins && requested.allowMutatingPlugins }

def capsWithinCeiling (effective ceiling : SandboxCaps) : Prop :=
  (effective.allowWorkspaceWrite = true → ceiling.allowWorkspaceWrite = true) ∧
  (effective.allowNetwork = true → ceiling.allowNetwork = true) ∧
  (effective.allowMutatingPlugins = true → ceiling.allowMutatingPlugins = true)

theorem intersect_caps_preserves_ceiling (ceiling requested : SandboxCaps) :
    capsWithinCeiling (intersectCaps ceiling requested) ceiling := by
  refine ⟨?_, ?_, ?_⟩
  · intro h
    cases hC : ceiling.allowWorkspaceWrite <;> simp [intersectCaps, hC] at h ⊢
  · intro h
    cases hC : ceiling.allowNetwork <;> simp [intersectCaps, hC] at h ⊢
  · intro h
    cases hC : ceiling.allowMutatingPlugins <;> simp [intersectCaps, hC] at h ⊢

/-- Logical orchestration thread state across multiple ACP harnesses. -/
structure ThreadOrchestratorState where
  activeHarness : AcpHarnessId
  turnInFlight : Bool
  currentTurn : Nat
  nextSessionId : Nat
  bindings : List HarnessSessionBinding
  hostCeiling : SandboxCaps
  effectiveCaps : SandboxCaps
  deriving DecidableEq, Repr

inductive HandoffPlan where
  | reuseAlreadySynced (acpSessionId : Nat)
  | resumeNativeDelta (acpSessionId fromTurnExclusive toTurnInclusive : Nat)
  | freshSessionWithSummary (newSessionId : Nat)
  deriving DecidableEq, Repr

def upsertBinding (bs : List HarnessSessionBinding) (b : HarnessSessionBinding) :
    List HarnessSessionBinding :=
  b :: bs.filter (fun existing => existing.harness != b.harness)

/-- Switches the active ACP harness on a thread with single-writer turn fencing,
    mandatory redaction, zero-delta reuse when already synced, non-empty native delta resume
    when live behind `currentTurn`, strictly monotonic fresh-session allocation when expired,
    and monotonic D24 policy intersection. -/
def switchHarness
    (st : ThreadOrchestratorState)
    (target : AcpHarnessId)
    (targetCaps : SandboxCaps)
    (payload : HandoffPayload) :
    Option (HandoffPlan × ThreadOrchestratorState) :=
  if st.turnInFlight then
    none
  else if !payload.redacted then
    none
  else
    let newCaps := intersectCaps st.hostCeiling targetCaps
    match st.bindings.find? (fun b => b.harness == target) with
    | some existing =>
        if existing.sessionAlive then
          if existing.syncedThroughTurn == st.currentTurn then
            some (.reuseAlreadySynced existing.acpSessionId,
                  { st with
                    activeHarness := target
                    effectiveCaps := newCaps })
          else if existing.syncedThroughTurn < st.currentTurn then
            if payload.fromTurnExclusive == existing.syncedThroughTurn &&
               payload.toTurnInclusive == st.currentTurn then
              let updatedBinding := { existing with syncedThroughTurn := st.currentTurn }
              some (.resumeNativeDelta existing.acpSessionId
                      existing.syncedThroughTurn st.currentTurn,
                    { st with
                      activeHarness := target
                      bindings := upsertBinding st.bindings updatedBinding
                      effectiveCaps := newCaps })
            else
              none
          else
            none
        else if payload.includesSummary then
          let freshId := Nat.max st.nextSessionId (existing.acpSessionId + 1)
          let freshBinding : HarnessSessionBinding :=
            { harness := target
              acpSessionId := freshId
              syncedThroughTurn := st.currentTurn
              sessionAlive := true }
          some (.freshSessionWithSummary freshId,
                { st with
                  activeHarness := target
                  nextSessionId := freshId + 1
                  bindings := upsertBinding st.bindings freshBinding
                  effectiveCaps := newCaps })
        else
          none
    | none =>
        if payload.includesSummary then
          let freshId := st.nextSessionId
          let freshBinding : HarnessSessionBinding :=
            { harness := target
              acpSessionId := freshId
              syncedThroughTurn := st.currentTurn
              sessionAlive := true }
          some (.freshSessionWithSummary freshId,
                { st with
                  activeHarness := target
                  nextSessionId := freshId + 1
                  bindings := upsertBinding st.bindings freshBinding
                  effectiveCaps := newCaps })
        else
          none

theorem harness_switch_blocked_while_turn_in_flight
    (st : ThreadOrchestratorState) (target : AcpHarnessId)
    (targetCaps : SandboxCaps) (payload : HandoffPayload) :
    st.turnInFlight = true →
    switchHarness st target targetCaps payload = none := by
  intro hBusy
  simp [switchHarness, hBusy]

theorem unredacted_handoff_always_rejected
    (st : ThreadOrchestratorState) (target : AcpHarnessId)
    (targetCaps : SandboxCaps) (payload : HandoffPayload) :
    payload.redacted = false →
    switchHarness st target targetCaps payload = none := by
  intro hUnred
  cases hBusy : st.turnInFlight <;> simp [switchHarness, hBusy, hUnred]

theorem synced_live_harness_reuses_without_empty_delta
    (st : ThreadOrchestratorState) (target : AcpHarnessId)
    (targetCaps : SandboxCaps) (payload : HandoffPayload)
    (existing : HarnessSessionBinding) :
    st.turnInFlight = false →
    payload.redacted = true →
    st.bindings.find? (fun b => b.harness == target) = some existing →
    existing.sessionAlive = true →
    existing.syncedThroughTurn = st.currentTurn →
    ∃ st', switchHarness st target targetCaps payload =
      some (.reuseAlreadySynced existing.acpSessionId, st') ∧
      st'.activeHarness = target ∧
      capsWithinCeiling st'.effectiveCaps st.hostCeiling := by
  intro hIdle hRed hFind hAlive hEq
  unfold switchHarness
  simp [hIdle, hRed, hFind, hAlive, hEq]
  exact intersect_caps_preserves_ceiling st.hostCeiling targetCaps

theorem live_harness_switch_resumes_native_session_with_exact_delta
    (st : ThreadOrchestratorState) (target : AcpHarnessId)
    (targetCaps : SandboxCaps) (payload : HandoffPayload)
    (existing : HarnessSessionBinding) :
    st.turnInFlight = false →
    payload.redacted = true →
    st.bindings.find? (fun b => b.harness == target) = some existing →
    existing.sessionAlive = true →
    existing.syncedThroughTurn < st.currentTurn →
    payload.fromTurnExclusive = existing.syncedThroughTurn →
    payload.toTurnInclusive = st.currentTurn →
    ∃ st', switchHarness st target targetCaps payload =
      some (.resumeNativeDelta existing.acpSessionId
              existing.syncedThroughTurn st.currentTurn, st') ∧
      existing.syncedThroughTurn < st.currentTurn ∧
      st'.activeHarness = target ∧
      capsWithinCeiling st'.effectiveCaps st.hostCeiling := by
  intro hIdle hRed hFind hAlive hLt hFrom hTo
  have hNe : existing.syncedThroughTurn ≠ st.currentTurn := Nat.ne_of_lt hLt
  unfold switchHarness
  simp [hIdle, hRed, hFind, hAlive, hNe, hLt, hFrom, hTo]
  exact intersect_caps_preserves_ceiling st.hostCeiling targetCaps

theorem expired_harness_switch_opens_strictly_newer_fresh_session
    (st : ThreadOrchestratorState) (target : AcpHarnessId)
    (targetCaps : SandboxCaps) (payload : HandoffPayload)
    (existing : HarnessSessionBinding) :
    st.turnInFlight = false →
    payload.redacted = true →
    payload.includesSummary = true →
    st.bindings.find? (fun b => b.harness == target) = some existing →
    existing.sessionAlive = false →
    ∃ freshId st', switchHarness st target targetCaps payload =
      some (.freshSessionWithSummary freshId, st') ∧
      existing.acpSessionId < freshId ∧
      freshId ≠ existing.acpSessionId ∧
      st'.nextSessionId = freshId + 1 ∧
      capsWithinCeiling st'.effectiveCaps st.hostCeiling := by
  intro hIdle hRed hSum hFind hDead
  refine ⟨Nat.max st.nextSessionId (existing.acpSessionId + 1), ?_⟩
  unfold switchHarness
  simp [hIdle, hRed, hSum, hFind, hDead]
  have hGt : existing.acpSessionId < Nat.max st.nextSessionId (existing.acpSessionId + 1) :=
    Nat.lt_of_lt_of_le (Nat.lt_succ_self existing.acpSessionId) (Nat.le_max_right _ _)
  exact ⟨hGt, Nat.ne_of_gt hGt, intersect_caps_preserves_ceiling st.hostCeiling targetCaps⟩

theorem harness_switch_preserves_sandbox_ceiling
    (st st' : ThreadOrchestratorState) (target : AcpHarnessId)
    (targetCaps : SandboxCaps) (payload : HandoffPayload) (plan : HandoffPlan) :
    switchHarness st target targetCaps payload = some (plan, st') →
    capsWithinCeiling st'.effectiveCaps st.hostCeiling := by
  intro h
  unfold switchHarness at h
  split at h
  · cases h
  · split at h
    · cases h
    · cases hFind : st.bindings.find? (fun b => b.harness == target) with
      | none =>
          simp [hFind] at h
          rcases h with ⟨_, _, hEq⟩
          subst hEq
          exact intersect_caps_preserves_ceiling st.hostCeiling targetCaps
      | some existing =>
          simp [hFind] at h
          split at h
          · split at h
            · cases h
              exact intersect_caps_preserves_ceiling st.hostCeiling targetCaps
            · split at h
              · simp at h
                rcases h with ⟨_, _, hEq⟩
                subst hEq
                exact intersect_caps_preserves_ceiling st.hostCeiling targetCaps
              · cases h
          · simp at h
            rcases h with ⟨_, _, hEq⟩
            subst hEq
            exact intersect_caps_preserves_ceiling st.hostCeiling targetCaps

end NokoSpec.Services.TuiBotOrchestrator
