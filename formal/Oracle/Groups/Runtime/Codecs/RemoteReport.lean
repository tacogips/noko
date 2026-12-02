import Oracle.Entry
import Oracle.Codec.Combinators
namespace Oracle.Groups.Runtime.RemoteReport
open Lean Oracle NokoSpec.Runtime.RemoteReport

def lockCodec : Codec.ObjectCodec HandoverLock := Codec.variant (fun x =>
  (match x with | .taskGate => "taskGate" | .sqlite => "sqlite" | .runtimeState => "runtimeState", Json.mkObj []))
  [⟨"taskGate", [], fun _ => pure .taskGate⟩, ⟨"sqlite", [], fun _ => pure .sqlite⟩,
   ⟨"runtimeState", [], fun _ => pure .runtimeState⟩]
def leaseCodec : Codec.ObjectCodec Lease := Codec.struct
  [⟨"digest", fun x => toJson x.digest⟩, ⟨"fence", fun x => Codec.encodeU64 x.fence⟩, ⟨"expiresAt", fun x => Codec.encodeU64 x.expiresAt⟩]
  (fun j => do return ⟨← j.getObjValAs? String "digest", ← Codec.u64 (← j.getObjVal? "fence"), ← Codec.u64 (← j.getObjVal? "expiresAt")⟩)
def reportCodec : Codec.ObjectCodec Report := Codec.struct
  [⟨"digest", fun x => toJson x.digest⟩, ⟨"fence", fun x => Codec.encodeU64 x.fence⟩, ⟨"payload", fun x => toJson x.payload⟩, ⟨"now", fun x => Codec.encodeU64 x.now⟩]
  (fun j => do return ⟨← j.getObjValAs? String "digest", ← Codec.u64 (← j.getObjVal? "fence"), ← j.getObjValAs? String "payload", ← Codec.u64 (← j.getObjVal? "now")⟩)
def receiptCodec : Codec.ObjectCodec Receipt := Codec.struct
  [⟨"lease", fun x => leaseCodec.encode x.lease⟩, ⟨"payload", fun x => toJson x.payload⟩]
  (fun j => do return ⟨← leaseCodec.decode (← j.getObjVal? "lease"), ← j.getObjValAs? String "payload"⟩)
def stateCodec : Codec.ObjectCodec State := Codec.struct
  [⟨"liveLease", fun x => Codec.encodeOptional leaseCodec.encode x.liveLease⟩, ⟨"receipt", fun x => Codec.encodeOptional receiptCodec.encode x.receipt⟩, ⟨"reconciliationWrites", fun x => Codec.encodeU64 x.reconciliationWrites⟩]
  (fun j => do return ⟨← Codec.optional leaseCodec.decode (← j.getObjVal? "liveLease"), ← Codec.optional receiptCodec.decode (← j.getObjVal? "receipt"), ← Codec.u64 (← j.getObjVal? "reconciliationWrites")⟩)
def outcomeCodec : Codec.ObjectCodec Outcome := Codec.variant (fun x =>
  (match x with | .unauthorized => "unauthorized" | .conflict => "conflict" | .committed => "committed" | .replayed => "replayed", Json.mkObj []))
  [⟨"unauthorized", [], fun _ => pure .unauthorized⟩, ⟨"conflict", [], fun _ => pure .conflict⟩, ⟨"committed", [], fun _ => pure .committed⟩, ⟨"replayed", [], fun _ => pure .replayed⟩]
def suspensionCodec : Codec.ObjectCodec SuspensionEvidence := Codec.struct
  [⟨"fence", fun x => Codec.encodeU64 x.fence⟩, ⟨"snapshotDigest", fun x => toJson x.snapshotDigest⟩, ⟨"packetDigest", fun x => toJson x.packetDigest⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "fence"), ← j.getObjValAs? String "snapshotDigest", ← j.getObjValAs? String "packetDigest"⟩)
def bindingCodec : Codec.ObjectCodec HandoverOwnerBinding := Codec.struct
  [⟨"task", fun x => toJson x.task⟩, ⟨"attempt", fun x => toJson x.attempt⟩, ⟨"session", fun x => toJson x.session⟩, ⟨"host", fun x => toJson x.host⟩, ⟨"fence", fun x => Codec.encodeU64 x.fence⟩, ⟨"request", fun x => toJson x.request⟩]
  (fun j => do return ⟨← j.getObjValAs? String "task", ← j.getObjValAs? String "attempt", ← j.getObjValAs? String "session", ← j.getObjValAs? String "host", ← Codec.u64 (← j.getObjVal? "fence"), ← j.getObjValAs? String "request"⟩)
def pendingCodec : Codec.ObjectCodec PendingOwnerLoss := Codec.struct
  [⟨"binding", fun x => bindingCodec.encode x.binding⟩, ⟨"expiresAt", fun x => Codec.encodeU64 x.expiresAt⟩, ⟨"immediateHandoverPending", fun x => toJson x.immediateHandoverPending⟩]
  (fun j => do return ⟨← bindingCodec.decode (← j.getObjVal? "binding"), ← Codec.u64 (← j.getObjVal? "expiresAt"), ← j.getObjValAs? Bool "immediateHandoverPending"⟩)
def gateCodec : Codec.ObjectCodec HandoverGateState := Codec.struct
  [⟨"owner", fun x => Codec.encodeOptional bindingCodec.encode x.owner⟩, ⟨"delivered", fun x => Codec.encodeU64 x.delivered⟩]
  (fun j => do return ⟨← Codec.optional bindingCodec.decode (← j.getObjVal? "owner"), ← Codec.u64 (← j.getObjVal? "delivered")⟩)
def ownerResultCodec : Codec.ObjectCodec OwnerLossResult := Codec.variant (fun x =>
  match x with
  | .denied p => ("denied", Json.mkObj [("pending", pendingCodec.encode p)])
  | .fenced r f => ("fenced", Json.mkObj [("request", toJson r), ("newFence", Codec.encodeU64 f)]))
  [⟨"denied", ["pending"], fun j => do return .denied (← pendingCodec.decode (← j.getObjVal? "pending"))⟩,
   ⟨"fenced", ["request", "newFence"], fun j => do return .fenced (← j.getObjValAs? String "request") (← Codec.u64 (← j.getObjVal? "newFence"))⟩]
end Oracle.Groups.Runtime.RemoteReport
