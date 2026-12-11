import Oracle.Groups.PluginsGP.Codecs.NotionOps
import Oracle.Entry

namespace Oracle.Groups.PluginsGP.NotionOps
open Lean Oracle NokoSpec.Plugins.Productivity.NotionOps

private def legacyAdmissionHandler (j : Json) : Except String Json := do
  Codec.object ["operation", "mixed", "rootsValid", "knownKeys", "required", "kindValid", "contentValid", "pathValid", "attachmentsValid"] j
  let operation : String ← OracleDecode.decode (← j.getObjVal? "operation")
  let mixed : Bool ← OracleDecode.decode (← j.getObjVal? "mixed")
  let rootsValid : Bool ← OracleDecode.decode (← j.getObjVal? "rootsValid")
  let knownKeys : Bool ← OracleDecode.decode (← j.getObjVal? "knownKeys")
  let required : Bool ← OracleDecode.decode (← j.getObjVal? "required")
  let kindValid : Bool ← OracleDecode.decode (← j.getObjVal? "kindValid")
  let contentValid : Bool ← OracleDecode.decode (← j.getObjVal? "contentValid")
  let pathValid : Bool ← OracleDecode.decode (← j.getObjVal? "pathValid")
  let attachmentsValid : Bool ← OracleDecode.decode (← j.getObjVal? "attachmentsValid")
  return OracleEncode.encode (legacyAdmission operation mixed rootsValid knownKeys required kindValid contentValid pathValid attachmentsValid)

private def decodePropertyHandler (j : Json) : Except String Json := do
  Codec.object ["input"] j
  let input : String ← OracleDecode.decode (← j.getObjVal? "input")
  return Codec.encodeOptional OracleEncode.encode (decodeProperty input)

private def deferChildrenHandler (j : Json) : Except String Json := do
  Codec.object ["depth", "kind", "count", "descendants", "bytes"] j
  let depth ← Codec.u64 (← j.getObjVal? "depth")
  let kind : String ← OracleDecode.decode (← j.getObjVal? "kind")
  let count ← Codec.u64 (← j.getObjVal? "count")
  let descendants ← Codec.u64 (← j.getObjVal? "descendants")
  let bytes ← Codec.u64 (← j.getObjVal? "bytes")
  return OracleEncode.encode (deferChildren depth kind count descendants bytes)

private def partialPublishRetryableHandler (j : Json) : Except String Json := do
  Codec.object ["succeeded", "retryable"] j
  let succeeded : Bool ← OracleDecode.decode (← j.getObjVal? "succeeded")
  let retryable : Bool ← OracleDecode.decode (← j.getObjVal? "retryable")
  return OracleEncode.encode (partialPublishRetryable succeeded retryable)

private def pagePathValidHandler (j : Json) : Except String Json := do
  Codec.object ["titles"] j
  let titles : List String ← OracleDecode.decode (← j.getObjVal? "titles")
  return OracleEncode.encode (pagePathValid titles 0)

private def readRequestAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["search", "uuidParsed", "knownOperation", "knownKeys", "pageSize", "cursor"] j
  let search : Bool ← OracleDecode.decode (← j.getObjVal? "search")
  let uuidParsed : Bool ← OracleDecode.decode (← j.getObjVal? "uuidParsed")
  let knownOperation : Bool ← OracleDecode.decode (← j.getObjVal? "knownOperation")
  let knownKeys : Bool ← OracleDecode.decode (← j.getObjVal? "knownKeys")
  let pageSize : Option Nat ← OracleDecode.decode (← j.getObjVal? "pageSize")
  let cursor : Option String ← OracleDecode.decode (← j.getObjVal? "cursor")
  return OracleEncode.encode (readRequestAccepted search uuidParsed knownOperation knownKeys pageSize cursor)

private def splitRichTextHandler (j : Json) : Except String Json := do
  Codec.object ["text"] j
  let input : String ← OracleDecode.decode (← j.getObjVal? "text")
  return OracleEncode.encode ((splitRichText input.toList).map String.ofList)

private def normalizeAsciiShapeHandler (j : Json) : Except String Json := do
  Codec.object ["units"] j
  let units ← Codec.u64 (← j.getObjVal? "units")
  let (blocks, first) := normalizeAsciiShape units
  return Json.mkObj [("blocks", Codec.encodeU64 blocks), ("first", Codec.encodeU64 first)]

private def decodeChunkBlock (j : Json) : Except String ChunkBlock := do
  Codec.object ["payload", "bytes", "nested"] j
  let payload : String ← OracleDecode.decode (← j.getObjVal? "payload")
  let bytes ← Codec.u64 (← j.getObjVal? "bytes")
  let nested ← Codec.u64 (← j.getObjVal? "nested")
  return ⟨payload, bytes, nested⟩

