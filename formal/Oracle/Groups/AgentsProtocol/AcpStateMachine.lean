import Oracle.Groups.AgentsProtocol.Codecs.AcpStateMachine

namespace Oracle.Groups.AgentsProtocol.AcpStateMachine
open Lean Oracle NokoSpec.Protocol.AcpStateMachine
private def obj := Json.mkObj
private def status (s : String) := obj [("kind", toJson s), ("fields", obj [])]
private def rankHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let x ← toolCallStatusCodec.decode (← j.getObjVal? "x")
  return Codec.encodeU64 (ToolCallRank x)
private def advanceHandler (j : Json) : Except String Json := do
  Codec.object ["old", "next"] j
  let old ← toolCallStatusCodec.decode (← j.getObjVal? "old")
  let next ← toolCallStatusCodec.decode (← j.getObjVal? "next")
  return toolCallStatusCodec.encode (advanceToolCall old next)
private def settleHandler (j : Json) : Except String Json := do
  Codec.object ["success", "calls"] j
  let success ← j.getObjValAs? Bool "success"
  let calls ← Codec.list toolCallStatusCodec.decode (← j.getObjVal? "calls")
  return Codec.encodeList toolCallStatusCodec.encode (settleOpenToolCalls success calls)

private def trackerHandler (j : Json) : Except String Json := do
  Codec.object ["t", "x"] j
  let t ← trackerCodec.decode (← j.getObjVal? "t")
  let x ← trackerEventCodec.decode (← j.getObjVal? "x")
  return trackerCodec.encode (stepTracker t x)
private def finishedHandler (j : Json) : Except String Json := do
  Codec.object ["t"] j
  return toJson (isFinished (← trackerCodec.decode (← j.getObjVal? "t")))
private def permissionHandler (j : Json) : Except String Json := do
  Codec.object ["p"] j
  return Codec.encodeOptional toJson (validatePermissionChoice (← permissionCodec.decode (← j.getObjVal? "p")))
private def tracker (accepted active : Bool) (idle : Json) :=
  obj [("accepted", toJson accepted), ("sawActive", toJson active), ("finalIdle", idle)]
private def perm (cancelled : Bool) :=
  obj [("offered", toJson ["yes"]), ("selected", toJson "yes"), ("isCancelled", toJson cancelled)]

private def allocHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let (id, next) := allocId (← connCodec.decode (← j.getObjVal? "s"))
  return toJson [OracleEncode.encode id, connCodec.encode next]
private def cancelHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id"] j
  return connCodec.encode (cancelInFlight (← connCodec.decode (← j.getObjVal? "s")) (← Codec.u64 (← j.getObjVal? "id")))
private def emitHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id", "response"] j
  let (next, result) := emitOnce (← connCodec.decode (← j.getObjVal? "s")) (← Codec.u64 (← j.getObjVal? "id")) (← Codec.i64 (← j.getObjVal? "response"))
  return toJson [connCodec.encode next, OracleEncode.encode result]
private def conn (next : String) (pending : List String) (flight : List Json) :=
  obj [("nextId", toJson next), ("pending", toJson pending), ("inFlight", toJson flight), ("closed", toJson false)]
private def flight (id : String) (cancelled : Bool) := toJson [toJson id, toJson cancelled]

private def versionHandler (j : Json) : Except String Json := do
  Codec.object ["hosted", "requested"] j
  let hosted : List Nat ← OracleDecode.decode (← j.getObjVal? "hosted")
  return OracleEncode.encode (selectVersion hosted (← Codec.u64 (← j.getObjVal? "requested")))
private def serverHandler (j : Json) : Except String Json := do
  Codec.object ["hosted", "phase", "input"] j
  let hosted : List Nat ← OracleDecode.decode (← j.getObjVal? "hosted")
  let (phase, result) := handleServerRequest hosted (← phaseCodec.decode (← j.getObjVal? "phase")) (← inputCodec.decode (← j.getObjVal? "input"))
  return toJson [phaseCodec.encode phase, resultCodec.encode result]
private def tagged (kind key value : String) := obj [("kind", toJson kind), ("fields", obj [(key, toJson value)])]

private def submitHandler (j : Json) : Except String Json := do
  Codec.object ["s", "key"] j
  let (s, result) := submitPrompt (← sessionCodec.decode (← j.getObjVal? "s")) (← j.getObjValAs? String "key")
  return toJson [sessionCodec.encode s, submitCodec.encode result]
private def beforeHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id"] j
  let (s, result) := cancelBeforeInsert (← sessionCodec.decode (← j.getObjVal? "s")) (← Codec.u64 (← j.getObjVal? "id"))
  return toJson [sessionCodec.encode s, OracleEncode.encode result]
