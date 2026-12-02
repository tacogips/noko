import Oracle.Groups.ServicesPlatform.Codecs.BotDroneLifecycle
namespace Oracle.Groups.ServicesPlatform.BotDroneLifecycle
open Lean Oracle NokoSpec.Services.BotDroneLifecycle
private def obj := Json.mkObj
private def s := Json.str
private def variant (k : String) := obj [("kind", s k), ("fields", obj [])]
private def terminalHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return toJson (isTerminal (← stateCodec.decode (← j.getObjVal? "a")))
private def budgetHandler (j : Json) : Except String Json := do
  Codec.object ["w"] j
  return toJson (isWatchdogExhausted (← budgetCodec.decode (← j.getObjVal? "w")))
private def capsHandler (j : Json) : Except String Json := do
  Codec.object ["c"] j
  return toJson (isMutatingWorkflow (← capsCodec.decode (← j.getObjVal? "c")))
private def budget (n m r q : String) := obj [("nudgesUsed", s n), ("maxNudges", s m), ("restartsUsed", s r), ("maxRestarts", s q)]
private def caps (w r p : Bool) := obj [("writesWorkspace", toJson w), ("runsMutatingCommand", toJson r), ("mutatingPlugin", toJson p)]
private def outputHandler (j : Json) : Except String Json := do
  Codec.object ["store", "allowedTopics", "refId"] j
  return Codec.encodeOptional outputCodec.encode (resolveAuthorizedOutput (← Codec.list outputCodec.decode (← j.getObjVal? "store")) (← Codec.list Codec.u64 (← j.getObjVal? "allowedTopics")) (← Codec.u64 (← j.getObjVal? "refId")))
private def output := obj [("outputRefId", s "1"), ("canonicalTopicId", s "2")]
private def outputArgs (topics : List Json) := obj [("store", toJson [output]), ("allowedTopics", toJson topics), ("refId", s "1")]
private def stepHandler (j : Json) : Except String Json := do
  Codec.object ["s", "ev"] j
  return stateCodec.encode (stepDrone (← stateCodec.decode (← j.getObjVal? "s")) (← eventCodec.decode (← j.getObjVal? "ev")))
private def escalationHandler (j : Json) : Except String Json := do
  Codec.object ["rec", "attemptId", "requestId", "optionId"] j
  return Codec.encodeOptional recordCodec.encode (resolveEscalation (← recordCodec.decode (← j.getObjVal? "rec")) (← Codec.u64 (← j.getObjVal? "attemptId")) (← Codec.u64 (← j.getObjVal? "requestId")) (← Codec.u64 (← j.getObjVal? "optionId")))
private def rec (status : Json) := obj [("attemptId", s "1"), ("requestId", s "2"), ("status", status)]
private def escArgs (status : Json) := obj [("rec", rec status), ("attemptId", s "1"), ("requestId", s "2"), ("optionId", s "3")]
private def launchHandler (j : Json) : Except String Json := do
  Codec.object ["plan", "approval"] j
  return toJson (canExecuteLaunch (← launchCodec.decode (← j.getObjVal? "plan")) (← Codec.optional approvalCodec.decode (← j.getObjVal? "approval")))
private def digest := obj [("workflowDigest", s "1"), ("paramsDigest", s "2"), ("workspaceDigest", s "3"), ("executorId", s "4"), ("policyDigest", s "5")]
private def plan := obj [("origin", variant "registered"), ("caps", caps true false false), ("staticValid", toJson true), ("policySatisfied", toJson true), ("digest", digest)]
private def approval (revoked : Bool) := obj [("approvedDigest", digest), ("revoked", toJson revoked)]
private def config := obj [("checkIntervalSeconds", s "900"), ("maxInterventions", s "1"), ("maxInstanceRestarts", s "1")]
private def mcaps (w e : Bool) := obj [("writesWorkspace", toJson w), ("writesExternal", toJson e)]
private def bundle (red : Bool) := obj [("sourceEpoch", s "1"), ("redacted", toJson red), ("includesSessionContext", toJson true), ("includesWorkflowLogs", toJson true)]
private def supervision (state : String) (td : Bool) (monitor : Bool) := obj [("targetEpoch", s "1"), ("state", variant state), ("teardownConfirmed", toJson td), ("interventionsUsed", s "0"), ("restartsUsed", s "0"), ("monitorEpoch", s "2"), ("hasMonitor", toJson monitor)]
private def controlArgs (mode state : String) := obj [("mode", variant mode), ("role", variant "drone"), ("cfg", config), ("rec", supervision state true true)]
private def attachArgs (mode state : String) := obj [("mode", variant mode), ("role", variant "drone"), ("targetState", variant state), ("cfg", config)]
private def eligibleArgs (mode : String) := obj [("mode", variant mode), ("role", variant "drone"), ("cfg", config), ("caps", mcaps false false)]
private def tickArgs (state : String) (td : Bool) := obj [("mode", variant "serve"), ("role", variant "drone"), ("cfg", config), ("caps", mcaps false false), ("rec", supervision state td true), ("stalledOrExhausted", toJson true), ("bundle", bundle true)]
private def sideHandler (j : Json) : Except String Json := do
  Codec.object ["c"] j
  return toJson (isSideEffectFreeMonitor (← monitorCapsCodec.decode (← j.getObjVal? "c")))
