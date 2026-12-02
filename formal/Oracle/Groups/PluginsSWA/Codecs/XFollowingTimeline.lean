import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.XFollowingTimeline
namespace Oracle.Groups.PluginsSWA.XFollowingTimeline
open Lean Oracle Oracle.Codec NokoSpec.Plugins.SocialWebApple.XFollowingTimeline
def requestCodec : ObjectCodec Request := variant
  (fun x => match x with | .accountMe => ("accountMe", Json.mkObj []) | .following a => ("following", Json.mkObj [("account", toJson a)]) | .tweets u => ("tweets", Json.mkObj [("user", toJson u)]))
  [⟨"accountMe", [], fun _ => pure .accountMe⟩, ⟨"following", ["account"], fun j => do return .following (← j.getObjValAs? String "account")⟩, ⟨"tweets", ["user"], fun j => do return .tweets (← j.getObjValAs? String "user")⟩]
end Oracle.Groups.PluginsSWA.XFollowingTimeline
