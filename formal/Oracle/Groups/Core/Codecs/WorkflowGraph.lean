import Oracle.Entry
namespace Oracle.Groups.Core.WorkflowGraph
open Lean Oracle NokoSpec.Core.WorkflowGraph

def decodeLabel (j : Json) : Except String (Option String) := Codec.optional (fromJson? (α := String)) j

def targetCodec : Codec.ObjectCodec TransitionTarget := Codec.variant
  (fun t => match t with
    | .localStep s => ("localStep", Json.mkObj [("step", toJson s)])
    | .crossWorkflow w s => ("crossWorkflow", Json.mkObj [("workflow", toJson w), ("step", toJson s)])
    | .dynamicWorkflow n => ("dynamicWorkflow", Json.mkObj [("name", toJson n)])
    | .fanout ss => ("fanout", Json.mkObj [("steps", toJson ss)]))
  [⟨"localStep", ["step"], fun j => do return .localStep (← j.getObjValAs? String "step")⟩,
   ⟨"crossWorkflow", ["workflow", "step"], fun j => do return .crossWorkflow (← j.getObjValAs? String "workflow") (← j.getObjValAs? String "step")⟩,
   ⟨"dynamicWorkflow", ["name"], fun j => do return .dynamicWorkflow (← j.getObjValAs? String "name")⟩,
   ⟨"fanout", ["steps"], fun j => do return .fanout (← j.getObjValAs? (List String) "steps")⟩]
def transitionCodec : Codec.ObjectCodec Transition := Codec.struct
  [⟨"label", fun t => toJson t.label⟩, ⟨"target", fun t => targetCodec.encode t.target⟩]
  (fun j => do return ⟨← decodeLabel (← j.getObjVal? "label"), ← targetCodec.decode (← j.getObjVal? "target")⟩)
def decodePair (decode : Json → Except String α) (j : Json) : Except String (String × α) := do
  let a ← j.getArr?
  if a.size != 2 then throw "expected pair"
  return (← fromJson? a[0]!, ← decode a[1]!)
def graphCodec : Codec.ObjectCodec WorkflowGraph := Codec.struct
  [⟨"steps", fun g => toJson g.steps⟩,
   ⟨"transitions", fun g => toJson (g.transitions.map fun (s,t) => toJson [toJson s, transitionCodec.encode t])⟩,
   ⟨"inheritance", fun g => toJson (g.inheritance.map fun (a,b) => toJson [a,b])⟩]
  (fun j => do return ⟨← j.getObjValAs? (List String) "steps",
    ← Codec.list (decodePair transitionCodec.decode) (← j.getObjVal? "transitions"),
    ← Codec.list (decodePair (fromJson? (α := String))) (← j.getObjVal? "inheritance")⟩)
end Oracle.Groups.Core.WorkflowGraph
