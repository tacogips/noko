import Oracle.Entry
import Oracle.Groups.PluginsPdf.Codecs.PageOps
import NokoSpec.Plugins.Pdf.PageOps

namespace Oracle.Groups.PluginsPdf.PageOps
open Lean Oracle NokoSpec.Plugins.Pdf.PageOps

private def rotateHandler (j : Json) : Except String Json := do
  Codec.object ["inherited", "degrees"] j
  let inherited ← Codec.i64 (← j.getObjVal? "inherited")
  let degrees ← Codec.i64 (← j.getObjVal? "degrees")
  return Codec.encodeOptional Codec.encodeI64 (rotate inherited degrees)

private def permutationHandler (j : Json) : Except String Json := do
  Codec.object ["spec", "pageCount"] j
  let spec : String ← fromJson? (← j.getObjVal? "spec")
  let count ← Codec.u64 (← j.getObjVal? "pageCount")
  return Codec.encodeOptional (Codec.encodeList Codec.encodeU64) (parsePermutation spec count)

private def splitHandler (j : Json) : Except String Json := do
  Codec.object ["pageCount", "maxFiles", "ranges"] j
  let count ← Codec.u64 (← j.getObjVal? "pageCount")
  let maxFiles ← Codec.u64 (← j.getObjVal? "maxFiles")
  let ranges ← Codec.list (Codec.list Codec.u64) (← j.getObjVal? "ranges")
  return Codec.encodeOptional (Codec.encodeList (Codec.encodeList Codec.encodeU64))
    (splitRanges count maxFiles ranges)

private def saveHandler (j : Json) : Except String Json := do
  Codec.object ["size", "limit"] j
  let size ← Codec.u64 (← j.getObjVal? "size")
  let limit ← Codec.u64 (← j.getObjVal? "limit")
  return match saveBounded size limit with
    | none => .null
    | some n => Codec.encodeU64 n

private def budgetHandler (j : Json) : Except String Json := do
  Codec.object ["remaining", "maxStreamBytes", "size"] j
  let remaining ← Codec.u64 (← j.getObjVal? "remaining")
  let maxStreamBytes ← Codec.u64 (← j.getObjVal? "maxStreamBytes")
  let size ← Codec.u64 (← j.getObjVal? "size")
  return match decodeBudget ⟨remaining, maxStreamBytes⟩ size with
    | none => .null
    | some budget => Json.mkObj [("remaining", Codec.encodeU64 budget.remaining),
        ("maxStreamBytes", Codec.encodeU64 budget.maxStreamBytes)]

private def encryptionHandler (j : Json) : Except String Json := do
  Codec.object ["algorithm", "allowLegacyRc4"] j
  let name : String ← fromJson? (← j.getObjVal? "algorithm")
  let flag : Bool ← fromJson? (← j.getObjVal? "allowLegacyRc4")
  let algorithm ← match name with
    | "aes256" => pure Encryption.aes256
    | "aes128" => pure Encryption.aes128
    | "rc4_128" => pure Encryption.rc4_128
    | "v1" => pure Encryption.v1
    | "r5" => pure Encryption.r5
    | _ => throw "unknown encryption algorithm"
  return toJson (encryptionAllowed algorithm flag)

private def dedupeHandler (j : Json) : Except String Json := do
  let names ← Codecs.PageOps.decodeNames j
  return toJson (dedupeNames names)

private def splitEachHandler (j : Json) : Except String Json := do
  Codec.object ["pageCount", "maxFiles"] j
  let count ← Codec.u64 (← j.getObjVal? "pageCount")
  let maxFiles ← Codec.u64 (← j.getObjVal? "maxFiles")
  return Codec.encodeOptional (Codec.encodeList (Codec.encodeList Codec.encodeU64))
    (splitEach count maxFiles)

private def mergeHandler (j : Json) : Except String Json := do
  Codec.object ["pages", "objects", "maxPages", "maxObjects"] j
  let pages ← Codec.u64 (← j.getObjVal? "pages")
  let objects ← Codec.u64 (← j.getObjVal? "objects")
  let maxPages ← Codec.u64 (← j.getObjVal? "maxPages")
  let maxObjects ← Codec.u64 (← j.getObjVal? "maxObjects")
  return toJson (mergeWithinLimits pages objects maxPages maxObjects)

private def metadataKeyHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  let key : String ← fromJson? (← j.getObjVal? "key")
  return toJson (metadataPatchKey key)

