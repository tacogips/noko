import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Protocol.TailcatBotMesh

namespace Oracle.Groups.AgentsProtocol.TailcatBotMesh
open Lean Oracle NokoSpec.Protocol.TailcatBotMesh

def streamConfigCodec : Codec.ObjectCodec StreamConfig := Codec.struct
  [⟨"maxControlStreams", fun x => Codec.encodeU64 x.maxControlStreams⟩,
   ⟨"maxDataStreams", fun x => Codec.encodeU64 x.maxDataStreams⟩,
   ⟨"maxFrameBytes", fun x => Codec.encodeU64 x.maxFrameBytes⟩]
  (fun j => do
    return ⟨← Codec.u64 (← j.getObjVal? "maxControlStreams"),
      ← Codec.u64 (← j.getObjVal? "maxDataStreams"),
      ← Codec.u64 (← j.getObjVal? "maxFrameBytes")⟩)
def rpcMethodCodec : Codec.ObjectCodec RpcMethod := Codec.variant
  (fun x => (match x with
    | .hello => "hello"
    | .discover => "discover"
    | .capabilities => "capabilities"
    | .status => "status"
    | .heartbeat => "heartbeat"
    | .goodbye => "goodbye"
    | .taskSubmit => "taskSubmit"
    | .taskCancel => "taskCancel"
    | .taskProgress => "taskProgress"
    | .taskResult => "taskResult"
    | .contextQuery => "contextQuery"
    | .permissionRequest => "permissionRequest"
    | .reviewRequest => "reviewRequest"
    | .artifactShare => "artifactShare"
    | .eventSubscribe => "eventSubscribe"
    , Json.mkObj []))
  [⟨"hello", [], fun _ => pure .hello⟩,
   ⟨"discover", [], fun _ => pure .discover⟩,
   ⟨"capabilities", [], fun _ => pure .capabilities⟩,
   ⟨"status", [], fun _ => pure .status⟩,
   ⟨"heartbeat", [], fun _ => pure .heartbeat⟩,
   ⟨"goodbye", [], fun _ => pure .goodbye⟩,
   ⟨"taskSubmit", [], fun _ => pure .taskSubmit⟩,
   ⟨"taskCancel", [], fun _ => pure .taskCancel⟩,
   ⟨"taskProgress", [], fun _ => pure .taskProgress⟩,
   ⟨"taskResult", [], fun _ => pure .taskResult⟩,
   ⟨"contextQuery", [], fun _ => pure .contextQuery⟩,
   ⟨"permissionRequest", [], fun _ => pure .permissionRequest⟩,
   ⟨"reviewRequest", [], fun _ => pure .reviewRequest⟩,
   ⟨"artifactShare", [], fun _ => pure .artifactShare⟩,
   ⟨"eventSubscribe", [], fun _ => pure .eventSubscribe⟩]
def streamClassCodec : Codec.ObjectCodec StreamClass := Codec.variant
  (fun x => (match x with
    | .control => "control"
    | .task => "task"
    | .event => "event"
    | .artifact => "artifact"
    , Json.mkObj []))
  [⟨"control", [], fun _ => pure .control⟩,
   ⟨"task", [], fun _ => pure .task⟩,
   ⟨"event", [], fun _ => pure .event⟩,
   ⟨"artifact", [], fun _ => pure .artifact⟩]
def streamUsageCodec : Codec.ObjectCodec StreamUsage := Codec.struct
  [⟨"activeControl", fun x => Codec.encodeU64 x.activeControl⟩,
   ⟨"activeData", fun x => Codec.encodeU64 x.activeData⟩]
  (fun j => do
    return ⟨← Codec.u64 (← j.getObjVal? "activeControl"),
      ← Codec.u64 (← j.getObjVal? "activeData")⟩)
