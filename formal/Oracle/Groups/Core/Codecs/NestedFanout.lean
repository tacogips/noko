import Oracle.Groups.Core.Codecs
import Oracle.Codec.Combinators

namespace Oracle.Groups.Core.NestedFanout
open Lean Oracle NokoSpec.Core.NestedFanout

def phaseCodec : Codec.ObjectCodec JournalPhase := Codec.variant
  (fun p => (match p with
    | .prepared => "prepared" | .childTerminal => "childTerminal"
    | .delivered => "delivered" | .recoveryRequired => "recoveryRequired", Json.mkObj []))
  [⟨"prepared", [], fun _ => pure .prepared⟩, ⟨"childTerminal", [], fun _ => pure .childTerminal⟩,
   ⟨"delivered", [], fun _ => pure .delivered⟩, ⟨"recoveryRequired", [], fun _ => pure .recoveryRequired⟩]

def reservationCodec : Codec.ObjectCodec ReservationRecord := Codec.struct
  [⟨"digest", fun x => Codec.encodeU64 x.digest⟩,
   ⟨"phase", fun x => phaseCodec.encode x.phase⟩,
   ⟨"parentDelivered", fun x => toJson x.parentDelivered⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "digest"),
    ← phaseCodec.decode (← j.getObjVal? "phase"), ← j.getObjValAs? Bool "parentDelivered"⟩)

def statusCodec : Codec.ObjectCodec BranchStatus := Codec.variant
  (fun p => (match p with
    | .created => "created" | .running => "running" | .suspended => "suspended"
    | .completed => "completed" | .failedMaxSteps => "failedMaxSteps" | .failedOther => "failedOther"
    | .cancelled => "cancelled" | .skipped => "skipped", Json.mkObj []))
  [⟨"created", [], fun _ => pure .created⟩, ⟨"running", [], fun _ => pure .running⟩,
   ⟨"suspended", [], fun _ => pure .suspended⟩, ⟨"completed", [], fun _ => pure .completed⟩,
   ⟨"failedMaxSteps", [], fun _ => pure .failedMaxSteps⟩, ⟨"failedOther", [], fun _ => pure .failedOther⟩,
   ⟨"cancelled", [], fun _ => pure .cancelled⟩, ⟨"skipped", [], fun _ => pure .skipped⟩]

def outcomeCodec : Codec.ObjectCodec BranchOutcome := Codec.struct
  [⟨"index", fun x => Codec.encodeU64 x.index⟩, ⟨"status", fun x => statusCodec.encode x.status⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "index"), ← statusCodec.decode (← j.getObjVal? "status")⟩)

def policyCodec : Codec.ObjectCodec FanoutPolicy := Codec.variant
  (fun p => (match p with | .failFast => "failFast" | .collectAll => "collectAll" | .collectPartial => "collectPartial", Json.mkObj []))
  [⟨"failFast", [], fun _ => pure .failFast⟩, ⟨"collectAll", [], fun _ => pure .collectAll⟩,
   ⟨"collectPartial", [], fun _ => pure .collectPartial⟩]

def calleeCodec : Codec.ObjectCodec CalleePin := Codec.struct
  [⟨"digest", fun x => Codec.encodeU64 x.digest⟩, ⟨"authority", fun x => Codec.encodeU64 x.authority⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "digest"), ← Codec.u64 (← j.getObjVal? "authority")⟩)

def receiptCodec : Codec.ObjectCodec ReceiptStatus := Codec.variant
  (fun p => (match p with | .completed => "completed" | .failed => "failed" | .cancelled => "cancelled" | .skipped => "skipped", Json.mkObj []))
  [⟨"completed", [], fun _ => pure .completed⟩, ⟨"failed", [], fun _ => pure .failed⟩,
   ⟨"cancelled", [], fun _ => pure .cancelled⟩, ⟨"skipped", [], fun _ => pure .skipped⟩]

def branchCodec : Codec.ObjectCodec PinnedBranch := Codec.struct
  [⟨"id", fun x => Codec.encodeU64 x.id⟩,
   ⟨"deps", fun x => toJson (x.deps.map Codec.encodeU64)⟩]
  (fun j => do
    let deps ← (← (← j.getObjVal? "deps").getArr?).toList.mapM Codec.u64
    return ⟨← Codec.u64 (← j.getObjVal? "id"), deps⟩)

end Oracle.Groups.Core.NestedFanout
