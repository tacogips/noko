import Lean

namespace Oracle.Codec
open Lean

/-- A field's name and projection; decoding is supplied by the structure constructor. -/
structure StructField (α : Type) where
  name : String
  encode : α → Json

/-- A codec built from exact object keys and a constructor that reads those keys. -/
structure ObjectCodec (α : Type) where
  encode : α → Json
  decode : Json → Except String α

private def exactKeys (keys : List String) (j : Json) : Except String Unit := do
  let actual := (← j.getObj?).toList.map Prod.fst
  if keys.eraseDups.length != keys.length || actual.length != keys.length ||
      actual.any (fun k => !keys.contains k) then
    throw "unexpected or missing object field"

/-- Define a structure codec with an exact field set. -/
def struct (fields : List (StructField α)) (construct : Json → Except String α) : ObjectCodec α where
  encode x := Json.mkObj (fields.map fun f => (f.name, f.encode x))
  decode j := do
    exactKeys (fields.map StructField.name) j
    construct j

/-- Each constructor has its own exact field set and decoder. -/
structure VariantCase (α : Type) where
  kind : String
  keys : List String
  decode : Json → Except String α

/-- Encode variants as {kind, fields}; reject unknown kinds and non-exact objects. -/
def variant (encodeCase : α → String × Json) (cases : List (VariantCase α)) : ObjectCodec α where
  encode x :=
    let (kind, fields) := encodeCase x
    Json.mkObj [("kind", toJson kind), ("fields", fields)]
  decode j := do
    exactKeys ["kind", "fields"] j
    let kind : String ← j.getObjValAs? String "kind"
    let fields ← j.getObjVal? "fields"
    match cases.filter (fun c => c.kind == kind) with
    | [c] => do
      exactKeys c.keys fields
      c.decode fields
    | _ => throw "unknown or ambiguous variant kind"

end Oracle.Codec
