import Oracle.Groups.Core.Codecs.DistributedLeaseFence
namespace Oracle.Groups.Core.DistributedLeaseFence
open Lean Oracle NokoSpec.Core.DistributedLeaseFence
private def obj := Json.mkObj
private def variant (x : String) := obj [("kind", toJson x), ("fields", obj [])]
private def job (status : String) (lease : Json := .null) (stopped : Json := .null) (result : Json := .null) : Json :=
  obj [("id", toJson [toJson "1", toJson "2"]), ("status", variant status), ("lease", lease), ("stoppedAt", stopped), ("result", result), ("archived", toJson false)]
private def lease := obj [("workerId", toJson "1"), ("incarnation", toJson "2"), ("token", toJson "3"), ("expiresAt", toJson "10")]
private def exec (imported : Bool) := obj [("sessionId", toJson "1"), ("execId", toJson "2"), ("imported", toJson imported), ("skipped", toJson false), ("isRemoteStep", toJson true)]
private def isTerminalHandler (j : Json) : Except String Json := do
  Codec.object ["_a"] j
  let _a ← statusCodec.decode (← j.getObjVal? "_a")
  return toJson (isTerminal _a)
private def matchesLeaseHandler (j : Json) : Except String Json := do
  Codec.object ["job", "worker", "incarnation", "token"] j
  let job ← jobCodec.decode (← j.getObjVal? "job")
  let worker ← Codec.u64 (← j.getObjVal? "worker")
  let incarnation ← Codec.u64 (← j.getObjVal? "incarnation")
  let token ← Codec.u64 (← j.getObjVal? "token")
  return toJson (matchesLease job worker incarnation token)
private def decideCompleteHandler (j : Json) : Except String Json := do
  Codec.object ["job", "worker", "currentIncarnation", "incarnation", "token", "now", "result", "success", "typed", "artifacts", "requested"] j
  let job ← jobCodec.decode (← j.getObjVal? "job")
  let worker ← Codec.u64 (← j.getObjVal? "worker")
  let currentIncarnation ← Codec.u64 (← j.getObjVal? "currentIncarnation")
  let incarnation ← Codec.u64 (← j.getObjVal? "incarnation")
  let token ← Codec.u64 (← j.getObjVal? "token")
  let now ← Codec.u64 (← j.getObjVal? "now")
  let result ← Codec.u64 (← j.getObjVal? "result")
  let success ← j.getObjValAs? Bool "success"
  let typed ← j.getObjValAs? Bool "typed"
  let artifacts ← Codec.list Codec.u64 (← j.getObjVal? "artifacts")
  let requested ← Codec.list Codec.u64 (← j.getObjVal? "requested")
  return completeDecisionCodec.encode (decideComplete job worker currentIncarnation incarnation token now result success typed artifacts requested)
private def decideAckStoppedHandler (j : Json) : Except String Json := do
  Codec.object ["job", "worker", "currentIncarnation", "incarnation", "token"] j
  let job ← jobCodec.decode (← j.getObjVal? "job")
  let worker ← Codec.u64 (← j.getObjVal? "worker")
  let currentIncarnation ← Codec.u64 (← j.getObjVal? "currentIncarnation")
  let incarnation ← Codec.u64 (← j.getObjVal? "incarnation")
  let token ← Codec.u64 (← j.getObjVal? "token")
  return ackDecisionCodec.encode (decideAckStopped job worker currentIncarnation incarnation token)
private def cancelJobHandler (j : Json) : Except String Json := do
  Codec.object ["job"] j
  let job ← jobCodec.decode (← j.getObjVal? "job")
  return jobCodec.encode (cancelJob job)
private def expireLeaseHandler (j : Json) : Except String Json := do
  Codec.object ["job", "now"] j
  let job ← jobCodec.decode (← j.getObjVal? "job")
  let now ← Codec.u64 (← j.getObjVal? "now")
  return jobCodec.encode (expireLease job now)
