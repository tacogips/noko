import Oracle.Entry

namespace Oracle.Groups.AgentsProtocol.AcpStateMachine
open Lean Oracle NokoSpec.Protocol.AcpStateMachine

def toolCallStatusCodec : Codec.ObjectCodec ToolCallStatus := Codec.variant
  (fun v => ((match v with
    | .pending => "pending" | .inProgress => "inProgress" | .paused => "paused"
    | .completed => "completed" | .failed => "failed" | .cancelled => "cancelled"), Json.mkObj []))
  [⟨"pending", [], fun _ => pure .pending⟩,
   ⟨"inProgress", [], fun _ => pure .inProgress⟩,
   ⟨"paused", [], fun _ => pure .paused⟩,
   ⟨"completed", [], fun _ => pure .completed⟩,
   ⟨"failed", [], fun _ => pure .failed⟩,
   ⟨"cancelled", [], fun _ => pure .cancelled⟩]

def trackerCodec : Codec.ObjectCodec V2TurnTracker := Codec.struct
  [⟨"accepted", fun x => toJson x.accepted⟩, ⟨"sawActive", fun x => toJson x.sawActive⟩,
   ⟨"finalIdle", fun x => Codec.encodeOptional toJson x.finalIdle⟩]
  (fun j => do
    return ⟨← j.getObjValAs? Bool "accepted", ← j.getObjValAs? Bool "sawActive",
      ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "finalIdle")⟩)

def trackerEventCodec : Codec.ObjectCodec TrackerEvent := Codec.variant
  (fun x => match x with
    | .accepted => ("accepted", Json.mkObj []) | .active => ("active", Json.mkObj [])
    | .other => ("other", Json.mkObj []) | .idle reason => ("idle", Json.mkObj [("reason", toJson reason)]))
  [⟨"accepted", [], fun _ => pure .accepted⟩, ⟨"active", [], fun _ => pure .active⟩,
   ⟨"other", [], fun _ => pure .other⟩, ⟨"idle", ["reason"], fun j => .idle <$> j.getObjValAs? String "reason"⟩]

def permissionCodec : Codec.ObjectCodec PermissionCheck := Codec.struct
  [⟨"offered", fun x => toJson x.offered⟩, ⟨"selected", fun x => Codec.encodeOptional toJson x.selected⟩,
   ⟨"isCancelled", fun x => toJson x.isCancelled⟩]
  (fun j => do
    return ⟨← j.getObjValAs? (List String) "offered",
      ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "selected"),
      ← j.getObjValAs? Bool "isCancelled"⟩)

def connCodec : Codec.ObjectCodec ConnState := Codec.struct
  [⟨"nextId", fun x => OracleEncode.encode x.nextId⟩,
   ⟨"pending", fun x => OracleEncode.encode x.pending⟩,
   ⟨"inFlight", fun x => OracleEncode.encode x.inFlight⟩,
   ⟨"closed", fun x => toJson x.closed⟩]
  (fun j => do
    return ⟨← OracleDecode.decode (← j.getObjVal? "nextId"),
      ← OracleDecode.decode (← j.getObjVal? "pending"),
      ← OracleDecode.decode (← j.getObjVal? "inFlight"),
      ← j.getObjValAs? Bool "closed"⟩)

def phaseCodec : Codec.ObjectCodec NegotiationPhase := Codec.variant
  (fun x => match x with
    | .uninitialized => ("uninitialized", Json.mkObj [])
    | .initialized v => ("initialized", Json.mkObj [("v", OracleEncode.encode v)])
    | .locked v => ("locked", Json.mkObj [("v", OracleEncode.encode v)]))
  [⟨"uninitialized", [], fun _ => pure .uninitialized⟩,
   ⟨"initialized", ["v"], fun j => do pure .initialized <*> Codec.u64 (← j.getObjVal? "v")⟩,
   ⟨"locked", ["v"], fun j => do pure .locked <*> Codec.u64 (← j.getObjVal? "v")⟩]
