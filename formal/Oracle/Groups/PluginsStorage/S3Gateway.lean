import Oracle.Entry
import Oracle.Groups.PluginsStorage.Codecs.S3Gateway

namespace Oracle.Groups.PluginsStorage.S3Gateway
open Lean Oracle NokoSpec.Plugins.Storage.S3Gateway
private def obj := Json.mkObj
private def bucketHandler (j : Json) : Except String Json := do
  Codec.object ["name"] j
  let name : List UInt8 ← OracleDecode.decode (← j.getObjVal? "name")
  return toJson (validBucketName name)
private def keyHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  let key : List UInt8 ← OracleDecode.decode (← j.getObjVal? "key")
  return toJson (validObjectKey key)
private def idHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s : List UInt8 ← OracleDecode.decode (← j.getObjVal? "s")
  return toJson (validSimpleIdentifier s)
private def principalHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s : List UInt8 ← OracleDecode.decode (← j.getObjVal? "s")
  return toJson (parsePrincipalId s)
private def versionHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s : List UInt8 ← OracleDecode.decode (← j.getObjVal? "s")
  return toJson (parseVersionToken s)
private def entityHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s : List UInt8 ← OracleDecode.decode (← j.getObjVal? "s")
  return toJson (parseEntityTag s)
private def errorHandler (j : Json) : Except String Json := do
  Codec.object ["kind"] j
  let kind ← j.getObjValAs? String "kind"
  let error ← match kind with
    | "invalidArgument" => pure BackendError.invalidArgument
    | "invalidBucketName" => pure .invalidBucketName
    | "invalidObjectKey" => pure .invalidObjectKey
    | "noSuchBucket" => pure .noSuchBucket
    | "noSuchKey" => pure .noSuchKey
    | "bucketAlreadyExists" => pure .bucketAlreadyExists
    | "preconditionFailed" => pure .preconditionFailed
    | "notModified" => pure .notModified
    | "invalidRange" => pure .invalidRange
    | "entityTooLarge" => pure .entityTooLarge
    | "checksumMismatch" => pure .checksumMismatch
    | "accessDenied" => pure .accessDenied
    | "unavailable" => pure .unavailable
    | "internal" => pure .internal
    | _ => throw "unknown backend error"
  let (status, code) := mapError error
  return obj [("status", toJson (toString status)), ("code", toJson code)]
private def timestampHandler (j : Json) : Except String Json := do
  Codec.object ["year", "month", "day", "hour", "minute", "second"] j
  let year ← Codec.u64 (← j.getObjVal? "year")
  let month ← Codec.u64 (← j.getObjVal? "month")
  let day ← Codec.u64 (← j.getObjVal? "day")
  let hour ← Codec.u64 (← j.getObjVal? "hour")
  let minute ← Codec.u64 (← j.getObjVal? "minute")
  let second ← Codec.u64 (← j.getObjVal? "second")
  return toJson (validTimestampFields ⟨year, month, day, hour, minute, second⟩)
private def credentialHandler (j : Json) : Except String Json := do
  Codec.object ["id", "secret"] j
  let id : List UInt8 ← OracleDecode.decode (← j.getObjVal? "id")
  let secret : List UInt8 ← OracleDecode.decode (← j.getObjVal? "secret")
  return toJson (validCredentialEntry id secret)
private def listenerHandler (j : Json) : Except String Json := do
  Codec.object ["plaintext", "loopback", "cert", "key"] j
  let p ← j.getObjValAs? Bool "plaintext"
  let l ← j.getObjValAs? Bool "loopback"
  let c ← j.getObjValAs? Bool "cert"
  let k ← j.getObjValAs? Bool "key"
  return toJson (validListener p l c k)
