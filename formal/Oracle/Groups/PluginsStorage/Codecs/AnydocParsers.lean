import Oracle.Codec.Instances
import NokoSpec.Plugins.Storage.AnydocParsers

namespace Oracle.Groups.PluginsStorage.AnydocParsers
open Lean Oracle

def encodeInflate : Except String (List UInt8) → Json
  | .ok bytes => Json.mkObj [("ok", OracleEncode.encode bytes)]
  | .error e => Json.mkObj [("error", toJson e)]
end Oracle.Groups.PluginsStorage.AnydocParsers
