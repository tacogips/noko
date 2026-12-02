import Oracle.Entry

namespace Oracle.Groups.AgentsProtocol.MeshDelegation
open Lean Oracle NokoSpec.Protocol.MeshDelegation

def roleCodec : Codec.ObjectCodec NodeRole := Codec.variant
  (fun x => match x with | .main => ("main", Json.mkObj []) | .sub => ("sub", Json.mkObj []))
  [⟨"main", [], fun _ => pure .main⟩, ⟨"sub", [], fun _ => pure .sub⟩]
def streamCodec : Codec.ObjectCodec StreamClass := Codec.variant
  (fun x => match x with | .control => ("control", Json.mkObj []) | .task => ("task", Json.mkObj []) | .artifact => ("artifact", Json.mkObj []))
  [⟨"control", [], fun _ => pure .control⟩, ⟨"task", [], fun _ => pure .task⟩, ⟨"artifact", [], fun _ => pure .artifact⟩]
def methodCodec : Codec.ObjectCodec WireMethod := Codec.variant
  (fun x => (match x with
    | .agentHello => "agentHello" | .agentHeartbeat => "agentHeartbeat" | .agentGoodbye => "agentGoodbye"
    | .nodeTelemetry => "nodeTelemetry" | .nodeWorkflowsList => "nodeWorkflowsList"
    | .workflowBundlePush => "workflowBundlePush" | .droneDelegate => "droneDelegate"
    | .droneCancel => "droneCancel" | .droneProgress => "droneProgress" | .droneEscalate => "droneEscalate"
    | .droneAnswer => "droneAnswer" | .droneResult => "droneResult" | .legacyTaskSubmit => "legacyTaskSubmit", Json.mkObj []))
  [⟨"agentHello", [], fun _ => pure .agentHello⟩, ⟨"agentHeartbeat", [], fun _ => pure .agentHeartbeat⟩,
   ⟨"agentGoodbye", [], fun _ => pure .agentGoodbye⟩, ⟨"nodeTelemetry", [], fun _ => pure .nodeTelemetry⟩,
   ⟨"nodeWorkflowsList", [], fun _ => pure .nodeWorkflowsList⟩, ⟨"workflowBundlePush", [], fun _ => pure .workflowBundlePush⟩,
   ⟨"droneDelegate", [], fun _ => pure .droneDelegate⟩, ⟨"droneCancel", [], fun _ => pure .droneCancel⟩,
   ⟨"droneProgress", [], fun _ => pure .droneProgress⟩, ⟨"droneEscalate", [], fun _ => pure .droneEscalate⟩,
   ⟨"droneAnswer", [], fun _ => pure .droneAnswer⟩, ⟨"droneResult", [], fun _ => pure .droneResult⟩,
   ⟨"legacyTaskSubmit", [], fun _ => pure .legacyTaskSubmit⟩]
def tierCodec : Codec.ObjectCodec PluginTier := Codec.variant
  (fun x => match x with | .read => ("read", Json.mkObj []) | .write => ("write", Json.mkObj []) | .admin => ("admin", Json.mkObj []))
  [⟨"read", [], fun _ => pure .read⟩, ⟨"write", [], fun _ => pure .write⟩, ⟨"admin", [], fun _ => pure .admin⟩]
def decodePolicy (j : Json) : Except String D24BinaryPolicy := do
  Codec.object ["maxTier", "deniedBins"] j
  return ⟨← tierCodec.decode (← j.getObjVal? "maxTier"), ← Codec.list Codec.u64 (← j.getObjVal? "deniedBins")⟩
def encodePolicy (p : D24BinaryPolicy) : Json := Json.mkObj
  [("maxTier", tierCodec.encode p.maxTier), ("deniedBins", Codec.encodeList Codec.encodeU64 p.deniedBins)]
def decodeBinding (j : Json) : Except String ArtifactBinding := do
  Codec.object ["digest", "peerId", "epoch", "topicId", "taskId"] j
  return ⟨← Codec.u64 (← j.getObjVal? "digest"), ← Codec.u64 (← j.getObjVal? "peerId"), ← Codec.u64 (← j.getObjVal? "epoch"), ← Codec.u64 (← j.getObjVal? "topicId"), ← Codec.u64 (← j.getObjVal? "taskId")⟩
def encodeBinding (b : ArtifactBinding) : Json := Json.mkObj [("digest", Codec.encodeU64 b.digest), ("peerId", Codec.encodeU64 b.peerId), ("epoch", Codec.encodeU64 b.epoch), ("topicId", Codec.encodeU64 b.topicId), ("taskId", Codec.encodeU64 b.taskId)]
def decodeBundle (j : Json) : Except String StagedBundle := do
  Codec.object ["binding", "senderRole", "knownEpoch", "digestMatches", "withinByteBudget", "sandboxValid"] j
  return ⟨← decodeBinding (← j.getObjVal? "binding"), ← roleCodec.decode (← j.getObjVal? "senderRole"), ← Codec.u64 (← j.getObjVal? "knownEpoch"), ← j.getObjValAs? Bool "digestMatches", ← j.getObjValAs? Bool "withinByteBudget", ← j.getObjValAs? Bool "sandboxValid"⟩
