import Oracle.Entry
import Oracle.Groups.PluginsSocial.Codecs.Instagram

namespace Oracle.Groups.PluginsSocial.Instagram
open Lean Oracle NokoSpec.Plugins.Social.Instagram
private def obj := Json.mkObj
private def cursorHandler (j : Json) : Except String Json := do
  Codec.object ["cursor"] j
  return toJson (safeCursor (← j.getObjValAs? String "cursor"))
private def challengeHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "expected", "supplied"] j
  return toJson (challengeResponse (← j.getObjValAs? String "mode") (← j.getObjValAs? String "expected") (← j.getObjValAs? String "supplied"))
private def signatureHandler (j : Json) : Except String Json := do
  Codec.object ["signature", "bodySize", "macOk"] j
  return toJson (signatureAllowed (← j.getObjValAs? String "signature") (← Codec.u64 (← j.getObjVal? "bodySize")) (← j.getObjValAs? Bool "macOk"))
private def messagingHandler (j : Json) : Except String Json := do
  Codec.object ["login", "privateReply", "scopes", "features", "humanAgent"] j
  return toJson (messagingAllowed (← j.getObjValAs? String "login") (← j.getObjValAs? Bool "privateReply") (← j.getObjValAs? (List String) "scopes") (← j.getObjValAs? (List String) "features") (← j.getObjValAs? Bool "humanAgent"))
private def confirmHandler (j : Json) : Except String Json := do
  Codec.object ["confirmed"] j
  return toJson (confirmationAllowed (← j.getObjValAs? Bool "confirmed"))
private def jsonHandler (j : Json) : Except String Json := do
  Codec.object ["byteCount", "syntaxValid"] j
  return toJson (jsonAllowed (← Codec.u64 (← j.getObjVal? "byteCount")) (← j.getObjValAs? Bool "syntaxValid"))
private def profileHandler (j : Json) : Except String Json := do
  Codec.object ["accessMode"] j
  return toJson (readerProfileAllowed (← j.getObjValAs? String "accessMode"))
private def identifierHandler (j : Json) : Except String Json := do
  Codec.object ["identifier"] j
  return toJson (identifierAllowed (← j.getObjValAs? String "identifier"))
private def pagingHandler (j : Json) : Except String Json := do
  Codec.object ["limit"] j
  return toJson (pagingAllowed (← Codec.u64 (← j.getObjVal? "limit")))
private def duplicateHandler (j : Json) : Except String Json := do
  Codec.object ["count"] j
  return toJson (duplicateOptionsAllowed (← Codec.u64 (← j.getObjVal? "count")))
private def ruploadHandler (j : Json) : Except String Json := do
  Codec.object ["raw"] j
  return toJson (ruploadAllowed (← j.getObjValAs? String "raw"))
private def redactHandler (j : Json) : Except String Json := do
  Codec.object ["message", "secret"] j
  return toJson (redactSingle (← j.getObjValAs? String "message") (← j.getObjValAs? String "secret"))
private def writerHandler (j : Json) : Except String Json := do
  Codec.object ["command", "offline", "confirmed"] j
  return toJson (writerPreflight (← j.getObjValAs? (List String) "command") (← j.getObjValAs? Bool "offline") (← j.getObjValAs? Bool "confirmed"))
private def readerHandler (j : Json) : Except String Json := do
  Codec.object ["command", "offline"] j
  return toJson (readerPreflight (← j.getObjValAs? (List String) "command") (← j.getObjValAs? Bool "offline"))
private def writerEx (confirmed : Bool) := obj [("command", toJson (["publish"] : List String)), ("offline", toJson false), ("confirmed", toJson confirmed)]
private def readerEx (cmd : String) := obj [("command", toJson ([cmd] : List String)), ("offline", toJson false)]
private def mutationHandler (j : Json) : Except String Json := do
  Codec.object ["command"] j
  return toJson (mutationAllowed (← j.getObjValAs? (List String) "command"))
