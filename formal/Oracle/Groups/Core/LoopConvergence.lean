import Oracle.Groups.Core.Codecs.LoopConvergence
namespace Oracle.Groups.Core.LoopConvergence
open Lean Oracle NokoSpec.Core.LoopConvergence
private def visit (j : Json) : Except String Json := do
  Codec.object ["maxVisits", "maxRepeated", "st", "decision", "fingerprints"] j
  let mv ← Codec.u64 (← j.getObjVal? "maxVisits")
  let mr ← Codec.u64 (← j.getObjVal? "maxRepeated")
  let st ← Codecs.tracker.decode (← j.getObjVal? "st")
  let d ← Codecs.decision.decode (← j.getObjVal? "decision")
  let fps : List String ← fromJson? (← j.getObjVal? "fingerprints")
  let result := recordGateVisit mv mr st d fps
  return .arr #[Codecs.tracker.encode result.1, Codecs.violation.encode result.2]
private def route (j : Json) : Except String Json := do
  Codec.object ["decision", "needsReplan", "flags"] j
  let d ← Codecs.decision.decode (← j.getObjVal? "decision")
  let r ← j.getObjValAs? Bool "needsReplan"
  let f ← Codecs.flags.decode (← j.getObjVal? "flags")
  return Codecs.flags.encode (reconcileRouting d r f)
private def variant (s : String) : Json := Json.mkObj [("kind", toJson s), ("fields", Json.mkObj [])]
private def tracker (visits rounds : String) (last : Json) : Json := Json.mkObj [("blockingVisitCount", toJson visits), ("repeatedRounds", toJson rounds), ("lastRejectedFingerprints", last)]
private def visitArgs (d : String) : Json := Json.mkObj [("maxVisits", toJson "1"), ("maxRepeated", toJson "2"), ("st", tracker "0" "0" .null), ("decision", variant d), ("fingerprints", toJson (["x"] : List String))]
private def flags (a : Bool) : Json := Json.mkObj [("always", toJson a), ("needsWork", toJson false), ("needsReplan", toJson false), ("accepted", toJson false)]
private def routeArgs (d : String) : Json := Json.mkObj [("decision", variant d), ("needsReplan", toJson false), ("flags", flags true)]
def entries : List OracleEntry := [
  -- First rejection reaches the visit limit; acceptance clears repetition without a visit.
  ⟨"Core.LoopConvergence", "recordGateVisit", ``NokoSpec.Core.LoopConvergence.recordGateVisit, visit,
   [(visitArgs "rejected", .arr #[tracker "1" "1" (toJson (["x"] : List String)), variant "gateVisitsExceeded"]),
    (visitArgs "accepted", .arr #[tracker "0" "0" .null, variant "none"]) ]⟩,
  -- Needs-work suppresses always; an accepted decision with no replan preserves it.
  ⟨"Core.LoopConvergence", "reconcileRouting", ``NokoSpec.Core.LoopConvergence.reconcileRouting, route,
   [(routeArgs "needsWork", flags false), (routeArgs "accepted", flags true)]⟩]
end Oracle.Groups.Core.LoopConvergence
