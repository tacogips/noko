import Oracle.Codec.Instances
import NokoSpec.Plugins.Storage.S3Protocol

namespace Oracle.Groups.PluginsStorage.S3Protocol
open Lean NokoSpec.Plugins.Storage.S3Protocol

def encodeOperation : Option Operation → Json
  | none => .null
  | some op => Json.mkObj [("kind", toJson (match op with
    | .listBuckets => "listBuckets" | .headBucket => "headBucket"
    | .listObjectsV2 => "listObjectsV2" | .headObject => "headObject"
    | .getObject => "getObject" | .putObject => "putObject"
    | .deleteObject => "deleteObject")), ("fields", Json.mkObj [])]
end Oracle.Groups.PluginsStorage.S3Protocol
