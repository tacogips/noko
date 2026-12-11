import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.XLookupCollection
namespace Oracle.Groups.PluginsSWA.XLookupCollection
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.XLookupCollection
def ownerCodec : ObjectCodec OwnerCheck := variant
  (fun x => (match x with | .verified => "verified" | .mismatch => "mismatch" | .unavailable => "unavailable", Json.mkObj []))
  [⟨"verified", [], fun _ => pure .verified⟩, ⟨"mismatch", [], fun _ => pure .mismatch⟩, ⟨"unavailable", [], fun _ => pure .unavailable⟩]
def callCodec : ObjectCodec ProviderCall := variant
  (fun x => match x with | .accountMe => ("accountMe", Json.mkObj []) | .posts ids => ("posts", Json.mkObj [("ids", toJson ids)]))
  [⟨"accountMe", [], fun _ => pure .accountMe⟩, ⟨"posts", ["ids"], fun j => do return .posts (← j.getObjValAs? (List String) "ids")⟩]
end Oracle.Groups.PluginsSWA.XLookupCollection
