import Oracle.Groups.PluginsGP.Codecs.AnalyticsApis
import Oracle.Entry

namespace Oracle.Groups.PluginsGP.AnalyticsApis
open Lean Oracle NokoSpec.Plugins.Google.AnalyticsApis
open Oracle.Groups.PluginsGP.Codecs.AnalyticsApis

private def permitsUrlHandler (j : Json) : Except String Json := do
  Codec.object ["host", "scheme", "urlHost", "port", "hasUser", "hasPassword"] j
  let host : String ← OracleDecode.decode (← j.getObjVal? "host")
  let url : Url := ⟨← OracleDecode.decode (← j.getObjVal? "scheme"),
    ← OracleDecode.decode (← j.getObjVal? "urlHost"),
    ← OracleDecode.decode (← j.getObjVal? "port"),
    ← OracleDecode.decode (← j.getObjVal? "hasUser"),
    ← OracleDecode.decode (← j.getObjVal? "hasPassword")⟩
  return OracleEncode.encode (permitsUrl host url)

private def permitsRedirectHandler (j : Json) : Except String Json := do
  Codec.object ["host", "isGet", "source", "target"] j
  let host : String ← OracleDecode.decode (← j.getObjVal? "host")
  let isGet : Bool ← OracleDecode.decode (← j.getObjVal? "isGet")
  let source ← decodeUrl (← j.getObjVal? "source")
  let target ← decodeUrl (← j.getObjVal? "target")
  return OracleEncode.encode (permitsRedirect host isGet source target)

private def deleteConfirmHandler (j : Json) : Except String Json := do
  Codec.object ["confirm", "target"] j
  let confirm : String ← OracleDecode.decode (← j.getObjVal? "confirm")
  let target : String ← OracleDecode.decode (← j.getObjVal? "target")
  return OracleEncode.encode (deleteConfirmValid confirm target)

private def scopeMonotoneSpecHandler (j : Json) : Except String Json := do
  Codec.object ["accepted", "granted", "extended"] j
  let accepted : List String ← OracleDecode.decode (← j.getObjVal? "accepted")
  let granted : List String ← OracleDecode.decode (← j.getObjVal? "granted")
  let extended : List String ← OracleDecode.decode (← j.getObjVal? "extended")
  return OracleEncode.encode (scopeMonotoneSpec accepted granted extended)

private def scopeSatisfiedHandler (j : Json) : Except String Json := do
  Codec.object ["accepted", "granted"] j
  let accepted : List String ← OracleDecode.decode (← j.getObjVal? "accepted")
  let granted : List String ← OracleDecode.decode (← j.getObjVal? "granted")
  return OracleEncode.encode (scopeSatisfied accepted granted)