private def chunkHandler (j : Json) : Except String Json := do
  Codec.object ["total", "chunk", "maxObject", "maxChunk"] j
  let total ← Codec.u64 (← j.getObjVal? "total")
  let chunk ← Codec.u64 (← j.getObjVal? "chunk")
  let maxObject ← Codec.u64 (← j.getObjVal? "maxObject")
  let maxChunk ← Codec.u64 (← j.getObjVal? "maxChunk")
  return toJson (acceptChunk total chunk maxObject maxChunk)
private def nextChunkHandler (j : Json) : Except String Json := do
  Codec.object ["total", "chunk", "maxObject", "maxChunk"] j
  let total ← Codec.u64 (← j.getObjVal? "total")
  let chunk ← Codec.optional Codec.u64 (← j.getObjVal? "chunk")
  let maxObject ← Codec.u64 (← j.getObjVal? "maxObject")
  let maxChunk ← Codec.u64 (← j.getObjVal? "maxChunk")
  return match nextChunk total chunk maxObject maxChunk with
    | .endOfInput => obj [("kind", toJson "endOfInput"), ("size", .null), ("newTotal", .null)]
    | .tooLarge => obj [("kind", toJson "tooLarge"), ("size", .null), ("newTotal", .null)]
    | .chunk size newTotal => obj [("kind", toJson "chunk"), ("size", toJson (toString size)), ("newTotal", toJson (toString newTotal))]
private def authHandler (j : Json) : Except String Json := do
  Codec.object ["grants", "principal", "operation", "bucket", "key"] j
  let grants ← Codec.list grantCodec.decode (← j.getObjVal? "grants")
  let principal ← j.getObjValAs? String "principal"
  let operation ← j.getObjValAs? String "operation"
  let bucket ← j.getObjValAs? String "bucket"
  let key : Option String ← OracleDecode.decode (← j.getObjVal? "key")
  return toJson (authorize grants principal operation bucket key)
private def pageHandler (j : Json) : Except String Json := do
  Codec.object ["expected", "actual", "now", "expiry", "canonical", "macOk"] j
  let expected ← scopeCodec.decode (← j.getObjVal? "expected")
  let actual ← scopeCodec.decode (← j.getObjVal? "actual")
  let now ← Codec.u64 (← j.getObjVal? "now")
  let expiry ← Codec.u64 (← j.getObjVal? "expiry")
  let canonical ← j.getObjValAs? Bool "canonical"
  let macOk ← j.getObjValAs? Bool "macOk"
  return toJson (decodePageToken expected actual now expiry canonical macOk)
private def sigHandler (j : Json) : Except String Json := do
  Codec.object ["skew", "ttl", "regionOk", "payload"] j
  let skew ← Codec.u64 (← j.getObjVal? "skew")
  let ttl ← Codec.optional Codec.u64 (← j.getObjVal? "ttl")
  let regionOk ← j.getObjValAs? Bool "regionOk"
  let payload ← payloadCodec.decode (← j.getObjVal? "payload")
  return toJson (sigv4Policy skew ttl regionOk payload)
private def sigHeaderHandler (j : Json) : Except String Json := do
  Codec.object ["skew", "regionOk", "payload", "host", "date", "contentSha", "canonical", "macOk"] j
  let skew ← Codec.u64 (← j.getObjVal? "skew")
  let regionOk ← j.getObjValAs? Bool "regionOk"
  let payload ← payloadCodec.decode (← j.getObjVal? "payload")
  let host ← j.getObjValAs? Bool "host"
  let date ← j.getObjValAs? Bool "date"
  let sha ← j.getObjValAs? Bool "contentSha"
  let canonical ← j.getObjValAs? Bool "canonical"
  let macOk ← j.getObjValAs? Bool "macOk"
  return toJson (verifyInboundHeader skew regionOk payload host date sha canonical macOk)