private def mutationEx (cmd : List String) := obj [("command", toJson cmd)]
private def readPlanHandler (j : Json) : Except String Json := do
  Codec.object ["identifier", "cursor"] j
  return toJson (readPlanAllowed (← j.getObjValAs? String "identifier") (← j.getObjValAs? (Option String) "cursor"))
private def subscriptionHandler (j : Json) : Except String Json := do
  Codec.object ["account", "token", "fields"] j
  return toJson (subscriptionAllowed (← j.getObjValAs? String "account") (← j.getObjValAs? String "token") (← j.getObjValAs? (Option (List String)) "fields"))
private def configSecretHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return toJson (configSecretAllowed (← j.getObjValAs? String "value"))
private def readPlanEx (id : String) := obj [("identifier", toJson id), ("cursor", Json.null)]
private def subscriptionEx (account : String) := obj [("account", toJson account), ("token", toJson "token"), ("fields", Json.null)]
private def tagsHandler (j : Json) : Except String Json := do
  Codec.object ["count", "productId", "unknownOuter", "unknownItem"] j
  return toJson (productTagsAllowed (← Codec.u64 (← j.getObjVal? "count")) (← j.getObjValAs? String "productId") (← j.getObjValAs? Bool "unknownOuter") (← j.getObjValAs? Bool "unknownItem"))
private def tagsEx (outer : Bool) := obj [("count", toJson "1"), ("productId", toJson "1"), ("unknownOuter", toJson outer), ("unknownItem", toJson false)]
private def readDecodeHandler (j : Json) : Except String Json := do
  Codec.object ["syntaxValid", "isObject", "hasError"] j
  return toJson (readDecodeAllowed (← j.getObjValAs? Bool "syntaxValid") (← j.getObjValAs? Bool "isObject") (← j.getObjValAs? Bool "hasError"))
private def graphSchemeHandler (j : Json) : Except String Json := do
  Codec.object ["instagram", "path"] j
  let result := graphScheme (← j.getObjValAs? Bool "instagram") (← j.getObjValAs? String "path")
  return match result with
    | none => Json.null
    | some (scheme, host, path) => obj [("scheme", toJson scheme), ("host", toJson host), ("path", toJson path)]
private def authenticatedHandler (j : Json) : Except String Json := do
  Codec.object ["signature", "bodySize", "macOk", "secretNonempty", "decoded"] j
  return toJson (authenticatedDecodeAllowed (← j.getObjValAs? String "signature") (← Codec.u64 (← j.getObjVal? "bodySize")) (← j.getObjValAs? Bool "macOk") (← j.getObjValAs? Bool "secretNonempty") (← j.getObjValAs? Bool "decoded"))
private def readDecodeEx (valid : Bool) := obj [("syntaxValid", toJson valid), ("isObject", toJson true), ("hasError", toJson false)]
private def graphSchemeEx (path : String) := obj [("instagram", toJson false), ("path", toJson path)]
private def authenticatedEx (sig : String) (macOk : Bool) := obj [("signature", toJson sig), ("bodySize", toJson "24"), ("macOk", toJson macOk), ("secretNonempty", toJson true), ("decoded", toJson true)]
private def deleteRequestHandler (j : Json) : Except String Json := do
  Codec.object ["target", "payloadEmpty"] j
  return toJson (deleteRequestPath (← j.getObjValAs? String "target") (← j.getObjValAs? Bool "payloadEmpty"))
private def schemaListHandler (j : Json) : Except String Json := do
  Codec.object ["schema", "count", "unknownOuter", "unknownItem"] j
  return toJson (schemaListAllowed (← j.getObjValAs? String "schema") (← Codec.u64 (← j.getObjVal? "count")) (← j.getObjValAs? Bool "unknownOuter") (← j.getObjValAs? Bool "unknownItem"))
