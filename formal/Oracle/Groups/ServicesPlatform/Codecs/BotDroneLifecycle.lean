import Oracle.Entry
namespace Oracle.Groups.ServicesPlatform.BotDroneLifecycle
open Lean Oracle NokoSpec.Services.BotDroneLifecycle

def stateCodec : Codec.ObjectCodec DroneState := Codec.variant
  (fun x => (match x with | .queued => "queued" | .starting => "starting" | .running => "running" | .stalled => "stalled" | .waitingUser => "waitingUser" | .disconnected => "disconnected" | .cancelling => "cancelling" | .completed => "completed" | .failedStalled => "failedStalled" | .failedError => "failedError" | .cancelled => "cancelled", Json.mkObj []))
  [{kind := "queued", keys := [], decode := fun _ => pure .queued}, {kind := "starting", keys := [], decode := fun _ => pure .starting}, {kind := "running", keys := [], decode := fun _ => pure .running}, {kind := "stalled", keys := [], decode := fun _ => pure .stalled}, {kind := "waitingUser", keys := [], decode := fun _ => pure .waitingUser}, {kind := "disconnected", keys := [], decode := fun _ => pure .disconnected}, {kind := "cancelling", keys := [], decode := fun _ => pure .cancelling}, {kind := "completed", keys := [], decode := fun _ => pure .completed}, {kind := "failedStalled", keys := [], decode := fun _ => pure .failedStalled}, {kind := "failedError", keys := [], decode := fun _ => pure .failedError}, {kind := "cancelled", keys := [], decode := fun _ => pure .cancelled}]
def budgetCodec : Codec.ObjectCodec WatchdogBudget := Codec.struct
  [{name := "nudgesUsed", encode := fun x => Codec.encodeU64 x.nudgesUsed}, {name := "maxNudges", encode := fun x => Codec.encodeU64 x.maxNudges}, {name := "restartsUsed", encode := fun x => Codec.encodeU64 x.restartsUsed}, {name := "maxRestarts", encode := fun x => Codec.encodeU64 x.maxRestarts}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "nudgesUsed"), ← Codec.u64 (← j.getObjVal? "maxNudges"), ← Codec.u64 (← j.getObjVal? "restartsUsed"), ← Codec.u64 (← j.getObjVal? "maxRestarts")⟩)
def capsCodec : Codec.ObjectCodec WorkflowCaps := Codec.struct
  [{name := "writesWorkspace", encode := fun x => toJson x.writesWorkspace}, {name := "runsMutatingCommand", encode := fun x => toJson x.runsMutatingCommand}, {name := "mutatingPlugin", encode := fun x => toJson x.mutatingPlugin}]
  (fun j => do return ⟨← j.getObjValAs? Bool "writesWorkspace", ← j.getObjValAs? Bool "runsMutatingCommand", ← j.getObjValAs? Bool "mutatingPlugin"⟩)
def outputCodec : Codec.ObjectCodec StoredOutput := Codec.struct
  [{name := "outputRefId", encode := fun x => Codec.encodeU64 x.outputRefId}, {name := "canonicalTopicId", encode := fun x => Codec.encodeU64 x.canonicalTopicId}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "outputRefId"), ← Codec.u64 (← j.getObjVal? "canonicalTopicId")⟩)
def eventCodec : Codec.ObjectCodec DroneEvent := Codec.variant
  (fun x => match x with | .placed => ("placed", Json.mkObj []) | .firstProgress => ("firstProgress", Json.mkObj []) | .stallDetected => ("stallDetected", Json.mkObj []) | .stallRecovered => ("stallRecovered", Json.mkObj []) | .escalationOpened => ("escalationOpened", Json.mkObj []) | .escalationAnswered => ("escalationAnswered", Json.mkObj []) | .nodeLost => ("nodeLost", Json.mkObj []) | .nodeReconnected => ("nodeReconnected", Json.mkObj []) | .cancelRequested => ("cancelRequested", Json.mkObj []) | .cancelTeardownConfirmed => ("cancelTeardownConfirmed", Json.mkObj []) | .completeOk => ("completeOk", Json.mkObj []) | .failError => ("failError", Json.mkObj []) | .watchdogTick w => ("watchdogTick", Json.mkObj [("budget", budgetCodec.encode w)]))
  [{kind := "placed", keys := [], decode := fun _ => pure .placed}, {kind := "firstProgress", keys := [], decode := fun _ => pure .firstProgress}, {kind := "stallDetected", keys := [], decode := fun _ => pure .stallDetected}, {kind := "stallRecovered", keys := [], decode := fun _ => pure .stallRecovered}, {kind := "escalationOpened", keys := [], decode := fun _ => pure .escalationOpened}, {kind := "escalationAnswered", keys := [], decode := fun _ => pure .escalationAnswered}, {kind := "nodeLost", keys := [], decode := fun _ => pure .nodeLost}, {kind := "nodeReconnected", keys := [], decode := fun _ => pure .nodeReconnected}, {kind := "cancelRequested", keys := [], decode := fun _ => pure .cancelRequested}, {kind := "cancelTeardownConfirmed", keys := [], decode := fun _ => pure .cancelTeardownConfirmed}, {kind := "completeOk", keys := [], decode := fun _ => pure .completeOk}, {kind := "failError", keys := [], decode := fun _ => pure .failError}, {kind := "watchdogTick", keys := ["budget"], decode := fun j => do return .watchdogTick (← budgetCodec.decode (← j.getObjVal? "budget"))}]
