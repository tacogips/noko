import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.XFollowingTimeline
namespace Oracle.Groups.PluginsSWA.XFollowingTimeline
open Lean Oracle NokoSpec.Plugins.SocialWebApple.XFollowingTimeline
private def obj := Json.mkObj
private def variant (kind : String) (fields : Json := obj []) := obj [("kind", toJson kind), ("fields", fields)]
private def plannedHandler (j : Json) : Except String Json := do
  Codec.object ["account", "users", "maxUsers"] j
  let a ← j.getObjValAs? String "account"
  let users ← j.getObjValAs? (List String) "users"
  let n ← Codec.u64 (← j.getObjVal? "maxUsers")
  return toJson ((plannedRequests a users n).map requestCodec.encode)
private def pageHandler (j : Json) : Except String Json := do
  Codec.object ["rows", "completed", "maxResults"] j
  let rows ← j.getObjValAs? (List String) "rows"
  let completed ← j.getObjValAs? Bool "completed"
  let n ← Codec.u64 (← j.getObjVal? "maxResults")
  return toJson (finalPage rows completed n)
private def authorHandler (j : Json) : Except String Json := do
  Codec.object ["authorId", "primary", "cached"] j
  let id ← j.getObjValAs? String "authorId"
  let primary : Option String ← fromJson? (← j.getObjVal? "primary")
  let cached : Option String ← fromJson? (← j.getObjVal? "cached")
  return toJson (resolveAuthor id primary cached)
private def deltaHandler (j : Json) : Except String Json := do
  Codec.object ["retainedAuthors", "primaryAuthors", "completed"] j
  let retained ← j.getObjValAs? (List String) "retainedAuthors"
  let primary ← j.getObjValAs? (List String) "primaryAuthors"
  let completed ← j.getObjValAs? Bool "completed"
  return toJson (authorDelta retained primary completed)
private def plannedArgs (n : String) := obj [("account", toJson "7"), ("users", toJson (["a", "b"] : List String)), ("maxUsers", toJson n)]
private def pageArgs (completed : Bool) := obj [("rows", toJson (["a", "b"] : List String)), ("completed", toJson completed), ("maxResults", toJson "1")]
private def authorArgs (cached : Option String) := obj [("authorId", toJson "a"), ("primary", toJson (none : Option String)), ("cached", toJson cached)]
private def deltaArgs (completed : Bool) := obj [("retainedAuthors", toJson (["a"] : List String)), ("primaryAuthors", toJson (["a", "b"] : List String)), ("completed", toJson completed)]
-- The account and following calls always precede up to maxUsers tweet calls.
-- Incomplete aggregates publish neither pages nor author deltas; cached authors must match.
def entries : List OracleEntry := [
  ⟨"Plugins.SocialWebApple.XFollowingTimeline", "plannedRequests", ``NokoSpec.Plugins.SocialWebApple.XFollowingTimeline.plannedRequests, plannedHandler, [(plannedArgs "1", toJson [variant "accountMe", variant "following" (obj [("account", toJson "7")]), variant "tweets" (obj [("user", toJson "a")])]), (plannedArgs "0", toJson [variant "accountMe", variant "following" (obj [("account", toJson "7")])])]⟩,
  ⟨"Plugins.SocialWebApple.XFollowingTimeline", "finalPage", ``NokoSpec.Plugins.SocialWebApple.XFollowingTimeline.finalPage, pageHandler, [(pageArgs true, toJson (some (["a"] : List String))), (pageArgs false, toJson (none : Option (List String)))]⟩,
  ⟨"Plugins.SocialWebApple.XFollowingTimeline", "resolveAuthor", ``NokoSpec.Plugins.SocialWebApple.XFollowingTimeline.resolveAuthor, authorHandler, [(authorArgs (some "a"), toJson (some "a")), (authorArgs (some "b"), toJson (none : Option String))]⟩,
  ⟨"Plugins.SocialWebApple.XFollowingTimeline", "authorDelta", ``NokoSpec.Plugins.SocialWebApple.XFollowingTimeline.authorDelta, deltaHandler, [(deltaArgs true, toJson (["a"] : List String)), (deltaArgs false, toJson ([] : List String))]⟩]
end Oracle.Groups.PluginsSWA.XFollowingTimeline
