import Oracle.Groups.Core.Codecs.NestedFanout
namespace Oracle.Groups.Core.NestedFanout
open Lean Oracle NokoSpec.Core.NestedFanout
private def obj := Json.mkObj
private def phase (s : String) := obj [("kind", toJson s), ("fields", obj [])]
private def recJson (digest : String) (p : String) (delivered : Bool) :=
  obj [("digest", toJson digest), ("phase", phase p), ("parentDelivered", toJson delivered)]
private def rankHandler (j : Json) : Except String Json := do
  Codec.object ["_a"] j
  return Codec.encodeU64 (phaseRank (← phaseCodec.decode (← j.getObjVal? "_a")))
private def advanceHandler (j : Json) : Except String Json := do
  Codec.object ["cur", "next"] j
  let cur ← phaseCodec.decode (← j.getObjVal? "cur")
  let next ← phaseCodec.decode (← j.getObjVal? "next")
  return Codec.encodeOptional phaseCodec.encode (advancePhase cur next)
private def childHandler (j : Json) : Except String Json := do
  Codec.object ["phase"] j
  return toJson (canRunChildEffect (← phaseCodec.decode (← j.getObjVal? "phase")))
private def reserveHandler (j : Json) : Except String Json := do
  Codec.object ["existing", "incomingDigest"] j
  let old ← Codec.optional reservationCodec.decode (← j.getObjVal? "existing")
  let digest ← Codec.u64 (← j.getObjVal? "incomingDigest")
  return match reserve old digest with
    | .ok x => obj [("ok", reservationCodec.encode x)]
    | .error _ => obj [("error", Json.null)]
private def deliverHandler (j : Json) : Except String Json := do
  Codec.object ["rec"] j
  let (record, n) := deliverParent (← reservationCodec.decode (← j.getObjVal? "rec"))
  return toJson [reservationCodec.encode record, Codec.encodeU64 n]
private def calleeHandler (j : Json) : Except String Json := do
  Codec.object ["pin", "resolvedDigest"] j
  let pin ← reservationCodec.decode (← j.getObjVal? "pin")
  let digest ← Codec.u64 (← j.getObjVal? "resolvedDigest")
  return Codec.encodeOptional Codec.encodeU64 (externalBranchCallee pin digest)

private def outcome (idx status : String) := obj [("index", toJson idx), ("status", phase status)]
private def dispositionHandler (j : Json) : Except String Json := do
  Codec.object ["_a"] j
  let status ← statusCodec.decode (← j.getObjVal? "_a")
  return phase (match classifyFanoutBranchState status with
    | .resumable => "resumable" | .terminalCompleted => "terminalCompleted"
    | .terminalFailed => "terminalFailed" | .activeRunning => "activeRunning")
private def predicateHandler (f : BranchOutcome → Bool) (j : Json) : Except String Json := do
  Codec.object ["outcome"] j
  return toJson (f (← outcomeCodec.decode (← j.getObjVal? "outcome")))
private def decodeOutcomes (j : Json) : Except String (List BranchOutcome) := do
  let xs ← j.getArr?
  xs.toList.mapM outcomeCodec.decode
private def startHandler (j : Json) : Except String Json := do
  Codec.object ["policy", "observed"] j
  let p ← policyCodec.decode (← j.getObjVal? "policy")
  let xs ← decodeOutcomes (← j.getObjVal? "observed")
  return toJson (mayStart p xs)
private def stepHandler (j : Json) : Except String Json := do
  Codec.object ["policy", "observed", "starts"] j
  let p ← policyCodec.decode (← j.getObjVal? "policy")
  let xs ← decodeOutcomes (← j.getObjVal? "observed")
  let n ← Codec.u64 (← j.getObjVal? "starts")
  return Codec.encodeU64 (schedulerStep p xs n)
private def orderHandler (j : Json) : Except String Json := do
  Codec.object ["input", "completionOrder"] j
  let xs ← decodeOutcomes (← j.getObjVal? "input")
  let ys ← decodeOutcomes (← j.getObjVal? "completionOrder")
  return toJson ((inputOrderedOutcomes xs ys).map outcomeCodec.encode)
-- Suspended is resumable, completed is terminal, and failedOther is failure.
-- Fail-fast stops after a failure; ordering follows input rather than completion order.

private def admitHandler (j : Json) : Except String Json := do
  Codec.object ["resolved", "supported", "readOnlyOk", "timeoutOk"] j
  let resolved ← Codec.optional calleeCodec.decode (← j.getObjVal? "resolved")
  let supported ← j.getObjValAs? Bool "supported"
  let readOnlyOk ← j.getObjValAs? Bool "readOnlyOk"
  let timeoutOk ← j.getObjValAs? Bool "timeoutOk"
  return Codec.encodeOptional calleeCodec.encode (admitExternal resolved supported readOnlyOk timeoutOk)
