import Oracle.Groups.PluginsGP.Codecs.NotionTier
namespace Oracle.Groups.PluginsGP.NotionTier
open Lean Oracle NokoSpec.Plugins.Productivity.NotionTier NokoSpec.Foundation.Httpx
private def obj := Json.mkObj
private def v (k : String) := obj [("kind", toJson k), ("fields", obj [])]
private def b {α : Type} [ToJson α] (x : α) := toJson x
private def s := Json.str
private def notionLinkedCratesHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : NotionRole ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.notionLinkedCrates a)
private def notionAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["role", "a"] j
  let role : NotionRole ← OracleDecode.decode (← j.getObjVal? "role")
  let a : NotionOpKind ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.notionAllows role a)
private def isRetryableNotionRejectionHandler (j : Json) : Except String Json := do
  Codec.object ["status", "code"] j
  let status : Option Nat ← OracleDecode.decode (← j.getObjVal? "status")
  let code : Option String ← OracleDecode.decode (← j.getObjVal? "code")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.isRetryableNotionRejection status code)
private def classifyNotionFailureHandler (j : Json) : Except String Json := do
  Codec.object ["isMutation", "httpxOutcome", "status", "code"] j
  let isMutation : Bool ← OracleDecode.decode (← j.getObjVal? "isMutation")
  let httpxOutcome : Option Outcome ← OracleDecode.decode (← j.getObjVal? "httpxOutcome")
  let status : Option Nat ← OracleDecode.decode (← j.getObjVal? "status")
  let code : Option String ← OracleDecode.decode (← j.getObjVal? "code")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.classifyNotionFailure isMutation httpxOutcome status code)
private def publishPagePartialDispositionHandler (j : Json) : Except String Json := do
  Codec.object ["nonIdempotentSucceeded", "base"] j
  let nonIdempotentSucceeded : Bool ← OracleDecode.decode (← j.getObjVal? "nonIdempotentSucceeded")
  let base : PartialDisposition ← OracleDecode.decode (← j.getObjVal? "base")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.publishPagePartialDisposition nonIdempotentSucceeded base)
private def validPublishChunkHandler (j : Json) : Except String Json := do
  Codec.object ["topBlocks", "totalNestedBlocks", "utf8Bytes"] j
  let topBlocks : Nat ← OracleDecode.decode (← j.getObjVal? "topBlocks")
  let totalNestedBlocks : Nat ← OracleDecode.decode (← j.getObjVal? "totalNestedBlocks")
  let utf8Bytes : Nat ← OracleDecode.decode (← j.getObjVal? "utf8Bytes")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.validPublishChunk topBlocks totalNestedBlocks utf8Bytes)
private def isPathPrefixHandler (j : Json) : Except String Json := do
  Codec.object ["a", "a_1"] j
  let a : PathSegs ← OracleDecode.decode (← j.getObjVal? "a")
  let a_1 : PathSegs ← OracleDecode.decode (← j.getObjVal? "a_1")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.isPathPrefix a a_1)
private def inAnyRootHandler (j : Json) : Except String Json := do
  Codec.object ["roots", "p"] j
  let roots : List PathSegs ← OracleDecode.decode (← j.getObjVal? "roots")
  let p : PathSegs ← OracleDecode.decode (← j.getObjVal? "p")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.inAnyRoot roots p)
private def resolveUploadPathHandler (j : Json) : Except String Json := do
  Codec.object ["workflowWorkingDir", "pluginCwd", "isAbsolute", "target"] j
  let workflowWorkingDir : PathSegs ← OracleDecode.decode (← j.getObjVal? "workflowWorkingDir")
  let pluginCwd : PathSegs ← OracleDecode.decode (← j.getObjVal? "pluginCwd")
  let isAbsolute : Bool ← OracleDecode.decode (← j.getObjVal? "isAbsolute")
  let target : PathSegs ← OracleDecode.decode (← j.getObjVal? "target")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.resolveUploadPath workflowWorkingDir pluginCwd isAbsolute target)
private def hostAuthorizedRootsHandler (j : Json) : Except String Json := do
  Codec.object ["workflowWorkingDir", "artifactDir", "allowedReadRoots"] j
  let workflowWorkingDir : PathSegs ← OracleDecode.decode (← j.getObjVal? "workflowWorkingDir")
  let artifactDir : Option PathSegs ← OracleDecode.decode (← j.getObjVal? "artifactDir")
  let allowedReadRoots : List PathSegs ← OracleDecode.decode (← j.getObjVal? "allowedReadRoots")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.hostAuthorizedRoots workflowWorkingDir artifactDir allowedReadRoots)
