import Oracle.Entry
import Oracle.Groups.PluginsSWA.Codecs.S3AnydocPolicy
namespace Oracle.Groups.PluginsSWA.S3AnydocPolicy
open Lean Oracle NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy
private def obj := Json.mkObj
private def v (k : String) := obj [("kind", toJson k), ("fields", obj [])]
private def encodeFormat : Option AnydocFormat → Json
  | none => .null
  | some x => formatCodec.encode x
private def parseHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s ← j.getObjValAs? String "s"
  return encodeFormat (parseFormat s)
private def extensionHandler (j : Json) : Except String Json := do
  Codec.object ["s"] j
  let s ← j.getObjValAs? String "s"
  return encodeFormat (formatFromExtension s)
private def resolveHandler (j : Json) : Except String Json := do
  Codec.object ["explicit", "content", "ext"] j
  let a ← Codec.optional formatCodec.decode (← j.getObjVal? "explicit")
  let b ← Codec.optional formatCodec.decode (← j.getObjVal? "content")
  let c ← Codec.optional formatCodec.decode (← j.getObjVal? "ext")
  return encodeFormat (resolveFormat a b c)
private def truncateHandler (j : Json) : Except String Json := do
  Codec.object ["rawLen", "maxBytes"] j
  let a ← Codec.u64 (← j.getObjVal? "rawLen")
  let b ← Codec.u64 (← j.getObjVal? "maxBytes")
  return Codec.encodeU64 (truncatedLen a b)
private def validKeyHandler (j : Json) : Except String Json := do
  Codec.object ["k"] j
  let k : NokoSpec.Foundation.Fsafe.Path ← OracleDecode.decode (← j.getObjVal? "k")
  return toJson (validS3ObjectKey k)
private def limitsHandler (j : Json) : Except String Json := do
  Codec.object ["l"] j
  let l ← limitsCodec.decode (← j.getObjVal? "l")
  return toJson (validAnydocLimits l)
private def limits (bytes : String) := obj [("maxInputBytes", toJson bytes),
  ("maxMarkdownBytes", toJson "0"), ("maxDocuments", toJson "0")]
-- A single ordinary component is valid, an empty path is not; input limit is 256000000.
private def sigHandler (j : Json) : Except String Json := do
  Codec.object ["i"] j
  let i ← sigV4PolicyInputCodec.decode (← j.getObjVal? "i")
  return toJson (verifySigV4Policy i)
private def authHandler (j : Json) : Except String Json := do
  Codec.object ["grants", "principal", "op", "bucket", "key"] j
  let grants ← Codec.list s3GrantCodec.decode (← j.getObjVal? "grants")
  let principal ← j.getObjValAs? String "principal"
  let op ← j.getObjValAs? String "op"
  let bucket ← j.getObjValAs? String "bucket"
  let key ← j.getObjValAs? String "key"
  return toJson (authorizeS3 grants principal op bucket key)
private def scopeHandler (j : Json) : Except String Json := do
  Codec.object ["e", "a", "now"] j
  let e ← pageTokenScopeCodec.decode (← j.getObjVal? "e")
  let a ← pageTokenScopeCodec.decode (← j.getObjVal? "a")
  let now ← Codec.i64 (← j.getObjVal? "now")
  return toJson (verifyPageTokenScope e a now)
private def sig (payload : String) := obj [("skewAbsSecs", toJson "900"), ("presignedTtlSecs", .null), ("region", toJson "us"), ("acceptedRegions", toJson ["us"]), ("payload", v payload)]
private def scope := obj [("backend", toJson "s3"), ("principal", toJson "p"), ("op", toJson "get"), ("bucket", toJson "b"), ("grantPrefix", toJson ""), ("requestedPrefix", toJson ""), ("delimiter", toJson "/"), ("expiresAt", toJson "10")]
private def grant := obj [("principal", toJson "p"), ("op", toJson "get"), ("bucket", toJson "b"), ("keyPrefix", toJson "a")]
private def authArgs (gs : List Json) := obj [("grants", toJson gs), ("principal", toJson "p"), ("op", toJson "get"), ("bucket", toJson "b"), ("key", toJson "abc")]
-- Matching region and maximum skew permit unsigned payload, but streaming is rejected.
-- A matching prefix grants access; no grants deny it. Expiry includes its boundary.
private def rootHandler (j : Json) : Except String Json := do
  Codec.object ["w"] j
  let w ← rootWalkCheckCodec.decode (← j.getObjVal? "w")
  return match checkRootWalk w with
    | .ok x => obj [("ok", OracleEncode.encode x)]
    | .error e => obj [("error", errorCodec.encode e)]
