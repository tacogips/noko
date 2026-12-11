import Oracle.Groups.ServicesPlatform.Codecs.PluginSystem
import NokoSpec.Services.PluginGraphqlAdmission

namespace Oracle.Groups.ServicesPlatform.PluginGraphqlAdmission
open Lean Oracle NokoSpec.Services.PluginGraphqlAdmission

def rootCodec : Codec.ObjectCodec RootKind := Codec.variant
  (fun x => (match x with | .query => "query" | .mutation => "mutation" | .subscription => "subscription", Json.mkObj []))
  [⟨"query", [], fun _ => pure .query⟩, ⟨"mutation", [], fun _ => pure .mutation⟩,
   ⟨"subscription", [], fun _ => pure .subscription⟩]
def fieldCodec : Codec.ObjectCodec Field := Codec.struct
  [⟨"kind", fun x => rootCodec.encode x.kind⟩, ⟨"name", fun x => toJson x.name⟩,
   ⟨"target", fun x => Codec.encodeOptional toJson x.target⟩]
  (fun j => do return ⟨← rootCodec.decode (← j.getObjVal? "kind"), ← j.getObjValAs? String "name",
    ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "target")⟩)
end Oracle.Groups.ServicesPlatform.PluginGraphqlAdmission