private def effectiveUploadRootsHandler (j : Json) : Except String Json := do
  Codec.object ["hostRoots", "baseRoots", "requestedLocalFileRoots"] j
  let hostRoots : List PathSegs ← OracleDecode.decode (← j.getObjVal? "hostRoots")
  let baseRoots : List PathSegs ← OracleDecode.decode (← j.getObjVal? "baseRoots")
  let requestedLocalFileRoots : List PathSegs ← OracleDecode.decode (← j.getObjVal? "requestedLocalFileRoots")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.effectiveUploadRoots hostRoots baseRoots requestedLocalFileRoots)
private def checkConfinedUploadPathHandler (j : Json) : Except String Json := do
  Codec.object ["hostRoots", "baseRoots", "requestedRoots", "targetPath", "isRegularFile", "sizeBytes"] j
  let hostRoots : List PathSegs ← OracleDecode.decode (← j.getObjVal? "hostRoots")
  let baseRoots : List PathSegs ← OracleDecode.decode (← j.getObjVal? "baseRoots")
  let requestedRoots : List PathSegs ← OracleDecode.decode (← j.getObjVal? "requestedRoots")
  let targetPath : PathSegs ← OracleDecode.decode (← j.getObjVal? "targetPath")
  let isRegularFile : Bool ← OracleDecode.decode (← j.getObjVal? "isRegularFile")
  let sizeBytes : Nat ← OracleDecode.decode (← j.getObjVal? "sizeBytes")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.checkConfinedUploadPath hostRoots baseRoots requestedRoots targetPath isRegularFile sizeBytes)
private def safeFilenameHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s : String ← OracleDecode.decode (← j.getObjVal? "s")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.safeFilename s)
private def trustedFileUrlHandler (j : Json) : Except String Json := do
  Codec.object ["scheme", "host", "allowedHosts"] j
  let scheme : String ← OracleDecode.decode (← j.getObjVal? "scheme")
  let host : String ← OracleDecode.decode (← j.getObjVal? "host")
  let allowedHosts : List String ← OracleDecode.decode (← j.getObjVal? "allowedHosts")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.trustedFileUrl scheme host allowedHosts)
private def validRetryAfterHandler (j : Json) : Except String Json := do
  Codec.object ["sec"] j
  let sec : Nat ← OracleDecode.decode (← j.getObjVal? "sec")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.validRetryAfter sec)
private def validatePagePathHandler (j : Json) : Except String Json := do
  Codec.object ["titles", "scanPages"] j
  let titles : List String ← OracleDecode.decode (← j.getObjVal? "titles")
  let scanPages : Nat ← OracleDecode.decode (← j.getObjVal? "scanPages")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.validatePagePath titles scanPages)
private def isLoopbackHostHandler (j : Json) : Except String Json := do
  Codec.object ["h"] j
  let h : String ← OracleDecode.decode (← j.getObjVal? "h")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.isLoopbackHost h)
private def checkLoopbackRequestHandler (j : Json) : Except String Json := do
  Codec.object ["r"] j
  let r : LoopbackReq ← OracleDecode.decode (← j.getObjVal? "r")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.NotionTier.checkLoopbackRequest r)
private def maxUploadBytesHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode maxUploadBytes

