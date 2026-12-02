import Oracle.Groups.PluginsGP.Codecs.OcrYoutubePolicy
namespace Oracle.Groups.PluginsGP.OcrYoutubePolicy
open Lean Oracle NokoSpec.Plugins.Productivity.OcrYoutubePolicy
private def obj := Json.mkObj
private def s := Json.str
private def b (x : Bool) := toJson x
private def arr (xs : List Json) := toJson xs
private def v (tag : String) := obj [("kind", s tag), ("fields", obj [])]
private def ocrLinkedCratesHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : OcrExecutable ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrLinkedCrates a)
private def classifyOcrMethodHandler (j : Json) : Except String Json := do
  Codec.object ["method", "isBatchDeleteDocuments", "isListDocuments"] j
  let method : OcrHttpMethod ← OracleDecode.decode (← j.getObjVal? "method")
  let isBatchDeleteDocuments : Bool ← OracleDecode.decode (← j.getObjVal? "isBatchDeleteDocuments")
  let isListDocuments : Bool ← OracleDecode.decode (← j.getObjVal? "isListDocuments")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.classifyOcrMethod method isBatchDeleteDocuments isListDocuments)
private def clientAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["clientCap", "methodCap"] j
  let clientCap : OcrCapability ← OracleDecode.decode (← j.getObjVal? "clientCap")
  let methodCap : OcrCapability ← OracleDecode.decode (← j.getObjVal? "methodCap")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.clientAllows clientCap methodCap)
private def ocrHostForLocationHandler (j : Json) : Except String Json := do
  Codec.object ["location"] j
  let location : String ← OracleDecode.decode (← j.getObjVal? "location")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrHostForLocation location)
private def canSpliceRawDocumentHandler (j : Json) : Except String Json := do
  Codec.object ["hasRawDocument", "hasInlineDocument", "hasGcsDocument"] j
  let hasRawDocument : Bool ← OracleDecode.decode (← j.getObjVal? "hasRawDocument")
  let hasInlineDocument : Bool ← OracleDecode.decode (← j.getObjVal? "hasInlineDocument")
  let hasGcsDocument : Bool ← OracleDecode.decode (← j.getObjVal? "hasGcsDocument")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.canSpliceRawDocument hasRawDocument hasInlineDocument hasGcsDocument)
private def ocrAllPagesStepHandler (j : Json) : Except String Json := do
  Codec.object ["cap", "pageCount", "maxPages", "seenTokens", "nextToken"] j
  let cap : OcrCapability ← OracleDecode.decode (← j.getObjVal? "cap")
  let pageCount : Nat ← OracleDecode.decode (← j.getObjVal? "pageCount")
  let maxPages : Nat ← OracleDecode.decode (← j.getObjVal? "maxPages")
  let seenTokens : List String ← OracleDecode.decode (← j.getObjVal? "seenTokens")
  let nextToken : String ← OracleDecode.decode (← j.getObjVal? "nextToken")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrAllPagesStep cap pageCount maxPages seenTokens nextToken)
private def ocrPollStepHandler (j : Json) : Except String Json := do
  Codec.object ["now", "deadline", "interval"] j
  let now : Nat ← OracleDecode.decode (← j.getObjVal? "now")
  let deadline : Nat ← OracleDecode.decode (← j.getObjVal? "deadline")
  let interval : Nat ← OracleDecode.decode (← j.getObjVal? "interval")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrPollStep now deadline interval)
private def jwtClaimsValidHandler (j : Json) : Except String Json := do
  Codec.object ["iat", "exp"] j
  let iat : Nat ← OracleDecode.decode (← j.getObjVal? "iat")
  let exp : Nat ← OracleDecode.decode (← j.getObjVal? "exp")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.jwtClaimsValid iat exp)
private def ocrWriteFailureOutcomeHandler (j : Json) : Except String Json := do
  Codec.object ["cap", "isTransportOr5xx"] j
  let cap : OcrCapability ← OracleDecode.decode (← j.getObjVal? "cap")
  let isTransportOr5xx : Bool ← OracleDecode.decode (← j.getObjVal? "isTransportOr5xx")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrWriteFailureOutcome cap isTransportOr5xx)
private def youtubeLinkedCratesHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : YouTubeExecutable ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubeLinkedCrates a)
private def youtubePinnedExecutableHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : YouTubeAction ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubePinnedExecutable a)
private def youtubeScopeAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["a", "a_1"] j
  let a : YouTubeScope ← OracleDecode.decode (← j.getObjVal? "a")
  let a_1 : YouTubeOpKind ← OracleDecode.decode (← j.getObjVal? "a_1")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubeScopeAllows a a_1)
