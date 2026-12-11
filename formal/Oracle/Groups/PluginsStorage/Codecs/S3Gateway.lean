import Oracle.Codec.Instances
import NokoSpec.Plugins.Storage.S3Gateway
import Oracle.Codec.Combinators

namespace Oracle.Groups.PluginsStorage.S3Gateway
open Lean Oracle Oracle.Codec NokoSpec.Plugins.Storage.S3Gateway

def grantCodec : ObjectCodec Grant := struct
  [⟨"principal", fun x => toJson x.principal⟩, ⟨"operation", fun x => toJson x.operation⟩,
   ⟨"bucket", fun x => toJson x.bucket⟩, ⟨"keyPrefix", fun x => OracleEncode.encode x.keyPrefix⟩]
  (fun j => do return ⟨← j.getObjValAs? String "principal", ← j.getObjValAs? String "operation",
    ← j.getObjValAs? String "bucket", ← OracleDecode.decode (← j.getObjVal? "keyPrefix")⟩)
def scopeCodec : ObjectCodec PageScope := struct
  [⟨"backend", fun x => toJson x.backend⟩, ⟨"principal", fun x => toJson x.principal⟩,
   ⟨"operation", fun x => toJson x.operation⟩, ⟨"bucket", fun x => toJson x.bucket⟩,
   ⟨"grantPrefix", fun x => toJson x.grantPrefix⟩, ⟨"requestedPrefix", fun x => toJson x.requestedPrefix⟩,
   ⟨"delimiter", fun x => toJson x.delimiter⟩]
  (fun j => do return ⟨← j.getObjValAs? String "backend", ← j.getObjValAs? String "principal",
    ← j.getObjValAs? String "operation", ← j.getObjValAs? String "bucket",
    ← j.getObjValAs? String "grantPrefix", ← j.getObjValAs? String "requestedPrefix",
    ← j.getObjValAs? String "delimiter"⟩)
def payloadCodec : ObjectCodec PayloadPolicy := variant
  (fun x => (match x with | .unsigned => "unsigned" | .sha256 => "sha256" | .streaming => "streaming" | .other => "other", Json.mkObj []))
  [⟨"unsigned", [], fun _ => pure .unsigned⟩, ⟨"sha256", [], fun _ => pure .sha256⟩,
   ⟨"streaming", [], fun _ => pure .streaming⟩, ⟨"other", [], fun _ => pure .other⟩]
end Oracle.Groups.PluginsStorage.S3Gateway