private def afterHandler (j : Json) : Except String Json := do
  Codec.object ["s", "settled"] j
  let (s, result) := cancelAfterInsert (← sessionCodec.decode (← j.getObjVal? "s")) (← outcomeCodec.decode (← j.getObjVal? "settled"))
  return toJson [sessionCodec.encode s, outcomeCodec.encode result]
private def sessionCancelHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let (s, result) := handleSessionCancel (← sessionCodec.decode (← j.getObjVal? "s"))
  return toJson [sessionCodec.encode s, OracleEncode.encode result]
private def dequeueHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let (s, result) := dequeueAtIdle (← sessionCodec.decode (← j.getObjVal? "s"))
  return toJson [sessionCodec.encode s, OracleEncode.encode result]
private def session (phase : String) (held : List Json) (interrupt : Bool) (inserted : List String) (idem : List Json) (next : String) :=
  obj [("phase", status phase), ("heldPrompts", toJson held), ("interruptRequested", toJson interrupt),
    ("inserted", toJson inserted), ("idempotency", toJson idem), ("nextId", toJson next)]
private def pair (key id : String) := toJson [key, id]
private def settled (out : Json) := obj [("kind", toJson "settled"), ("fields", obj [("outcome", out)])]

-- Pending has rank 0, while completed is terminal at rank 2.
-- Progress advances pending; a terminal call cannot be moved backwards.
-- Successful settlement completes open calls, while failure leaves terminal calls unchanged.
-- An accepted tracker records idle; stale idle is ignored. Both accepted and idle are required to finish.
-- An offered selection is returned unless the permission request is cancelled.
-- Allocation returns the current ID and appends it; cancellation marks an existing ID only.
-- Emission removes a matching flight and returns its response, or does nothing for a missing ID.
-- Version negotiation picks the highest hosted version no greater than the request; no match is null.
-- An initial request errors; initialization chooses the compatible version and updates the phase.
-- Idle submissions insert immediately; closed sessions reject. Cancellation removes held prompts only.
-- Post-insertion cancellation preserves the outcome. Session cancellation interrupts running work.
-- Idle dequeues the oldest held prompt; a running session cannot dequeue.
def entries : List OracleEntry := [
  ⟨"Protocol.AcpStateMachine", "submitPrompt", ``NokoSpec.Protocol.AcpStateMachine.submitPrompt, submitHandler,
   [(obj [("s", session "idle" [] false [] [] "1"), ("key", toJson "k")], toJson [session "running" [] false ["1"] [pair "k" "1"] "2", settled (tagged "inserted" "msgId" "1")]),
    (obj [("s", session "closed" [] false [] [] "1"), ("key", toJson "k")], toJson [session "closed" [] false [] [] "1", status "rejected"])]⟩,
  ⟨"Protocol.AcpStateMachine", "cancelBeforeInsert", ``NokoSpec.Protocol.AcpStateMachine.cancelBeforeInsert, beforeHandler,
   [(obj [("s", session "running" [pair "k" "1"] false [] [] "2"), ("id", toJson "1")], toJson [session "running" [] false [] [] "2", toJson ["-32800"]]),
    (obj [("s", session "idle" [] false [] [] "1"), ("id", toJson "1")], toJson [session "idle" [] false [] [] "1", toJson ([] : List String)])]⟩,
  ⟨"Protocol.AcpStateMachine", "cancelAfterInsert", ``NokoSpec.Protocol.AcpStateMachine.cancelAfterInsert, afterHandler,
   [(obj [("s", session "idle" [] false [] [] "1"), ("settled", tagged "inserted" "msgId" "1")], toJson [session "idle" [] false [] [] "1", tagged "inserted" "msgId" "1"]),
    (obj [("s", session "closed" [] false [] [] "0"), ("settled", status "cancelled")], toJson [session "closed" [] false [] [] "0", status "cancelled"])]⟩,
  ⟨"Protocol.AcpStateMachine", "handleSessionCancel", ``NokoSpec.Protocol.AcpStateMachine.handleSessionCancel, sessionCancelHandler,
   [(obj [("s", session "running" [pair "k" "1"] false [] [] "2")], toJson [session "running" [] true [] [] "2", toJson ["-32800"]]),
    (obj [("s", session "idle" [] false [] [] "1")], toJson [session "idle" [] false [] [] "1", toJson ([] : List String)])]⟩,
  ⟨"Protocol.AcpStateMachine", "dequeueAtIdle", ``NokoSpec.Protocol.AcpStateMachine.dequeueAtIdle, dequeueHandler,
   [(obj [("s", session "idle" [pair "k" "1"] false [] [] "2")], toJson [session "running" [] false ["1"] [pair "k" "1"] "2", toJson "1"]),
    (obj [("s", session "running" [pair "k" "1"] false [] [] "2")], toJson [session "running" [pair "k" "1"] false [] [] "2", Json.null])]⟩,
  ⟨"Protocol.AcpStateMachine", "selectVersion", ``NokoSpec.Protocol.AcpStateMachine.selectVersion, versionHandler,
   [(obj [("hosted", toJson ["1", "3"]), ("requested", toJson "2")], toJson "1"),
    (obj [("hosted", toJson ["3"]), ("requested", toJson "2")], Json.null)]⟩,
  ⟨"Protocol.AcpStateMachine", "handleServerRequest", ``NokoSpec.Protocol.AcpStateMachine.handleServerRequest, serverHandler,
   [(obj [("hosted", toJson ["1", "3"]), ("phase", status "uninitialized"), ("input", tagged "initialize" "requested" "2")], toJson [tagged "initialized" "v" "1", tagged "accepted" "v" "1"]),
    (obj [("hosted", toJson ([] : List String)), ("phase", status "uninitialized"), ("input", status "request")], toJson [status "uninitialized", tagged "error" "code" "-32600"])]⟩,
  ⟨"Protocol.AcpStateMachine", "allocId", ``NokoSpec.Protocol.AcpStateMachine.allocId, allocHandler,
   [(obj [("s", conn "1" [] [])], toJson [toJson "1", conn "2" ["1"] []]),
    (obj [("s", conn "0" ["2"] [])], toJson [toJson "0", conn "1" ["2", "0"] []])]⟩,
  ⟨"Protocol.AcpStateMachine", "cancelInFlight", ``NokoSpec.Protocol.AcpStateMachine.cancelInFlight, cancelHandler,
   [(obj [("s", conn "1" [] [flight "1" false]), ("id", toJson "1")], conn "1" [] [flight "1" true]),
    (obj [("s", conn "1" [] []), ("id", toJson "1")], conn "1" [] [])]⟩,
  ⟨"Protocol.AcpStateMachine", "emitOnce", ``NokoSpec.Protocol.AcpStateMachine.emitOnce, emitHandler,
   [(obj [("s", conn "1" [] [flight "1" false]), ("id", toJson "1"), ("response", toJson "7")], toJson [conn "1" [] [], toJson ["7"]]),
    (obj [("s", conn "1" [] []), ("id", toJson "1"), ("response", toJson "7")], toJson [conn "1" [] [], toJson ([] : List String)])]⟩,
  ⟨"Protocol.AcpStateMachine", "stepTracker", ``NokoSpec.Protocol.AcpStateMachine.stepTracker, trackerHandler,
   [(obj [("t", tracker true false Json.null), ("x", obj [("kind", toJson "idle"), ("fields", obj [("reason", toJson "done")])])], tracker true false (toJson "done")),
    (obj [("t", tracker false false Json.null), ("x", obj [("kind", toJson "idle"), ("fields", obj [("reason", toJson "done")])])], tracker false false Json.null)]⟩,
  ⟨"Protocol.AcpStateMachine", "isFinished", ``NokoSpec.Protocol.AcpStateMachine.isFinished, finishedHandler,
   [(obj [("t", tracker true false (toJson "done"))], toJson true), (obj [("t", tracker false true (toJson "done"))], toJson false)]⟩,
  ⟨"Protocol.AcpStateMachine", "validatePermissionChoice", ``NokoSpec.Protocol.AcpStateMachine.validatePermissionChoice, permissionHandler,
   [(obj [("p", perm false)], toJson "yes"), (obj [("p", perm true)], Json.null)]⟩,
  ⟨"Protocol.AcpStateMachine", "ToolCallRank", ``NokoSpec.Protocol.AcpStateMachine.ToolCallRank, rankHandler,
    [(obj [("x", status "pending")], toJson "0"), (obj [("x", status "completed")], toJson "2")]⟩,
  ⟨"Protocol.AcpStateMachine", "advanceToolCall", ``NokoSpec.Protocol.AcpStateMachine.advanceToolCall, advanceHandler,
    [(obj [("old", status "pending"), ("next", status "inProgress")], status "inProgress"),
     (obj [("old", status "completed"), ("next", status "pending")], status "completed")]⟩,
  ⟨"Protocol.AcpStateMachine", "settleOpenToolCalls", ``NokoSpec.Protocol.AcpStateMachine.settleOpenToolCalls, settleHandler,
    [(obj [("success", toJson true), ("calls", toJson [status "pending"])], toJson [status "completed"]),
     (obj [("success", toJson false), ("calls", toJson [status "completed"])], toJson [status "completed"])]⟩]
end Oracle.Groups.AgentsProtocol.AcpStateMachine