private def channelGuardHandler (j : Json) : Except String Json := do
  Codec.object ["authenticatedChannelId", "targetChannelId"] j
  let authenticatedChannelId : String ← OracleDecode.decode (← j.getObjVal? "authenticatedChannelId")
  let targetChannelId : String ← OracleDecode.decode (← j.getObjVal? "targetChannelId")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.channelGuard authenticatedChannelId targetChannelId)
private def validUploadSessionUrlHandler (j : Json) : Except String Json := do
  Codec.object ["scheme", "host", "path", "hasUserinfo", "hasPort"] j
  let scheme : String ← OracleDecode.decode (← j.getObjVal? "scheme")
  let host : String ← OracleDecode.decode (← j.getObjVal? "host")
  let path : String ← OracleDecode.decode (← j.getObjVal? "path")
  let hasUserinfo : Bool ← OracleDecode.decode (← j.getObjVal? "hasUserinfo")
  let hasPort : Bool ← OracleDecode.decode (← j.getObjVal? "hasPort")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.validUploadSessionUrl scheme host path hasUserinfo hasPort)
private def validVideoUploadHandler (j : Json) : Except String Json := do
  Codec.object ["sizeBytes", "titleLen", "descBytes"] j
  let sizeBytes : Nat ← OracleDecode.decode (← j.getObjVal? "sizeBytes")
  let titleLen : Nat ← OracleDecode.decode (← j.getObjVal? "titleLen")
  let descBytes : Nat ← OracleDecode.decode (← j.getObjVal? "descBytes")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.validVideoUpload sizeBytes titleLen descBytes)
private def validCaptionUploadHandler (j : Json) : Except String Json := do
  Codec.object ["sizeBytes", "nameLen"] j
  let sizeBytes : Nat ← OracleDecode.decode (← j.getObjVal? "sizeBytes")
  let nameLen : Nat ← OracleDecode.decode (← j.getObjVal? "nameLen")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.validCaptionUpload sizeBytes nameLen)
private def youtubeChunkFailureDecisionHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Oracle.Groups.Common.decisionCodec.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubeChunkFailureDecision)
private def youtubeCredPrecedenceHandler (j : Json) : Except String Json := do
  Codec.object ["hasAccessToken", "hasTokenStoreJson", "hasSavedFile"] j
  let hasAccessToken : Bool ← OracleDecode.decode (← j.getObjVal? "hasAccessToken")
  let hasTokenStoreJson : Bool ← OracleDecode.decode (← j.getObjVal? "hasTokenStoreJson")
  let hasSavedFile : Bool ← OracleDecode.decode (← j.getObjVal? "hasSavedFile")
  return Oracle.Groups.Common.sourceCodec.encode (NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubeCredPrecedence hasAccessToken hasTokenStoreJson hasSavedFile)
