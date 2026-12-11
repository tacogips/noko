import Oracle.Entry
import Oracle.Groups.PluginsStorage.Codecs.AnydocParsers

namespace Oracle.Groups.PluginsStorage.AnydocParsers
open Lean Oracle NokoSpec.Plugins.Storage.AnydocParsers
private def obj := Json.mkObj
private def inflateHandler (j : Json) : Except String Json := do
  Codec.object ["input", "cap"] j
  let input : List UInt8 ← OracleDecode.decode (← j.getObjVal? "input")
  let cap ← Codec.u64 (← j.getObjVal? "cap")
  match storedPayload input with
  | none => throw "expected a complete single final stored block"
  | some _ => return encodeInflate (inflateStored input cap)
private def escapeHandler (j : Json) : Except String Json := do
  Codec.object ["c"] j
  let c : Char ← OracleDecode.decode (← j.getObjVal? "c")
  return OracleEncode.encode (pdfLiteralEscape c)
private def octalHandler (j : Json) : Except String Json := do
  Codec.object ["digits"] j
  let digits ← j.getObjValAs? String "digits"
  return OracleEncode.encode (pdfOctalEscape digits)
private def hexHandler (j : Json) : Except String Json := do
  Codec.object ["digits"] j
  let digits ← j.getObjValAs? String "digits"
  return OracleEncode.encode (pdfHexByte digits)
private def rtfDepthHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  let caseName ← j.getObjValAs? String "case"
  match rtfDepthFixture caseName with
  | some result => return toJson result
  | none => throw "unsupported RTF depth fixture"
private def toUnicodeHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  let caseName ← j.getObjValAs? String "case"
  match pdfToUnicode caseName with
  | some result => return toJson result
  | none => throw "unsupported ToUnicode fixture"
private def xmlHandler (j : Json) : Except String Json := do
  Codec.object ["text"] j
  let input ← j.getObjValAs? String "text"
  return match decodeXmlEntities input with
    | .ok value => obj [("ok", toJson value)]
    | .error e => obj [("error", toJson e)]
private def ratioHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  match zipRatioFixture (← j.getObjValAs? String "case") with
  | some result => return toJson result
  | none => throw "unsupported ZIP ratio fixture"
private def cellHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  match cellCapFixture (← j.getObjValAs? String "case") with
  | some result => return toJson result
  | none => throw "unsupported spreadsheet fixture"
private def hostileHandler (j : Json) : Except String Json := do
  Codec.object ["case"] j
  let caseName ← j.getObjValAs? String "case"
  match hostileParser caseName with
  | some result => return toJson result
  | none => throw "unsupported hostile parser fixture"
private def hostileArgs (s : String) := obj [("case", toJson s)]
private def digitArgs (s : String) := obj [("digits", toJson s)]
private def inflateArgs (bytes : List UInt8) (cap : Nat) :=
  obj [("input", OracleEncode.encode bytes), ("cap", OracleEncode.encode cap)]
private def escapeArgs (c : String) := obj [("c", toJson c)]
def entries : List OracleEntry := [
  ⟨"Plugins.Storage.AnydocParsers", "decodeXmlEntities", ``NokoSpec.Plugins.Storage.AnydocParsers.decodeXmlEntities,
    xmlHandler, [(obj [("text", toJson "&lt;&#65;")], obj [("ok", toJson "<A")]),
      (obj [("text", toJson "&#xD800;")], obj [("error", toJson "Malformed")])]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "zipRatioFixture", ``NokoSpec.Plugins.Storage.AnydocParsers.zipRatioFixture,
    ratioHandler, [(obj [("case", toJson "fixed")], toJson false)]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "cellCapFixture", ``NokoSpec.Plugins.Storage.AnydocParsers.cellCapFixture,
    cellHandler, [(obj [("case", toJson "fixed")], toJson false)]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "rtfDepthFixture", ``NokoSpec.Plugins.Storage.AnydocParsers.rtfDepthFixture,
    rtfDepthHandler, [(obj [("case", toJson "fixed")], toJson false)]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "pdfToUnicode", ``NokoSpec.Plugins.Storage.AnydocParsers.pdfToUnicode,
    toUnicodeHandler, [(hostileArgs "simple", toJson "A")]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "hostileParser", ``NokoSpec.Plugins.Storage.AnydocParsers.hostileParser,
    hostileHandler, [(hostileArgs "emptyZip", toJson "MissingPart"), (hostileArgs "flateLimit", toJson "ResourceLimit")]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "inflateStored", ``NokoSpec.Plugins.Storage.AnydocParsers.inflateStored,
    inflateHandler, [(inflateArgs [1, 0, 0, 255, 255] 0, obj [("ok", OracleEncode.encode ([] : List UInt8))]),
      (inflateArgs [1, 3, 0, 252, 255, 97, 98, 99] 2, obj [("error", toJson "limit")]),
      (inflateArgs [1, 3, 0, 252, 255, 97, 98, 99] 3, obj [("ok", OracleEncode.encode ([97, 98, 99] : List UInt8))])]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "pdfOctalEscape", ``NokoSpec.Plugins.Storage.AnydocParsers.pdfOctalEscape,
    octalHandler, [(digitArgs "101", toJson "A"), (digitArgs "102", toJson "B")]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "pdfHexByte", ``NokoSpec.Plugins.Storage.AnydocParsers.pdfHexByte,
    hexHandler, [(digitArgs "41", toJson "A"), (digitArgs "42", toJson "B")]⟩,
  ⟨"Plugins.Storage.AnydocParsers", "pdfLiteralEscape", ``NokoSpec.Plugins.Storage.AnydocParsers.pdfLiteralEscape,
    escapeHandler, [(escapeArgs "n", toJson "\n"), (escapeArgs "(", toJson "(")]⟩]
end Oracle.Groups.PluginsStorage.AnydocParsers
