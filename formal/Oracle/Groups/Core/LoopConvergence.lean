import Oracle.Groups.Core.Codecs.LoopConvergence
import Oracle.Groups.Core.Codecs.LoopPolicy
namespace Oracle.Groups.Core.LoopConvergence
open Lean Oracle NokoSpec.Core.LoopConvergence

private def field (j : Json) (k : String) : Except String Json := j.getObjVal? k
private def nat (j : Json) (k : String) : Except String Nat := do Codec.u64 (← field j k)
private def flag (j : Json) (k : String) : Except String Bool := j.getObjValAs? Bool k

private def visit (j : Json) : Except String Json := do
  Codec.object ["maxVisits", "maxRepeated", "st", "decision", "fingerprints"] j
  let st ← Codecs.tracker.decode (← field j "st")
  let d ← Codecs.decision.decode (← field j "decision")
  let result := recordGateVisit (← nat j "maxVisits") (← nat j "maxRepeated") st d
    (← Codecs.strings (← field j "fingerprints"))
  return .arr #[Codecs.tracker.encode result.1, Codecs.violation.encode result.2]

private def visitKind (j : Json) : Except String Json := do
  Codec.object ["hasPayload", "text", "isGateStep", "skippedStatus", "advisoryFailed"] j
  let text ← Codec.optional Codecs.string (← field j "text")
  let payload := if (← flag j "hasPayload") then some text else none
  let result := visitDecision payload (← flag j "isGateStep") (← flag j "skippedStatus")
    (← flag j "advisoryFailed")
  return Codec.encodeOptional Codecs.decision.encode result

private def normalize (j : Json) : Except String Json := do
  Codec.object ["required", "decision", "high", "medium"] j
  let required ← Codec.optional Codecs.requirement.decode (← field j "required")
  let d ← Codecs.decision.decode (← field j "decision")
  let result := normalizeDecision required d (← nat j "high") (← nat j "medium")
  return .arr #[Codecs.decision.encode result.1, toJson result.2]

private def guardRoute (j : Json) : Except String Json := do
  Codec.object ["policy", "onStallFail", "isGateStep", "violation", "corridor"] j
  let result := publicationGuard (← Codecs.policy.decode (← field j "policy"))
    (← flag j "onStallFail") (← flag j "isGateStep") (← Codecs.violation.decode (← field j "violation"))
    (← Codecs.strings (← field j "corridor"))
  return Codecs.guardRoute result

private def advisory (j : Json) : Except String Json := do
  Codec.object ["policy", "onStallFail", "isGateStep", "violation"] j
  let result := advisoryGuardFails (← Codecs.policy.decode (← field j "policy"))
    (← flag j "onStallFail") (← flag j "isGateStep") (← Codecs.violation.decode (← field j "violation"))
  return toJson result

private def route (j : Json) : Except String Json := do
  Codec.object ["decision", "goalPresent", "goal", "flags"] j
  let result := reconcileRouting (← Codecs.reviewDecision.decode (← field j "decision"))
    (← flag j "goalPresent") (← Codec.optional Codecs.bool (← field j "goal"))
    (← Codecs.flags.decode (← field j "flags"))
  return Codec.encodeOptional Codecs.correction result

private def corridor (j : Json) : Except String Json := do
  Codec.object ["edges", "steps", "gates", "origin", "selected"] j
  let result := selectCorridor (← Codecs.edges (← field j "edges")) (← Codecs.strings (← field j "steps"))
    (← Codecs.strings (← field j "gates")) (← Codecs.string (← field j "origin"))
    (← Codec.optional Codecs.edges (← field j "selected"))
  return Codec.encodeOptional toJson result

private def stallCorridor (j : Json) : Except String Json := do
  Codec.object ["edges", "steps", "gates", "origin", "selected"] j
  let result := violationCorridor (← Codecs.edges (← field j "edges")) (← Codecs.strings (← field j "steps"))
    (← Codecs.strings (← field j "gates")) (← Codecs.string (← field j "origin"))
    (← Codecs.edges (← field j "selected"))
  return Codec.encodeOptional toJson result