private def cleanHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  return toJson (isCleanTerminal (← stateCodec.decode (← j.getObjVal? "s")))
private def handoverHandler (j : Json) : Except String Json := do
  Codec.object ["expectedEpoch", "b"] j
  return toJson (isValidHandoverBundle (← Codec.u64 (← j.getObjVal? "expectedEpoch")) (← handoverCodec.decode (← j.getObjVal? "b")))
private def reconcileHandler (j : Json) : Except String Json := do
  Codec.object ["rec"] j
  return supervisionCodec.encode (reconcileMonitorOnTerminal (← supervisionCodec.decode (← j.getObjVal? "rec")))
private def attachHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "role", "targetState", "cfg"] j
  return toJson (canAttachMonitorInstance (← modeCodec.decode (← j.getObjVal? "mode")) (← roleCodec.decode (← j.getObjVal? "role")) (← stateCodec.decode (← j.getObjVal? "targetState")) (← monitorConfigCodec.decode (← j.getObjVal? "cfg")))
private def eligibleHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "role", "cfg", "caps"] j
  return toJson (isEligibleMonitorTick (← modeCodec.decode (← j.getObjVal? "mode")) (← roleCodec.decode (← j.getObjVal? "role")) (← monitorConfigCodec.decode (← j.getObjVal? "cfg")) (← monitorCapsCodec.decode (← j.getObjVal? "caps")))
private def controlHandler (f : ExecutionMode → InstanceRole → MonitorConfig → TargetSupervisionRecord → TargetSupervisionRecord) (j : Json) : Except String Json := do
  Codec.object ["mode", "role", "cfg", "rec"] j
  return supervisionCodec.encode (f (← modeCodec.decode (← j.getObjVal? "mode")) (← roleCodec.decode (← j.getObjVal? "role")) (← monitorConfigCodec.decode (← j.getObjVal? "cfg")) (← supervisionCodec.decode (← j.getObjVal? "rec")))
private def tickHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "role", "cfg", "caps", "rec", "stalledOrExhausted", "bundle"] j
  let result := evaluateMonitorTick (← modeCodec.decode (← j.getObjVal? "mode")) (← roleCodec.decode (← j.getObjVal? "role")) (← monitorConfigCodec.decode (← j.getObjVal? "cfg")) (← monitorCapsCodec.decode (← j.getObjVal? "caps")) (← supervisionCodec.decode (← j.getObjVal? "rec")) (← j.getObjValAs? Bool "stalledOrExhausted") (← handoverCodec.decode (← j.getObjVal? "bundle"))
  return .arr #[actionCodec.encode result.1, supervisionCodec.encode result.2]
