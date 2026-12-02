import Oracle.Groups.PluginsGP.Codecs.GoogleOAuthScope
namespace Oracle.Groups.PluginsGP.GoogleOAuthScope
open Lean Oracle NokoSpec.Plugins.Google.GoogleOAuthScope
private def obj := Json.mkObj
private def s := Json.str
private def b (x : Bool) := toJson x
private def v (k : String) := obj [("kind", s k), ("fields", obj [])]
private def group (a t : Bool) := obj [("accessToken", b a), ("tokenStoreJson", b t), ("tokenStorePath", b false), ("serviceAccountJson", b false), ("serviceAccountPath", b false)]
private def isWriteScopeHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  let a : OAuthScope ← OracleDecode.decode (← j.getObjVal? "a")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.isWriteScope a)
private def requiredScopesHandler (j : Json) : Except String Json := do
  Codec.object ["p", "r", "sub"] j
  let p : GoogleProduct ← OracleDecode.decode (← j.getObjVal? "p")
  let r : GoogleRole ← OracleDecode.decode (← j.getObjVal? "r")
  let sub : Option MarketingSubProduct ← OracleDecode.decode (← j.getObjVal? "sub")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.requiredScopes p r sub)
private def EnvGroup_activeCountHandler (j : Json) : Except String Json := do
  Codec.object ["g"] j
  let g : EnvGroup ← OracleDecode.decode (← j.getObjVal? "g")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.EnvGroup.activeCount g)
private def selectFromGroupHandler (j : Json) : Except String Json := do
  Codec.object ["g"] j
  let g : EnvGroup ← OracleDecode.decode (← j.getObjVal? "g")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.selectFromGroup g)
private def selectExternalHandler (j : Json) : Except String Json := do
  Codec.object ["profileGroup", "productGroup"] j
  let profileGroup : EnvGroup ← OracleDecode.decode (← j.getObjVal? "profileGroup")
  let productGroup : EnvGroup ← OracleDecode.decode (← j.getObjVal? "productGroup")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.selectExternal profileGroup productGroup)
private def resolveTokenSourceHandler (j : Json) : Except String Json := do
  Codec.object ["hasExternal", "stored", "legacy", "revoked"] j
  let hasExternal : Bool ← OracleDecode.decode (← j.getObjVal? "hasExternal")
  let stored : Bool ← OracleDecode.decode (← j.getObjVal? "stored")
  let legacy : Bool ← OracleDecode.decode (← j.getObjVal? "legacy")
  let revoked : Bool ← OracleDecode.decode (← j.getObjVal? "revoked")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.resolveTokenSource hasExternal stored legacy revoked)
private def tokenRefreshDueHandler (j : Json) : Except String Json := do
  Codec.object ["now", "expiresAt", "margin"] j
  let now : Nat ← OracleDecode.decode (← j.getObjVal? "now")
  let expiresAt : Nat ← OracleDecode.decode (← j.getObjVal? "expiresAt")
  let margin : Nat ← OracleDecode.decode (← j.getObjVal? "margin")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.tokenRefreshDue now expiresAt margin)
private def revokeDecisionHandler (j : Json) : Except String Json := do
  Codec.object ["confirm"] j
  let confirm : Bool ← OracleDecode.decode (← j.getObjVal? "confirm")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.revokeDecision confirm)
private def invalidRaptDecisionHandler (j : Json) : Except String Json := do
  Codec.object ["oauthError", "oauthErrorSubtype"] j
  let oauthError : String ← OracleDecode.decode (← j.getObjVal? "oauthError")
  let oauthErrorSubtype : String ← OracleDecode.decode (← j.getObjVal? "oauthErrorSubtype")
  return OracleEncode.encode (NokoSpec.Plugins.Google.GoogleOAuthScope.invalidRaptDecision oauthError oauthErrorSubtype)