private def redirect (j : Json) : Except String Json := do
  Codec.object ["maximum", "visited", "corridorLen", "acyclicBound", "currentInCorridor"] j
  let result := shouldRedirectToReserve (← nat j "maximum") (← nat j "visited") (← nat j "corridorLen")
    (← Codec.optional Codec.u64 (← field j "acyclicBound")) (← flag j "currentInCorridor")
  return toJson result

private def budget (j : Json) : Except String Json := do
  Codec.object ["cfg", "usage", "onExceededFail", "visited"] j
  let result := enforceBudget (← LoopPolicy.Codecs.budgetConfig.decode (← field j "cfg"))
    (← LoopPolicy.Codecs.budgetUsage.decode (← field j "usage")) (← flag j "onExceededFail")
    (← nat j "visited")
  return Codecs.budgetOutcome result

private def obj := Json.mkObj
private def s (x : String) : Json := toJson x
private def b (x : Bool) : Json := toJson x
private def list (xs : List String) : Json := toJson xs
private def variant (k : String) : Json := obj [("kind", s k), ("fields", obj [])]
private def bounded (k : String) (v r : String) : Json :=
  obj [("kind", s k), ("fields", obj [("maxVisits", s v), ("maxRepeated", s r)])]
private def tracker (visits blocking rounds : String) (last : Json) (stalled : Bool) : Json :=
  obj [("visits", s visits), ("blockingVisitCount", s blocking), ("repeatedRounds", s rounds),
    ("lastRejectedFingerprints", last), ("stalled", b stalled)]
private def visitArgs (d : String) (st : Json) : Json :=
  obj [("maxVisits", s "1"), ("maxRepeated", s "3"), ("st", st), ("decision", variant d), ("fingerprints", list ["x"])]
private def kindArgs (payload gate skipped : Bool) : Json :=
  obj [("hasPayload", b payload), ("text", .null), ("isGateStep", b gate), ("skippedStatus", b skipped), ("advisoryFailed", b false)]
private def normalizeArgs (required : Json) : Json :=
  obj [("required", required), ("decision", variant "accepted"), ("high", s "1"), ("medium", s "0")]
private def maxHigh : Json := obj [("expected", .null), ("maxHigh", s "0"), ("maxMedium", .null)]
private def guardArgs (policy : Json) (corridor : List String) : Json :=
  obj [("policy", policy), ("onStallFail", b true), ("isGateStep", b true),
    ("violation", variant "gateVisitsExceeded"), ("corridor", list corridor)]
private def advisoryArgs (policy : Json) : Json :=
  obj [("policy", policy), ("onStallFail", b true), ("isGateStep", b true), ("violation", variant "repeatedFindingsStall")]
private def routeArgs (d : String) : Json :=
  obj [("decision", variant d), ("goalPresent", b false), ("goal", .null),
    ("flags", obj [("always", b true), ("needsWork", .null), ("needsReplan", .null)])]
private def edgeJson (source : String) (target : Json) : Json :=
  obj [("source", s source), ("target", target), ("unconditional", b true)]
private def corridorArgs (edges : List Json) (selected : Json) : Json :=
  obj [("edges", .arr edges.toArray), ("steps", list ["a", "b"]), ("gates", list []),
    ("origin", s "a"), ("selected", selected)]
private def redirectArgs (visited : String) : Json :=
  obj [("maximum", s "10"), ("visited", s visited), ("corridorLen", s "2"), ("acyclicBound", .null), ("currentInCorridor", b false)]
private def budgetArgs (visited : String) : Json :=
  obj [("cfg", obj [("maxTotalTokens", s "3"), ("maxWallClockMs", .null), ("maxSessionAttempts", .null)]),
    ("usage", obj [("totalTokens", s "4"), ("wallClockMs", .null), ("attemptNumber", s "1")]),
    ("onExceededFail", b true), ("visited", s visited)]