private def setMetadataHandler (j : Json) : Except String Json := do
  Codec.object ["old", "key", "value", "query"] j
  let old : Option String ← fromJson? (← j.getObjVal? "old")
  let key : String ← fromJson? (← j.getObjVal? "key")
  let value : String ← fromJson? (← j.getObjVal? "value")
  let query : String ← fromJson? (← j.getObjVal? "query")
  return toJson (setMetadata (fun _ => old) key value query)

private def clearMetadataHandler (j : Json) : Except String Json := do
  Codec.object ["info", "xmp"] j
  let info : Option (List (String × String)) ← fromJson? (← j.getObjVal? "info")
  let xmp : Option String ← fromJson? (← j.getObjVal? "xmp")
  let result := clearMetadata ⟨info, xmp⟩
  return Json.mkObj [("info", toJson result.info), ("xmp", toJson result.xmp)]

private def defaultEncryptionHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson (match defaultEncryption with
    | .aes256 => "aes256" | .aes128 => "aes128" | .rc4_128 => "rc4_128"
    | .v1 => "v1" | .r5 => "r5")

def entries : List OracleEntry := [
  ⟨"Plugins.Pdf.PageOps", "clearMetadata", ``clearMetadata, clearMetadataHandler,
    [(Json.mkObj [("info", .null), ("xmp", toJson "metadata")],
      Json.mkObj [("info", .null), ("xmp", .null)])]⟩,
  ⟨"Plugins.Pdf.PageOps", "defaultEncryption", ``defaultEncryption, defaultEncryptionHandler,
    [(Json.mkObj [], toJson "aes256")]⟩,
  ⟨"Plugins.Pdf.PageOps", "dedupeNames", ``dedupeNames, dedupeHandler,
    [(Json.mkObj [("names", toJson (["a.txt", "a.txt"] : List String))],
      toJson (["a.txt", "a-2.txt"] : List String))]⟩,
  ⟨"Plugins.Pdf.PageOps", "splitEach", ``splitEach, splitEachHandler,
    [(Json.mkObj [("pageCount", toJson "1"), ("maxFiles", toJson "1")], toJson [["1"]])]⟩,
  ⟨"Plugins.Pdf.PageOps", "mergeWithinLimits", ``mergeWithinLimits, mergeHandler,
    [(Json.mkObj [("pages", toJson "3"), ("objects", toJson "8"),
      ("maxPages", toJson "3"), ("maxObjects", toJson "8")], toJson true)]⟩,
  ⟨"Plugins.Pdf.PageOps", "metadataPatchKey", ``metadataPatchKey, metadataKeyHandler,
    [(Json.mkObj [("key", toJson "Title")], toJson true)]⟩,
  ⟨"Plugins.Pdf.PageOps", "setMetadata", ``setMetadata, setMetadataHandler,
    [(Json.mkObj [("old", .null), ("key", toJson "Title"), ("value", toJson "new"),
      ("query", toJson "Title")], toJson "new")]⟩,
  ⟨"Plugins.Pdf.PageOps", "parsePermutation", ``parsePermutation, permutationHandler,
    [(Json.mkObj [("spec", toJson "1"), ("pageCount", toJson "1")], toJson ["1"])]⟩,
  ⟨"Plugins.Pdf.PageOps", "splitRanges", ``splitRanges, splitHandler,
    [(Json.mkObj [("pageCount", toJson "1"), ("maxFiles", toJson "1"),
      ("ranges", toJson [["1"]])], toJson [["1"]])]⟩,
  ⟨"Plugins.Pdf.PageOps", "rotate", ``rotate, rotateHandler,
    [(Json.mkObj [("inherited", toJson "0"), ("degrees", toJson "-90")], toJson "270")]⟩,
  ⟨"Plugins.Pdf.PageOps", "saveBounded", ``saveBounded, saveHandler,
    [(Json.mkObj [("size", toJson "125"), ("limit", toJson "0")], .null)]⟩,
  ⟨"Plugins.Pdf.PageOps", "decodeBudget", ``decodeBudget, budgetHandler,
    [(Json.mkObj [("remaining", toJson "3"), ("maxStreamBytes", toJson "2"),
      ("size", toJson "1")], Json.mkObj [("remaining", toJson "2"),
      ("maxStreamBytes", toJson "2")])]⟩,
  ⟨"Plugins.Pdf.PageOps", "encryptionAllowed", ``encryptionAllowed, encryptionHandler,
    [(Json.mkObj [("algorithm", toJson "rc4_128"), ("allowLegacyRc4", toJson false)],
      toJson false)]⟩]

end Oracle.Groups.PluginsPdf.PageOps
