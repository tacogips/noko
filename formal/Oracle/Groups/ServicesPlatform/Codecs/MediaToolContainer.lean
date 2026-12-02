import Oracle.Groups.ServicesPlatform.Codecs.ContainerSelection
import NokoSpec.Services.MediaToolContainer
namespace Oracle.Groups.ServicesPlatform.MediaToolContainer
open Lean Oracle NokoSpec.Services.MediaToolContainer
open Oracle.Groups.ServicesPlatform.ContainerSelection (runtimeCodec)
def hostCodec : Codec.ObjectCodec HostOs := Codec.variant
  (fun x => (match x with | .linux => "linux" | .macos => "macos", Json.mkObj []))
  [⟨"linux", [], fun _ => pure .linux⟩, ⟨"macos", [], fun _ => pure .macos⟩]
def imageCodec : Codec.ObjectCodec ImageRef := Codec.struct
  [⟨"imageId", fun x => toJson x.imageId⟩, ⟨"tagged", fun x => toJson x.tagged⟩]
  (fun j => do return ⟨← j.getObjValAs? String "imageId", ← j.getObjValAs? Bool "tagged"⟩)
def mountCodec : Codec.ObjectCodec InputMount := Codec.struct
  [⟨"hostSource", fun x => toJson x.hostSource⟩, ⟨"guestDest", fun x => toJson x.guestDest⟩]
  (fun j => do return ⟨← j.getObjValAs? String "hostSource", ← j.getObjValAs? String "guestDest"⟩)
def profileCodec : Codec.ObjectCodec ToolProfile := Codec.struct
  [⟨"runtime", fun x => runtimeCodec.encode x.runtime⟩, ⟨"runner", fun x => toJson x.runner⟩,
   ⟨"image", fun x => imageCodec.encode x.image⟩, ⟨"runnerTrusted", fun x => toJson x.runnerTrusted⟩,
   ⟨"program", fun x => toJson x.program⟩, ⟨"inputMounts", fun x => Codec.encodeList mountCodec.encode x.inputMounts⟩]
  (fun j => do return ⟨← runtimeCodec.decode (← j.getObjVal? "runtime"), ← j.getObjValAs? String "runner", ← imageCodec.decode (← j.getObjVal? "image"),
    ← j.getObjValAs? Bool "runnerTrusted", ← j.getObjValAs? String "program", ← Codec.list mountCodec.decode (← j.getObjVal? "inputMounts")⟩)
def observationCodec : Codec.ObjectCodec Observation := Codec.struct
  [⟨"inspectedId", fun x => toJson x.inspectedId⟩, ⟨"probe", fun x => toJson x.probe⟩,
   ⟨"engineLimits", fun x => toJson x.engineLimits⟩, ⟨"appleAdmitted", fun x => toJson x.appleAdmitted⟩]
  (fun j => do return ⟨← j.getObjValAs? String "inspectedId", ← j.getObjValAs? Bool "probe", ← j.getObjValAs? Bool "engineLimits", ← j.getObjValAs? Bool "appleAdmitted"⟩)
def keyCodec : Codec.ObjectCodec AdmissionKey := Codec.struct
  [⟨"runtime", fun x => runtimeCodec.encode x.runtime⟩, ⟨"runner", fun x => toJson x.runner⟩, ⟨"digest", fun x => toJson x.digest⟩]
  (fun j => do return ⟨← runtimeCodec.decode (← j.getObjVal? "runtime"), ← j.getObjValAs? String "runner", ← j.getObjValAs? String "digest"⟩)
def networkCodec : Codec.ObjectCodec Network := Codec.variant
  (fun x => (match x with | .none => "none" | .bridge => "bridge", Json.mkObj []))
  [⟨"none", [], fun _ => pure .none⟩, ⟨"bridge", [], fun _ => pure .bridge⟩]
def accessCodec : Codec.ObjectCodec Access := Codec.variant
  (fun x => (match x with | .readOnly => "readOnly" | .readWrite => "readWrite", Json.mkObj []))
  [⟨"readOnly", [], fun _ => pure .readOnly⟩, ⟨"readWrite", [], fun _ => pure .readWrite⟩]
def admittedCodec : Codec.ObjectCodec Admitted := Codec.struct
  [⟨"key", fun x => keyCodec.encode x.key⟩, ⟨"network", fun x => networkCodec.encode x.network⟩,
   ⟨"rootfs", fun x => accessCodec.encode x.rootfs⟩, ⟨"inputs", fun x => accessCodec.encode x.inputs⟩]
  (fun j => do return ⟨← keyCodec.decode (← j.getObjVal? "key"), ← networkCodec.decode (← j.getObjVal? "network"),
    ← accessCodec.decode (← j.getObjVal? "rootfs"), ← accessCodec.decode (← j.getObjVal? "inputs" )⟩)
def cacheItemCodec : Codec.ObjectCodec (AdmissionKey × Admitted) :=
  { encode := fun x => toJson [keyCodec.encode x.1, admittedCodec.encode x.2],
    decode := fun j => do
      let a ← j.getArr?
      if a.size != 2 then throw "expected pair"
      return (← keyCodec.decode a[0]!, ← admittedCodec.decode a[1]!) }
end Oracle.Groups.ServicesPlatform.MediaToolContainer
