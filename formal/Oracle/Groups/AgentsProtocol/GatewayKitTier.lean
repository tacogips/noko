import Oracle.Groups.AgentsProtocol.Codecs.GatewayKitTier
namespace Oracle.Groups.AgentsProtocol.GatewayKitTier
open Lean Oracle NokoSpec.Protocol.GatewayKitTier
private def obj := Json.mkObj
private def tag (s : String) := obj [("kind", toJson s), ("fields", obj [])]
private def forbidden (j : Json) : Except String Json := do
  Codec.object ["x"] j
  return toJson (tierForbidden (← tierCodec.decode (← j.getObjVal? "x")))
private def schema (j : Json) : Except String Json := do
  Codec.object ["cfg"] j
  return Codec.encodeList encodeKey (printedSchema (← decodeConfig (← j.getObjVal? "cfg")))
private def catalog (xs : List Json) := obj [("operations", toJson xs), ("isReadOnly", toJson true)]
private def config (full authorized : List Json) := obj [("fullCatalog", catalog full), ("authorizedCatalog", catalog authorized), ("resolvers", toJson ([] : List Json))]
private def query := toJson [tag "query", toJson "status"]

def entries : List OracleEntry := [
  -- Reader forbids write and admin; admin forbids no crate.
  ⟨"Protocol.GatewayKitTier", "tierForbidden", ``tierForbidden, forbidden,
    [(obj [("x", tag "reader")], toJson (["write", "admin"] : List String)), (obj [("x", tag "admin")], toJson ([] : List String))]⟩,
  -- The printed schema contains exactly the authorized operations, even if the full catalog has more.
  ⟨"Protocol.GatewayKitTier", "printedSchema", ``printedSchema, schema,
    [(obj [("cfg", config [query] [query])], toJson [query]), (obj [("cfg", config [query] [])], toJson ([] : List Json))]⟩]
end Oracle.Groups.AgentsProtocol.GatewayKitTier