private def effectsHandler (j : Json) : Except String Json := do
  Codec.object ["branches", "a"] j
  let n ← Codec.u64 (← j.getObjVal? "branches")
  let a ← Codec.optional calleeCodec.decode (← j.getObjVal? "a")
  return Codec.encodeU64 (externalEffects n a)
private def receiptHandler (j : Json) : Except String Json := do
  Codec.object ["receipt"] j
  return toJson (receiptFailure (← Codec.optional receiptCodec.decode (← j.getObjVal? "receipt")))
private def pin := obj [("digest", toJson "1"), ("authority", toJson "2")]
-- Admission requires all three checks; an absent pin causes zero effects.
-- Only failed, cancelled, and skipped receipts count as failures.

private def decisionJson : JoinDecision → Json
  | .pending => phase "pending"
  | .succeeded completed failures => obj [("kind", toJson "succeeded"), ("fields", obj [("completed", toJson (completed.map outcomeCodec.encode)), ("failedBranches", toJson (failures.map outcomeCodec.encode))])]
  | .failed completed failures => obj [("kind", toJson "failed"), ("fields", obj [("completed", toJson (completed.map outcomeCodec.encode)), ("failedBranches", toJson (failures.map outcomeCodec.encode))])]
private def settleHandler (f : FanoutPolicy → List BranchOutcome → JoinDecision) (j : Json) : Except String Json := do
  Codec.object ["policy", "outcomes"] j
  let p ← policyCodec.decode (← j.getObjVal? "policy")
  let xs ← decodeOutcomes (← j.getObjVal? "outcomes")
  return decisionJson (f p xs)
private def resumeHandler (j : Json) : Except String Json := do
  Codec.object ["pin", "resolved", "ws"] j
  let p ← calleeCodec.decode (← j.getObjVal? "pin")
  let r ← Codec.optional calleeCodec.decode (← j.getObjVal? "resolved")
  let ws ← (← (← j.getObjVal? "ws").getArr?).toList.mapM Oracle.Groups.Core.wavePinCodec.decode
  return toJson ((resumeExternal p r ws).map Oracle.Groups.Core.wavePinCodec.encode)
private def wave (fenced pinned : Bool) := obj [("fenced", toJson fenced), ("pinned", toJson pinned)]
private def successEmpty := obj [("kind", toJson "succeeded"), ("fields", obj [("completed", toJson ([] : List Json)), ("failedBranches", toJson ([] : List Json))])]
private def settlementExamples : List (Json × Json) :=
  [(obj [("policy", phase "collectAll"), ("outcomes", toJson ([] : List Json))], successEmpty),
   (obj [("policy", phase "failFast"), ("outcomes", toJson [outcome "0" "running"])], phase "pending")]
-- Empty collect-all succeeds; running branches keep the join pending.
-- A mismatched pin fences each wave member; a matching pin leaves it untouched.

private def natList (j : Json) : Except String (List Nat) := do
  (← j.getArr?).toList.mapM Codec.u64
private def natListJson (xs : List Nat) := toJson (xs.map Codec.encodeU64)
private def itemHandler (j : Json) : Except String Json := do
  Codec.object ["items"] j
  let items ← natList (← j.getObjVal? "items")
  return toJson ((itemBranches items).map fun (i, x) => toJson [Codec.encodeU64 i, Codec.encodeU64 x])
private def mapEntries (j : Json) : Except String (List (Nat × List Nat)) := do
  (← j.getArr?).toList.mapM fun row => do
    Codec.object ["id", "deps"] row
    return (← Codec.u64 (← row.getObjVal? "id"), ← natList (← row.getObjVal? "deps"))
private def dependencyHandler (j : Json) : Except String Json := do
  Codec.object ["branches", "completed", "dependencies"] j
  let branches ← natList (← j.getObjVal? "branches")
  let completed ← natList (← j.getObjVal? "completed")
  let deps ← mapEntries (← j.getObjVal? "dependencies")
  return natListJson (dependencyWave branches completed (fun id => (deps.lookup id).getD []))
private def receipts (j : Json) : Except String (List (Nat × ReceiptStatus)) := do
  (← j.getArr?).toList.mapM fun row => do
    Codec.object ["id", "status"] row
    return (← Codec.u64 (← row.getObjVal? "id"), ← receiptCodec.decode (← row.getObjVal? "status"))
private def graphArgs (j : Json) : Except String (List PinnedBranch × List (Nat × ReceiptStatus)) := do
  let graph ← (← (← j.getObjVal? "graph").getArr?).toList.mapM branchCodec.decode
  let rs ← receipts (← j.getObjVal? "receipts")
  return (graph, rs)