private def outcome (violation : String) (fails : Bool) : Json := obj [("violation", s violation), ("fails", b fails)]

def entries : List OracleEntry := [
  -- The cap trips only when exceeded; a skip counts and keeps no fingerprints.
  ⟨"Core.LoopConvergence", "recordGateVisit", ``NokoSpec.Core.LoopConvergence.recordGateVisit, visit,
   [(visitArgs "rejected" (tracker "0" "0" "0" .null false),
       .arr #[tracker "1" "1" "1" (list ["x"]) false, variant "none"]),
    (visitArgs "skipped" (tracker "1" "1" "1" (list ["x"]) false),
       .arr #[tracker "2" "2" "0" .null true, variant "gateVisitsExceeded"])]⟩,
  ⟨"Core.LoopConvergence", "visitDecision", ``NokoSpec.Core.LoopConvergence.visitDecision, visitKind,
   [(kindArgs true false false, variant "needsWork"), (kindArgs false true true, variant "skipped"),
    (kindArgs false false true, .null)]⟩,
  ⟨"Core.LoopConvergence", "normalizeDecision", ``NokoSpec.Core.LoopConvergence.normalizeDecision, normalize,
   [(normalizeArgs maxHigh, .arr #[variant "rejected", list ["max-high-findings"]]),
    (normalizeArgs .null, .arr #[variant "accepted", list []])]⟩,
  ⟨"Core.LoopConvergence", "publicationGuard", ``NokoSpec.Core.LoopConvergence.publicationGuard, guardRoute,
   [(guardArgs (bounded "defaultPolicy" "4" "2") ["a"], obj [("kind", s "terminal"), ("fields", obj [("entry", s "a")])]),
    (guardArgs (bounded "defaultPolicy" "4" "2") [], variant "abandon"),
    (guardArgs (bounded "declared" "4" "2") [], variant "fail")]⟩,
  ⟨"Core.LoopConvergence", "advisoryGuardFails", ``NokoSpec.Core.LoopConvergence.advisoryGuardFails, advisory,
   [(advisoryArgs (bounded "declared" "4" "2"), b true), (advisoryArgs (bounded "defaultPolicy" "4" "2"), b false)]⟩,
  ⟨"Core.LoopConvergence", "reconcileRouting", ``NokoSpec.Core.LoopConvergence.reconcileRouting, route,
   [(routeArgs "needsWork", obj [("needsReplan", b false), ("needsWork", b true)]), (routeArgs "other", .null)]⟩,
  ⟨"Core.LoopConvergence", "selectCorridor", ``NokoSpec.Core.LoopConvergence.selectCorridor, corridor,
   [(corridorArgs [edgeJson "a" (s "b")] .null, list ["a", "b"]),
    (corridorArgs [edgeJson "a" .null] .null, .null)]⟩,
  ⟨"Core.LoopConvergence", "violationCorridor", ``NokoSpec.Core.LoopConvergence.violationCorridor, stallCorridor,
   [(corridorArgs [edgeJson "a" (s "b")] (.arr #[]), list ["a", "b"]),
    (corridorArgs [edgeJson "a" (s "a")] (.arr #[]), .null)]⟩,
  ⟨"Core.LoopConvergence", "shouldRedirectToReserve", ``NokoSpec.Core.LoopConvergence.shouldRedirectToReserve, redirect,
   [(redirectArgs "7", b true), (redirectArgs "6", b false)]⟩,
  ⟨"Core.LoopConvergence", "enforceBudget", ``NokoSpec.Core.LoopConvergence.enforceBudget, budget,
   [(budgetArgs "1", outcome "tokensExceeded" true), (budgetArgs "0", outcome "none" false)]⟩]
end Oracle.Groups.Core.LoopConvergence
