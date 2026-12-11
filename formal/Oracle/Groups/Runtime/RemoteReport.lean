import Oracle.Groups.Runtime.Codecs.RemoteReport
namespace Oracle.Groups.Runtime.RemoteReport
open Lean Oracle NokoSpec.Runtime.RemoteReport
private def obj := Json.mkObj
private def variant (x : String) := obj [("kind", toJson x), ("fields", obj [])]
private def rankHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return Codec.encodeU64 (HandoverLock.rank (← lockCodec.decode (← j.getObjVal? "a")))
private def matchesHandler (j : Json) : Except String Json := do
  Codec.object ["lease", "report"] j
  return toJson (matchesLive (← leaseCodec.decode (← j.getObjVal? "lease")) (← reportCodec.decode (← j.getObjVal? "report")))
private def lease := obj [("digest", toJson "d"), ("fence", toJson "1"), ("expiresAt", toJson "10")]
private def report (now : String) := obj [("digest", toJson "d"), ("fence", toJson "1"), ("payload", toJson "p"), ("now", toJson now)]
private def reconcileHandler (j : Json) : Except String Json := do
  Codec.object ["state", "report", "validDisposition"] j
  let (s, o) := reconcile (← stateCodec.decode (← j.getObjVal? "state")) (← reportCodec.decode (← j.getObjVal? "report")) (← j.getObjValAs? Bool "validDisposition")
  return .arr #[stateCodec.encode s, outcomeCodec.encode o]
private def callbackHandler (j : Json) : Except String Json := do
  Codec.object ["state", "report", "validSnapshot"] j
  return toJson (runtimeCallbacksAllowed (← stateCodec.decode (← j.getObjVal? "state")) (← reportCodec.decode (← j.getObjVal? "report")) (← j.getObjValAs? Bool "validSnapshot"))
private def suspensionHandler (j : Json) : Except String Json := do
  Codec.object ["state", "report", "staged", "snapshotDigest", "packetDigest"] j
  return toJson (suspendedReconciliationAllowed (← stateCodec.decode (← j.getObjVal? "state")) (← reportCodec.decode (← j.getObjVal? "report")) (← Codec.optional suspensionCodec.decode (← j.getObjVal? "staged")) (← j.getObjValAs? String "snapshotDigest") (← j.getObjValAs? String "packetDigest"))
private def ownerHandler (j : Json) : Except String Json := do
  Codec.object ["pending", "expected", "now", "authorized", "durableCommit"] j
  return ownerResultCodec.encode (reconcileExpiredOwner (← pendingCodec.decode (← j.getObjVal? "pending")) (← bindingCodec.decode (← j.getObjVal? "expected")) (← Codec.u64 (← j.getObjVal? "now")) (← j.getObjValAs? Bool "authorized") (← j.getObjValAs? Bool "durableCommit"))
private def deliverHandler (j : Json) : Except String Json := do
  Codec.object ["state", "expected", "admitted"] j
  return gateCodec.encode (deliverAtGate (← gateCodec.decode (← j.getObjVal? "state")) (← bindingCodec.decode (← j.getObjVal? "expected")) (← j.getObjValAs? Bool "admitted"))
private def fenceHandler (j : Json) : Except String Json := do
  Codec.object ["state", "expected", "commit"] j
  return gateCodec.encode (fenceAtGate (← gateCodec.decode (← j.getObjVal? "state")) (← bindingCodec.decode (← j.getObjVal? "expected")) (← j.getObjValAs? Bool "commit"))
