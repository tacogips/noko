import Oracle.Entry

namespace Oracle.Groups.Core
open Lean Oracle NokoSpec.Core

def stepExecStateCodec : Codec.ObjectCodec RunnerCore.StepExecState := Codec.struct
  [⟨"hasPendingRoute", fun x => toJson x.hasPendingRoute⟩,
   ⟨"hasAcceptedOutput", fun x => toJson x.hasAcceptedOutput⟩,
   ⟨"adapterDispatches", fun x => Codec.encodeU64 x.adapterDispatches⟩]
  (fun j => do
    return ⟨← j.getObjValAs? Bool "hasPendingRoute", ← j.getObjValAs? Bool "hasAcceptedOutput",
      ← Codec.u64 (← j.getObjVal? "adapterDispatches")⟩)

instance : OracleEncode RunnerCore.StepExecState := ⟨stepExecStateCodec.encode⟩
instance : OracleDecode RunnerCore.StepExecState := ⟨stepExecStateCodec.decode⟩

def wavePinCodec : Codec.ObjectCodec NestedFanout.WavePin := Codec.struct
  [⟨"fenced", fun x => toJson x.fenced⟩, ⟨"pinned", fun x => toJson x.pinned⟩]
  (fun j => do return ⟨← j.getObjValAs? Bool "fenced", ← j.getObjValAs? Bool "pinned"⟩)

instance : OracleEncode NestedFanout.WavePin := ⟨wavePinCodec.encode⟩
instance : OracleDecode NestedFanout.WavePin := ⟨wavePinCodec.decode⟩
end Oracle.Groups.Core