private def schemaListEx (count : String) := obj [("schema", toJson "quick_replies"), ("count", toJson count), ("unknownOuter", toJson false), ("unknownItem", toJson false)]
private def configProfileHandler (j : Json) : Except String Json := do
  Codec.object ["id", "provider", "accessMode", "secretRef", "duplicateId", "unknownKey"] j
  return toJson (configProfileAllowed (← j.getObjValAs? String "id") (← j.getObjValAs? String "provider") (← j.getObjValAs? String "accessMode") (← j.getObjValAs? String "secretRef") (← j.getObjValAs? Bool "duplicateId") (← j.getObjValAs? Bool "unknownKey"))
private def configProfileEx (dup : Bool) := obj [("id", toJson "a"), ("provider", toJson "meta-instagram"), ("accessMode", toJson "read"), ("secretRef", toJson "env:TOKEN"), ("duplicateId", toJson dup), ("unknownKey", toJson false)]
private def readMediaHandler (j : Json) : Except String Json := do
  Codec.object ["identifier", "cursor"] j
  return toJson (readMediaPath (← j.getObjValAs? String "identifier") (← j.getObjValAs? (Option String) "cursor"))
private def webhookDecodeHandler (j : Json) : Except String Json := do
  Codec.object ["shape", "field", "valueObject"] j
  return toJson (webhookDecodeAllowed (← j.getObjValAs? String "shape") (← j.getObjValAs? String "field") (← j.getObjValAs? Bool "valueObject"))
private def webhookDecodeEx (isObj : Bool) := obj [("shape", toJson "single"), ("field", toJson "story_insights"), ("valueObject", toJson isObj)]
private def servicePathHandler (j : Json) : Except String Json := do
  Codec.object ["operation", "target"] j
  return toJson (servicePath (← j.getObjValAs? String "operation") (← j.getObjValAs? String "target"))
private def configSelectHandler (j : Json) : Except String Json := do
  Codec.object ["ids", "modes", "defaultId", "selectedId", "mode"] j
  return toJson (configProfileSelect (← j.getObjValAs? (List String) "ids") (← j.getObjValAs? (List String) "modes") (← j.getObjValAs? (Option String) "defaultId") (← j.getObjValAs? (Option String) "selectedId") (← j.getObjValAs? String "mode"))
private def configSelectEx (mode : String) := obj [("ids", toJson (["a"] : List String)), ("modes", toJson (["read"] : List String)), ("defaultId", Json.null), ("selectedId", Json.null), ("mode", toJson mode)]
private def redactTokensHandler (j : Json) : Except String Json := do
  Codec.object ["message", "secrets"] j
  return toJson (redactTokens (← j.getObjValAs? String "message") (← j.getObjValAs? (List String) "secrets"))
private def readPlanPathHandler (j : Json) : Except String Json := do
  Codec.object ["operation", "identifier", "cursor"] j
  return toJson (readPlanPath (← j.getObjValAs? String "operation") (← j.getObjValAs? String "identifier") (← j.getObjValAs? (Option String) "cursor"))
