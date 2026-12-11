import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.XLookupCollection
namespace Oracle.Groups.PluginsSWA.XLookupCollection
open Lean Oracle NokoSpec.Plugins.SocialWebApple.XLookupCollection
private def obj := Json.mkObj
private def variant (kind : String) (fields : Json := obj []) := obj [("kind", toJson kind), ("fields", fields)]
private def dispatchHandler (j : Json) : Except String Json := do
  Codec.object ["admitted", "requested", "owner", "canLookup"] j
  let a ← j.getObjValAs? Bool "admitted"
  let ids ← j.getObjValAs? (List String) "requested"
  let owner ← ownerCodec.decode (← j.getObjVal? "owner")
  let ready ← j.getObjValAs? Bool "canLookup"
  return toJson ((dispatches a ids owner ready).map callCodec.encode)
private def idsHandler (pending : Bool) (j : Json) : Except String Json := do
  Codec.object ["ids", "limit", "accepted"] j
  let ids ← j.getObjValAs? (List String) "ids"
  let limit ← Codec.u64 (← j.getObjVal? "limit")
  let accepted ← j.getObjValAs? (List String) "accepted"
  return toJson (if pending then pendingIds ids limit accepted else returnedIds ids limit accepted)
private def args (limit : String) (accepted : List String) := obj [("ids", toJson (["a", "b"] : List String)), ("limit", toJson limit), ("accepted", toJson accepted)]
-- Verified owners permit the account and posts calls; an empty request permits neither.
-- With limit one only a can return; without accepted IDs both remain pending.
def entries : List OracleEntry := [
  ⟨"Plugins.SocialWebApple.XLookupCollection", "dispatches", ``NokoSpec.Plugins.SocialWebApple.XLookupCollection.dispatches, dispatchHandler, [(obj [("admitted", toJson true), ("requested", toJson (["a"] : List String)), ("owner", variant "verified"), ("canLookup", toJson true)], toJson [variant "accountMe", variant "posts" (obj [("ids", toJson (["a"] : List String))])]), (obj [("admitted", toJson true), ("requested", toJson ([] : List String)), ("owner", variant "verified"), ("canLookup", toJson true)], toJson ([] : List Json))]⟩,
  ⟨"Plugins.SocialWebApple.XLookupCollection", "returnedIds", ``NokoSpec.Plugins.SocialWebApple.XLookupCollection.returnedIds, idsHandler false, [(args "1" ["a", "b"], toJson (["a"] : List String)), (args "0" ["a"], toJson ([] : List String))]⟩,
  ⟨"Plugins.SocialWebApple.XLookupCollection", "pendingIds", ``NokoSpec.Plugins.SocialWebApple.XLookupCollection.pendingIds, idsHandler true, [(args "1" ["a", "b"], toJson (["b"] : List String)), (args "1" [], toJson (["a", "b"] : List String))]⟩]
end Oracle.Groups.PluginsSWA.XLookupCollection
