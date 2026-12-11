import Oracle.Entry
import Oracle.Groups.PluginsSocial.Codecs.XWrite

namespace Oracle.Groups.PluginsSocial.XWrite
open Lean Oracle NokoSpec.Plugins.Social.XWrite
private def obj := Json.mkObj
private def listSupportsHandler (j : Json) : Except String Json := do
  Codec.object ["field"] j
  return toJson (listSupports (← j.getObjValAs? String "field"))
private def articleSupportsHandler (j : Json) : Except String Json := do
  Codec.object ["field"] j
  return toJson (articleSupports (← j.getObjValAs? String "field"))
private def dmSupportsHandler (j : Json) : Except String Json := do
  Codec.object ["field"] j
  return toJson (dmSupports (← j.getObjValAs? String "field"))
private def openapiSupportsHandler (j : Json) : Except String Json := do
  Codec.object ["field"] j
  return toJson (openapiSupports (← j.getObjValAs? String "field"))
private def validIdHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return toJson (validId (← j.getObjValAs? String "value"))
private def openapiSelectionHandler (j : Json) : Except String Json := do
  Codec.object ["selection"] j
  return toJson (openapiSelection (← j.getObjValAs? String "selection"))
private def listSelectionHandler (j : Json) : Except String Json := do
  Codec.object ["field", "selection"] j
  return toJson (listSelection (← j.getObjValAs? String "field") (← j.getObjValAs? String "selection"))
private def articleSelectionHandler (j : Json) : Except String Json := do
  Codec.object ["field", "selection"] j
  return toJson (articleSelection (← j.getObjValAs? String "field") (← j.getObjValAs? String "selection"))
private def dmSelectionHandler (j : Json) : Except String Json := do
  Codec.object ["field", "selection"] j
  return toJson (dmSelection (← j.getObjValAs? String "field") (← j.getObjValAs? String "selection"))
private def attachmentHandler (j : Json) : Except String Json := do
  Codec.object ["scenario"] j
  return toJson (attachmentFixture (← j.getObjValAs? String "scenario"))
private def readHandler (j : Json) : Except String Json := do
  Codec.object ["advertised", "size", "limit"] j
  return toJson (readBounded (← Codec.u64 (← j.getObjVal? "advertised")) (← Codec.u64 (← j.getObjVal? "size")) (← Codec.u64 (← j.getObjVal? "limit")))
private def readCase (size : String) := obj [("advertised", toJson "4"), ("size", toJson size), ("limit", toJson "4")]
private def readerOptionsHandler (j : Json) : Except String Json := do
  Codec.object ["containsWriteOption", "optionsValid"] j
  return toJson (readerOptions (← j.getObjValAs? Bool "containsWriteOption") (← j.getObjValAs? Bool "optionsValid"))
private def admitMutationHandler (j : Json) : Except String Json := do
  Codec.object ["supported", "decoded"] j
  return toJson (admitMutation (← j.getObjValAs? Bool "supported") (← j.getObjValAs? Bool "decoded"))
def entries : List OracleEntry := [
 ⟨"Plugins.Social.XWrite", "admitMutation", ``NokoSpec.Plugins.Social.XWrite.admitMutation, admitMutationHandler, [(obj [("supported", toJson true), ("decoded", toJson true)], toJson true), (obj [("supported", toJson false), ("decoded", toJson true)], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "readerOptions", ``NokoSpec.Plugins.Social.XWrite.readerOptions, readerOptionsHandler, [(obj [("containsWriteOption", toJson false), ("optionsValid", toJson true)], toJson true), (obj [("containsWriteOption", toJson true), ("optionsValid", toJson true)], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "attachmentFixture", ``NokoSpec.Plugins.Social.XWrite.attachmentFixture, attachmentHandler, [(obj [("scenario", toJson "regular")], toJson true), (obj [("scenario", toJson "relative")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "readBounded", ``NokoSpec.Plugins.Social.XWrite.readBounded, readHandler, [(readCase "4", toJson true), (readCase "5", toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "listSupports", ``NokoSpec.Plugins.Social.XWrite.listSupports, listSupportsHandler, [(obj [("field", toJson "createList")], toJson true), (obj [("field", toJson "unknown")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "articleSupports", ``NokoSpec.Plugins.Social.XWrite.articleSupports, articleSupportsHandler, [(obj [("field", toJson "publishArticle")], toJson true), (obj [("field", toJson "unknown")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "dmSupports", ``NokoSpec.Plugins.Social.XWrite.dmSupports, dmSupportsHandler, [(obj [("field", toJson "deleteDirectMessage")], toJson true), (obj [("field", toJson "unknown")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "openapiSupports", ``NokoSpec.Plugins.Social.XWrite.openapiSupports, openapiSupportsHandler, [(obj [("field", toJson "hideReply")], toJson true), (obj [("field", toJson "unknown")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "validId", ``NokoSpec.Plugins.Social.XWrite.validId, validIdHandler, [(obj [("value", toJson "123")], toJson true), (obj [("value", toJson "bad")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "openapiSelection", ``NokoSpec.Plugins.Social.XWrite.openapiSelection, openapiSelectionHandler, [(obj [("selection", toJson "ok")], toJson true), (obj [("selection", toJson "id")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "listSelection", ``NokoSpec.Plugins.Social.XWrite.listSelection, listSelectionHandler, [(obj [("field", toJson "createList"), ("selection", toJson "name")], toJson true), (obj [("field", toJson "createList"), ("selection", toJson "deleted")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "articleSelection", ``NokoSpec.Plugins.Social.XWrite.articleSelection, articleSelectionHandler, [(obj [("field", toJson "publishArticle"), ("selection", toJson "postId")], toJson true), (obj [("field", toJson "publishArticle"), ("selection", toJson "id")], toJson false)]⟩,
 ⟨"Plugins.Social.XWrite", "dmSelection", ``NokoSpec.Plugins.Social.XWrite.dmSelection, dmSelectionHandler, [(obj [("field", toJson "deleteDirectMessage"), ("selection", toJson "id")], toJson true), (obj [("field", toJson "deleteDirectMessage"), ("selection", toJson "text")], toJson false)]⟩]
end Oracle.Groups.PluginsSocial.XWrite
