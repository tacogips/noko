import Oracle.Codec
import NokoSpec.Agents.TypeSafeDecision

namespace Oracle.Groups.AgentsProtocol.TypeSafeDecision
open Lean Oracle NokoSpec.Agents.TypeSafeDecision

def primitiveCodec : Codec.ObjectCodec Primitive := Codec.variant
  (fun v => match v with
    | .choice => ("choice", Json.mkObj []) | .score => ("score", Json.mkObj [])
    | .noul => ("noul", Json.mkObj []) | .box => ("box", Json.mkObj []))
  [⟨"choice", [], fun _ => pure .choice⟩, ⟨"score", [], fun _ => pure .score⟩,
   ⟨"noul", [], fun _ => pure .noul⟩, ⟨"box", [], fun _ => pure .box⟩]

def decodeTypedId (j : Json) : Except String TypedId := do
  let xs ← j.getArr?
  if xs.size != 2 then throw "expected typed ID pair"
  return (← fromJson? xs[0]!, ← primitiveCodec.decode xs[1]!)

def encodeTypedId (v : TypedId) : Json := toJson [toJson v.1, primitiveCodec.encode v.2]
end Oracle.Groups.AgentsProtocol.TypeSafeDecision