private def sigPresignedHandler (j : Json) : Except String Json := do
  Codec.object ["futureSkew", "elapsed", "ttl", "regionOk", "payload", "host", "canonical", "macOk"] j
  let futureSkew ← Codec.u64 (← j.getObjVal? "futureSkew")
  let elapsed ← Codec.u64 (← j.getObjVal? "elapsed")
  let ttl ← Codec.u64 (← j.getObjVal? "ttl")
  let regionOk ← j.getObjValAs? Bool "regionOk"
  let payload ← payloadCodec.decode (← j.getObjVal? "payload")
  let host ← j.getObjValAs? Bool "host"
  let canonical ← j.getObjValAs? Bool "canonical"
  let macOk ← j.getObjValAs? Bool "macOk"
  return toJson (verifyInboundPresigned futureSkew elapsed ttl regionOk payload host canonical macOk)
private def scope := obj [("backend", toJson "s3"), ("principal", toJson "p"), ("operation", toJson "get"), ("bucket", toJson "bucket"), ("grantPrefix", toJson ""), ("requestedPrefix", toJson ""), ("delimiter", toJson "/")]
private def pageArgs (now : String) := obj [("expected", scope), ("actual", scope), ("now", toJson now), ("expiry", toJson "10"), ("canonical", toJson true), ("macOk", toJson true)]
private def authArgs := obj [("grants", toJson ([] : List Json)), ("principal", toJson "p"), ("operation", toJson "get"), ("bucket", toJson "bucket"), ("key", .null)]
private def grant := obj [("principal", toJson "p"), ("operation", toJson "get"), ("bucket", toJson "bucket"), ("keyPrefix", .null)]
private def authMatchArgs := obj [("grants", toJson [grant]), ("principal", toJson "p"), ("operation", toJson "get"), ("bucket", toJson "bucket"), ("key", .null)]
private def sigArgs (payload : String) := obj [("skew", toJson "0"), ("ttl", .null), ("regionOk", toJson true), ("payload", obj [("kind", toJson payload), ("fields", obj [])])]
private def sigHeaderArgs (host : Bool) := obj [("skew", toJson "0"), ("regionOk", toJson true), ("payload", obj [("kind", toJson "unsigned"), ("fields", obj [])]), ("host", toJson host), ("date", toJson true), ("contentSha", toJson true), ("canonical", toJson true), ("macOk", toJson true)]
private def sigPresignedArgs (host : Bool) := obj [("futureSkew", toJson "0"), ("elapsed", toJson "0"), ("ttl", toJson "60"), ("regionOk", toJson true), ("payload", obj [("kind", toJson "unsigned"), ("fields", obj [])]), ("host", toJson host), ("canonical", toJson true), ("macOk", toJson true)]
private def bytes (xs : List String) : Json := toJson xs
private def listenerArgs (p l c k : Bool) := obj [("plaintext", toJson p), ("loopback", toJson l), ("cert", toJson c), ("key", toJson k)]
private def chunkArgs (t c m n : String) := obj [("total", toJson t), ("chunk", toJson c), ("maxObject", toJson m), ("maxChunk", toJson n)]

