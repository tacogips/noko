import Oracle.Groups.Runtime.Codecs.WorkRuntime
namespace Oracle.Groups.Runtime.WorkRuntime
open Lean Oracle NokoSpec.Runtime.WorkRuntime
private def obj := Json.mkObj
private def variant (name : String) := obj [("kind", toJson name), ("fields", obj [])]
private def terminalHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return toJson (TaskState.isTerminal (← taskStateCodec.decode (← j.getObjVal? "a")))
private def liveHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return toJson (AttemptRec.live (← attemptCodec.decode (← j.getObjVal? "a")))
private def heartbeatHandler (j : Json) : Except String Json := do
  Codec.object ["task", "fence"] j
  return toJson (heartbeat (← taskCodec.decode (← j.getObjVal? "task")) (← Codec.u64 (← j.getObjVal? "fence")))
private def blockingHandler (j : Json) : Except String Json := do
  Codec.object ["f"] j
  return toJson (FindingRec.blocking (← findingCodec.decode (← j.getObjVal? "f")))
private def samePayloadHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  return toJson (DecisionRec.samePayload (← decisionCodec.decode (← j.getObjVal? "a")) (← decisionCodec.decode (← j.getObjVal? "b")))
private def completionHandler (j : Json) : Except String Json := do
  Codec.object ["gates", "findings"] j
  return completionVerdictCodec.encode (evaluateCompletion (← Codec.list gateCodec.decode (← j.getObjVal? "gates")) (← Codec.list findingCodec.decode (← j.getObjVal? "findings")))
private def decision (payload createdAt : String) := obj [("taskId", toJson "1"), ("kind", variant "start"),
  ("producer", variant "system"), ("payload", toJson payload), ("createdAt", toJson createdAt), ("result", variant "running")]
private def gate (outcome : String) := obj [("gateId", toJson "1"), ("required", toJson true), ("outcome", variant outcome)]
private def attempt (state : String) := obj [("taskId", toJson "1"), ("state", variant state), ("phase", variant "reserved")]
private def task := obj [("state", variant "running"), ("fence", toJson "3")]
private def finding (severity status : String) := obj [("gateId", toJson "1"), ("severity", variant severity), ("status", variant status)]
private def stateArg (s : WorkState) := workStateCodec.encode s
private def emptyState : WorkState := {}
private def readyState : WorkState := { tasks := [(1, ⟨.ready, 0⟩)] }
private def reservedState : WorkState := { attempts := [(2, ⟨1, .prepared, .reserved⟩)] }
private def fenceState : WorkState := { tasks := [(1, ⟨.running, 3⟩)], attempts := [(2, ⟨1, .running, .nodeStarted⟩)], leases := [(2, ⟨3, .active⟩)] }
private def sealingState : WorkState := { tasks := [(1, ⟨.running, 2⟩)], attempts := [(2, ⟨1, .running, .nodeStarted⟩)], leases := [(2, ⟨4, .active⟩)], handovers := [(3, ⟨.unsealed, true, true, none⟩)] }
private def sealedState : WorkState := { handovers := [(3, ⟨.sealed, true, true, none⟩)] }
private def transactionResult (encode : α → Json) (r : Except WorkError (WorkState × α)) : Json :=
  match r with
  | .error e => obj [("kind", toJson "error"), ("error", workErrorCodec.encode e)]
  | .ok (s, v) => obj [("kind", toJson "ok"), ("value", toJson [stateArg s, encode v])]