private def encodeChunkBlock (b : ChunkBlock) : Json :=
  Json.mkObj [("payload", toJson b.payload), ("bytes", Codec.encodeU64 b.bytes),
    ("nested", Codec.encodeU64 b.nested)]

private def notionBlockChunksHandler (j : Json) : Except String Json := do
  Codec.object ["blocks"] j
  let blocks ← Codec.list decodeChunkBlock (← j.getObjVal? "blocks")
  return Codec.encodeOptional (Codec.encodeList (Codec.encodeList encodeChunkBlock)) (notionBlockChunks blocks)

def entries : List OracleEntry := [
  ⟨"Plugins.Productivity.NotionOps", "normalizeAsciiShape",
    ``NokoSpec.Plugins.Productivity.NotionOps.normalizeAsciiShape, normalizeAsciiShapeHandler,
    [(Json.mkObj [("units", Codec.encodeU64 2001)],
      Json.mkObj [("blocks", Codec.encodeU64 1), ("first", Codec.encodeU64 2)])]⟩,
  ⟨"Plugins.Productivity.NotionOps", "legacyAdmission",
    ``NokoSpec.Plugins.Productivity.NotionOps.legacyAdmission, legacyAdmissionHandler,
    [(Json.mkObj [("operation", toJson ("unknown" : String)), ("mixed", toJson false),
      ("rootsValid", toJson true), ("knownKeys", toJson true), ("required", toJson true),
      ("kindValid", toJson true), ("contentValid", toJson true), ("pathValid", toJson true),
      ("attachmentsValid", toJson true)], toJson ("none" : String))]⟩,
  ⟨"Plugins.Productivity.NotionOps", "decodeProperty",
    ``NokoSpec.Plugins.Productivity.NotionOps.decodeProperty, decodePropertyHandler,
    [(Json.mkObj [("input", toJson ("hello%20world" : String))], toJson ("hello world" : String)),
     (Json.mkObj [("input", toJson ("%FF" : String))], Json.null)]⟩,
  ⟨"Plugins.Productivity.NotionOps", "deferChildren",
    ``NokoSpec.Plugins.Productivity.NotionOps.deferChildren, deferChildrenHandler,
    [(Json.mkObj [("depth", Codec.encodeU64 3), ("kind", toJson ("paragraph" : String)),
      ("count", Codec.encodeU64 1), ("descendants", Codec.encodeU64 1),
      ("bytes", Codec.encodeU64 6)], toJson true)]⟩,
  ⟨"Plugins.Productivity.NotionOps", "notionBlockChunks",
    ``NokoSpec.Plugins.Productivity.NotionOps.notionBlockChunks, notionBlockChunksHandler,
    [(Json.mkObj [("blocks", toJson ([] : List String))], toJson ([] : List String))]⟩,
  ⟨"Plugins.Productivity.NotionOps", "splitRichText",
    ``NokoSpec.Plugins.Productivity.NotionOps.splitRichText, splitRichTextHandler,
    [(Json.mkObj [("text", toJson ("hello" : String))], toJson (["hello"] : List String)),
     (Json.mkObj [("text", toJson ("" : String))], toJson ([""] : List String))]⟩,
  ⟨"Plugins.Productivity.NotionOps", "readRequestAccepted",
    ``NokoSpec.Plugins.Productivity.NotionOps.readRequestAccepted, readRequestAcceptedHandler,
    [(Json.mkObj [("search", toJson false), ("uuidParsed", toJson true),
       ("knownOperation", toJson true), ("knownKeys", toJson true),
       ("pageSize", Json.null), ("cursor", Json.null)], toJson true),
     (Json.mkObj [("search", toJson false), ("uuidParsed", toJson false),
       ("knownOperation", toJson true), ("knownKeys", toJson true),
       ("pageSize", Json.null), ("cursor", Json.null)], toJson false)]⟩,
  ⟨"Plugins.Productivity.NotionOps", "pagePathValid",
    ``NokoSpec.Plugins.Productivity.NotionOps.pagePathValid, pagePathValidHandler,
    [(Json.mkObj [("titles", toJson (["child"] : List String))], toJson true),
     (Json.mkObj [("titles", toJson ([] : List String))], toJson false)]⟩,
  ⟨"Plugins.Productivity.NotionOps", "partialPublishRetryable",
    ``NokoSpec.Plugins.Productivity.NotionOps.partialPublishRetryable, partialPublishRetryableHandler,
    [(Json.mkObj [("succeeded", toJson true), ("retryable", toJson true)], toJson false),
     (Json.mkObj [("succeeded", toJson false), ("retryable", toJson true)], toJson true)]⟩]
end Oracle.Groups.PluginsGP.NotionOps