private def matchesResourcePatternHandler (j : Json) : Except String Json := do
  Codec.object ["value", "patterns"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  let patterns : List String ← OracleDecode.decode (← j.getObjVal? "patterns")
  return OracleEncode.encode (matchesResourcePattern value patterns)

private def selectionDepthHandler (j : Json) : Except String Json := do
  Codec.object ["depth", "levels"] j
  let depth : Nat ← OracleDecode.decode (← j.getObjVal? "depth")
  let levels : List Nat ← OracleDecode.decode (← j.getObjVal? "levels")
  return OracleEncode.encode (selectionDepth depth levels)

private def profileIdsAreUniqueHandler (j : Json) : Except String Json := do
  Codec.object ["ids"] j
  let ids : List String ← OracleDecode.decode (← j.getObjVal? "ids")
  return OracleEncode.encode (profileIdsAreUnique ids)

private def knownTierHandler (j : Json) : Except String Json := do
  Codec.object ["field", "mutation"] j
  let field : String ← OracleDecode.decode (← j.getObjVal? "field")
  let mutation : Bool ← OracleDecode.decode (← j.getObjVal? "mutation")
  return OracleEncode.encode (knownTier field mutation)

private def accountRequestHandler (j : Json) : Except String Json := do
  Codec.object ["name"] j
  let name : String ← OracleDecode.decode (← j.getObjVal? "name")
  return OracleEncode.encode (accountRequest name)

private def tierDeniedHandler (j : Json) : Except String Json := do
  Codec.object ["field", "mutation", "tier"] j
  let field : String ← OracleDecode.decode (← j.getObjVal? "field")
  let mutation : Bool ← OracleDecode.decode (← j.getObjVal? "mutation")
  let tier : String ← OracleDecode.decode (← j.getObjVal? "tier")
  return OracleEncode.encode (tierDenied field mutation tier)

private def mutationRequestUnsupportedHandler (j : Json) : Except String Json := do
  Codec.object ["field", "unsupported"] j
  let field : String ← OracleDecode.decode (← j.getObjVal? "field")
  let unsupported : List String ← OracleDecode.decode (← j.getObjVal? "unsupported")
  return OracleEncode.encode (mutationRequestUnsupported field unsupported)

private def mutationRequestOutcomeHandler (j : Json) : Except String Json := do
  Codec.object ["field", "unsupported"] j
  let field : String ← OracleDecode.decode (← j.getObjVal? "field")
  let unsupported : List String ← OracleDecode.decode (← j.getObjVal? "unsupported")
  return OracleEncode.encode (mutationRequestOutcome field unsupported)

private def url (host : String) : Json := Json.mkObj [("scheme", toJson "https"),
  ("host", toJson host), ("port", Json.str "443"), ("hasUser", toJson false),
  ("hasPassword", toJson false)]
private def host := "analyticsadmin.googleapis.com"

def entries : List OracleEntry := [
  ⟨"Plugins.Google.AnalyticsApis", "scopeMonotoneSpec", ``NokoSpec.Plugins.Google.AnalyticsApis.scopeMonotoneSpec,
    scopeMonotoneSpecHandler,
    [(Json.mkObj [("accepted", toJson (["analytics.edit"] : List String)), ("granted", toJson ([] : List String)), ("extended", toJson (["unrelated"] : List String))], toJson true)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "mutationRequestOutcome", ``NokoSpec.Plugins.Google.AnalyticsApis.mutationRequestOutcome,
    mutationRequestOutcomeHandler, [(Json.mkObj [("field", toJson "gtmCreateBuiltInVariable"),
      ("unsupported", toJson (["gtmCreateBuiltInVariable"] : List String))], Json.null)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "tierDenied", ``NokoSpec.Plugins.Google.AnalyticsApis.tierDenied,
    tierDeniedHandler, [(Json.mkObj [("field", toJson "gaDeleteAccount"), ("mutation", toJson true),
      ("tier", toJson "reader")], toJson true)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "mutationRequestUnsupported", ``NokoSpec.Plugins.Google.AnalyticsApis.mutationRequestUnsupported,
    mutationRequestUnsupportedHandler, [(Json.mkObj [("field", toJson "gtmCreateBuiltInVariable"),
      ("unsupported", toJson (["gtmCreateBuiltInVariable"] : List String))], toJson true)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "accountRequest", ``NokoSpec.Plugins.Google.AnalyticsApis.accountRequest,
    accountRequestHandler, [(Json.mkObj [("name", toJson "accounts/123")],
      toJson "https://analyticsadmin.googleapis.com/v1beta/accounts/123"),
      (Json.mkObj [("name", toJson "accounts/..")], Json.null)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "knownTier", ``NokoSpec.Plugins.Google.AnalyticsApis.knownTier,
    knownTierHandler, [(Json.mkObj [("field", toJson "gaDeleteAccount"), ("mutation", toJson true)], toJson "admin"),
      (Json.mkObj [("field", toJson "unknown"), ("mutation", toJson true)], Json.null)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "profileIdsAreUnique", ``NokoSpec.Plugins.Google.AnalyticsApis.profileIdsAreUnique,
    profileIdsAreUniqueHandler, [(Json.mkObj [("ids", toJson (["alpha", "ALPHA"] : List String))], toJson false),
      (Json.mkObj [("ids", toJson (["alpha", "beta"] : List String))], toJson true),
      (Json.mkObj [("ids", toJson (["é"] : List String))], Json.null)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "selectionDepth", ``NokoSpec.Plugins.Google.AnalyticsApis.selectionDepth,
    selectionDepthHandler, [(Json.mkObj [("depth", Json.str "1"),
      ("levels", toJson ([Json.str "7"] : List Json))], toJson true),
      (Json.mkObj [("depth", Json.str "1"),
      ("levels", toJson ([Json.str "8"] : List Json))], toJson false)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "matchesResourcePattern", ``NokoSpec.Plugins.Google.AnalyticsApis.matchesResourcePattern,
    matchesResourcePatternHandler, [(Json.mkObj [("value", toJson "accounts/123"),
      ("patterns", toJson (["accounts/{id}"] : List String))], toJson true),
      (Json.mkObj [("value", toJson "accounts/.."),
      ("patterns", toJson (["accounts/{id}"] : List String))], toJson false)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "permitsUrl", ``NokoSpec.Plugins.Google.AnalyticsApis.permitsUrl,
    permitsUrlHandler, [(Json.mkObj [("host", toJson host), ("scheme", toJson "https"),
      ("urlHost", toJson host), ("port", Json.str "443"), ("hasUser", toJson false),
      ("hasPassword", toJson false)], toJson true)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "permitsRedirect", ``NokoSpec.Plugins.Google.AnalyticsApis.permitsRedirect,
    permitsRedirectHandler, [(Json.mkObj [("host", toJson host), ("isGet", toJson true),
      ("source", url host), ("target", url "evil.example")], toJson false)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "deleteConfirmValid", ``NokoSpec.Plugins.Google.AnalyticsApis.deleteConfirmValid,
    deleteConfirmHandler, [(Json.mkObj [("confirm", toJson "a"), ("target", toJson "a")], toJson true),
      (Json.mkObj [("confirm", toJson ""), ("target", toJson "")], toJson false)]⟩,
  ⟨"Plugins.Google.AnalyticsApis", "scopeSatisfied", ``NokoSpec.Plugins.Google.AnalyticsApis.scopeSatisfied,
    scopeSatisfiedHandler, [(Json.mkObj [("accepted", toJson (["analytics"] : List String)),
      ("granted", toJson (["https://www.googleapis.com/auth/analytics"] : List String))], toJson true)]⟩
]
end Oracle.Groups.PluginsGP.AnalyticsApis