def entries : List OracleEntry := [
  -- The reader links read but not write/delete; the deleter adds delete.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "ocrLinkedCrates", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrLinkedCrates, ocrLinkedCratesHandler, [(obj [("a", v "ocrReader")], arr [v "core", v "auth", v "read", v "cli"]), (obj [("a", v "ocrDeleter")], arr [v "core", v "auth", v "read", v "delete", v "cli"])]⟩,
  -- Batch deletion takes precedence over the read method and list flag.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "classifyOcrMethod", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.classifyOcrMethod, classifyOcrMethodHandler, [(obj [("method", v "get"), ("isBatchDeleteDocuments", b false), ("isListDocuments", b false)], v "reader"), (obj [("method", v "get"), ("isBatchDeleteDocuments", b true), ("isListDocuments", b true)], v "deleter")]⟩,
  -- Access requires exact capability equality.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "clientAllows", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.clientAllows, clientAllowsHandler, [(obj [("clientCap", v "reader"), ("methodCap", v "reader")], b true), (obj [("clientCap", v "writer"), ("methodCap", v "deleter")], b false)]⟩,
  -- Global uses the bare host; a regional location is prepended.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "ocrHostForLocation", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrHostForLocation, ocrHostForLocationHandler, [(obj [("location", s "global")], s "documentai.googleapis.com"), (obj [("location", s "us")], s "us-documentai.googleapis.com")]⟩,
  -- Splicing is allowed only when all document forms are absent.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "canSpliceRawDocument", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.canSpliceRawDocument, canSpliceRawDocumentHandler, [(obj [("hasRawDocument", b false), ("hasInlineDocument", b false), ("hasGcsDocument", b false)], b true), (obj [("hasRawDocument", b false), ("hasInlineDocument", b true), ("hasGcsDocument", b false)], b false)]⟩,
  -- A new token below the limit fetches; equality with the limit stops.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "ocrAllPagesStep", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrAllPagesStep, ocrAllPagesStepHandler, [(obj [("cap", v "reader"), ("pageCount", s "1"), ("maxPages", s "3"), ("seenTokens", arr []), ("nextToken", s "next")], v "fetchNext"), (obj [("cap", v "reader"), ("pageCount", s "3"), ("maxPages", s "3"), ("seenTokens", arr []), ("nextToken", s "next")], v "errorPageLimit")]⟩,
  -- The remaining three units cap sleep; at the deadline polling stops.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "ocrPollStep", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrPollStep, ocrPollStepHandler, [(obj [("now", s "7"), ("deadline", s "10"), ("interval", s "5")], s "3"), (obj [("now", s "10"), ("deadline", s "10"), ("interval", s "5")], .null)]⟩,
  -- Expiration must equal issued-at plus 3600.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "jwtClaimsValid", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.jwtClaimsValid, jwtClaimsValidHandler, [(obj [("iat", s "10"), ("exp", s "3610")], b true), (obj [("iat", s "10"), ("exp", s "3609")], b false)]⟩,
  -- Transport failure has unknown outcome for writes, but not reads; neither retries.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "ocrWriteFailureOutcome", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.ocrWriteFailureOutcome, ocrWriteFailureOutcomeHandler, [(obj [("cap", v "writer"), ("isTransportOr5xx", b true)], obj [("outcomeUnknown", b true), ("retry", b false)]), (obj [("cap", v "reader"), ("isTransportOr5xx", b true)], obj [("outcomeUnknown", b false), ("retry", b false)])]⟩,
  -- The full binary adds write to the reader crate set.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "youtubeLinkedCrates", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubeLinkedCrates, youtubeLinkedCratesHandler, [(obj [("a", v "youtubeReader")], arr [v "core", v "read", v "cli"]), (obj [("a", v "youtubeFull")], arr [v "core", v "read", v "write", v "cli"])]⟩,
  -- Collect pins the reader; write pins the full binary.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "youtubePinnedExecutable", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubePinnedExecutable, youtubePinnedExecutableHandler, [(obj [("a", v "collect")], v "youtubeReader"), (obj [("a", v "write")], v "youtubeFull")]⟩,
  -- Readonly admits reads and denies writes.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "youtubeScopeAllows", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubeScopeAllows, youtubeScopeAllowsHandler, [(obj [("a", v "readonly"), ("a_1", v "readOp")], b true), (obj [("a", v "readonly"), ("a_1", v "writeOp")], b false)]⟩,
  -- Equal nonempty channel IDs pass; empty IDs fail even when equal.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "channelGuard", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.channelGuard, channelGuardHandler, [(obj [("authenticatedChannelId", s "x"), ("targetChannelId", s "x")], b true), (obj [("authenticatedChannelId", s ""), ("targetChannelId", s "")], b false)]⟩,
  -- The exact HTTPS endpoint passes; HTTP fails.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "validUploadSessionUrl", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.validUploadSessionUrl, validUploadSessionUrlHandler, [(obj [("scheme", s "https"), ("host", s "www.googleapis.com"), ("path", s "/upload/youtube/v3/videos"), ("hasUserinfo", b false), ("hasPort", b false)], b true), (obj [("scheme", s "http"), ("host", s "www.googleapis.com"), ("path", s "/upload/youtube/v3/videos"), ("hasUserinfo", b false), ("hasPort", b false)], b false)]⟩,
  -- 256 GiB, 100 title characters and 5000 description bytes are inclusive limits; one extra byte fails.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "validVideoUpload", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.validVideoUpload, validVideoUploadHandler, [(obj [("sizeBytes", s "274877906944"), ("titleLen", s "100"), ("descBytes", s "5000")], b true), (obj [("sizeBytes", s "274877906945"), ("titleLen", s "100"), ("descBytes", s "5000")], b false)]⟩,
  -- 100 MiB and 150 characters are inclusive limits; an empty name fails.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "validCaptionUpload", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.validCaptionUpload, validCaptionUploadHandler, [(obj [("sizeBytes", s "104857600"), ("nameLen", s "150")], b true), (obj [("sizeBytes", s "1"), ("nameLen", s "0")], b false)]⟩,
  -- A failed chunk after bytes are sent has an unknown outcome and is not retried.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "youtubeChunkFailureDecision", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubeChunkFailureDecision, youtubeChunkFailureDecisionHandler, [(obj [], v "unknown"), (obj [], v "unknown")]⟩,
  -- An explicit token wins; with no source there is no credential.
  ⟨"Plugins.Productivity.OcrYoutubePolicy", "youtubeCredPrecedence", ``NokoSpec.Plugins.Productivity.OcrYoutubePolicy.youtubeCredPrecedence, youtubeCredPrecedenceHandler, [(obj [("hasAccessToken", b true), ("hasTokenStoreJson", b true), ("hasSavedFile", b true)], v "explicit"), (obj [("hasAccessToken", b false), ("hasTokenStoreJson", b false), ("hasSavedFile", b false)], v "none")]⟩,
]
end Oracle.Groups.PluginsGP.OcrYoutubePolicy
