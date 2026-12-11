import Oracle.Entry
import Oracle.Groups.PluginsSocial.Codecs.XCore

namespace Oracle.Groups.PluginsSocial.XCore
open Lean Oracle NokoSpec.Plugins.Social.XCore
private def obj := Json.mkObj
private def encodeHandler (j : Json) : Except String Json := do
  Codec.object ["input"] j
  return toJson (percentEncode (← j.getObjValAs? String "input"))
private def queryHandler (j : Json) : Except String Json := do
  Codec.object ["parameters"] j
  return toJson (encodeRequestQuery (← j.getObjValAs? (List (String × String)) "parameters"))
private def scanHandler (j : Json) : Except String Json := do
  Codec.object ["document"] j
  return toJson (some (scanMutation (← j.getObjValAs? String "document")))
private def oauthHandler (j : Json) : Except String Json := do
  Codec.object ["method", "uri", "parameters"] j
  return toJson (oauthBaseString (← j.getObjValAs? String "method")
    (← j.getObjValAs? String "uri") (← j.getObjValAs? (List (String × String)) "parameters"))
private def memoryHandler (j : Json) : Except String Json := do
  Codec.object ["known", "candidates"] j
  let known ← j.getObjValAs? (List String) "known"
  let candidates ← j.getObjValAs? (List String) "candidates"
  if known.length > 100 || !known.all validUserId then
    throw "known IDs must be valid and bounded"
  return obj [("capacity", Codec.encodeU64 (memoryCapacity known)),
    ("unknown", toJson (unknownIds known candidates)),
    ("delta", toJson (rememberedIds known candidates))]
private def idHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  return toJson (validUserId (← j.getObjValAs? String "id"))
private def envHandler (j : Json) : Except String Json := do
  Codec.object ["primary", "legacy"] j
  return toJson (envAllowed (← j.getObjValAs? (Option String) "primary") (← j.getObjValAs? (Option String) "legacy"))
private def encodeEx (s : String) := obj [("input", toJson s)]
private def idEx (s : String) := obj [("id", toJson s)]
private def envEx (s : String) := obj [("primary", toJson (some "a")), ("legacy", toJson (some s))]
private def queryEx (p : List (String × String)) := obj [("parameters", toJson p)]
private def memoryEx (known candidates : List String) :=
  obj [("known", toJson known), ("candidates", toJson candidates)]
private def memoryResult (capacity : Nat) (unknown : Option (List String)) (delta : List String) :=
  obj [("capacity", Codec.encodeU64 capacity), ("unknown", toJson unknown), ("delta", toJson delta)]
def entries : List OracleEntry := [
  ⟨"Plugins.Social.XCore", "scanMutation", ``NokoSpec.Plugins.Social.XCore.scanMutation, scanHandler,
    [(obj [("document", toJson "query { a }")], toJson (some false)),
     (obj [("document", toJson "mutation { a }")], toJson (some true))]⟩,
  ⟨"Plugins.Social.XCore", "oauthBaseString", ``NokoSpec.Plugins.Social.XCore.oauthBaseString, oauthHandler,
    [(obj [("method", toJson "get"), ("uri", toJson "https://example.test"), ("parameters", toJson ([] : List (String × String)))],
      toJson "GET&https%3A%2F%2Fexample.test&")]⟩,
  ⟨"Plugins.Social.XCore", "memoryProjection", ``NokoSpec.Plugins.Social.XCore.memoryCapacity, memoryHandler,
    [(memoryEx [] [], memoryResult 1041 (some []) []),
     (memoryEx ["1"] ["1", "2"], memoryResult 1041 (some ["2"]) ["2"]) ]⟩,
  ⟨"Plugins.Social.XCore", "encodeRequestQuery", ``NokoSpec.Plugins.Social.XCore.encodeRequestQuery, queryHandler,
    [(queryEx [], toJson ""), (queryEx [("a", "+"), ("a", "~")], toJson "a=%2B&a=~")]⟩,
  ⟨"Plugins.Social.XCore", "percentEncode", ``NokoSpec.Plugins.Social.XCore.percentEncode, encodeHandler,
    [(encodeEx "~*+ é", toJson "~%2A%2B%20%C3%A9"), (encodeEx "", toJson "")]⟩,
  ⟨"Plugins.Social.XCore", "validUserId", ``NokoSpec.Plugins.Social.XCore.validUserId, idHandler,
    [(idEx "123", toJson true), (idEx "x", toJson false)]⟩,
  ⟨"Plugins.Social.XCore", "envAllowed", ``NokoSpec.Plugins.Social.XCore.envAllowed, envHandler,
    [(envEx "a", toJson true), (envEx "b", toJson false)]⟩]
end Oracle.Groups.PluginsSocial.XCore
