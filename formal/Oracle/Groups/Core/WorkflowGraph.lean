import Oracle.Groups.Core.Codecs.WorkflowGraph
import Oracle.Groups.Core.EvalCorridor
namespace Oracle.Groups.Core.WorkflowGraph
open Lean Oracle NokoSpec.Core.WorkflowGraph
private def handler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a ← decodeLabel (← j.getObjVal? "a")
  return toJson (isUnconditionalLabel a)
private def outHandler (j : Json) : Except String Json := do
  Codec.object ["g", "s"] j
  let g ← graphCodec.decode (← j.getObjVal? "g")
  let s ← j.getObjValAs? String "s"
  return Codec.encodeList transitionCodec.encode (outTransitions g s)
private def nextHandler (j : Json) : Except String Json := do
  Codec.object ["g", "s"] j
  let g ← graphCodec.decode (← j.getObjVal? "g")
  let s ← j.getObjValAs? String "s"
  return toJson (nextUnconditionalLocal g s)
private def boundHandler (j : Json) : Except String Json := do
  Codec.object ["g", "_s"] j
  let g ← graphCodec.decode (← j.getObjVal? "g")
  let s ← j.getObjValAs? String "_s"
  return Codec.encodeU64 (acyclicRemainingStepBound g s)
private def corridorHandler (terminal : Bool) (j : Json) : Except String Json := do
  Codec.object ["g", "start", "fuel"] j
  let g ← graphCodec.decode (← j.getObjVal? "g")
  let start ← j.getObjValAs? String "start"
  let fuel ← Codec.field OracleDecode.decode "fuel" j
  let result := if terminal then Oracle.Groups.Core.evalTerminalCorridor g start fuel
    else Oracle.Groups.Core.evalCorridorCandidate g start fuel
  return match result with
    | none => .null
    | some chain => toJson chain
private def trans := Json.mkObj [("label", .null), ("target", Json.mkObj [("kind", toJson "localStep"), ("fields", Json.mkObj [("step", toJson "b")])])]
private def graph := Json.mkObj [("steps", toJson (["a", "b"] : List String)),
  ("transitions", toJson [toJson [toJson "a", trans]]), ("inheritance", toJson ([] : List Json))]
private def args (s : String) := Json.mkObj [("g", graph), ("s", toJson s)]
private def corridorArgs (g : Json) (start : String) (fuel : Nat) := Json.mkObj [
  ("g", g), ("start", toJson start), ("fuel", Codec.encodeU64 fuel)]
private def cycleGraph := Json.mkObj [("steps", toJson (["a", "b"] : List String)),
  ("transitions", toJson [toJson [toJson "a", trans], toJson [toJson "b",
    Json.mkObj [("label", .null), ("target", Json.mkObj [("kind", toJson "localStep"),
      ("fields", Json.mkObj [("step", toJson "a")])])]]]),
  ("inheritance", toJson ([] : List Json))]
private def incompleteGraph := Json.mkObj [("steps", toJson (["a"] : List String)),
  ("transitions", toJson [toJson [toJson "a", trans]]), ("inheritance", toJson ([] : List Json))]
-- An absent label and "always" are unconditional; any other label is conditional.
def entries : List OracleEntry := [
  -- One edge reaches sink b; a cycle has no sink regardless of fuel. A sink needs no fuel.
  -- oracle-recursion: CLAMP; bound: g.transitions.length; proof: Oracle.Groups.Core.evalCorridorCandidate_eq
  ⟨"Core.WorkflowGraph", "corridorCandidate", ``corridorCandidate, corridorHandler false,
    [(corridorArgs graph "a" 18446744073709551615, toJson (["a", "b"] : List String)),
     (corridorArgs cycleGraph "a" 18446744073709551615, .null),
     (corridorArgs graph "b" 0, toJson (["b"] : List String))]⟩,
  -- Both chain steps must exist; a cycle still cannot produce a terminal corridor.
  -- oracle-recursion: CLAMP; bound: g.transitions.length; proof: Oracle.Groups.Core.evalTerminalCorridor_eq
  ⟨"Core.WorkflowGraph", "terminalCorridor", ``terminalCorridor, corridorHandler true,
    [(corridorArgs graph "a" 18446744073709551615, toJson (["a", "b"] : List String)),
     (corridorArgs incompleteGraph "a" 1, .null),
     (corridorArgs cycleGraph "a" 18446744073709551615, .null)]⟩,
  -- The only edge leaves a, so b has no outgoing transitions.
  ⟨"Core.WorkflowGraph", "outTransitions", ``NokoSpec.Core.WorkflowGraph.outTransitions, outHandler,
    [(args "a", toJson [trans]), (args "b", toJson ([] : List Json))]⟩,
  -- A sole unlabeled local edge resolves to b; a sink has no next step.
  ⟨"Core.WorkflowGraph", "nextUnconditionalLocal", ``NokoSpec.Core.WorkflowGraph.nextUnconditionalLocal, nextHandler,
    [(args "a", toJson "b"), (args "b", .null)]⟩,
  -- The bound is the number of steps and does not depend on the current step.
  ⟨"Core.WorkflowGraph", "acyclicRemainingStepBound", ``NokoSpec.Core.WorkflowGraph.acyclicRemainingStepBound, boundHandler,
    [(Json.mkObj [("g", graph), ("_s", toJson "a")], toJson "2"),
     (Json.mkObj [("g", Json.mkObj [("steps", toJson ([] : List String)), ("transitions", toJson ([] : List Json)), ("inheritance", toJson ([] : List Json))]), ("_s", toJson "")], toJson "0")]⟩,
  ⟨"Core.WorkflowGraph", "isUnconditionalLabel", ``NokoSpec.Core.WorkflowGraph.isUnconditionalLabel, handler,
    [(Json.mkObj [("a", toJson "always")], toJson true),
     (Json.mkObj [("a", toJson "sometimes")], toJson false),
     (Json.mkObj [("a", .null)], toJson true),
     (Json.mkObj [("a", toJson "true")], toJson true)]⟩]
end Oracle.Groups.Core.WorkflowGraph
