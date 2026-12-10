import Oracle.Entry
import NokoSpec.Core.LoopConvergence
namespace Oracle.Groups.Core.LoopConvergence.Codecs
open Lean Oracle NokoSpec.Core.LoopConvergence NokoSpec.Core.LoopPolicy

private def unit (name : String) : String × Json := (name, Json.mkObj [])

def decision : Codec.ObjectCodec GateDecision := Codec.variant
  (fun x => unit (match x with | .accepted => "accepted" | .rejected => "rejected" | .needsWork => "needsWork" | .skipped => "skipped"))
  [⟨"accepted", [], fun _ => pure .accepted⟩, ⟨"rejected", [], fun _ => pure .rejected⟩, ⟨"needsWork", [], fun _ => pure .needsWork⟩, ⟨"skipped", [], fun _ => pure .skipped⟩]
def violation : Codec.ObjectCodec ConvergenceViolation := Codec.variant
  (fun x => unit (match x with | .none => "none" | .gateVisitsExceeded => "gateVisitsExceeded" | .repeatedFindingsStall => "repeatedFindingsStall"))
  [⟨"none", [], fun _ => pure .none⟩, ⟨"gateVisitsExceeded", [], fun _ => pure .gateVisitsExceeded⟩, ⟨"repeatedFindingsStall", [], fun _ => pure .repeatedFindingsStall⟩]
def reviewDecision : Codec.ObjectCodec ReviewDecision := Codec.variant
  (fun x => unit (match x with | .needsWork => "needsWork" | .needsReplan => "needsReplan" | .accepted => "accepted" | .other => "other"))
  [⟨"needsWork", [], fun _ => pure .needsWork⟩, ⟨"needsReplan", [], fun _ => pure .needsReplan⟩, ⟨"accepted", [], fun _ => pure .accepted⟩, ⟨"other", [], fun _ => pure .other⟩]

def strings (j : Json) : Except String (List String) := fromJson? j
def bool (j : Json) : Except String Bool := fromJson? j
def string (j : Json) : Except String String := fromJson? j

def tracker : Codec.ObjectCodec TrackerState := Codec.struct
  [⟨"visits", fun x => Codec.encodeU64 x.visits⟩, ⟨"blockingVisitCount", fun x => Codec.encodeU64 x.blockingVisitCount⟩,
   ⟨"repeatedRounds", fun x => Codec.encodeU64 x.repeatedRounds⟩,
   ⟨"lastRejectedFingerprints", fun x => Codec.encodeOptional toJson x.lastRejectedFingerprints⟩,
   ⟨"stalled", fun x => toJson x.stalled⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "visits"), ← Codec.u64 (← j.getObjVal? "blockingVisitCount"),
    ← Codec.u64 (← j.getObjVal? "repeatedRounds"), ← Codec.optional strings (← j.getObjVal? "lastRejectedFingerprints"),
    ← j.getObjValAs? Bool "stalled"⟩)

def requirement : Codec.ObjectCodec AcceptRequirement := Codec.struct
  [⟨"expected", fun x => Codec.encodeOptional decision.encode x.expected⟩,
   ⟨"maxHigh", fun x => Codec.encodeOptional Codec.encodeU64 x.maxHigh⟩,
   ⟨"maxMedium", fun x => Codec.encodeOptional Codec.encodeU64 x.maxMedium⟩]
  (fun j => do return ⟨← Codec.optional decision.decode (← j.getObjVal? "expected"),
    ← Codec.optional Codec.u64 (← j.getObjVal? "maxHigh"), ← Codec.optional Codec.u64 (← j.getObjVal? "maxMedium")⟩)

def policy : Codec.ObjectCodec EffectiveConvergencePolicy := Codec.variant
  (fun x => match x with
    | .declared v r => ("declared", Json.mkObj [("maxVisits", Codec.encodeU64 v), ("maxRepeated", Codec.encodeU64 r)])
    | .defaultPolicy v r => ("defaultPolicy", Json.mkObj [("maxVisits", Codec.encodeU64 v), ("maxRepeated", Codec.encodeU64 r)])
    | .authoredInactive => unit "authoredInactive"
    | .disabled => unit "disabled")
  [⟨"declared", ["maxVisits", "maxRepeated"], fun j => do return .declared (← Codec.u64 (← j.getObjVal? "maxVisits")) (← Codec.u64 (← j.getObjVal? "maxRepeated"))⟩,
   ⟨"defaultPolicy", ["maxVisits", "maxRepeated"], fun j => do return .defaultPolicy (← Codec.u64 (← j.getObjVal? "maxVisits")) (← Codec.u64 (← j.getObjVal? "maxRepeated"))⟩,
   ⟨"authoredInactive", [], fun _ => pure .authoredInactive⟩, ⟨"disabled", [], fun _ => pure .disabled⟩]

def guardRoute : GuardRoute → Json
  | .unchanged => Json.mkObj [("kind", toJson "unchanged"), ("fields", Json.mkObj [])]
  | .terminal entry => Json.mkObj [("kind", toJson "terminal"), ("fields", Json.mkObj [("entry", toJson entry)])]
  | .fail => Json.mkObj [("kind", toJson "fail"), ("fields", Json.mkObj [])]
  | .abandon => Json.mkObj [("kind", toJson "abandon"), ("fields", Json.mkObj [])]

def flags : Codec.ObjectCodec RoutingFlags := Codec.struct
  [⟨"always", fun x => Codec.encodeOptional toJson x.always⟩, ⟨"needsWork", fun x => Codec.encodeOptional toJson x.needsWork⟩,
   ⟨"needsReplan", fun x => Codec.encodeOptional toJson x.needsReplan⟩]
  (fun j => do return ⟨← Codec.optional bool (← j.getObjVal? "always"), ← Codec.optional bool (← j.getObjVal? "needsWork"),
    ← Codec.optional bool (← j.getObjVal? "needsReplan")⟩)

def correction (c : Correction) : Json :=
  Json.mkObj [("needsReplan", toJson c.needsReplan), ("needsWork", toJson c.needsWork)]

def edge : Codec.ObjectCodec Edge := Codec.struct
  [⟨"source", fun x => toJson x.source⟩, ⟨"target", fun x => Codec.encodeOptional toJson x.target⟩,
   ⟨"unconditional", fun x => toJson x.unconditional⟩]
  (fun j => do return ⟨← j.getObjValAs? String "source", ← Codec.optional string (← j.getObjVal? "target"),
    ← j.getObjValAs? Bool "unconditional"⟩)

def edges (j : Json) : Except String (List Edge) := do
  (← j.getArr?).toList.mapM edge.decode

def budgetOutcome (x : BudgetOutcome) : Json := Json.mkObj
  [("violation", toJson (match x.violation with
      | .none => "none" | .tokensExceeded => "tokensExceeded"
      | .wallClockExceeded => "wallClockExceeded" | .attemptsExceeded => "attemptsExceeded")),
   ("fails", toJson x.fails)]
end Oracle.Groups.Core.LoopConvergence.Codecs