private def readHandler (j : Json) : Except String Json := do
  Codec.object ["w"] j
  let w ← boundedReadCheckCodec.decode (← j.getObjVal? "w")
  return match checkBoundedRead w with
    | .ok () => obj [("ok", .null)]
    | .error e => obj [("error", errorCodec.encode e)]
private def converterHandler (j : Json) : Except String Json := do
  Codec.object ["mode", "operatorBin", "workflowOverride"] j
  let mode ← modeCodec.decode (← j.getObjVal? "mode")
  let op ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "operatorBin")
  let wf ← Codec.optional (fromJson? (α := String)) (← j.getObjVal? "workflowOverride")
  return match selectConverter mode op wf with
    | .ok x => obj [("ok", converterCodec.encode x)]
    | .error e => obj [("error", errorCodec.encode e)]
private def root (bad : Bool) := obj [("rootAncestorSymlink", toJson bad), ("rootComps", toJson ([] : List Json)), ("relPath", toJson [toJson "97"]), ("encounteredSymlink", toJson false)]
private def readCheck (regular : Bool) := obj [("isRegularFile", toJson regular), ("isSpecialOrFifo", toJson false), ("statSize", toJson "1"), ("streamBytes", toJson "1"), ("maxInputBytes", toJson "1"), ("docCount", toJson "1"), ("maxDocuments", toJson "1")]
-- A safe one-component walk resolves to that component; a root symlink fails first.
-- Equal read limits pass, nonregular files fail; workflow overrides are blocked.
-- XLSX is an excel alias, unknown extensions fail; explicit format takes precedence.
-- Truncation returns the smaller of the raw length and limit.
def entries : List OracleEntry := [
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "checkRootWalk", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.checkRootWalk, rootHandler, [(obj [("w", root false)], obj [("ok", toJson [toJson [toJson "97"]])]), (obj [("w", root true)], obj [("error", v "invalidRoot")])]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "checkBoundedRead", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.checkBoundedRead, readHandler, [(obj [("w", readCheck true)], obj [("ok", .null)]), (obj [("w", readCheck false)], obj [("error", v "notRegular")])]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "selectConverter", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.selectConverter, converterHandler, [(obj [("mode", v "workflowPlugin"), ("operatorBin", .null), ("workflowOverride", .null)], obj [("ok", v "native")]), (obj [("mode", v "workflowPlugin"), ("operatorBin", .null), ("workflowOverride", toJson "x")], obj [("error", v "policyBlocked")])]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "verifySigV4Policy", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.verifySigV4Policy, sigHandler, [(obj [("i", sig "unsignedPayload")], toJson true), (obj [("i", sig "streaming")], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "authorizeS3", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.authorizeS3, authHandler, [(authArgs [grant], toJson true), (authArgs [], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "verifyPageTokenScope", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.verifyPageTokenScope, scopeHandler, [(obj [("e", scope), ("a", scope), ("now", toJson "10")], toJson true), (obj [("e", scope), ("a", scope), ("now", toJson "11")], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "validS3ObjectKey", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.validS3ObjectKey, validKeyHandler, [(obj [("k", toJson [toJson "97"])], toJson true), (obj [("k", toJson ([] : List Json))], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "validAnydocLimits", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.validAnydocLimits, limitsHandler, [(obj [("l", limits "256000000")], toJson true), (obj [("l", limits "256000001")], toJson false)]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "parseFormat", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.parseFormat, parseHandler, [(obj [("s", toJson "XLSX")], v "excel"), (obj [("s", toJson "unknown")], .null)]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "formatFromExtension", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.formatFromExtension, extensionHandler, [(obj [("s", toJson "docm")], v "docx"), (obj [("s", toJson "")], .null)]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "resolveFormat", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.resolveFormat, resolveHandler, [(obj [("explicit", v "pdf"), ("content", v "doc"), ("ext", .null)], v "pdf"), (obj [("explicit", .null), ("content", .null), ("ext", .null)], .null)]⟩,
  ⟨"Plugins.SocialWebApple.S3AnydocPolicy", "truncatedLen", ``NokoSpec.Plugins.SocialWebApple.S3AnydocPolicy.truncatedLen, truncateHandler, [(obj [("rawLen", toJson "10"), ("maxBytes", toJson "5")], toJson "5"), (obj [("rawLen", toJson "0"), ("maxBytes", toJson "5")], toJson "0")]⟩
]
end Oracle.Groups.PluginsSWA.S3AnydocPolicy