def inputCodec : Codec.ObjectCodec ServerInput := Codec.variant
  (fun x => match x with
    | .request => ("request", Json.mkObj []) | .notification => ("notification", Json.mkObj [])
    | .initialize n => ("initialize", Json.mkObj [("requested", OracleEncode.encode n)]))
  [⟨"request", [], fun _ => pure .request⟩, ⟨"notification", [], fun _ => pure .notification⟩,
   ⟨"initialize", ["requested"], fun j => do pure .initialize <*> Codec.u64 (← j.getObjVal? "requested")⟩]
def resultCodec : Codec.ObjectCodec ServerResult := Codec.variant
  (fun x => match x with
    | .ignored => ("ignored", Json.mkObj [])
    | .accepted v => ("accepted", Json.mkObj [("v", OracleEncode.encode v)])
    | .dispatched v => ("dispatched", Json.mkObj [("v", OracleEncode.encode v)])
    | .error code => ("error", Json.mkObj [("code", OracleEncode.encode code)]))
  [⟨"ignored", [], fun _ => pure .ignored⟩,
   ⟨"accepted", ["v"], fun j => do pure .accepted <*> Codec.u64 (← j.getObjVal? "v")⟩,
   ⟨"dispatched", ["v"], fun j => do pure .dispatched <*> Codec.u64 (← j.getObjVal? "v")⟩,
   ⟨"error", ["code"], fun j => do pure .error <*> Codec.i64 (← j.getObjVal? "code")⟩]

def sessionPhaseCodec : Codec.ObjectCodec V2SessionState := Codec.variant
  (fun x => ((match x with | .idle => "idle" | .running => "running" | .closed => "closed" | .deleted => "deleted"), Json.mkObj []))
  [⟨"idle", [], fun _ => pure .idle⟩, ⟨"running", [], fun _ => pure .running⟩,
   ⟨"closed", [], fun _ => pure .closed⟩, ⟨"deleted", [], fun _ => pure .deleted⟩]
def outcomeCodec : Codec.ObjectCodec V2PromptRaceOutcome := Codec.variant
  (fun x => match x with
    | .cancelled => ("cancelled", Json.mkObj [])
    | .inserted id => ("inserted", Json.mkObj [("msgId", OracleEncode.encode id)]))
  [⟨"cancelled", [], fun _ => pure .cancelled⟩,
   ⟨"inserted", ["msgId"], fun j => do pure .inserted <*> Codec.u64 (← j.getObjVal? "msgId")⟩]
def submitCodec : Codec.ObjectCodec SubmitResult := Codec.variant
  (fun x => match x with
    | .rejected => ("rejected", Json.mkObj [])
    | .held id => ("held", Json.mkObj [("id", OracleEncode.encode id)])
    | .settled out => ("settled", Json.mkObj [("outcome", outcomeCodec.encode out)]))
  [⟨"rejected", [], fun _ => pure .rejected⟩,
   ⟨"held", ["id"], fun j => do pure .held <*> Codec.u64 (← j.getObjVal? "id")⟩,
   ⟨"settled", ["outcome"], fun j => do pure .settled <*> outcomeCodec.decode (← j.getObjVal? "outcome")⟩]
def sessionCodec : Codec.ObjectCodec Session := Codec.struct
  [⟨"phase", fun x => sessionPhaseCodec.encode x.phase⟩,
   ⟨"heldPrompts", fun x => OracleEncode.encode x.heldPrompts⟩,
   ⟨"interruptRequested", fun x => toJson x.interruptRequested⟩,
   ⟨"inserted", fun x => OracleEncode.encode x.inserted⟩,
   ⟨"idempotency", fun x => OracleEncode.encode x.idempotency⟩,
   ⟨"nextId", fun x => OracleEncode.encode x.nextId⟩]
  (fun j => do return ⟨← sessionPhaseCodec.decode (← j.getObjVal? "phase"),
    ← OracleDecode.decode (← j.getObjVal? "heldPrompts"), ← j.getObjValAs? Bool "interruptRequested",
    ← OracleDecode.decode (← j.getObjVal? "inserted"), ← OracleDecode.decode (← j.getObjVal? "idempotency"),
    ← Codec.u64 (← j.getObjVal? "nextId")⟩)

end Oracle.Groups.AgentsProtocol.AcpStateMachine
