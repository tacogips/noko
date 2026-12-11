import Oracle.Entry
namespace Oracle.Groups.ServicesAdmission.ServingAdmission
open Lean Oracle NokoSpec.Services.ServingAdmission

def leaseCodec : Codec.ObjectCodec Lease := Codec.struct
  [{name := "requestId", encode := fun x => toJson x.requestId}, {name := "deadline", encode := fun x => Codec.encodeU64 x.deadline}]
  (fun j => do return ⟨← j.getObjValAs? String "requestId", ← Codec.u64 (← j.getObjVal? "deadline")⟩)
def generationCodec : Codec.ObjectCodec Generation := Codec.struct
  [{name := "id", encode := fun x => Codec.encodeU64 x.id}, {name := "lease", encode := fun x => Codec.encodeOptional leaseCodec.encode x.lease}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "id"), ← Codec.optional leaseCodec.decode (← j.getObjVal? "lease")⟩)
def controllerCodec : Codec.ObjectCodec Controller := Codec.struct
  [{name := "next", encode := fun x => Codec.encodeU64 x.next}, {name := "current", encode := fun x => Codec.encodeOptional generationCodec.encode x.current}]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "next"), ← Codec.optional generationCodec.decode (← j.getObjVal? "current")⟩)
end Oracle.Groups.ServicesAdmission.ServingAdmission