private def ackStoppedHandler (j : Json) : Except String Json := do
  Codec.object ["job", "decision", "now"] j
  let job ← jobCodec.decode (← j.getObjVal? "job")
  let decision ← ackDecisionCodec.decode (← j.getObjVal? "decision")
  let now ← Codec.u64 (← j.getObjVal? "now")
  return jobCodec.encode (ackStopped job decision now)
private def completeHandler (j : Json) : Except String Json := do
  Codec.object ["job", "decision", "result", "success"] j
  let job ← jobCodec.decode (← j.getObjVal? "job")
  let decision ← completeDecisionCodec.decode (← j.getObjVal? "decision")
  let result ← Codec.u64 (← j.getObjVal? "result")
  let success ← j.getObjValAs? Bool "success"
  return jobCodec.encode (complete job decision result success)
private def selectForArchiveEligibleHandler (j : Json) : Except String Json := do
  Codec.object ["job"] j
  let job ← jobCodec.decode (← j.getObjVal? "job")
  return toJson (selectForArchiveEligible job)
private def expectedJobIdsHandler (j : Json) : Except String Json := do
  Codec.object ["execs"] j
  let execs ← Codec.list executionCodec.decode (← j.getObjVal? "execs")
  return Codec.encodeList pairEncode (expectedJobIds execs)
private def jobProvesStoppedHandler (j : Json) : Except String Json := do
  Codec.object ["j"] j
  let j ← jobCodec.decode (← j.getObjVal? "j")
  return toJson (jobProvesStopped j)
private def provesCancellationStoppedHandler (j : Json) : Except String Json := do
  Codec.object ["expected", "ownedJobs"] j
  let expected ← Codec.list pairDecode (← j.getObjVal? "expected")
  let ownedJobs ← Codec.list jobCodec.decode (← j.getObjVal? "ownedJobs")
  return toJson (provesCancellationStopped expected ownedJobs)
