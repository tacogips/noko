import Oracle.Codec.Combinators
import Oracle.Codec.Instances
import NokoSpec.Plugins.SocialWebApple.XDigest

namespace Oracle.Groups.PluginsSWA.XDigest
open Lean Oracle

def stringsCodec : Codec.ObjectCodec (List String) where
  encode := toJson
  decode := fromJson?

def topicsCodec : Codec.ObjectCodec (List (List String)) where
  encode := toJson
  decode := fromJson?
end Oracle.Groups.PluginsSWA.XDigest