def entries : List OracleEntry := [
  ⟨"Plugins.Storage.S3Gateway", "nextChunk", ``NokoSpec.Plugins.Storage.S3Gateway.nextChunk, nextChunkHandler,
    [(obj [("total", toJson "0"), ("chunk", toJson "1"), ("maxObject", toJson "1"), ("maxChunk", toJson "1")], obj [("kind", toJson "chunk"), ("size", toJson "1"), ("newTotal", toJson "1")]),
     (obj [("total", toJson "0"), ("chunk", .null), ("maxObject", toJson "1"), ("maxChunk", toJson "1")], obj [("kind", toJson "endOfInput"), ("size", .null), ("newTotal", .null)])]⟩,
  ⟨"Plugins.Storage.S3Gateway", "verifyInboundPresigned", ``NokoSpec.Plugins.Storage.S3Gateway.verifyInboundPresigned, sigPresignedHandler,
    [(sigPresignedArgs true, toJson true), (sigPresignedArgs false, toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "verifyInboundHeader", ``NokoSpec.Plugins.Storage.S3Gateway.verifyInboundHeader, sigHeaderHandler,
    [(sigHeaderArgs true, toJson true), (sigHeaderArgs false, toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "validBucketName", ``NokoSpec.Plugins.Storage.S3Gateway.validBucketName, bucketHandler,
    [(obj [("name", bytes ["97", "98", "99"])], toJson true), (obj [("name", bytes ["97"])], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "validObjectKey", ``NokoSpec.Plugins.Storage.S3Gateway.validObjectKey, keyHandler,
    [(obj [("key", bytes ["97"])], toJson true), (obj [("key", bytes [])], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "validSimpleIdentifier", ``NokoSpec.Plugins.Storage.S3Gateway.validSimpleIdentifier, idHandler,
    [(obj [("s", bytes ["97"])], toJson true), (obj [("s", bytes [])], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "parsePrincipalId", ``NokoSpec.Plugins.Storage.S3Gateway.parsePrincipalId, principalHandler,
    [(obj [("s", bytes ["97"])], toJson true), (obj [("s", bytes [])], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "parseVersionToken", ``NokoSpec.Plugins.Storage.S3Gateway.parseVersionToken, versionHandler,
    [(obj [("s", bytes ["97"])], toJson true), (obj [("s", bytes [])], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "parseEntityTag", ``NokoSpec.Plugins.Storage.S3Gateway.parseEntityTag, entityHandler,
    [(obj [("s", bytes ["97"])], toJson true), (obj [("s", bytes [])], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "mapError", ``NokoSpec.Plugins.Storage.S3Gateway.mapError, errorHandler,
    [(obj [("kind", toJson "noSuchKey")], obj [("status", toJson "404"), ("code", toJson "Not Found")]),
     (obj [("kind", toJson "internal")], obj [("status", toJson "500"), ("code", toJson "Internal Server Error")])]⟩,
  ⟨"Plugins.Storage.S3Gateway", "validTimestampFields", ``NokoSpec.Plugins.Storage.S3Gateway.validTimestampFields, timestampHandler,
    [(obj [("year", toJson "2024"), ("month", toJson "2"), ("day", toJson "29"), ("hour", toJson "0"), ("minute", toJson "0"), ("second", toJson "0")], toJson true),
     (obj [("year", toJson "2023"), ("month", toJson "2"), ("day", toJson "29"), ("hour", toJson "0"), ("minute", toJson "0"), ("second", toJson "0")], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "validCredentialEntry", ``NokoSpec.Plugins.Storage.S3Gateway.validCredentialEntry, credentialHandler,
    [(obj [("id", bytes ["97"]), ("secret", bytes (List.replicate 16 "97"))], toJson true), (obj [("id", bytes []), ("secret", bytes [])], toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "validListener", ``NokoSpec.Plugins.Storage.S3Gateway.validListener, listenerHandler,
    [(listenerArgs true true false false, toJson true), (listenerArgs true false true true, toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "acceptChunk", ``NokoSpec.Plugins.Storage.S3Gateway.acceptChunk, chunkHandler,
    [(chunkArgs "0" "1" "1" "1", toJson true), (chunkArgs "1" "1" "1" "1", toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "authorize", ``NokoSpec.Plugins.Storage.S3Gateway.authorize, authHandler,
    [(authArgs, toJson false), (authMatchArgs, toJson true)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "decodePageToken", ``NokoSpec.Plugins.Storage.S3Gateway.decodePageToken, pageHandler,
    [(pageArgs "10", toJson true), (pageArgs "11", toJson false)]⟩,
  ⟨"Plugins.Storage.S3Gateway", "sigv4Policy", ``NokoSpec.Plugins.Storage.S3Gateway.sigv4Policy, sigHandler,
    [(sigArgs "unsigned", toJson true), (sigArgs "streaming", toJson false)]⟩]
end Oracle.Groups.PluginsStorage.S3Gateway