def taskStateCodec : Codec.ObjectCodec TaskState := Codec.variant
  (fun x => match x with
    | .queued => ("queued", Json.mkObj [])
    | .dispatched => ("dispatched", Json.mkObj [])
    | .running => ("running", Json.mkObj [])
    | .succeeded h => ("succeeded", Json.mkObj [("resultHash", Codec.encodeU64 h)])
    | .failed e => ("failed", Json.mkObj [("errCode", Codec.encodeU64 e)])
    | .cancelled a => ("cancelled", Json.mkObj [("acked", toJson a)]))
  [⟨"queued", [], fun _ => pure .queued⟩,
   ⟨"dispatched", [], fun _ => pure .dispatched⟩,
   ⟨"running", [], fun _ => pure .running⟩,
   ⟨"succeeded", ["resultHash"], fun j => return .succeeded (← Codec.u64 (← j.getObjVal? "resultHash"))⟩,
   ⟨"failed", ["errCode"], fun j => return .failed (← Codec.u64 (← j.getObjVal? "errCode"))⟩,
   ⟨"cancelled", ["acked"], fun j => return .cancelled (← fromJson? (← j.getObjVal? "acked"))⟩]
def peerHealthCodec : Codec.ObjectCodec PeerHealth := Codec.variant
  (fun x => match x with
    | .online n => ("online", Json.mkObj [("missed", Codec.encodeU64 n)])
    | .suspected n => ("suspected", Json.mkObj [("missed", Codec.encodeU64 n)])
    | .offline => ("offline", Json.mkObj []))
  [⟨"online", ["missed"], fun j => return .online (← Codec.u64 (← j.getObjVal? "missed"))⟩,
   ⟨"suspected", ["missed"], fun j => return .suspected (← Codec.u64 (← j.getObjVal? "missed"))⟩,
   ⟨"offline", [], fun _ => pure .offline⟩]
def heartbeatStateCodec : Codec.ObjectCodec HeartbeatState := Codec.struct
  [⟨"health", fun x => peerHealthCodec.encode x.health⟩,
   ⟨"pendingSeq", fun x => Codec.encodeOptional Codec.encodeU64 x.pendingSeq⟩]
  (fun j => do
    return ⟨← peerHealthCodec.decode (← j.getObjVal? "health"),
      ← Codec.optional Codec.u64 (← j.getObjVal? "pendingSeq")⟩)
def outboxOpCodec : Codec.ObjectCodec OutboxOp := Codec.variant
  (fun x => (match x with | .taskSubmit => "taskSubmit" | .taskCancel => "taskCancel", Json.mkObj []))
  [⟨"taskSubmit", [], fun _ => pure .taskSubmit⟩,
   ⟨"taskCancel", [], fun _ => pure .taskCancel⟩]
def outboxKeyCodec : Codec.ObjectCodec OutboxKey := Codec.struct
  [⟨"targetEnv", fun x => Codec.encodeU64 x.targetEnv⟩,
   ⟨"taskEnv", fun x => Codec.encodeU64 x.taskId.1⟩,
   ⟨"taskSeq", fun x => Codec.encodeU64 x.taskId.2⟩,
   ⟨"op", fun x => outboxOpCodec.encode x.op⟩]
  (fun j => do
    return ⟨← Codec.u64 (← j.getObjVal? "targetEnv"),
      (← Codec.u64 (← j.getObjVal? "taskEnv"), ← Codec.u64 (← j.getObjVal? "taskSeq")),
      ← outboxOpCodec.decode (← j.getObjVal? "op")⟩)
def outboxEntryCodec : Codec.ObjectCodec OutboxEntry := Codec.struct
  [⟨"key", fun x => outboxKeyCodec.encode x.key⟩,
   ⟨"epoch", fun x => Codec.encodeU64 x.epoch⟩,
   ⟨"attempts", fun x => Codec.encodeU64 x.attempts⟩,
   ⟨"maxAttempts", fun x => Codec.encodeU64 x.maxAttempts⟩]
  (fun j => do
    return ⟨← outboxKeyCodec.decode (← j.getObjVal? "key"),
      ← Codec.u64 (← j.getObjVal? "epoch"), ← Codec.u64 (← j.getObjVal? "attempts"),
      ← Codec.u64 (← j.getObjVal? "maxAttempts")⟩)
