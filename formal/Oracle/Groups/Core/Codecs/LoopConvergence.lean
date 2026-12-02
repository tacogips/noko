import Oracle.Entry
import NokoSpec.Core.LoopConvergence
namespace Oracle.Groups.Core.LoopConvergence.Codecs
open Lean Oracle NokoSpec.Core.LoopConvergence

def decision : Codec.ObjectCodec GateDecision := Codec.variant
  (fun x => (match x with | .accepted => "accepted" | .rejected => "rejected" | .needsWork => "needsWork" | .skipped => "skipped", Json.mkObj []))
  [⟨"accepted", [], fun _ => pure .accepted⟩, ⟨"rejected", [], fun _ => pure .rejected⟩, ⟨"needsWork", [], fun _ => pure .needsWork⟩, ⟨"skipped", [], fun _ => pure .skipped⟩]
def violation : Codec.ObjectCodec ConvergenceViolation := Codec.variant
  (fun x => (match x with | .none => "none" | .gateVisitsExceeded => "gateVisitsExceeded" | .repeatedFindingsStall => "repeatedFindingsStall", Json.mkObj []))
  [⟨"none", [], fun _ => pure .none⟩, ⟨"gateVisitsExceeded", [], fun _ => pure .gateVisitsExceeded⟩, ⟨"repeatedFindingsStall", [], fun _ => pure .repeatedFindingsStall⟩]
def tracker : Codec.ObjectCodec TrackerState := Codec.struct
  [⟨"blockingVisitCount", fun x => Codec.encodeU64 x.blockingVisitCount⟩, ⟨"repeatedRounds", fun x => Codec.encodeU64 x.repeatedRounds⟩, ⟨"lastRejectedFingerprints", fun x => Codec.encodeOptional toJson x.lastRejectedFingerprints⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "blockingVisitCount"), ← Codec.u64 (← j.getObjVal? "repeatedRounds"), ← Codec.optional (fun j => fromJson? j : Json → Except String (List String)) (← j.getObjVal? "lastRejectedFingerprints")⟩)
def flags : Codec.ObjectCodec RoutingFlags := Codec.struct
  [⟨"always", fun x => toJson x.always⟩, ⟨"needsWork", fun x => toJson x.needsWork⟩, ⟨"needsReplan", fun x => toJson x.needsReplan⟩, ⟨"accepted", fun x => toJson x.accepted⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "always", ← j.getObjValAs? Bool "needsWork", ← j.getObjValAs? Bool "needsReplan", ← j.getObjValAs? Bool "accepted"⟩)
end Oracle.Groups.Core.LoopConvergence.Codecs
