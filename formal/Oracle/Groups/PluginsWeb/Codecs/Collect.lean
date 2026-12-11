import Oracle.Codec.Combinators
import Oracle.Groups.PluginsSWA.Codecs.WebPublicIpGuard
import NokoSpec.Plugins.Web.Collect

namespace Oracle.Groups.PluginsWeb.Collect
open Lean Oracle Oracle.Codec NokoSpec.Plugins.Web.Collect

def cliCommandCodec : ObjectCodec CliCommand := variant
  (fun x => match x with
    | .help => ("help", Json.mkObj [])
    | .version => ("version", Json.mkObj [])
    | .unsupported => ("unsupported", Json.mkObj []))
  [⟨"help", [], fun _ => pure .help⟩,
   ⟨"version", [], fun _ => pure .version⟩,
   ⟨"unsupported", [], fun _ => pure .unsupported⟩]
instance : OracleEncode CliCommand := ⟨cliCommandCodec.encode⟩
end Oracle.Groups.PluginsWeb.Collect