private def err (e : WorkError) : Json := obj [("kind", toJson "error"), ("error", workErrorCodec.encode e)]
private def ok (s : WorkState) (v : Json) : Json := obj [("kind", toJson "ok"), ("value", toJson [stateArg s, v])]
private def natArg (j : Json) (n : String) := do Codec.u64 (← j.getObjVal? n)
private def stateInput (s : WorkState) := obj [("s", stateArg s)]
private def one (s : WorkState) (key : String) (id : Nat) := obj [("s", stateArg s), (key, Codec.encodeU64 id)]
private def two (s : WorkState) (k : String) (a : Nat) (l : String) (b : Nat) := obj [("s", stateArg s), (k, Codec.encodeU64 a), (l, Codec.encodeU64 b)]
private def three (s : WorkState) := obj [("s", stateArg s), ("taskId", Codec.encodeU64 1), ("attemptId", Codec.encodeU64 2), ("handoverId", Codec.encodeU64 3)]
private def noLiveHandler (j : Json) : Except String Json := do
  Codec.object ["s", "taskId"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return toJson (noLive s (← natArg j "taskId"))
private def singleLiveHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return toJson (singleLive s)
private def pendingCancellationHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return toJson (pendingCancellation s (← natArg j "id"))
private def reserveAttemptHandler (j : Json) : Except String Json := do
  Codec.object ["s", "taskId", "attemptId"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult (fun _ => Json.null) (reserveAttempt (← natArg j "taskId") (← natArg j "attemptId") s)
private def authorizeLaunchHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult (fun _ => Json.null) (authorizeLaunch (← natArg j "id") s)
private def recoverPreLaunchHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult (fun _ => Json.null) (recoverPreLaunch (← natArg j "id") s)
private def reconcileAttemptHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult (fun _ => Json.null) (reconcileAttempt (← natArg j "id") s)
private def requestCancellationHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult (fun _ => Json.null) (requestCancellation (← natArg j "id") s)
private def fenceOrphanHandler (j : Json) : Except String Json := do
  Codec.object ["s", "taskId", "attemptId"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult taskCodec.encode (fenceOrphan (← natArg j "taskId") (← natArg j "attemptId") s)
private def sealHandoverHandler (j : Json) : Except String Json := do
  Codec.object ["s", "taskId", "attemptId", "handoverId"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult (fun _ => Json.null) (sealHandover (← natArg j "taskId") (← natArg j "attemptId") (← natArg j "handoverId") s)
private def applyDecisionHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id", "d"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult taskStateCodec.encode (applyDecision (← natArg j "id") (← decisionCodec.decode (← j.getObjVal? "d")) s)
private def grantTakeoverHandler (j : Json) : Except String Json := do
  Codec.object ["s", "id", "successor"] j
  let s ← workStateCodec.decode (← j.getObjVal? "s")
  return transactionResult (fun _ => Json.null) (grantTakeover (← natArg j "id") (← natArg j "successor") s)
private def fenceExampleHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return workStateCodec.encode fenceExample
private def exampleDecisionHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return decisionCodec.encode exampleDecision
private def exampleStateHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return workStateCodec.encode exampleState
private def reservationExampleHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return workStateCodec.encode reservationExample
private def sealingExampleHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return workStateCodec.encode sealingExample
-- Succeeded is terminal while running is not. Prepared is live; reconciled is not.
-- The heartbeat compares fences exactly. Only open high or critical findings block.
-- Creation time is deliberately excluded from payload identity; changing payload breaks it.
-- An accepted required gate passes with no findings; a pending required gate fails.
def entries : List OracleEntry := [
  -- Model declaration fenceExample specifies these fields directly.
  ⟨"Runtime.WorkRuntime", "fenceExample", ``fenceExample, fenceExampleHandler, [(obj [], workStateCodec.encode (fenceState)), (obj [], workStateCodec.encode (fenceState))]⟩,
  -- Model declaration exampleDecision specifies these fields directly.
  ⟨"Runtime.WorkRuntime", "exampleDecision", ``exampleDecision, exampleDecisionHandler, [(obj [], decisionCodec.encode (⟨1, .start, .system, 7, 10, .running⟩)), (obj [], decisionCodec.encode (⟨1, .start, .system, 7, 10, .running⟩))]⟩,
  -- Model declaration exampleState specifies these fields directly.
  ⟨"Runtime.WorkRuntime", "exampleState", ``exampleState, exampleStateHandler, [(obj [], workStateCodec.encode ({ tasks := [(1, ⟨.ready, 0⟩)], appliedDecisions := [(4, ⟨1, .start, .system, 7, 10, .running⟩)] })), (obj [], workStateCodec.encode ({ tasks := [(1, ⟨.ready, 0⟩)], appliedDecisions := [(4, ⟨1, .start, .system, 7, 10, .running⟩)] }))]⟩,
  -- Model declaration reservationExample specifies these fields directly.
  ⟨"Runtime.WorkRuntime", "reservationExample", ``reservationExample, reservationExampleHandler, [(obj [], workStateCodec.encode (readyState)), (obj [], workStateCodec.encode (readyState))]⟩,
  -- Model declaration sealingExample specifies these fields directly.
  ⟨"Runtime.WorkRuntime", "sealingExample", ``sealingExample, sealingExampleHandler, [(obj [], workStateCodec.encode (sealingState)), (obj [], workStateCodec.encode (sealingState))]⟩,

  -- Lines 97-99: an empty attempt table has no live attempt; a prepared one does.
  ⟨"Runtime.WorkRuntime", "noLive", ``noLive, noLiveHandler,
    [(one emptyState "taskId" 1, toJson true), (one reservedState "taskId" 1, toJson false)]⟩,
  -- Lines 114-116: one live attempt is valid; two distinct live IDs for one task are not.
  ⟨"Runtime.WorkRuntime", "singleLive", ``singleLive, singleLiveHandler,
    [(stateInput reservedState, toJson true), (stateInput { attempts := [(2, ⟨1, .prepared, .reserved⟩), (3, ⟨1, .running, .authorized⟩)] }, toJson false)]⟩,
  -- Lines 166-169: an absent cancellation is false; an unacknowledged one is pending.
  ⟨"Runtime.WorkRuntime", "pendingCancellation", ``pendingCancellation, pendingCancellationHandler,
    [(one emptyState "id" 2, toJson false), (one { cancellations := [(2, ⟨false⟩)] } "id" 2, toJson true)]⟩,
  -- Lines 155-164: ready task reserves a prepared attempt; absent task is missing.
  ⟨"Runtime.WorkRuntime", "reserveAttempt", ``reserveAttempt, reserveAttemptHandler,
    [(two readyState "taskId" 1 "attemptId" 2, ok { tasks := [(1, ⟨.ready, 0⟩)], attempts := [(2, ⟨1, .prepared, .reserved⟩)] } .null),
     (two emptyState "taskId" 1 "attemptId" 2, err .missing)]⟩,
  -- Lines 171-177: reserved becomes authorized; absence is missing.
  ⟨"Runtime.WorkRuntime", "authorizeLaunch", ``authorizeLaunch, authorizeLaunchHandler,
    [(one reservedState "id" 2, ok { attempts := [(2, ⟨1, .prepared, .authorized⟩)] } .null), (one emptyState "id" 2, err .missing)]⟩,
  -- Lines 179-183: reserved is unchanged; an absent attempt is missing.
  ⟨"Runtime.WorkRuntime", "recoverPreLaunch", ``recoverPreLaunch, recoverPreLaunchHandler,
    [(one reservedState "id" 2, ok reservedState .null), (one emptyState "id" 2, err .missing)]⟩,
  -- Lines 185-189: an existing attempt is reconciled; absence is missing.
  ⟨"Runtime.WorkRuntime", "reconcileAttempt", ``reconcileAttempt, reconcileAttemptHandler,
    [(one reservedState "id" 2, ok { attempts := [(2, ⟨1, .reconciled, .reserved⟩)] } .null), (one emptyState "id" 2, err .missing)]⟩,
  -- Lines 191-192: insertion creates an unacknowledged cancellation, including on replay.
  ⟨"Runtime.WorkRuntime", "requestCancellation", ``requestCancellation, requestCancellationHandler,
    [(one emptyState "id" 2, ok { cancellations := [(2, ⟨false⟩)] } .null),
     (one { cancellations := [(2, ⟨true⟩)] } "id" 2, ok { cancellations := [(2, ⟨false⟩)] } .null)]⟩,
  -- Lines 202-212: max(3,3)+1 fences the task and lease; missing records fail.
  ⟨"Runtime.WorkRuntime", "fenceOrphan", ``fenceOrphan, fenceOrphanHandler,
    [(two fenceState "taskId" 1 "attemptId" 2, ok { tasks := [(1, ⟨.running, 4⟩)], attempts := [(2, ⟨1, .terminal, .fenced⟩)], leases := [(2, ⟨3, .fenced⟩)] } (taskCodec.encode ⟨.running, 4⟩)),
     (two emptyState "taskId" 1 "attemptId" 2, err .missing)]⟩,
  -- Lines 214-224: sealing advances fence to five, reconciles and removes the lease.
  ⟨"Runtime.WorkRuntime", "sealHandover", ``sealHandover, sealHandoverHandler,
    [(three sealingState, ok { tasks := [(1, ⟨.waiting, 5⟩)], attempts := [(2, ⟨1, .reconciled, .nodeStarted⟩)], handovers := [(3, ⟨.sealed, true, true, none⟩)] } .null),
     (three emptyState, err .missing)]⟩,
  -- Lines 229-237: a new decision updates the task; absent task is missing.
  ⟨"Runtime.WorkRuntime", "applyDecision", ``applyDecision, applyDecisionHandler,
    [(obj [("s", stateArg readyState), ("id", Codec.encodeU64 4), ("d", decision "7" "10")],
      ok { tasks := [(1, ⟨.running, 0⟩)], appliedDecisions := [(4, ⟨1, .start, .system, 7, 10, .running⟩)] } (variant "running")),
     (obj [("s", stateArg emptyState), ("id", Codec.encodeU64 4), ("d", decision "7" "10")], err .missing)]⟩,
  -- Lines 239-244: a complete sealed handover is consumed; an unsealed one is invalid.
  ⟨"Runtime.WorkRuntime", "grantTakeover", ``grantTakeover, grantTakeoverHandler,
    [(two sealedState "id" 3 "successor" 4, ok { handovers := [(3, ⟨.consumed, true, true, some 4⟩)] } .null),
     (two { handovers := [(3, ⟨.unsealed, true, true, none⟩)] } "id" 3 "successor" 4, err .invalid)]⟩,

  -- Model line 225: identity compares payload fields but ignores createdAt.
  ⟨"Runtime.WorkRuntime", "DecisionRec.samePayload", ``DecisionRec.samePayload, samePayloadHandler,
    [(obj [("a", decision "7" "10"), ("b", decision "7" "99")], toJson true),
     (obj [("a", decision "7" "10"), ("b", decision "8" "10")], toJson false)]⟩,
  -- Model line 249: an unaccepted required gate makes the verdict unmet.
  ⟨"Runtime.WorkRuntime", "evaluateCompletion", ``evaluateCompletion, completionHandler,
    [(obj [("gates", toJson [gate "accepted"]), ("findings", toJson ([] : List Json))], variant "satisfied"),
     (obj [("gates", toJson [gate "pending"]), ("findings", toJson ([] : List Json))], variant "unmet")]⟩,
  -- Model line 11: succeeded is terminal; running is not.
  ⟨"Runtime.WorkRuntime", "TaskState.isTerminal", ``TaskState.isTerminal, terminalHandler,
    [(obj [("a", variant "succeeded")], toJson true), (obj [("a", variant "running")], toJson false)]⟩,
  -- Model line 95: prepared is live; reconciled is not.
  ⟨"Runtime.WorkRuntime", "AttemptRec.live", ``AttemptRec.live, liveHandler,
    [(obj [("a", attempt "prepared")], toJson true), (obj [("a", attempt "reconciled")], toJson false)]⟩,
  -- Model line 200: heartbeat compares the supplied fence with task.fence.
  ⟨"Runtime.WorkRuntime", "heartbeat", ``heartbeat, heartbeatHandler,
    [(obj [("task", task), ("fence", toJson "3")], toJson true), (obj [("task", task), ("fence", toJson "4")], toJson false)]⟩,
  -- Model line 247: a finding blocks only when open and high or critical.
  ⟨"Runtime.WorkRuntime", "FindingRec.blocking", ``FindingRec.blocking, blockingHandler,
    [(obj [("f", finding "high" "open")], toJson true), (obj [("f", finding "high" "resolved")], toJson false)]⟩]
end Oracle.Groups.Runtime.WorkRuntime
