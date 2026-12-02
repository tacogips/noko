import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.XDigest

namespace Oracle.Groups.PluginsSWA.XDigest
open Lean Oracle NokoSpec.Plugins.SocialWebApple.XDigest
private def obj := Json.mkObj
private def sourcesHandler (j : Json) : Except String Json := do
  Codec.object ["selected", "proposed"] j
  let selected ← stringsCodec.decode (← j.getObjVal? "selected")
  let proposed ← stringsCodec.decode (← j.getObjVal? "proposed")
  return stringsCodec.encode (retainedSources selected proposed)
private def topicsHandler (j : Json) : Except String Json := do
  Codec.object ["selected", "topics"] j
  let selected ← stringsCodec.decode (← j.getObjVal? "selected")
  let topics ← topicsCodec.decode (← j.getObjVal? "topics")
  return topicsCodec.encode (retainedTopics selected topics)
private def sendHandler (j : Json) : Except String Json := do
  Codec.object ["topics", "nonblankReply"] j
  let topics ← topicsCodec.decode (← j.getObjVal? "topics")
  let reply ← j.getObjValAs? Bool "nonblankReply"
  return toJson (shouldSend topics reply)
private def cursorHandler (j : Json) : Except String Json := do
  Codec.object ["previous", "candidate", "published"] j
  let previous ← j.getObjValAs? String "previous"
  let candidate ← j.getObjValAs? String "candidate"
  let published ← j.getObjValAs? Bool "published"
  return toJson (settledCursor previous candidate published)
-- Filtering retains only selected IDs; a topic without a retained source disappears.
-- Delivery requires a topic and reply; publication with an empty candidate preserves the cursor.
def entries : List OracleEntry := [
  ⟨"Plugins.SocialWebApple.XDigest", "retainedSources", ``NokoSpec.Plugins.SocialWebApple.XDigest.retainedSources, sourcesHandler,
    [(obj [("selected", toJson (["a"] : List String)), ("proposed", toJson (["b", "a"] : List String))], toJson (["a"] : List String)), (obj [("selected", toJson ([] : List String)), ("proposed", toJson (["a"] : List String))], toJson ([] : List String))]⟩,
  ⟨"Plugins.SocialWebApple.XDigest", "retainedTopics", ``NokoSpec.Plugins.SocialWebApple.XDigest.retainedTopics, topicsHandler,
    [(obj [("selected", toJson (["a"] : List String)), ("topics", toJson ([["a"], ["b"]] : List (List String)))], toJson ([["a"]] : List (List String))), (obj [("selected", toJson ([] : List String)), ("topics", toJson ([["a"]] : List (List String)))], toJson ([] : List (List String)))]⟩,
  ⟨"Plugins.SocialWebApple.XDigest", "shouldSend", ``NokoSpec.Plugins.SocialWebApple.XDigest.shouldSend, sendHandler,
    [(obj [("topics", toJson ([["a"]] : List (List String))), ("nonblankReply", toJson true)], toJson true), (obj [("topics", toJson ([] : List (List String))), ("nonblankReply", toJson true)], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.XDigest", "settledCursor", ``NokoSpec.Plugins.SocialWebApple.XDigest.settledCursor, cursorHandler,
    [(obj [("previous", toJson "old"), ("candidate", toJson "new"), ("published", toJson true)], toJson "new"), (obj [("previous", toJson "old"), ("candidate", toJson ""), ("published", toJson true)], toJson "old")]⟩]
end Oracle.Groups.PluginsSWA.XDigest
