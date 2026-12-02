import Oracle.Groups.Core.Codecs
import Oracle.Codec.Combinators
import NokoSpec.Core.DistributedLeaseFence
namespace Oracle.Groups.Core.DistributedLeaseFence
open Lean Oracle NokoSpec.Core.DistributedLeaseFence
def statusCodec : Codec.ObjectCodec JobStatus := Codec.variant
  (fun x => (match x with
    | .queued => "queued"
    | .leased => "leased"
    | .succeeded => "succeeded"
    | .failed => "failed"
    | .cancelled => "cancelled"
    | .lost => "lost"
    , Json.mkObj []))
  [⟨"queued", [], fun _ => pure .queued⟩, ⟨"leased", [], fun _ => pure .leased⟩, ⟨"succeeded", [], fun _ => pure .succeeded⟩, ⟨"failed", [], fun _ => pure .failed⟩, ⟨"cancelled", [], fun _ => pure .cancelled⟩, ⟨"lost", [], fun _ => pure .lost⟩]
def completeDecisionCodec : Codec.ObjectCodec CompleteDecision := Codec.variant
  (fun x => (match x with
    | .commitNew => "commitNew"
    | .idempotentReplay => "idempotentReplay"
    | .conflictingResult => "conflictingResult"
    | .staleWorker => "staleWorker"
    | .staleLease => "staleLease"
    | .invalidExports => "invalidExports"
    , Json.mkObj []))
  [⟨"commitNew", [], fun _ => pure .commitNew⟩, ⟨"idempotentReplay", [], fun _ => pure .idempotentReplay⟩, ⟨"conflictingResult", [], fun _ => pure .conflictingResult⟩, ⟨"staleWorker", [], fun _ => pure .staleWorker⟩, ⟨"staleLease", [], fun _ => pure .staleLease⟩, ⟨"invalidExports", [], fun _ => pure .invalidExports⟩]
def ackDecisionCodec : Codec.ObjectCodec AckStopDecision := Codec.variant
  (fun x => (match x with
    | .ackRecorded => "ackRecorded"
    | .idempotentAck => "idempotentAck"
    | .staleWorker => "staleWorker"
    | .staleLease => "staleLease"
    , Json.mkObj []))
  [⟨"ackRecorded", [], fun _ => pure .ackRecorded⟩, ⟨"idempotentAck", [], fun _ => pure .idempotentAck⟩, ⟨"staleWorker", [], fun _ => pure .staleWorker⟩, ⟨"staleLease", [], fun _ => pure .staleLease⟩]
def pairDecode (j : Json) : Except String (Nat × Nat) := do
  let a ← j.getArr?
  if a.size != 2 then throw "expected pair"
  return (← Codec.u64 a[0]!, ← Codec.u64 a[1]!)
def pairEncode (p : Nat × Nat) : Json := toJson [Codec.encodeU64 p.1, Codec.encodeU64 p.2]
def leaseCodec : Codec.ObjectCodec Lease := Codec.struct
  [⟨"workerId", fun x => Codec.encodeU64 x.workerId⟩, ⟨"incarnation", fun x => Codec.encodeU64 x.incarnation⟩, ⟨"token", fun x => Codec.encodeU64 x.token⟩, ⟨"expiresAt", fun x => Codec.encodeU64 x.expiresAt⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "workerId"), ← Codec.u64 (← j.getObjVal? "incarnation"), ← Codec.u64 (← j.getObjVal? "token"), ← Codec.u64 (← j.getObjVal? "expiresAt")⟩)
def jobCodec : Codec.ObjectCodec Job := Codec.struct
  [⟨"id", fun x => pairEncode x.id⟩, ⟨"status", fun x => statusCodec.encode x.status⟩, ⟨"lease", fun x => Codec.encodeOptional leaseCodec.encode x.lease⟩, ⟨"stoppedAt", fun x => Codec.encodeOptional Codec.encodeU64 x.stoppedAt⟩, ⟨"result", fun x => Codec.encodeOptional Codec.encodeU64 x.result⟩, ⟨"archived", fun x => toJson x.archived⟩]
  (fun j => do return ⟨← pairDecode (← j.getObjVal? "id"), ← statusCodec.decode (← j.getObjVal? "status"), ← Codec.optional leaseCodec.decode (← j.getObjVal? "lease"), ← Codec.optional Codec.u64 (← j.getObjVal? "stoppedAt"), ← Codec.optional Codec.u64 (← j.getObjVal? "result"), ← j.getObjValAs? Bool "archived"⟩)
def executionCodec : Codec.ObjectCodec ExecutionEntry := Codec.struct
  [⟨"sessionId", fun x => Codec.encodeU64 x.sessionId⟩, ⟨"execId", fun x => Codec.encodeU64 x.execId⟩, ⟨"imported", fun x => toJson x.imported⟩, ⟨"skipped", fun x => toJson x.skipped⟩, ⟨"isRemoteStep", fun x => toJson x.isRemoteStep⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "sessionId"), ← Codec.u64 (← j.getObjVal? "execId"), ← j.getObjValAs? Bool "imported", ← j.getObjValAs? Bool "skipped", ← j.getObjValAs? Bool "isRemoteStep"⟩)
end Oracle.Groups.Core.DistributedLeaseFence