private def readPlanPathEx (op : String) := obj [("operation", toJson op), ("identifier", toJson "42"), ("cursor", Json.null)]
private def cursorEx (s : String) := obj [("cursor", toJson s)]
private def challengeEx (s : String) := obj [("mode", toJson "subscribe"), ("expected", toJson "secret"), ("supplied", toJson s)]
private def signatureEx (s : String) (macOk : Bool) := obj [("signature", toJson s), ("bodySize", toJson "0"), ("macOk", toJson macOk)]
private def messagingEx (agent : Bool) := obj [("login", toJson "instagram"), ("privateReply", toJson false), ("scopes", toJson (["instagram_business_basic", "instagram_business_manage_messages"] : List String)), ("features", toJson ([] : List String)), ("humanAgent", toJson agent)]
private def jsonEx (n : String) := obj [("byteCount", toJson n), ("syntaxValid", toJson true)]
def entries : List OracleEntry := [
  ⟨"Plugins.Social.Instagram", "readPlanPath", ``NokoSpec.Plugins.Social.Instagram.readPlanPath, readPlanPathHandler,
    [(readPlanPathEx "media", toJson (some "42/media")), (readPlanPathEx "invalid", Json.null)]⟩,
  ⟨"Plugins.Social.Instagram", "redactTokens", ``NokoSpec.Plugins.Social.Instagram.redactTokens, redactTokensHandler,
    [(obj [("message", toJson "abcdef"), ("secrets", toJson (["abc", "abcdef"] : List String))], toJson "[REDACTED]"), (obj [("message", toJson "safe"), ("secrets", toJson ([] : List String))], toJson "safe")]⟩,
  ⟨"Plugins.Social.Instagram", "configProfileSelect", ``NokoSpec.Plugins.Social.Instagram.configProfileSelect, configSelectHandler,
    [(configSelectEx "read", toJson "ok"), (configSelectEx "write", toJson "CAPABILITY_DENIED")]⟩,
  ⟨"Plugins.Social.Instagram", "servicePath", ``NokoSpec.Plugins.Social.Instagram.servicePath, servicePathHandler,
    [(obj [("operation", toJson "create"), ("target", toJson "42")], toJson (some "/v26.0/42/media")), (obj [("operation", toJson "create"), ("target", toJson "../x")], Json.null)]⟩,
  ⟨"Plugins.Social.Instagram", "webhookDecodeAllowed", ``NokoSpec.Plugins.Social.Instagram.webhookDecodeAllowed, webhookDecodeHandler,
    [(webhookDecodeEx true, toJson true), (webhookDecodeEx false, toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "readMediaPath", ``NokoSpec.Plugins.Social.Instagram.readMediaPath, readMediaHandler,
    [(obj [("identifier", toJson "42"), ("cursor", toJson (some "a="))], toJson (some "42/media?after=a%3D")), (readPlanEx "../x", Json.null)]⟩,
  ⟨"Plugins.Social.Instagram", "configProfileAllowed", ``NokoSpec.Plugins.Social.Instagram.configProfileAllowed, configProfileHandler,
    [(configProfileEx false, toJson true), (configProfileEx true, toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "schemaListAllowed", ``NokoSpec.Plugins.Social.Instagram.schemaListAllowed, schemaListHandler,
    [(schemaListEx "13", toJson true), (schemaListEx "14", toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "deleteRequestPath", ``NokoSpec.Plugins.Social.Instagram.deleteRequestPath, deleteRequestHandler,
    [(obj [("target", toJson "42"), ("payloadEmpty", toJson true)], toJson (some "/v26.0/42")), (obj [("target", toJson "../x"), ("payloadEmpty", toJson true)], Json.null)]⟩,
  ⟨"Plugins.Social.Instagram", "readDecodeAllowed", ``NokoSpec.Plugins.Social.Instagram.readDecodeAllowed, readDecodeHandler,
    [(readDecodeEx true, toJson true), (readDecodeEx false, toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "graphScheme", ``NokoSpec.Plugins.Social.Instagram.graphScheme, graphSchemeHandler,
    [(graphSchemeEx "me/media", obj [("scheme", toJson "https"), ("host", toJson "graph.facebook.com"), ("path", toJson "/v26.0/me/media")]), (graphSchemeEx "../x", Json.null)]⟩,
  ⟨"Plugins.Social.Instagram", "authenticatedDecodeAllowed", ``NokoSpec.Plugins.Social.Instagram.authenticatedDecodeAllowed, authenticatedHandler,
    [(authenticatedEx "sha256=19f0f4094e8b776203b34dacd2783e4ac2c30f40647e54225f57526af89a38ee" true, toJson true), (authenticatedEx "sha1=00" false, toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "productTagsAllowed", ``NokoSpec.Plugins.Social.Instagram.productTagsAllowed, tagsHandler,
    [(tagsEx false, toJson true), (tagsEx true, toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "readPlanAllowed", ``NokoSpec.Plugins.Social.Instagram.readPlanAllowed, readPlanHandler,
    [(readPlanEx "123", toJson true), (readPlanEx "../x", toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "subscriptionAllowed", ``NokoSpec.Plugins.Social.Instagram.subscriptionAllowed, subscriptionHandler,
    [(subscriptionEx "123", toJson true), (subscriptionEx "../x", toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "configSecretAllowed", ``NokoSpec.Plugins.Social.Instagram.configSecretAllowed, configSecretHandler,
    [(obj [("value", toJson "env:TOKEN")], toJson true), (obj [("value", toJson "env:")], toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "mutationAllowed", ``NokoSpec.Plugins.Social.Instagram.mutationAllowed, mutationHandler,
    [(mutationEx ["moderate", "delete", "42"], toJson true), (mutationEx ["moderate", "delete", ""], toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "writerPreflight", ``NokoSpec.Plugins.Social.Instagram.writerPreflight, writerHandler,
    [(writerEx true, toJson "mutation"), (writerEx false, toJson "confirmation")]⟩,
  ⟨"Plugins.Social.Instagram", "readerPreflight", ``NokoSpec.Plugins.Social.Instagram.readerPreflight, readerHandler,
    [(readerEx "account", toJson true), (readerEx "unknown", toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "redactSingle", ``NokoSpec.Plugins.Social.Instagram.redactSingle, redactHandler,
    [(obj [("message", toJson "abc"), ("secret", toJson "abc")], toJson "[REDACTED]"), (obj [("message", toJson "abc"), ("secret", toJson "")], toJson "abc")]⟩,
  ⟨"Plugins.Social.Instagram", "ruploadAllowed", ``NokoSpec.Plugins.Social.Instagram.ruploadAllowed, ruploadHandler,
    [(obj [("raw", toJson "https://rupload.facebook.com/path")], toJson true), (obj [("raw", toJson "http://rupload.facebook.com/path")], toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "identifierAllowed", ``NokoSpec.Plugins.Social.Instagram.identifierAllowed, identifierHandler,
    [(obj [("identifier", toJson "abc_12")], toJson true), (obj [("identifier", toJson "../a")], toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "pagingAllowed", ``NokoSpec.Plugins.Social.Instagram.pagingAllowed, pagingHandler,
    [(obj [("limit", toJson "1")], toJson true), (obj [("limit", toJson "0")], toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "duplicateOptionsAllowed", ``NokoSpec.Plugins.Social.Instagram.duplicateOptionsAllowed, duplicateHandler,
    [(obj [("count", toJson "1")], toJson true), (obj [("count", toJson "2")], toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "safeCursor", ``NokoSpec.Plugins.Social.Instagram.safeCursor, cursorHandler,
    [(cursorEx "abc_=", toJson true), (cursorEx "a/b", toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "challengeResponse", ``NokoSpec.Plugins.Social.Instagram.challengeResponse, challengeHandler,
    [(challengeEx "secret", toJson true), (challengeEx "Secret", toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "signatureAllowed", ``NokoSpec.Plugins.Social.Instagram.signatureAllowed, signatureHandler,
    [(signatureEx "sha256=2711cc23e9ab1b8a9bc0fe991238da92671624a9ebdaf1c1abec06e7e9a14f9b" true, toJson true), (signatureEx "sha1=00" false, toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "messagingAllowed", ``NokoSpec.Plugins.Social.Instagram.messagingAllowed, messagingHandler,
    [(messagingEx false, toJson true), (messagingEx true, toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "confirmationAllowed", ``NokoSpec.Plugins.Social.Instagram.confirmationAllowed, confirmHandler,
    [(obj [("confirmed", toJson true)], toJson true), (obj [("confirmed", toJson false)], toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "jsonAllowed", ``NokoSpec.Plugins.Social.Instagram.jsonAllowed, jsonHandler,
    [(jsonEx "262144", toJson true), (jsonEx "262145", toJson false)]⟩,
  ⟨"Plugins.Social.Instagram", "readerProfileAllowed", ``NokoSpec.Plugins.Social.Instagram.readerProfileAllowed, profileHandler,
    [(obj [("accessMode", toJson "read")], toJson true), (obj [("accessMode", toJson "write")], toJson false)]⟩]
end Oracle.Groups.PluginsSocial.Instagram
