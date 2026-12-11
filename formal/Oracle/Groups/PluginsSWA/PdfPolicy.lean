import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.PdfPolicy
namespace Oracle.Groups.PluginsSWA.PdfPolicy
open Lean Oracle NokoSpec.Plugins.SocialWebApple.PdfPolicy
private def obj := Json.mkObj
private def v (k : String) := obj [("kind", toJson k), ("fields", obj [])]
private def encodeError : Option PdfErrorKind → Json
  | none => .null
  | some x => errorCodec.encode x
private def kindHandler (j : Json) : Except String Json := do
  Codec.object ["k"] j
  let k ← errorCodec.decode (← j.getObjVal? "k")
  return toJson (kindName k)
private def exitHandler (j : Json) : Except String Json := do
  Codec.object ["k"] j
  let k ← errorCodec.decode (← j.getObjVal? "k")
  return Codec.encodeU64 (exitCode k)
private def limitsHandler (j : Json) : Except String Json := do
  Codec.object ["l"] j
  let l ← limitsCodec.decode (← j.getObjVal? "l")
  return toJson (validPdfLimits l)
private def writeHandler (j : Json) : Except String Json := do
  Codec.object ["op"] j
  let op ← operationCodec.decode (← j.getObjVal? "op")
  return toJson (isWrite op)
private def admitHandler (j : Json) : Except String Json := do
  Codec.object ["tier", "op", "pluginMode"] j
  let tier ← tierCodec.decode (← j.getObjVal? "tier")
  let op ← operationCodec.decode (← j.getObjVal? "op")
  let pm ← j.getObjValAs? Bool "pluginMode"
  return encodeError (admit tier op pm)
private def outputHandler (j : Json) : Except String Json := do
  Codec.object ["r"] j
  let r ← outputCodec.decode (← j.getObjVal? "r")
  return encodeError (decideOutput r)
private def pageHandler (j : Json) : Except String Json := do
  Codec.object ["spec", "pageCount"] j
  let spec ← j.getObjValAs? String "spec"
  let count ← Codec.u64 (← j.getObjVal? "pageCount")
  return match parsePageSelection spec count with
    | none => .null
    | some pages => toJson (pages.map Codec.encodeU64)
private def nameHandler (j : Json) : Except String Json := do
  Codec.object ["raw", "index"] j
  let raw ← j.getObjValAs? String "raw"
  let index ← Codec.u64 (← j.getObjVal? "index")
  return toJson (sanitizeEmbeddedName raw index)
private def limits := obj [("maxInputBytes", toJson "1"), ("maxObjects", toJson "1"), ("maxPages", toJson "1"), ("maxStreamBytes", toJson "1"), ("maxTotalDecompressedBytes", toJson "1"), ("maxOutputBytes", toJson "1"), ("maxTextBytes", toJson "1"), ("maxExtractedFiles", toJson "1"), ("maxMergeInputs", toJson "1"), ("timeoutMs", toJson "1")]
private def output := obj [("inPlace", toJson true), ("inPlaceFlag", toJson false), ("targetExists", toJson false), ("force", toJson false), ("sameAsInput", toJson false), ("pluginMode", toJson false)]
def entries : List OracleEntry := [
  ⟨"Plugins.SocialWebApple.PdfPolicy", "kindName", ``NokoSpec.Plugins.SocialWebApple.PdfPolicy.kindName, kindHandler, [(obj [("k", v "usage")], toJson "usage")]⟩,
  ⟨"Plugins.SocialWebApple.PdfPolicy", "exitCode", ``NokoSpec.Plugins.SocialWebApple.PdfPolicy.exitCode, exitHandler, [(obj [("k", v "usage")], toJson "2")]⟩,
  ⟨"Plugins.SocialWebApple.PdfPolicy", "validPdfLimits", ``NokoSpec.Plugins.SocialWebApple.PdfPolicy.validPdfLimits, limitsHandler, [(obj [("l", limits)], toJson true)]⟩,
  ⟨"Plugins.SocialWebApple.PdfPolicy", "isWrite", ``NokoSpec.Plugins.SocialWebApple.PdfPolicy.isWrite, writeHandler, [(obj [("op", v "merge")], toJson true)]⟩,
  ⟨"Plugins.SocialWebApple.PdfPolicy", "admit", ``NokoSpec.Plugins.SocialWebApple.PdfPolicy.admit, admitHandler, [(obj [("tier", v "reader"), ("op", v "merge"), ("pluginMode", toJson false)], v "tierDenied")]⟩,
  ⟨"Plugins.SocialWebApple.PdfPolicy", "decideOutput", ``NokoSpec.Plugins.SocialWebApple.PdfPolicy.decideOutput, outputHandler, [(obj [("r", output)], v "policyDenied")]⟩,
  ⟨"Plugins.SocialWebApple.PdfPolicy", "parsePageSelection", ``NokoSpec.Plugins.SocialWebApple.PdfPolicy.parsePageSelection, pageHandler, [(obj [("spec", toJson "1"), ("pageCount", toJson "2")], toJson [toJson "1"])]⟩,
  ⟨"Plugins.SocialWebApple.PdfPolicy", "sanitizeEmbeddedName", ``NokoSpec.Plugins.SocialWebApple.PdfPolicy.sanitizeEmbeddedName, nameHandler, [(obj [("raw", toJson "file.txt"), ("index", toJson "1")], toJson "file.txt")]⟩
]
end Oracle.Groups.PluginsSWA.PdfPolicy
