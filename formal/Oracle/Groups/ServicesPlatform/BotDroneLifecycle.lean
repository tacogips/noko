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
def entries : List OracleEntry := [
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