def decodeIngress (j : Json) : Except String MeshV2Ingress := do
  Codec.object ["peerAuthenticated", "sessionReady", "negotiatedV2", "senderRole", "receiverRole", "method", "streamClass", "hopCount", "msgEpoch", "knownEpoch"] j
  return ⟨← j.getObjValAs? Bool "peerAuthenticated", ← j.getObjValAs? Bool "sessionReady", ← j.getObjValAs? Bool "negotiatedV2", ← roleCodec.decode (← j.getObjVal? "senderRole"), ← roleCodec.decode (← j.getObjVal? "receiverRole"), ← methodCodec.decode (← j.getObjVal? "method"), ← streamCodec.decode (← j.getObjVal? "streamClass"), ← Codec.u64 (← j.getObjVal? "hopCount"), ← Codec.u64 (← j.getObjVal? "msgEpoch"), ← Codec.u64 (← j.getObjVal? "knownEpoch")⟩
def phaseCodec : Codec.ObjectCodec AttemptPhase := Codec.variant
  (fun p => match p with
    | .unplaced => ("unplaced", Json.mkObj [])
    | .pendingAck n a => ("pendingAck", Json.mkObj [("node", Codec.encodeU64 n), ("attemptId", Codec.encodeU64 a)])
    | .active n a => ("active", Json.mkObj [("node", Codec.encodeU64 n), ("attemptId", Codec.encodeU64 a)])
    | .cancelling n a => ("cancelling", Json.mkObj [("node", Codec.encodeU64 n), ("attemptId", Codec.encodeU64 a)])
    | .terminal n a => ("terminal", Json.mkObj [("node", Codec.encodeU64 n), ("attemptId", Codec.encodeU64 a)]))
  [⟨"unplaced", [], fun _ => pure .unplaced⟩,
   ⟨"pendingAck", ["node", "attemptId"], fun j => do return .pendingAck (← Codec.u64 (← j.getObjVal? "node")) (← Codec.u64 (← j.getObjVal? "attemptId"))⟩,
   ⟨"active", ["node", "attemptId"], fun j => do return .active (← Codec.u64 (← j.getObjVal? "node")) (← Codec.u64 (← j.getObjVal? "attemptId"))⟩,
   ⟨"cancelling", ["node", "attemptId"], fun j => do return .cancelling (← Codec.u64 (← j.getObjVal? "node")) (← Codec.u64 (← j.getObjVal? "attemptId"))⟩,
   ⟨"terminal", ["node", "attemptId"], fun j => do return .terminal (← Codec.u64 (← j.getObjVal? "node")) (← Codec.u64 (← j.getObjVal? "attemptId"))⟩]
def eventCodec : Codec.ObjectCodec MainFenceEvent := Codec.variant
  (fun e => match e with
    | .dispatchTo n => ("dispatchTo", Json.mkObj [("node", Codec.encodeU64 n)])
    | .ackAccepted n a => ("ackAccepted", Json.mkObj [("node", Codec.encodeU64 n), ("attemptId", Codec.encodeU64 a)])
    | .ackRejected n a => ("ackRejected", Json.mkObj [("node", Codec.encodeU64 n), ("attemptId", Codec.encodeU64 a)])
    | .ackTimeout => ("ackTimeout", Json.mkObj [])
    | .requestCancel => ("requestCancel", Json.mkObj [])
    | .ackCancelled n a => ("ackCancelled", Json.mkObj [("node", Codec.encodeU64 n), ("attemptId", Codec.encodeU64 a)])
    | .complete n a => ("complete", Json.mkObj [("node", Codec.encodeU64 n), ("attemptId", Codec.encodeU64 a)]))
  [⟨"dispatchTo", ["node"], fun j => do return .dispatchTo (← Codec.u64 (← j.getObjVal? "node"))⟩,
   ⟨"ackAccepted", ["node", "attemptId"], fun j => do return .ackAccepted (← Codec.u64 (← j.getObjVal? "node")) (← Codec.u64 (← j.getObjVal? "attemptId"))⟩,
   ⟨"ackRejected", ["node", "attemptId"], fun j => do return .ackRejected (← Codec.u64 (← j.getObjVal? "node")) (← Codec.u64 (← j.getObjVal? "attemptId"))⟩,
   ⟨"ackTimeout", [], fun _ => pure .ackTimeout⟩, ⟨"requestCancel", [], fun _ => pure .requestCancel⟩,
   ⟨"ackCancelled", ["node", "attemptId"], fun j => do return .ackCancelled (← Codec.u64 (← j.getObjVal? "node")) (← Codec.u64 (← j.getObjVal? "attemptId"))⟩,
   ⟨"complete", ["node", "attemptId"], fun j => do return .complete (← Codec.u64 (← j.getObjVal? "node")) (← Codec.u64 (← j.getObjVal? "attemptId"))⟩]
def decodeFence (j : Json) : Except String MainFenceState := do
  Codec.object ["nextAttemptId", "phase"] j
  return ⟨← Codec.u64 (← j.getObjVal? "nextAttemptId"), ← phaseCodec.decode (← j.getObjVal? "phase")⟩
def encodeFence (st : MainFenceState) : Json := Json.mkObj [("nextAttemptId", Codec.encodeU64 st.nextAttemptId), ("phase", phaseCodec.encode st.phase)]
end Oracle.Groups.AgentsProtocol.MeshDelegation