def peerBindingCodec : Codec.ObjectCodec PeerBinding := Codec.struct
  [⟨"envId", fun x => Codec.encodeU64 x.envId⟩, ⟨"expectedPeer", fun x => Codec.encodeU64 x.expectedPeer⟩,
   ⟨"activeBot", fun x => Codec.encodeOptional Codec.encodeU64 x.activeBot⟩, ⟨"knownEpoch", fun x => Codec.encodeU64 x.knownEpoch⟩]
  (fun j => do
    return ⟨← Codec.u64 (← j.getObjVal? "envId"), ← Codec.u64 (← j.getObjVal? "expectedPeer"),
      ← Codec.optional Codec.u64 (← j.getObjVal? "activeBot"), ← Codec.u64 (← j.getObjVal? "knownEpoch")⟩)
def connPhaseCodec : Codec.ObjectCodec ConnPhase := Codec.variant
  (fun x => match x with
    | .unauthenticated => ("unauthenticated", Json.mkObj [])
    | .closed => ("closed", Json.mkObj [])
    | .ready v e b ep => ("ready", Json.mkObj [("version", Codec.encodeU64 v), ("peerEnv", Codec.encodeU64 e), ("peerBot", Codec.encodeU64 b), ("peerEpoch", Codec.encodeU64 ep)]))
  [⟨"unauthenticated", [], fun _ => pure .unauthenticated⟩, ⟨"closed", [], fun _ => pure .closed⟩,
   ⟨"ready", ["version", "peerEnv", "peerBot", "peerEpoch"], fun j => do
      return .ready (← Codec.u64 (← j.getObjVal? "version")) (← Codec.u64 (← j.getObjVal? "peerEnv")) (← Codec.u64 (← j.getObjVal? "peerBot")) (← Codec.u64 (← j.getObjVal? "peerEpoch"))⟩]
def taskIdCodec : Codec.ObjectCodec TaskId := Codec.struct
  [⟨"env", fun x => Codec.encodeU64 x.1⟩, ⟨"seq", fun x => Codec.encodeU64 x.2⟩]
  (fun j => do return (← Codec.u64 (← j.getObjVal? "env"), ← Codec.u64 (← j.getObjVal? "seq")))
def taskRequestCodec : Codec.ObjectCodec TaskRequest := Codec.struct
  [⟨"taskId", fun x => taskIdCodec.encode x.taskId⟩,
   ⟨"requiredCaps", fun x => toJson (x.requiredCaps.map Codec.encodeU64)⟩,
   ⟨"hopCount", fun x => Codec.encodeU64 x.hopCount⟩]
  (fun j => do return ⟨← taskIdCodec.decode (← j.getObjVal? "taskId"),
    ← Codec.list Codec.u64 (← j.getObjVal? "requiredCaps"), ← Codec.u64 (← j.getObjVal? "hopCount")⟩)
def taskPairCodec : Codec.ObjectCodec (TaskId × TaskState) := Codec.struct
  [⟨"taskId", fun x => taskIdCodec.encode x.1⟩, ⟨"state", fun x => taskStateCodec.encode x.2⟩]
  (fun j => do return (← taskIdCodec.decode (← j.getObjVal? "taskId"), ← taskStateCodec.decode (← j.getObjVal? "state")))
def pendingPermissionCodec : Codec.ObjectCodec PendingPermission := Codec.struct
  [⟨"requestId", fun x => Codec.encodeU64 x.requestId⟩, ⟨"taskId", fun x => taskIdCodec.encode x.taskId⟩,
   ⟨"approverEnv", fun x => Codec.encodeU64 x.approverEnv⟩, ⟨"createdEpoch", fun x => Codec.encodeU64 x.createdEpoch⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "requestId"), ← taskIdCodec.decode (← j.getObjVal? "taskId"),
    ← Codec.u64 (← j.getObjVal? "approverEnv"), ← Codec.u64 (← j.getObjVal? "createdEpoch")⟩)
end Oracle.Groups.AgentsProtocol.TailcatBotMesh
