import Oracle.Entry
import Oracle.Codec.Combinators

namespace Oracle.Groups.Runtime.RerunReview
open Lean Oracle NokoSpec.Runtime.RerunReview

def identityCodec : Codec.ObjectCodec ReviewIdentity := Codec.struct
  [⟨"owner", fun x => toJson x.owner⟩, ⟨"session", fun x => toJson x.session⟩,
   ⟨"execution", fun x => toJson x.execution⟩, ⟨"gate", fun x => toJson x.gate⟩,
   ⟨"workflowDigest", fun x => toJson x.workflowDigest⟩, ⟨"outputDigest", fun x => toJson x.outputDigest⟩]
  (fun j => do return ⟨← j.getObjValAs? String "owner", ← j.getObjValAs? String "session",
    ← j.getObjValAs? String "execution", ← j.getObjValAs? String "gate",
    ← j.getObjValAs? String "workflowDigest", ← j.getObjValAs? String "outputDigest"⟩)

def publicationCodec : Codec.ObjectCodec Publication := Codec.struct
  [⟨"identity", fun x => identityCodec.encode x.identity⟩,
   ⟨"validatedGate", fun x => toJson x.validatedGate⟩,
   ⟨"acceptedOutput", fun x => toJson x.acceptedOutput⟩, ⟨"committed", fun x => toJson x.committed⟩]
  (fun j => do return ⟨← identityCodec.decode (← j.getObjVal? "identity"),
    ← j.getObjValAs? Bool "validatedGate", ← j.getObjValAs? Bool "acceptedOutput",
    ← j.getObjValAs? Bool "committed"⟩)

def witnessCodec : Codec.ObjectCodec ReadWitness := Codec.struct
  [⟨"session", fun x => toJson x.session⟩, ⟨"owner", fun x => toJson x.owner⟩,
   ⟨"snapshotDigest", fun x => toJson x.snapshotDigest⟩]
  (fun j => do return ⟨← j.getObjValAs? String "session", ← j.getObjValAs? String "owner",
    ← j.getObjValAs? String "snapshotDigest"⟩)
end Oracle.Groups.Runtime.RerunReview