private def leaseVal : Lease := ⟨"d", 1, 10⟩
private def liveState : State := ⟨some leaseVal, none, 0⟩
private def binding : HandoverOwnerBinding := ⟨"t", "a", "s", "h", 1, "r"⟩
private def gate : HandoverGateState := ⟨some binding, 0⟩
private def pending : PendingOwnerLoss := ⟨binding, 10, true⟩
private def recArgs (now : String) := obj [("state", stateCodec.encode liveState), ("report", report now), ("validDisposition", toJson true)]
private def cbArgs (valid : Bool) := obj [("state", stateCodec.encode liveState), ("report", report "9"), ("validSnapshot", toJson valid)]
private def suspArgs (packet : String) := obj [("state", stateCodec.encode liveState), ("report", report "9"), ("staged", suspensionCodec.encode ⟨1, "s", "p"⟩), ("snapshotDigest", toJson "s"), ("packetDigest", toJson packet)]
private def ownerArgs (now : String) := obj [("pending", pendingCodec.encode pending), ("expected", bindingCodec.encode binding), ("now", toJson now), ("authorized", toJson true), ("durableCommit", toJson true)]
private def gateArgs (key : String) (flag : Bool) := obj [("state", gateCodec.encode gate), ("expected", bindingCodec.encode binding), (key, toJson flag)]
-- Matching digest and fence are admitted before expiry; equality with expiry is rejected.
-- The lock order assigns taskGate rank zero and runtimeState rank two.
-- A matching unexpired lease commits one receipt and increments writes; expiry denies.
-- Snapshot and packet must match; expiry is strict, and each gate mutation needs its flag.
def entries : List OracleEntry := [
  ⟨"Runtime.RemoteReport", "reconcile", ``NokoSpec.Runtime.RemoteReport.reconcile, reconcileHandler,
   [(recArgs "9", .arr #[stateCodec.encode ⟨none, some ⟨leaseVal, "p"⟩, 1⟩, outcomeCodec.encode .committed]), (recArgs "10", .arr #[stateCodec.encode liveState, outcomeCodec.encode .unauthorized])]⟩,
  ⟨"Runtime.RemoteReport", "runtimeCallbacksAllowed", ``NokoSpec.Runtime.RemoteReport.runtimeCallbacksAllowed, callbackHandler, [(cbArgs true, toJson true), (cbArgs false, toJson false)]⟩,
  ⟨"Runtime.RemoteReport", "suspendedReconciliationAllowed", ``NokoSpec.Runtime.RemoteReport.suspendedReconciliationAllowed, suspensionHandler, [(suspArgs "p", toJson true), (suspArgs "x", toJson false)]⟩,
  ⟨"Runtime.RemoteReport", "reconcileExpiredOwner", ``NokoSpec.Runtime.RemoteReport.reconcileExpiredOwner, ownerHandler, [(ownerArgs "11", ownerResultCodec.encode (.fenced "r" 2)), (ownerArgs "10", ownerResultCodec.encode (.denied pending))]⟩,
  ⟨"Runtime.RemoteReport", "deliverAtGate", ``NokoSpec.Runtime.RemoteReport.deliverAtGate, deliverHandler, [(gateArgs "admitted" true, gateCodec.encode ⟨some binding, 1⟩), (gateArgs "admitted" false, gateCodec.encode gate)]⟩,
  ⟨"Runtime.RemoteReport", "fenceAtGate", ``NokoSpec.Runtime.RemoteReport.fenceAtGate, fenceHandler, [(gateArgs "commit" true, gateCodec.encode ⟨none, 0⟩), (gateArgs "commit" false, gateCodec.encode gate)]⟩,
  ⟨"Runtime.RemoteReport", "matchesLive", ``NokoSpec.Runtime.RemoteReport.matchesLive, matchesHandler,
    [(obj [("lease", lease), ("report", report "9")], toJson true), (obj [("lease", lease), ("report", report "10")], toJson false)]⟩,
  ⟨"Runtime.RemoteReport", "HandoverLock.rank", ``NokoSpec.Runtime.RemoteReport.HandoverLock.rank, rankHandler,
    [(obj [("a", variant "taskGate")], toJson "0"), (obj [("a", variant "runtimeState")], toJson "2")]⟩]
end Oracle.Groups.Runtime.RemoteReport