-- The examples below follow the decision ordering and transitions in the spec:
-- matching lease fields and unexpired time permit a commit; stale incarnations reject first.
-- Cancellation clears a queued lease; expiry starts at equality; only recorded acknowledgements
-- and accepted completions change jobs. Imported executions are omitted, and missing or lost
-- jobs do not prove cancellation stopped. Terminal and archive predicates follow their cases.
def entries : List OracleEntry := [
  ⟨"Core.DistributedLeaseFence", "isTerminal", ``NokoSpec.Core.DistributedLeaseFence.isTerminal, isTerminalHandler,
    [(obj [("_a", variant "succeeded")], toJson true), (obj [("_a", variant "leased")], toJson false)]⟩,
  ⟨"Core.DistributedLeaseFence", "matchesLease", ``NokoSpec.Core.DistributedLeaseFence.matchesLease, matchesLeaseHandler,
    [(obj [("job", job "leased" lease), ("worker", toJson "1"), ("incarnation", toJson "2"), ("token", toJson "3")], toJson true), (obj [("job", job "queued"), ("worker", toJson "1"), ("incarnation", toJson "2"), ("token", toJson "3")], toJson false)]⟩,
  ⟨"Core.DistributedLeaseFence", "decideComplete", ``NokoSpec.Core.DistributedLeaseFence.decideComplete, decideCompleteHandler,
    [(obj [("job", job "leased" lease), ("worker", toJson "1"), ("currentIncarnation", toJson "2"), ("incarnation", toJson "2"), ("token", toJson "3"), ("now", toJson "9"), ("result", toJson "5"), ("success", toJson true), ("typed", toJson true), ("artifacts", toJson ([] : List Json)), ("requested", toJson ([] : List Json))], variant "commitNew"), (obj [("job", job "queued"), ("worker", toJson "1"), ("currentIncarnation", toJson "2"), ("incarnation", toJson "1"), ("token", toJson "3"), ("now", toJson "9"), ("result", toJson "5"), ("success", toJson true), ("typed", toJson true), ("artifacts", toJson ([] : List Json)), ("requested", toJson ([] : List Json))], variant "staleWorker")]⟩,
  ⟨"Core.DistributedLeaseFence", "decideAckStopped", ``NokoSpec.Core.DistributedLeaseFence.decideAckStopped, decideAckStoppedHandler,
    [(obj [("job", job "cancelled" lease), ("worker", toJson "1"), ("currentIncarnation", toJson "2"), ("incarnation", toJson "2"), ("token", toJson "3")], variant "ackRecorded"), (obj [("job", job "cancelled"), ("worker", toJson "1"), ("currentIncarnation", toJson "2"), ("incarnation", toJson "2"), ("token", toJson "3")], variant "staleLease")]⟩,
  ⟨"Core.DistributedLeaseFence", "cancelJob", ``NokoSpec.Core.DistributedLeaseFence.cancelJob, cancelJobHandler,
    [(obj [("job", job "queued")], job "cancelled"), (obj [("job", job "succeeded")], job "succeeded")]⟩,
  ⟨"Core.DistributedLeaseFence", "expireLease", ``NokoSpec.Core.DistributedLeaseFence.expireLease, expireLeaseHandler,
    [(obj [("job", job "leased" lease), ("now", toJson "10")], job "lost" lease), (obj [("job", job "leased" lease), ("now", toJson "9")], job "leased" lease)]⟩,
  ⟨"Core.DistributedLeaseFence", "ackStopped", ``NokoSpec.Core.DistributedLeaseFence.ackStopped, ackStoppedHandler,
    [(obj [("job", job "cancelled"), ("decision", variant "ackRecorded"), ("now", toJson "4")], job "cancelled" .null (toJson "4")), (obj [("job", job "cancelled"), ("decision", variant "staleLease"), ("now", toJson "4")], job "cancelled")]⟩,
  ⟨"Core.DistributedLeaseFence", "complete", ``NokoSpec.Core.DistributedLeaseFence.complete, completeHandler,
    [(obj [("job", job "leased"), ("decision", variant "commitNew"), ("result", toJson "4"), ("success", toJson true)], job "succeeded" .null .null (toJson "4")), (obj [("job", job "queued"), ("decision", variant "commitNew"), ("result", toJson "4"), ("success", toJson true)], job "queued")]⟩,
  ⟨"Core.DistributedLeaseFence", "selectForArchiveEligible", ``NokoSpec.Core.DistributedLeaseFence.selectForArchiveEligible, selectForArchiveEligibleHandler,
    [(obj [("job", job "succeeded")], toJson true), (obj [("job", job "cancelled" lease)], toJson false)]⟩,
  ⟨"Core.DistributedLeaseFence", "expectedJobIds", ``NokoSpec.Core.DistributedLeaseFence.expectedJobIds, expectedJobIdsHandler,
    [(obj [("execs", toJson [exec false])], toJson [toJson [toJson "1", toJson "2"]]), (obj [("execs", toJson [exec true])], toJson ([] : List Json))]⟩,
  ⟨"Core.DistributedLeaseFence", "jobProvesStopped", ``NokoSpec.Core.DistributedLeaseFence.jobProvesStopped, jobProvesStoppedHandler,
    [(obj [("j", job "succeeded")], toJson true), (obj [("j", job "lost")], toJson false)]⟩,
  ⟨"Core.DistributedLeaseFence", "provesCancellationStopped", ``NokoSpec.Core.DistributedLeaseFence.provesCancellationStopped, provesCancellationStoppedHandler,
    [(obj [("expected", toJson [toJson [toJson "1", toJson "2"]]), ("ownedJobs", toJson [job "succeeded"])], toJson true), (obj [("expected", toJson [toJson [toJson "1", toJson "2"]]), ("ownedJobs", toJson ([] : List Json))], toJson false)]⟩
]
end Oracle.Groups.Core.DistributedLeaseFence
