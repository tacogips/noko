import Oracle.Groups.ServicesAdmission.Codecs.ExecutionAdmission

namespace Oracle.Groups.ServicesAdmission.ExecutionAdmission
open Lean Oracle NokoSpec.Services.ExecutionAdmission
private def obj := Json.mkObj
private def s := Json.str
private def optionalNat (j : Json) (key : String) := do Codec.optional Codec.u64 (← j.getObjVal? key)
private def canonicalHandler (j : Json) : Except String Json := do
  Codec.object ["marker", "maxSteps"] j
  return admissionCodec.encode (canonical (← markerCodec.decode (← j.getObjVal? "marker")) (← optionalNat j "maxSteps"))
private def validHandler (j : Json) : Except String Json := do
  Codec.object ["input"] j
  return toJson (validInput (← optionalNat j "input"))
private def recoverHandler (j : Json) : Except String Json := do
  Codec.object ["trusted", "maxSteps", "witnessEffective", "marker", "witness", "stored"] j
  let result := recover (← Codec.u64 (← j.getObjVal? "trusted")) (← optionalNat j "maxSteps") (← Codec.u64 (← j.getObjVal? "witnessEffective")) (← Codec.optional markerCodec.decode (← j.getObjVal? "marker")) (← Codec.optional markerCodec.decode (← j.getObjVal? "witness")) (← Codec.optional admissionCodec.decode (← j.getObjVal? "stored"))
  return Codec.encodeOptional Codec.encodeU64 result
private def limitHandler (j : Json) : Except String Json := do
  Codec.object ["explicit", "nodeCount", "recoveredLoopAllowance"] j
  return Codec.encodeU64 (totalStepLimit (← optionalNat j "explicit") (← Codec.u64 (← j.getObjVal? "nodeCount")) (← Codec.u64 (← j.getObjVal? "recoveredLoopAllowance")))
private def marker (input : Json) := obj [("input", input), ("trusted", s "5")]
private def adm (input effective : Json) := obj [("marker", marker input), ("effective", effective), ("maxSteps", .null)]
private def legacy (witness : String) := obj [("trusted", s "5"), ("maxSteps", .null), ("witnessEffective", s witness), ("marker", .null), ("witness", .null), ("stored", .null)]
def entries : List OracleEntry := [
  -- Explicit input overrides the trusted value; absent input defaults to five.
  ⟨"Services.ExecutionAdmission", "canonical", ``canonical, canonicalHandler,
    [(obj [("marker", marker (s "3")), ("maxSteps", .null)], adm (s "3") (s "3")),
     (obj [("marker", marker .null), ("maxSteps", .null)], adm .null (s "5"))]⟩,
  -- Positive input is valid; zero is outside the accepted range.
  ⟨"Services.ExecutionAdmission", "validInput", ``validInput, validHandler,
    [(obj [("input", s "1")], toJson true), (obj [("input", s "0")], toJson false)]⟩,
  -- Legacy records require the witness to equal the trusted value.
  ⟨"Services.ExecutionAdmission", "recover", ``recover, recoverHandler,
    [(legacy "5", s "5"), (legacy "6", .null)]⟩,
  -- An explicit limit wins; otherwise the node and loop allowances are added.
  ⟨"Services.ExecutionAdmission", "totalStepLimit", ``totalStepLimit, limitHandler,
    [(obj [("explicit", s "4"), ("nodeCount", s "2"), ("recoveredLoopAllowance", s "3")], s "4"),
     (obj [("explicit", .null), ("nodeCount", s "0"), ("recoveredLoopAllowance", s "3")], s "3")]⟩]
end Oracle.Groups.ServicesAdmission.ExecutionAdmission
