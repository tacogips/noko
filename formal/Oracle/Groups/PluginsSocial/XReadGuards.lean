import Oracle.Entry
import Oracle.Groups.PluginsSocial.Codecs.XReadGuards

namespace Oracle.Groups.PluginsSocial.XReadGuards
open Lean Oracle NokoSpec.Plugins.Social.XReadGuards
private def handler (j : Json) : Except String Json := do
  Codec.object ["fields"] j
  return toJson (lookupSelectionAllowed (← j.getObjValAs? (List String) "fields"))
private def pathHandler (j : Json) : Except String Json := do
  Codec.object ["parts", "allowRoot"] j
  return toJson (relativePathAllowed (← j.getObjValAs? (List String) "parts")
    (← j.getObjValAs? Bool "allowRoot"))
private def cacheHandler (j : Json) : Except String Json := do
  Codec.object ["rows", "bytes", "maxRows", "maxBytes"] j
  return toJson (cacheDeltaAllowed (← Codec.u64 (← j.getObjVal? "rows"))
    (← Codec.u64 (← j.getObjVal? "bytes")) (← Codec.u64 (← j.getObjVal? "maxRows"))
    (← Codec.u64 (← j.getObjVal? "maxBytes")))
private def cacheSample (rows bytes : String) := Json.mkObj [("rows", toJson rows),
  ("bytes", toJson bytes), ("maxRows", toJson ("10000" : String)),
  ("maxBytes", toJson ("800000" : String))]
private def sdkHandler (j : Json) : Except String Json := do
  Codec.object ["operation", "template", "timeout", "remaining"] j
  return toJson (sdkValidate (← j.getObjValAs? Bool "operation")
    (← j.getObjValAs? Bool "template") (← Codec.u64 (← j.getObjVal? "timeout"))
    (← Codec.u64 (← j.getObjVal? "remaining")))
private def sdkSample (operation template : Bool) (timeout remaining : String) :=
  Json.mkObj [("operation", toJson operation), ("template", toJson template),
    ("timeout", toJson timeout), ("remaining", toJson remaining)]
private def sample (fields : List String) := Json.mkObj [("fields", toJson fields)]
def entries : List OracleEntry := [
  ⟨"Plugins.Social.XReadGuards", "cacheDeltaAllowed", ``NokoSpec.Plugins.Social.XReadGuards.cacheDeltaAllowed, cacheHandler,
    [(cacheSample "0" "2", toJson true), (cacheSample "10001" "800001", toJson false)]⟩,
  ⟨"Plugins.Social.XReadGuards", "relativePathAllowed", ``NokoSpec.Plugins.Social.XReadGuards.relativePathAllowed, pathHandler,
    [(Json.mkObj [("parts", toJson (["state.json"] : List String)), ("allowRoot", toJson false)], toJson true),
     (Json.mkObj [("parts", toJson (["..", "state.json"] : List String)), ("allowRoot", toJson false)], toJson false)]⟩,
  ⟨"Plugins.Social.XReadGuards", "lookupSelectionAllowed", ``NokoSpec.Plugins.Social.XReadGuards.lookupSelectionAllowed, handler,
    [(sample ["posts"], toJson true), (sample ["unknown"], toJson false)]⟩,
  ⟨"Plugins.Social.XReadGuards", "sdkValidate", ``NokoSpec.Plugins.Social.XReadGuards.sdkValidate, sdkHandler,
    [(sdkSample true false "1" "1", toJson true), (sdkSample true true "1" "1", toJson false)]⟩]
end Oracle.Groups.PluginsSocial.XReadGuards
