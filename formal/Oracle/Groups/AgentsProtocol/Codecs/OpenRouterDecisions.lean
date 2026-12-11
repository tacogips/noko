import Oracle.Codec
import NokoSpec.Agents.OpenRouterDecisions

namespace Oracle.Groups.AgentsProtocol.OpenRouterDecisions
open Lean Oracle NokoSpec.Agents.OpenRouterDecisions

def decodeStatus (j : Json) : Except String Nat := Codec.u64 j

def familyCodec : Codec.ObjectCodec Family := Codec.variant
  (fun f => match f with
    | .perplexity => ("perplexity", Json.mkObj [])
    | .typeSafeJev => ("typeSafeJev", Json.mkObj [])
    | .other => ("other", Json.mkObj []))
  [⟨"perplexity", [], fun _ => pure .perplexity⟩,
   ⟨"typeSafeJev", [], fun _ => pure .typeSafeJev⟩,
   ⟨"other", [], fun _ => pure .other⟩]

def questionCodec : Codec.ObjectCodec Question := Codec.variant
  (fun q => match q with
    | .noul instructions criteria => ("noul", Json.mkObj [("instructions", toJson instructions), ("criteria", toJson criteria)])
    | .box => ("box", Json.mkObj [])
    | .choice xs => ("choice", Json.mkObj [("criteria", toJson xs)])
    | .score xs => ("score", Json.mkObj [("criteria", toJson xs)]))
  [⟨"noul", ["instructions", "criteria"], fun j => return .noul (← j.getObjValAs? Bool "instructions") (← j.getObjValAs? Bool "criteria")⟩, ⟨"box", [], fun _ => pure .box⟩,
   ⟨"choice", ["criteria"], fun j => return .choice (← j.getObjValAs? (List String) "criteria")⟩,
   ⟨"score", ["criteria"], fun j => return .score (← j.getObjValAs? (List String) "criteria")⟩]

def encodeProbability (p : String × Int) : Json := toJson [toJson p.1, Codec.encodeI64 p.2]

def decodeProbability (j : Json) : Except String (String × Int) := do
  let xs ← j.getArr?
  if xs.size != 2 then throw "expected probability pair"
  return (← fromJson? xs[0]!, ← Codec.i64 xs[1]!)

def answerCodec : Codec.ObjectCodec Answer := Codec.variant
  (fun a => match a with
    | .noul v => ("noul", Json.mkObj [("value", Codec.encodeI64 v)])
    | .score v p legend => ("score", Json.mkObj [("value", Codec.encodeI64 v), ("probabilities", (match p with | none => Json.null | some ps => Codec.encodeList encodeProbability ps)), ("legend", toJson legend)])
    | .choice s p => ("choice", Json.mkObj [("selected", toJson s), ("probabilities", (match p with | none => Json.null | some ps => Codec.encodeList encodeProbability ps))])
    | .box t b l r => ("box", Json.mkObj [("top", Codec.encodeI64 t), ("bottom", Codec.encodeI64 b), ("left", Codec.encodeI64 l), ("right", Codec.encodeI64 r)])
    | .refusal => ("refusal", Json.mkObj []))
  [⟨"noul", ["value"], fun j => return .noul (← Codec.field Codec.i64 "value" j)⟩,
   ⟨"score", ["value", "probabilities", "legend"], fun j => return .score (← Codec.field Codec.i64 "value" j) (← Codec.field (Codec.optional (Codec.list decodeProbability)) "probabilities" j) (← Codec.field (Codec.optional fromJson?) "legend" j)⟩,
   ⟨"choice", ["selected", "probabilities"], fun j => do
      let selected ← j.getObjValAs? String "selected"
      let probabilities ← Codec.field (Codec.optional (Codec.list decodeProbability)) "probabilities" j
      return Answer.choice selected probabilities⟩,
   ⟨"box", ["top", "bottom", "left", "right"], fun j => return .box (← Codec.field Codec.i64 "top" j) (← Codec.field Codec.i64 "bottom" j) (← Codec.field Codec.i64 "left" j) (← Codec.field Codec.i64 "right" j)⟩, ⟨"refusal", [], fun _ => pure .refusal⟩]

def decodePair (decode : Json → Except String α) (j : Json) : Except String (String × α) := do
  let xs ← j.getArr?
  if xs.size != 2 then throw "expected key/value pair"
  return (← fromJson? xs[0]!, ← decode xs[1]!)

def decodeNode (j : Json) : Except String Node := do
  Codec.object ["depth", "imageUrl", "reference"] j
  return ⟨← Codec.field Codec.u64 "depth" j, ← j.getObjValAs? Bool "imageUrl",
    ← Codec.field (Codec.optional fromJson?) "reference" j⟩

def decodeRequest (j : Json) : Except String Request := do
  Codec.object ["family", "questions", "nodes", "assets"] j
  return ⟨← Codec.field familyCodec.decode "family" j,
    ← Codec.field (Codec.list (decodePair questionCodec.decode)) "questions" j,
    ← Codec.field (Codec.list decodeNode) "nodes" j,
    ← j.getObjValAs? (List String) "assets"⟩
end Oracle.Groups.AgentsProtocol.OpenRouterDecisions
