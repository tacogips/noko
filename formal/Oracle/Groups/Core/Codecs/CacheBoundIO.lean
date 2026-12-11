import Oracle.Entry
import NokoSpec.Core.CacheBoundIO
namespace Oracle.Groups.Core.CacheBoundIO.Codecs
open Lean Oracle NokoSpec.Core.CacheBoundIO

def identity : Codec.ObjectCodec Identity := Codec.struct
  [⟨"device", fun x => Codec.encodeU64 x.device⟩, ⟨"inode", fun x => Codec.encodeU64 x.inode⟩]
  (fun j => do return ⟨← Codec.u64 (← j.getObjVal? "device"), ← Codec.u64 (← j.getObjVal? "inode")⟩)
def lease : Codec.ObjectCodec LeaseState := Codec.variant
  (fun x => (match x with | .reserved => "reserved" | .connected => "connected" | .closed => "closed" | .released => "released", Json.mkObj []))
  [⟨"reserved", [], fun _ => pure .reserved⟩, ⟨"connected", [], fun _ => pure .connected⟩, ⟨"closed", [], fun _ => pure .closed⟩, ⟨"released", [], fun _ => pure .released⟩]
def stage : Codec.ObjectCodec SeedStage := Codec.variant
  (fun x => (match x with | .absent => "absent" | .uncommitted => "uncommitted" | .committed => "committed", Json.mkObj []))
  [⟨"absent", [], fun _ => pure .absent⟩, ⟨"uncommitted", [], fun _ => pure .uncommitted⟩, ⟨"committed", [], fun _ => pure .committed⟩]
def destination : Codec.ObjectCodec SeedDestination := Codec.variant
  (fun x => (match x with | .absent => "absent" | .foreign => "foreign" | .published => "published", Json.mkObj []))
  [⟨"absent", [], fun _ => pure .absent⟩, ⟨"foreign", [], fun _ => pure .foreign⟩, ⟨"published", [], fun _ => pure .published⟩]
def publication : Codec.ObjectCodec SeedPublication := Codec.struct
  [⟨"stage", fun x => stage.encode x.stage⟩, ⟨"destination", fun x => destination.encode x.destination⟩]
  (fun j => do return ⟨← stage.decode (← j.getObjVal? "stage"), ← destination.decode (← j.getObjVal? "destination")⟩)
end Oracle.Groups.Core.CacheBoundIO.Codecs
