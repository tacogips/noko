import Oracle.Entry
namespace Oracle.Groups.AgentsProtocol.GatewayKitTier
open Lean Oracle NokoSpec.Protocol.GatewayKitTier

def tierCodec : Codec.ObjectCodec Tier := Codec.variant
  (fun x => match x with | .reader => ("reader", Json.mkObj []) | .writer => ("writer", Json.mkObj []) | .admin => ("admin", Json.mkObj []))
  [⟨"reader", [], fun _ => pure .reader⟩, ⟨"writer", [], fun _ => pure .writer⟩, ⟨"admin", [], fun _ => pure .admin⟩]
def opCodec : Codec.ObjectCodec OpKind := Codec.variant
  (fun x => match x with | .query => ("query", Json.mkObj []) | .mutation => ("mutation", Json.mkObj []) | .command => ("command", Json.mkObj []))
  [⟨"query", [], fun _ => pure .query⟩, ⟨"mutation", [], fun _ => pure .mutation⟩, ⟨"command", [], fun _ => pure .command⟩]
def decodeKey (j : Json) : Except String OpKey := do
  let a ← j.getArr?
  if a.size != 2 then throw "expected operation pair"
  return (← opCodec.decode a[0]!, ← fromJson? a[1]!)
def encodeKey (x : OpKey) : Json := toJson [opCodec.encode x.1, toJson x.2]
def decodeCatalog (j : Json) : Except String Catalog := do
  Codec.object ["operations", "isReadOnly"] j
  return ⟨← Codec.list decodeKey (← j.getObjVal? "operations"), ← j.getObjValAs? Bool "isReadOnly"⟩
def decodeConfig (j : Json) : Except String RuntimeConfig := do
  Codec.object ["fullCatalog", "authorizedCatalog", "resolvers"] j
  return ⟨← decodeCatalog (← j.getObjVal? "fullCatalog"), ← decodeCatalog (← j.getObjVal? "authorizedCatalog"), ← Codec.list decodeKey (← j.getObjVal? "resolvers")⟩
end Oracle.Groups.AgentsProtocol.GatewayKitTier
