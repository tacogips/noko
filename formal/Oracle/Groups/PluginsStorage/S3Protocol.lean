import Oracle.Entry
import Oracle.Groups.PluginsStorage.Codecs.S3Protocol

namespace Oracle.Groups.PluginsStorage.S3Protocol
open Lean Oracle NokoSpec.Plugins.Storage.S3Protocol
private def obj := Json.mkObj
private def routeHandler (j : Json) : Except String Json := do
  Codec.object ["method", "hasBucket", "hasKey", "listV2"] j
  let method ← j.getObjValAs? String "method"
  let bucket ← j.getObjValAs? Bool "hasBucket"
  let key ← j.getObjValAs? Bool "hasKey"
  let listV2 ← j.getObjValAs? Bool "listV2"
  return encodeOperation (routeRequest method bucket key listV2)
private def routeRawHandler (j : Json) : Except String Json := do
  Codec.object ["host", "path", "suffixes", "method", "listV2"] j
  let host ← j.getObjValAs? String "host"
  let path ← j.getObjValAs? String "path"
  let suffixes ← j.getObjValAs? (List String) "suffixes"
  let method ← j.getObjValAs? String "method"
  let listV2 ← j.getObjValAs? Bool "listV2"
  return encodeOperation (routeRaw host path suffixes method listV2)
private def targetRawHandler (j : Json) : Except String Json := do
  Codec.object ["host", "path", "suffixes"] j
  let host ← j.getObjValAs? String "host"
  let path ← j.getObjValAs? String "path"
  let suffixes ← j.getObjValAs? (List String) "suffixes"
  return match resolveTargetRaw host path suffixes with
    | none => .null
    | some target => obj [("bucket", OracleEncode.encode target.bucket), ("key", OracleEncode.encode target.key)]
private def escapeHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s ← j.getObjValAs? String "s"
  return toJson (escapeXmlText s)
private def errorHandler (j : Json) : Except String Json := do
  Codec.object ["code", "message"] j
  let code ← j.getObjValAs? String "code"
  let message ← j.getObjValAs? String "message"
  return toJson (encodeError code message)
private def listInput (j : Json) : Except String ListObjectsV2 := do
  Codec.object ["keys", "prefixes", "token", "truncated"] j
  let keys ← j.getObjValAs? (List String) "keys"
  let prefixes ← j.getObjValAs? (List String) "prefixes"
  let token : Option String ← OracleDecode.decode (← j.getObjVal? "token")
  let truncated ← j.getObjValAs? Bool "truncated"
  return ⟨keys.map String.toList, prefixes.map String.toList, token.map String.toList, truncated⟩
private def listResult (x : ListObjectsV2) : Json := obj
  [("keys", toJson (x.keys.map String.ofList)), ("prefixes", toJson (x.prefixes.map String.ofList)),
   ("token", OracleEncode.encode (x.token.map String.ofList)), ("truncated", toJson x.truncated)]
private def listEncodeHandler (j : Json) : Except String Json := do
  return toJson (encodeListObjectsXml (← listInput j))
private def listRoundtripHandler (j : Json) : Except String Json := do
  return listResult (roundtripListObjectsV2 (← listInput j))
private def unescapeHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s ← j.getObjValAs? String "s"
  return OracleEncode.encode (unescapeNamedXmlText s)
private def percentHandler (j : Json) : Except String Json := do
  Codec.object ["bytes"] j
  let bytes : List UInt8 ← OracleDecode.decode (← j.getObjVal? "bytes")
  return OracleEncode.encode (percentDecodeRaw bytes)
private def percentUtf8Handler (j : Json) : Except String Json := do
  Codec.object ["bytes"] j
  let bytes : List UInt8 ← OracleDecode.decode (← j.getObjVal? "bytes")
  return OracleEncode.encode (percentDecodeUtf8 bytes)
private def args (method : String) (bucket key listV2 : Bool) := obj
  [("method", toJson method), ("hasBucket", toJson bucket), ("hasKey", toJson key), ("listV2", toJson listV2)]