def entries : List OracleEntry := [
  -- The fixed 20 MiB cap is 20 × 1024 × 1024 = 20971520; there are no inputs to vary.
  ⟨"Plugins.Productivity.NotionTier", "maxUploadBytes", ``NokoSpec.Plugins.Productivity.NotionTier.maxUploadBytes, maxUploadBytesHandler,
    [(obj [], s "20971520"), (obj [], s "20971520")]⟩,
  -- Reader links read; writer adds write.
  ⟨"Plugins.Productivity.NotionTier", "notionLinkedCrates", ``NokoSpec.Plugins.Productivity.NotionTier.notionLinkedCrates, notionLinkedCratesHandler, [(obj [("a", v "reader")], b [v "core", v "read", v "cli"]), (obj [("a", v "writer")], b [v "core", v "read", v "write", v "cli"])]⟩,
  -- Queries are allowed; readers cannot publish.
  ⟨"Plugins.Productivity.NotionTier", "notionAllows", ``NokoSpec.Plugins.Productivity.NotionTier.notionAllows, notionAllowsHandler, [(obj [("role", v "reader"), ("a", v "queryOp")], b true), (obj [("role", v "reader"), ("a", v "publishPage")], b false)]⟩,
  -- 429 qualifies; 400 without a code does not.
  ⟨"Plugins.Productivity.NotionTier", "isRetryableNotionRejection", ``NokoSpec.Plugins.Productivity.NotionTier.isRetryableNotionRejection, isRetryableNotionRejectionHandler, [(obj [("status", s "429"), ("code", .null)], b true), (obj [("status", s "400"), ("code", .null)], b false)]⟩,
  -- A 429 rejection retries; no outcome is unknown and cannot retry.
  ⟨"Plugins.Productivity.NotionTier", "classifyNotionFailure", ``NokoSpec.Plugins.Productivity.NotionTier.classifyNotionFailure, classifyNotionFailureHandler, [(obj [("isMutation", b true), ("httpxOutcome", v "rejected"), ("status", s "429"), ("code", .null)], obj [("outcome", v "rejected"), ("retryable", b true)]), (obj [("isMutation", b true), ("httpxOutcome", .null), ("status", .null), ("code", .null)], obj [("outcome", v "unknown"), ("retryable", b false)])]⟩,
  -- No successful write preserves disposition; a partial write makes it unknown.
  ⟨"Plugins.Productivity.NotionTier", "publishPagePartialDisposition", ``NokoSpec.Plugins.Productivity.NotionTier.publishPagePartialDisposition, publishPagePartialDispositionHandler, [(obj [("nonIdempotentSucceeded", b false), ("base", obj [("retryable", b true), ("retryAfter", s "1"), ("outcome", v "rejected")])], obj [("retryable", b true), ("retryAfter", s "1"), ("outcome", v "rejected")]), (obj [("nonIdempotentSucceeded", b true), ("base", obj [("retryable", b true), ("retryAfter", s "1"), ("outcome", v "rejected")])], obj [("retryable", b false), ("retryAfter", .null), ("outcome", v "unknown")])]⟩,
  -- Limits are inclusive; 101 top blocks exceeds the limit.
  ⟨"Plugins.Productivity.NotionTier", "validPublishChunk", ``NokoSpec.Plugins.Productivity.NotionTier.validPublishChunk, validPublishChunkHandler, [(obj [("topBlocks", s "100"), ("totalNestedBlocks", s "900"), ("utf8Bytes", s "399488")], b true), (obj [("topBlocks", s "101"), ("totalNestedBlocks", s "0"), ("utf8Bytes", s "0")], b false)]⟩,
  -- Matching first segment is a prefix; a different segment is not.
  ⟨"Plugins.Productivity.NotionTier", "isPathPrefix", ``NokoSpec.Plugins.Productivity.NotionTier.isPathPrefix, isPathPrefixHandler, [(obj [("a", b [s "home"]), ("a_1", b [s "home", s "file"])], b true), (obj [("a", b [s "else"]), ("a_1", b [s "home", s "file"])], b false)]⟩,
  -- A matching root contains the file; an empty root list contains none.
  ⟨"Plugins.Productivity.NotionTier", "inAnyRoot", ``NokoSpec.Plugins.Productivity.NotionTier.inAnyRoot, inAnyRootHandler, [(obj [("roots", b [b [s "home"]]), ("p", b [s "home", s "file"])], b true), (obj [("roots", b ([] : List Json)), ("p", b [s "home", s "file"])], b false)]⟩,
  -- Relative paths join the workflow directory; absolute paths remain unchanged.
  ⟨"Plugins.Productivity.NotionTier", "resolveUploadPath", ``NokoSpec.Plugins.Productivity.NotionTier.resolveUploadPath, resolveUploadPathHandler, [(obj [("workflowWorkingDir", b [s "home"]), ("pluginCwd", b [s "ignored"]), ("isAbsolute", b false), ("target", b [s "file"])], b [s "home", s "file"]), (obj [("workflowWorkingDir", b [s "home"]), ("pluginCwd", b [s "ignored"]), ("isAbsolute", b true), ("target", b [s "file"])], b [s "file"])]⟩,
  -- Artifact directory is appended only when present.
  ⟨"Plugins.Productivity.NotionTier", "hostAuthorizedRoots", ``NokoSpec.Plugins.Productivity.NotionTier.hostAuthorizedRoots, hostAuthorizedRootsHandler, [(obj [("workflowWorkingDir", b [s "home"]), ("artifactDir", b [s "art"]), ("allowedReadRoots", b ([] : List Json))], b [b [s "home"], b [s "art"]]), (obj [("workflowWorkingDir", b [s "home"]), ("artifactDir", .null), ("allowedReadRoots", b ([] : List Json))], b [b [s "home"]])]⟩,
  -- Requested roots must be within a host root.
  ⟨"Plugins.Productivity.NotionTier", "effectiveUploadRoots", ``NokoSpec.Plugins.Productivity.NotionTier.effectiveUploadRoots, effectiveUploadRootsHandler, [(obj [("hostRoots", b [b [s "home"]]), ("baseRoots", b [b [s "home"]]), ("requestedLocalFileRoots", b [b [s "home", s "file"]])], b [b [s "home"], b [s "home", s "file"]]), (obj [("hostRoots", b [b [s "home"]]), ("baseRoots", b [b [s "home"]]), ("requestedLocalFileRoots", b [b [s "else"]])], .null)]⟩,
  -- A regular one-byte file under an allowed root passes; zero bytes fails.
  ⟨"Plugins.Productivity.NotionTier", "checkConfinedUploadPath", ``NokoSpec.Plugins.Productivity.NotionTier.checkConfinedUploadPath, checkConfinedUploadPathHandler, [(obj [("hostRoots", b [b [s "home"]]), ("baseRoots", b [b [s "home"]]), ("requestedRoots", b ([] : List Json)), ("targetPath", b [s "home", s "file"]), ("isRegularFile", b true), ("sizeBytes", s "1")], b true), (obj [("hostRoots", b [b [s "home"]]), ("baseRoots", b [b [s "home"]]), ("requestedRoots", b ([] : List Json)), ("targetPath", b [s "home", s "file"]), ("isRegularFile", b true), ("sizeBytes", s "0")], b false)]⟩,
  -- A plain filename passes; a slash is forbidden.
  ⟨"Plugins.Productivity.NotionTier", "safeFilename", ``NokoSpec.Plugins.Productivity.NotionTier.safeFilename, safeFilenameHandler, [(obj [("s", s "file.txt")], b true), (obj [("s", s "a/b")], b false)]⟩,
  -- HTTPS and an allowed host are both required.
  ⟨"Plugins.Productivity.NotionTier", "trustedFileUrl", ``NokoSpec.Plugins.Productivity.NotionTier.trustedFileUrl, trustedFileUrlHandler, [(obj [("scheme", s "https"), ("host", s "a"), ("allowedHosts", b [s "a"])], b true), (obj [("scheme", s "http"), ("host", s "a"), ("allowedHosts", b [s "a"])], b false)]⟩,
  -- One day is allowed; one second more is rejected.
  ⟨"Plugins.Productivity.NotionTier", "validRetryAfter", ``NokoSpec.Plugins.Productivity.NotionTier.validRetryAfter, validRetryAfterHandler, [(obj [("sec", s "86400")], b true), (obj [("sec", s "86401")], b false)]⟩,
  -- A single title and 100 pages pass; no titles fail.
  ⟨"Plugins.Productivity.NotionTier", "validatePagePath", ``NokoSpec.Plugins.Productivity.NotionTier.validatePagePath, validatePagePathHandler, [(obj [("titles", b [s "Title"]), ("scanPages", s "100")], b true), (obj [("titles", b ([] : List Json)), ("scanPages", s "0")], b false)]⟩,
  -- localhost with a port matches; an external hostname does not.
  ⟨"Plugins.Productivity.NotionTier", "isLoopbackHost", ``NokoSpec.Plugins.Productivity.NotionTier.isLoopbackHost, isLoopbackHostHandler, [(obj [("h", s "localhost:1")], b true), (obj [("h", s "example:1")], b false)]⟩,
  -- A valid loopback POST is allowed; an origin is rejected first.
  ⟨"Plugins.Productivity.NotionTier", "checkLoopbackRequest", ``NokoSpec.Plugins.Productivity.NotionTier.checkLoopbackRequest, checkLoopbackRequestHandler, [(obj [("r", obj [("method", s "POST"), ("path", s "/graphql"), ("host", s "localhost:1"), ("hasOrigin", b false), ("hasTransferEncoding", b false), ("hasContentLength", b true), ("expectedToken", .null), ("authHeader", .null)])], v "allow"), (obj [("r", obj [("method", s "POST"), ("path", s "/graphql"), ("host", s "localhost:1"), ("hasOrigin", b true), ("hasTransferEncoding", b false), ("hasContentLength", b true), ("expectedToken", .null), ("authHeader", .null)])], v "reject403")]⟩,
]
end Oracle.Groups.PluginsGP.NotionTier
