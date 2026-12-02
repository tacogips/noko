import Oracle.Groups.ServicesPlatform.Codecs.PluginGraphqlAdmission

namespace Oracle.Groups.ServicesPlatform.PluginGraphqlAdmission
open Lean Oracle NokoSpec.Services.PluginGraphqlAdmission
open Oracle.Groups.ServicesPlatform.PluginSystem (invocationCodec)
private def obj := Json.mkObj
private def s := Json.str
private def field (name : String) (target : Json) := obj [("kind", obj [("kind", s "query"), ("fields", obj [])]), ("name", s name), ("target", target)]
private def ctx := obj [("pluginId", s "p"), ("effectiveScopes", toJson (["plugin:read"] : List String)), ("active", toJson true), ("confinementEstablished", toJson true)]
private def requiredHandler (j : Json) : Except String Json := do
  Codec.object ["field"] j
  return Codec.encodeOptional toJson (requiredScope (← fieldCodec.decode (← j.getObjVal? "field")))
private def fieldHandler (j : Json) : Except String Json := do
  Codec.object ["invocation", "field"] j
  return toJson (authorizeField (← invocationCodec.decode (← j.getObjVal? "invocation")) (← fieldCodec.decode (← j.getObjVal? "field")))
private def docHandler (j : Json) : Except String Json := do
  Codec.object ["invocation", "operations"] j
  return toJson (authorizeDocument (← invocationCodec.decode (← j.getObjVal? "invocation")) (← Codec.list (Codec.list fieldCodec.decode) (← j.getObjVal? "operations")))
def entries : List OracleEntry := [
  -- The plugin query needs read permission; an unknown query has no scope.
  ⟨"Services.PluginGraphqlAdmission", "requiredScope", ``requiredScope, requiredHandler,
    [(obj [("field", field "plugin" (s "p"))], s "plugin:read"), (obj [("field", field "plugins" .null)], .null)]⟩,
  -- An active confined caller with read permission can target itself, but not another plugin.
  ⟨"Services.PluginGraphqlAdmission", "authorizeField", ``authorizeField, fieldHandler,
    [(obj [("invocation", ctx), ("field", field "plugin" (s "p"))], toJson true), (obj [("invocation", ctx), ("field", field "plugin" (s "q"))], toJson false)]⟩,
  -- Empty operations pass vacuously; one unknown field rejects the document.
  ⟨"Services.PluginGraphqlAdmission", "authorizeDocument", ``authorizeDocument, docHandler,
    [(obj [("invocation", ctx), ("operations", toJson ([] : List Json))], toJson true),
     (obj [("invocation", ctx), ("operations", toJson [toJson [field "plugins" .null]])], toJson false)]⟩]
end Oracle.Groups.ServicesPlatform.PluginGraphqlAdmission