private def listArgs (key : String) := obj [("keys", toJson [key]), ("prefixes", toJson ([] : List String)), ("token", .null), ("truncated", toJson false)]
def entries : List OracleEntry := [
  ⟨"Plugins.Storage.S3Protocol", "encodeListObjectsXml", ``NokoSpec.Plugins.Storage.S3Protocol.encodeListObjectsXml, listEncodeHandler,
    [(listArgs "key", toJson (encodeListObjectsXml ⟨["key".toList], [], none, false⟩)),
     (listArgs "<", toJson (encodeListObjectsXml ⟨["<".toList], [], none, false⟩))]⟩,
  ⟨"Plugins.Storage.S3Protocol", "roundtripListObjectsV2", ``NokoSpec.Plugins.Storage.S3Protocol.roundtripListObjectsV2, listRoundtripHandler,
    [(listArgs "key", listArgs "key"), (listArgs "", obj [("keys", toJson ([] : List String)), ("prefixes", toJson ([] : List String)), ("token", .null), ("truncated", toJson false)])]⟩,
  ⟨"Plugins.Storage.S3Protocol", "encodeError", ``NokoSpec.Plugins.Storage.S3Protocol.encodeError, errorHandler,
    [(obj [("code", toJson "A"), ("message", toJson "B")], toJson (encodeError "A" "B")),
     (obj [("code", toJson "<"), ("message", toJson "&")], toJson (encodeError "<" "&"))]⟩,
  ⟨"Plugins.Storage.S3Protocol", "resolveTargetRaw", ``NokoSpec.Plugins.Storage.S3Protocol.resolveTargetRaw, targetRawHandler,
    [(obj [("host", toJson "s3.example"), ("path", toJson "/bucket/key"), ("suffixes", toJson (["s3.example"] : List String))], obj [("bucket", toJson "bucket"), ("key", toJson "key")]),
     (obj [("host", toJson "s3.example"), ("path", toJson "/bucket/%2e%2e/a"), ("suffixes", toJson (["s3.example"] : List String))], .null)]⟩,
  ⟨"Plugins.Storage.S3Protocol", "routeRaw", ``NokoSpec.Plugins.Storage.S3Protocol.routeRaw, routeRawHandler,
    [(obj [("host", toJson "s3.example"), ("path", toJson "/bucket/key"), ("suffixes", toJson (["s3.example"] : List String)), ("method", toJson "GET"), ("listV2", toJson false)], encodeOperation (some .getObject)),
     (obj [("host", toJson "s3.example"), ("path", toJson "/bucket/%2e%2e/a"), ("suffixes", toJson (["s3.example"] : List String)), ("method", toJson "GET"), ("listV2", toJson false)], .null)]⟩,
  ⟨"Plugins.Storage.S3Protocol", "routeRequest", ``NokoSpec.Plugins.Storage.S3Protocol.routeRequest, routeHandler,
    [(args "GET" false false false, encodeOperation (some .listBuckets)), (args "POST" true true false, .null)]⟩,
  ⟨"Plugins.Storage.S3Protocol", "escapeXmlText", ``NokoSpec.Plugins.Storage.S3Protocol.escapeXmlText, escapeHandler,
    [(obj [("s", toJson "a")], toJson "a"), (obj [("s", toJson "<")], toJson "&lt;")]⟩,
  ⟨"Plugins.Storage.S3Protocol", "unescapeNamedXmlText", ``NokoSpec.Plugins.Storage.S3Protocol.unescapeNamedXmlText, unescapeHandler,
    [(obj [("s", toJson "a")], toJson "a"), (obj [("s", toJson "&lt;")], toJson "<")]⟩,
  ⟨"Plugins.Storage.S3Protocol", "percentDecodeRaw", ``NokoSpec.Plugins.Storage.S3Protocol.percentDecodeRaw, percentHandler,
    [(obj [("bytes", toJson ["97"])], toJson ["97"]), (obj [("bytes", toJson ["37"])], .null)]⟩,
  ⟨"Plugins.Storage.S3Protocol", "percentDecodeUtf8", ``NokoSpec.Plugins.Storage.S3Protocol.percentDecodeUtf8, percentUtf8Handler,
    [(obj [("bytes", toJson ["37", "52", "49"])], toJson "A"), (obj [("bytes", toJson ["37", "70", "70"])], .null)]⟩]
end Oracle.Groups.PluginsStorage.S3Protocol