def statusCodec : Codec.ObjectCodec EscalationStatus := Codec.variant
  (fun x => match x with | .pending => ("pending", Json.mkObj []) | .cancelled => ("cancelled", Json.mkObj []) | .answered id => ("answered", Json.mkObj [("optionId", Codec.encodeU64 id)]))
  [{kind := "pending", keys := [], decode := fun _ => pure .pending}, {kind := "cancelled", keys := [], decode := fun _ => pure .cancelled}, {kind := "answered", keys := ["optionId"], decode := fun j => do return .answered (← Codec.u64 (← j.getObjVal? "optionId"))}]
def recordCodec : Codec.ObjectCodec EscalationRecord := Codec.struct
  [{name := "attemptId", encode := fun x => Codec.encodeU64 x.attemptId}, {name := "requestId", encode := fun x => Codec.encodeU64 x.requestId}, {name := "status", encode := fun x => statusCodec.encode x.status}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "attemptId"), ← Codec.u64 (← j.getObjVal? "requestId"), ← statusCodec.decode (← j.getObjVal? "status")⟩)
def originCodec : Codec.ObjectCodec WorkflowOrigin := Codec.variant
  (fun x => (match x with | .registered => "registered" | .archetype => "archetype" | .generated => "generated", Json.mkObj []))
  [{kind := "registered", keys := [], decode := fun _ => pure .registered}, {kind := "archetype", keys := [], decode := fun _ => pure .archetype}, {kind := "generated", keys := [], decode := fun _ => pure .generated}]
def digestCodec : Codec.ObjectCodec LaunchDigest := Codec.struct
  [{name := "workflowDigest", encode := fun x => Codec.encodeU64 x.workflowDigest}, {name := "paramsDigest", encode := fun x => Codec.encodeU64 x.paramsDigest}, {name := "workspaceDigest", encode := fun x => Codec.encodeU64 x.workspaceDigest}, {name := "executorId", encode := fun x => Codec.encodeU64 x.executorId}, {name := "policyDigest", encode := fun x => Codec.encodeU64 x.policyDigest}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "workflowDigest"), ← Codec.u64 (← j.getObjVal? "paramsDigest"), ← Codec.u64 (← j.getObjVal? "workspaceDigest"), ← Codec.u64 (← j.getObjVal? "executorId"), ← Codec.u64 (← j.getObjVal? "policyDigest")⟩)
def launchCodec : Codec.ObjectCodec ResolvedLaunch := Codec.struct
  [{name := "origin", encode := fun x => originCodec.encode x.origin}, {name := "caps", encode := fun x => capsCodec.encode x.caps}, {name := "staticValid", encode := fun x => toJson x.staticValid}, {name := "policySatisfied", encode := fun x => toJson x.policySatisfied}, {name := "digest", encode := fun x => digestCodec.encode x.digest}]
  (fun j => do return ⟨← originCodec.decode (← j.getObjVal? "origin"), ← capsCodec.decode (← j.getObjVal? "caps"), ← j.getObjValAs? Bool "staticValid", ← j.getObjValAs? Bool "policySatisfied", ← digestCodec.decode (← j.getObjVal? "digest")⟩)
def approvalCodec : Codec.ObjectCodec ApprovalToken := Codec.struct
  [{name := "approvedDigest", encode := fun x => digestCodec.encode x.approvedDigest}, {name := "revoked", encode := fun x => toJson x.revoked}]
  (fun j => do return ⟨← digestCodec.decode (← j.getObjVal? "approvedDigest"), ← j.getObjValAs? Bool "revoked"⟩)
def modeCodec : Codec.ObjectCodec ExecutionMode := Codec.variant
  (fun x => (match x with | .directRun => "directRun" | .serve => "serve", Json.mkObj []))
  [{kind := "directRun", keys := [], decode := fun _ => pure .directRun}, {kind := "serve", keys := [], decode := fun _ => pure .serve}]