-- Derived from the specification branches: read-only scopes, profile precedence, conflicting credentials, expiry boundary, and confirmation/error matching.
def entries : List OracleEntry := [
  ⟨"Plugins.Google.GoogleOAuthScope", "isWriteScope", ``NokoSpec.Plugins.Google.GoogleOAuthScope.isWriteScope, isWriteScopeHandler, [(obj [("a", v "gmailReadonly")], b false), (obj [("a", v "gmailSend")], b true)]⟩,
  ⟨"Plugins.Google.GoogleOAuthScope", "requiredScopes", ``NokoSpec.Plugins.Google.GoogleOAuthScope.requiredScopes, requiredScopesHandler, [(obj [("p", v "docs"), ("r", v "reader"), ("sub", .null)], toJson [v "documentsReadonly"]), (obj [("p", v "marketing"), ("r", v "reader"), ("sub", .null)], .null)]⟩,
  ⟨"Plugins.Google.GoogleOAuthScope", "EnvGroup.activeCount", ``NokoSpec.Plugins.Google.GoogleOAuthScope.EnvGroup.activeCount, EnvGroup_activeCountHandler, [(obj [("g", group true false)], s "1"), (obj [("g", group false false)], s "0")]⟩,
  ⟨"Plugins.Google.GoogleOAuthScope", "selectFromGroup", ``NokoSpec.Plugins.Google.GoogleOAuthScope.selectFromGroup, selectFromGroupHandler, [(obj [("g", group true false)], obj [("kind", s "ok"), ("value", v "accessToken")]), (obj [("g", group true true)], obj [("kind", s "error"), ("error", v "conflictingSources")])]⟩,
  ⟨"Plugins.Google.GoogleOAuthScope", "selectExternal", ``NokoSpec.Plugins.Google.GoogleOAuthScope.selectExternal, selectExternalHandler, [(obj [("profileGroup", group true false), ("productGroup", group false true)], obj [("kind", s "ok"), ("value", v "accessToken")]), (obj [("profileGroup", group false false), ("productGroup", group false false)], obj [("kind", s "ok"), ("value", .null)])]⟩,
  ⟨"Plugins.Google.GoogleOAuthScope", "resolveTokenSource", ``NokoSpec.Plugins.Google.GoogleOAuthScope.resolveTokenSource, resolveTokenSourceHandler, [(obj [("hasExternal", b true), ("stored", b true), ("legacy", b true), ("revoked", b false)], v "explicit"), (obj [("hasExternal", b false), ("stored", b false), ("legacy", b true), ("revoked", b true)], v "none")]⟩,
  ⟨"Plugins.Google.GoogleOAuthScope", "tokenRefreshDue", ``NokoSpec.Plugins.Google.GoogleOAuthScope.tokenRefreshDue, tokenRefreshDueHandler, [(obj [("now", s "10"), ("expiresAt", s "12"), ("margin", s "2")], b true), (obj [("now", s "10"), ("expiresAt", s "13"), ("margin", s "2")], b false)]⟩,
  ⟨"Plugins.Google.GoogleOAuthScope", "revokeDecision", ``NokoSpec.Plugins.Google.GoogleOAuthScope.revokeDecision, revokeDecisionHandler, [(obj [("confirm", b true)], v "ok"), (obj [("confirm", b false)], v "confirmRequired")]⟩,
  ⟨"Plugins.Google.GoogleOAuthScope", "invalidRaptDecision", ``NokoSpec.Plugins.Google.GoogleOAuthScope.invalidRaptDecision, invalidRaptDecisionHandler, [(obj [("oauthError", s "invalid_grant"), ("oauthErrorSubtype", s "invalid_rapt")], obj [("kind", s "authRequired"), ("fields", obj [("automaticRetry", b false)])]), (obj [("oauthError", s "other"), ("oauthErrorSubtype", s "invalid_rapt")], v "otherError")]⟩,
]
end Oracle.Groups.PluginsGP.GoogleOAuthScope