private def recreated (state : String) (monitor : Bool) := obj [("targetEpoch", s "1"), ("state", variant state), ("teardownConfirmed", toJson true), ("interventionsUsed", s "0"), ("restartsUsed", s "0"), ("monitorEpoch", s "3"), ("hasMonitor", toJson monitor)]
private def resumed := obj [("targetEpoch", s "2"), ("state", variant "running"), ("teardownConfirmed", toJson false), ("interventionsUsed", s "0"), ("restartsUsed", s "0"), ("monitorEpoch", s "3"), ("hasMonitor", toJson true)]
def entries : List OracleEntry := [
  -- D27 and orchestration §5 forbid workspace and external writes.
  ⟨"Services.BotDroneLifecycle", "isSideEffectFreeMonitor", ``isSideEffectFreeMonitor, sideHandler, [(obj [("c", mcaps false false)], toJson true), (obj [("c", mcaps false true)], toJson false)]⟩,
  -- D27 admits serve targets, but never direct runs.
  ⟨"Services.BotDroneLifecycle", "canAttachMonitorInstance", ``canAttachMonitorInstance, attachHandler, [(attachArgs "serve" "running", toJson true), (attachArgs "directRun" "running", toJson false)]⟩,
  -- D27 cleanup removes terminal monitors while active targets retain them.
  ⟨"Services.BotDroneLifecycle", "reconcileMonitorOnTerminal", ``reconcileMonitorOnTerminal, reconcileHandler, [(obj [("rec", supervision "completed" true true)], supervision "completed" true false), (obj [("rec", supervision "running" true true)], supervision "running" true true)]⟩,
  -- D27 requires serve mode for each side-effect-free tick.
  ⟨"Services.BotDroneLifecycle", "isEligibleMonitorTick", ``isEligibleMonitorTick, eligibleHandler, [(eligibleArgs "serve", toJson true), (eligibleArgs "directRun", toJson false)]⟩,
  -- D27 recreation increments the monitor epoch and preserves durable counters.
  ⟨"Services.BotDroneLifecycle", "deleteAndRecreateMonitor", ``deleteAndRecreateMonitor, controlHandler deleteAndRecreateMonitor, [(controlArgs "serve" "running", recreated "running" true), (controlArgs "directRun" "running", recreated "running" false)]⟩,
  -- D27 requires a redacted bundle with matching epoch and both context and logs.
  ⟨"Services.BotDroneLifecycle", "isValidHandoverBundle", ``isValidHandoverBundle, handoverHandler, [(obj [("expectedEpoch", s "1"), ("b", bundle true)], toJson true), (obj [("expectedEpoch", s "1"), ("b", bundle false)], toJson false)]⟩,
  -- D27 forced continuation creates a fresh monitor only under serve.
  ⟨"Services.BotDroneLifecycle", "forcedResumeTarget", ``forcedResumeTarget, controlHandler forcedResumeTarget, [(controlArgs "serve" "completed", resumed), (controlArgs "directRun" "completed", supervision "completed" true true)]⟩,
  -- D27 clean completion removes the monitor; stalled failure needs recovery.
  ⟨"Services.BotDroneLifecycle", "isCleanTerminal", ``isCleanTerminal, cleanHandler, [(obj [("s", variant "completed")], toJson true), (obj [("s", variant "failedStalled")], toJson false)]⟩,
  -- D27 cleans up on completion and fences a stalled replacement until teardown.
  ⟨"Services.BotDroneLifecycle", "evaluateMonitorTick", ``evaluateMonitorTick, tickHandler, [(tickArgs "completed" true, .arr #[variant "cleanupMonitor", supervision "completed" true false]), (tickArgs "failedStalled" false, .arr #[variant "requestTeardownBeforeRestart", supervision "failedStalled" false true])]⟩,

  -- A mutating launch requires an exact unrevoked approval; revocation denies it.
  ⟨"Services.BotDroneLifecycle", "canExecuteLaunch", ``canExecuteLaunch, launchHandler, [(obj [("plan", plan), ("approval", approval false)], toJson true), (obj [("plan", plan), ("approval", approval true)], toJson false)]⟩,
  -- Placement starts a queued drone; terminal states absorb events.
  ⟨"Services.BotDroneLifecycle", "stepDrone", ``stepDrone, stepHandler, [(obj [("s", variant "queued"), ("ev", variant "placed")], variant "starting"), (obj [("s", variant "completed"), ("ev", variant "failError")], variant "completed")]⟩,
  -- Matching pending records become answered; cancelled records cannot resolve.
  ⟨"Services.BotDroneLifecycle", "resolveEscalation", ``resolveEscalation, escalationHandler, [(escArgs (variant "pending"), rec (obj [("kind", s "answered"), ("fields", obj [("optionId", s "3")])])), (escArgs (variant "cancelled"), .null)]⟩,
  -- The canonical topic must be present in the caller's allowed topics.
  ⟨"Services.BotDroneLifecycle", "resolveAuthorizedOutput", ``resolveAuthorizedOutput, outputHandler, [(outputArgs [s "2"], output), (outputArgs [], .null)]⟩,
  -- Completed is terminal; cancelling still awaits teardown.
  ⟨"Services.BotDroneLifecycle", "isTerminal", ``isTerminal, terminalHandler, [(obj [("a", variant "completed")], toJson true), (obj [("a", variant "cancelling")], toJson false)]⟩,
  -- Both counters must reach their respective ceilings.
  ⟨"Services.BotDroneLifecycle", "isWatchdogExhausted", ``isWatchdogExhausted, budgetHandler, [(obj [("w", budget "2" "2" "1" "1")], toJson true), (obj [("w", budget "2" "2" "0" "1")], toJson false)]⟩,
  -- Any mutating capability suffices; no capability is read-only.
  ⟨"Services.BotDroneLifecycle", "isMutatingWorkflow", ``isMutatingWorkflow, capsHandler, [(obj [("c", caps true false false)], toJson true), (obj [("c", caps false false false)], toJson false)]⟩]
end Oracle.Groups.ServicesPlatform.BotDroneLifecycle