def roleCodec : Codec.ObjectCodec InstanceRole := Codec.variant
  (fun x => (match x with | .bot => "bot" | .drone => "drone" | .systemSupervisor => "systemSupervisor", Json.mkObj []))
  -- D30: one Bot per instance; the pre-D30 role names decode to it.
  [{kind := "bot", keys := [], decode := fun _ => pure .bot}, {kind := "mainBot", keys := [], decode := fun _ => pure .bot}, {kind := "knowledgeBot", keys := [], decode := fun _ => pure .bot}, {kind := "drone", keys := [], decode := fun _ => pure .drone}, {kind := "systemSupervisor", keys := [], decode := fun _ => pure .systemSupervisor}]
def monitorConfigCodec : Codec.ObjectCodec MonitorConfig := Codec.struct
  [{name := "checkIntervalSeconds", encode := fun x => Codec.encodeU64 x.checkIntervalSeconds}, {name := "maxInterventions", encode := fun x => Codec.encodeU64 x.maxInterventions}, {name := "maxInstanceRestarts", encode := fun x => Codec.encodeU64 x.maxInstanceRestarts}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "checkIntervalSeconds"), ← Codec.u64 (← j.getObjVal? "maxInterventions"), ← Codec.u64 (← j.getObjVal? "maxInstanceRestarts")⟩)
def monitorCapsCodec : Codec.ObjectCodec MonitorCapabilities := Codec.struct
  [{name := "writesWorkspace", encode := fun x => toJson x.writesWorkspace}, {name := "writesExternal", encode := fun x => toJson x.writesExternal}]
  (fun j => do return ⟨← j.getObjValAs? Bool "writesWorkspace", ← j.getObjValAs? Bool "writesExternal"⟩)
def supervisionCodec : Codec.ObjectCodec TargetSupervisionRecord := Codec.struct
  [{name := "targetEpoch", encode := fun x => Codec.encodeU64 x.targetEpoch}, {name := "state", encode := fun x => stateCodec.encode x.state}, {name := "teardownConfirmed", encode := fun x => toJson x.teardownConfirmed}, {name := "interventionsUsed", encode := fun x => Codec.encodeU64 x.interventionsUsed}, {name := "restartsUsed", encode := fun x => Codec.encodeU64 x.restartsUsed}, {name := "monitorEpoch", encode := fun x => Codec.encodeU64 x.monitorEpoch}, {name := "hasMonitor", encode := fun x => toJson x.hasMonitor}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "targetEpoch"), ← stateCodec.decode (← j.getObjVal? "state"), ← j.getObjValAs? Bool "teardownConfirmed", ← Codec.u64 (← j.getObjVal? "interventionsUsed"), ← Codec.u64 (← j.getObjVal? "restartsUsed"), ← Codec.u64 (← j.getObjVal? "monitorEpoch"), ← j.getObjValAs? Bool "hasMonitor"⟩)
def handoverCodec : Codec.ObjectCodec HandoverBundle := Codec.struct
  [{name := "sourceEpoch", encode := fun x => Codec.encodeU64 x.sourceEpoch}, {name := "redacted", encode := fun x => toJson x.redacted}, {name := "includesSessionContext", encode := fun x => toJson x.includesSessionContext}, {name := "includesWorkflowLogs", encode := fun x => toJson x.includesWorkflowLogs}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "sourceEpoch"), ← j.getObjValAs? Bool "redacted", ← j.getObjValAs? Bool "includesSessionContext", ← j.getObjValAs? Bool "includesWorkflowLogs"⟩)
def actionCodec : Codec.ObjectCodec MonitorAction := Codec.variant
  (fun x => match x with
    | .noop => ("noop", Json.mkObj [])
    | .cleanupMonitor => ("cleanupMonitor", Json.mkObj [])
    | .interveneSession => ("interveneSession", Json.mkObj [])
    | .requestTeardownBeforeRestart => ("requestTeardownBeforeRestart", Json.mkObj [])
    | .handoverRestart n => ("handoverRestart", Json.mkObj [("newEpoch", Codec.encodeU64 n)])
    | .escalateOperator => ("escalateOperator", Json.mkObj []))
  [{kind := "noop", keys := [], decode := fun _ => pure .noop},
   {kind := "cleanupMonitor", keys := [], decode := fun _ => pure .cleanupMonitor},
   {kind := "interveneSession", keys := [], decode := fun _ => pure .interveneSession},
   {kind := "requestTeardownBeforeRestart", keys := [], decode := fun _ => pure .requestTeardownBeforeRestart},
   {kind := "handoverRestart", keys := ["newEpoch"], decode := fun j => do return .handoverRestart (← Codec.u64 (← j.getObjVal? "newEpoch"))},
   {kind := "escalateOperator", keys := [], decode := fun _ => pure .escalateOperator}]
end Oracle.Groups.ServicesPlatform.BotDroneLifecycle