private def readyHandler (j : Json) : Except String Json := do
  Codec.object ["graph", "receipts"] j
  let (graph, rs) ← graphArgs j
  return natListJson (ready graph (fun id => rs.lookup id))
private def blockedHandler (j : Json) : Except String Json := do
  Codec.object ["policy", "graph", "receipts"] j
  let p ← policyCodec.decode (← j.getObjVal? "policy")
  let (graph, rs) ← graphArgs j
  return natListJson (blocked p graph (fun id => rs.lookup id))
private def branch (id : String) (deps : List String) := obj [("id", toJson id), ("deps", toJson deps)]
private def receipt (id status : String) := obj [("id", toJson id), ("status", phase status)]
-- Indexing follows source order; missing dependency-map keys mean no dependencies.
-- An unreceipted root is ready; a failed dependency blocks its dependent.
-- Phase ranks are ordered 0 through 3; delivered cannot advance to recovery.
-- A new reservation stores its digest; a mismatch fails, and delivery emits once.
def entries : List OracleEntry := [
  ⟨"Core.NestedFanout", "classifyFanoutBranchState", ``NokoSpec.Core.NestedFanout.classifyFanoutBranchState, dispositionHandler,
    [(obj [("_a", phase "completed")], phase "terminalCompleted"), (obj [("_a", phase "suspended")], phase "resumable")]⟩,
  ⟨"Core.NestedFanout", "isCompleted", ``NokoSpec.Core.NestedFanout.isCompleted, predicateHandler isCompleted,
    [(obj [("outcome", outcome "0" "completed")], toJson true), (obj [("outcome", outcome "0" "running")], toJson false)]⟩,
  ⟨"Core.NestedFanout", "isFailure", ``NokoSpec.Core.NestedFanout.isFailure, predicateHandler isFailure,
    [(obj [("outcome", outcome "0" "failedOther")], toJson true), (obj [("outcome", outcome "0" "failedMaxSteps")], toJson false)]⟩,
  ⟨"Core.NestedFanout", "isPending", ``NokoSpec.Core.NestedFanout.isPending, predicateHandler isPending,
    [(obj [("outcome", outcome "0" "suspended")], toJson true), (obj [("outcome", outcome "0" "completed")], toJson false)]⟩,
  ⟨"Core.NestedFanout", "mayStart", ``NokoSpec.Core.NestedFanout.mayStart, startHandler,
    [(obj [("policy", phase "failFast"), ("observed", toJson ([] : List Json))], toJson true),
     (obj [("policy", phase "failFast"), ("observed", toJson [outcome "0" "failedOther"])], toJson false)]⟩,
  ⟨"Core.NestedFanout", "schedulerStep", ``NokoSpec.Core.NestedFanout.schedulerStep, stepHandler,
    [(obj [("policy", phase "collectAll"), ("observed", toJson ([] : List Json)), ("starts", toJson "1")], toJson "2"),
     (obj [("policy", phase "failFast"), ("observed", toJson [outcome "0" "failedOther"]), ("starts", toJson "1")], toJson "1")]⟩,
  ⟨"Core.NestedFanout", "inputOrderedOutcomes", ``NokoSpec.Core.NestedFanout.inputOrderedOutcomes, orderHandler,
    [(obj [("input", toJson [outcome "0" "completed", outcome "1" "completed"]), ("completionOrder", toJson [outcome "1" "completed", outcome "0" "completed"])], toJson [outcome "0" "completed", outcome "1" "completed"]),
     (obj [("input", toJson [outcome "0" "completed"]), ("completionOrder", toJson ([] : List Json))], toJson ([] : List Json))]⟩,
  ⟨"Core.NestedFanout", "admitExternal", ``NokoSpec.Core.NestedFanout.admitExternal, admitHandler,
    [(obj [("resolved", pin), ("supported", toJson true), ("readOnlyOk", toJson true), ("timeoutOk", toJson true)], pin),
     (obj [("resolved", pin), ("supported", toJson false), ("readOnlyOk", toJson true), ("timeoutOk", toJson true)], .null)]⟩,
  ⟨"Core.NestedFanout", "externalEffects", ``NokoSpec.Core.NestedFanout.externalEffects, effectsHandler,
    [(obj [("branches", toJson "3"), ("a", pin)], toJson "3"), (obj [("branches", toJson "3"), ("a", .null)], toJson "0")]⟩,
  ⟨"Core.NestedFanout", "receiptFailure", ``NokoSpec.Core.NestedFanout.receiptFailure, receiptHandler,
    [(obj [("receipt", phase "failed")], toJson true), (obj [("receipt", .null)], toJson false)]⟩,
  ⟨"Core.NestedFanout", "settle", ``NokoSpec.Core.NestedFanout.settle, settleHandler settle, settlementExamples⟩,
  ⟨"Core.NestedFanout", "settleExternal", ``NokoSpec.Core.NestedFanout.settleExternal, settleHandler settleExternal, settlementExamples⟩,
  ⟨"Core.NestedFanout", "resumeExternal", ``NokoSpec.Core.NestedFanout.resumeExternal, resumeHandler,
    [(obj [("pin", pin), ("resolved", pin), ("ws", toJson [wave false true])], toJson [wave false true]),
     (obj [("pin", pin), ("resolved", .null), ("ws", toJson [wave false true])], toJson [wave true true])]⟩,
  ⟨"Core.NestedFanout", "itemBranches", ``NokoSpec.Core.NestedFanout.itemBranches, itemHandler,
    [(obj [("items", toJson (["7", "8"] : List String))], toJson [toJson (["0", "7"] : List String), toJson (["1", "8"] : List String)]),
     (obj [("items", toJson ([] : List String))], toJson ([] : List Json))]⟩,
  ⟨"Core.NestedFanout", "dependencyWave", ``NokoSpec.Core.NestedFanout.dependencyWave, dependencyHandler,
    [(obj [("branches", toJson (["1"] : List String)), ("completed", toJson ([] : List String)), ("dependencies", toJson ([] : List Json))], toJson (["1"] : List String)),
     (obj [("branches", toJson (["1"] : List String)), ("completed", toJson ([] : List String)), ("dependencies", toJson [branch "1" ["2"]])], toJson ([] : List String))]⟩,
  ⟨"Core.NestedFanout", "ready", ``NokoSpec.Core.NestedFanout.ready, readyHandler,
    [(obj [("graph", toJson [branch "1" []]), ("receipts", toJson ([] : List Json))], toJson (["1"] : List String)),
     (obj [("graph", toJson [branch "1" ["2"]]), ("receipts", toJson ([] : List Json))], toJson ([] : List String))]⟩,
  ⟨"Core.NestedFanout", "blocked", ``NokoSpec.Core.NestedFanout.blocked, blockedHandler,
    [(obj [("policy", phase "collectAll"), ("graph", toJson [branch "1" ["2"]]), ("receipts", toJson [receipt "2" "failed"])], toJson (["1"] : List String)),
     (obj [("policy", phase "collectAll"), ("graph", toJson [branch "1" []]), ("receipts", toJson ([] : List Json))], toJson ([] : List String))]⟩,
  ⟨"Core.NestedFanout", "phaseRank", ``NokoSpec.Core.NestedFanout.phaseRank, rankHandler,
    [(obj [("_a", phase "childTerminal")], toJson "1"), (obj [("_a", phase "prepared")], toJson "0")]⟩,
  ⟨"Core.NestedFanout", "advancePhase", ``NokoSpec.Core.NestedFanout.advancePhase, advanceHandler,
    [(obj [("cur", phase "prepared"), ("next", phase "delivered")], phase "delivered"),
     (obj [("cur", phase "delivered"), ("next", phase "recoveryRequired")], .null)]⟩,
  ⟨"Core.NestedFanout", "canRunChildEffect", ``NokoSpec.Core.NestedFanout.canRunChildEffect, childHandler,
    [(obj [("phase", phase "prepared")], toJson true), (obj [("phase", phase "delivered")], toJson false)]⟩,
  ⟨"Core.NestedFanout", "reserve", ``NokoSpec.Core.NestedFanout.reserve, reserveHandler,
    [(obj [("existing", .null), ("incomingDigest", toJson "1")], obj [("ok", recJson "1" "prepared" false)]),
     (obj [("existing", recJson "1" "prepared" false), ("incomingDigest", toJson "2")], obj [("error", .null)])]⟩,
  ⟨"Core.NestedFanout", "deliverParent", ``NokoSpec.Core.NestedFanout.deliverParent, deliverHandler,
    [(obj [("rec", recJson "1" "prepared" false)], toJson [recJson "1" "prepared" true, toJson "1"]),
     (obj [("rec", recJson "1" "prepared" true)], toJson [recJson "1" "prepared" true, toJson "0"])]⟩,
  ⟨"Core.NestedFanout", "externalBranchCallee", ``NokoSpec.Core.NestedFanout.externalBranchCallee, calleeHandler,
    [(obj [("pin", recJson "1" "prepared" false), ("resolvedDigest", toJson "1")], toJson "1"),
     (obj [("pin", recJson "1" "prepared" false), ("resolvedDigest", toJson "2")], .null)]⟩]
end Oracle.Groups.Core.NestedFanout
