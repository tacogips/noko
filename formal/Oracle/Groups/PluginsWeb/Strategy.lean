import Oracle.Entry
import Oracle.Groups.PluginsWeb.Codecs.Strategy

namespace Oracle.Groups.PluginsWeb.Strategy
open Lean Oracle NokoSpec.Plugins.Web.Strategy

private def xmlHandler (j : Json) : Except String Json := do
  Codec.object ["xml"] j
  let xml ← j.getObjValAs? String "xml"
  return toJson (validateFeedXml xml.toUTF8.data.toList)

private def xmlArgs (xml : String) : Json := Json.mkObj [("xml", toJson xml)]

private def extractHandler (j : Json) : Except String Json := do
  Codec.object ["input"] j
  let input ← j.getObjValAs? String "input"
  return match extractJsonPayload input with
    | some (_, value) => value
    | none => .null

private def extractArgs (input : String) : Json := Json.mkObj [("input", toJson input)]

def entries : List OracleEntry := [
  ⟨"Plugins.Web.Strategy", "validateFeedXml", ``NokoSpec.Plugins.Web.Strategy.validateFeedXml,
    xmlHandler, [(xmlArgs "<rss/>", toJson true),
      (xmlArgs "<!DOCTYPE rss><rss/>", toJson false),
      (xmlArgs "<!entity x 'hello'>", toJson false)]⟩,
  ⟨"Plugins.Web.Strategy", "extractJsonPayload", ``NokoSpec.Plugins.Web.Strategy.extractJsonPayload,
    extractHandler, [(extractArgs "no json", .null), (extractArgs "prefix [1] suffix", toJson ([1] : List Nat))]⟩]
end Oracle.Groups.PluginsWeb.Strategy
