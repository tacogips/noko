import Oracle.Entry

namespace Oracle.Groups.ServicesAdmission.ExecutionAdmission
open Lean Oracle NokoSpec.Services.ExecutionAdmission

def markerCodec : Codec.ObjectCodec OverrideMarker := Codec.struct
  [{name := "input", encode := fun x => Codec.encodeOptional Codec.encodeU64 x.input},
   {name := "trusted", encode := fun x => Codec.encodeU64 x.trusted}]
  (fun j => do return ⟨← Codec.optional Codec.u64 (← j.getObjVal? "input"), ← Codec.u64 (← j.getObjVal? "trusted")⟩)

def admissionCodec : Codec.ObjectCodec Admission := Codec.struct
  [{name := "marker", encode := fun x => markerCodec.encode x.marker},
   {name := "effective", encode := fun x => Codec.encodeU64 x.effective},
   {name := "maxSteps", encode := fun x => Codec.encodeOptional Codec.encodeU64 x.maxSteps}]
  (fun j => do return ⟨← markerCodec.decode (← j.getObjVal? "marker"), ← Codec.u64 (← j.getObjVal? "effective"), ← Codec.optional Codec.u64 (← j.getObjVal? "maxSteps")⟩)
end Oracle.Groups.ServicesAdmission.ExecutionAdmission
