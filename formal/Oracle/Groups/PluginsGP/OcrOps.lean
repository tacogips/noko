import Oracle.Groups.PluginsGP.Codecs.OcrOps

namespace Oracle.Groups.PluginsGP.OcrOps
open Lean Oracle NokoSpec.Plugins.Productivity.OcrYoutubePolicy
open Oracle.Groups.PluginsGP.OcrYoutubePolicy

private def claimsValidHandler (j : Json) : Except String Json := do
  Codec.object ["issued", "expiry"] j
  let issued : Nat ← OracleDecode.decode (← j.getObjVal? "issued")
  let expiry : Nat ← OracleDecode.decode (← j.getObjVal? "expiry")
  if issued > 9223372036854772207 then throw "issued exceeds signed timestamp range"
  if expiry > 18446744073709551615 then throw "expiry exceeds unsigned timestamp range"
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.claimsValid issued expiry)

private def selectProviderHandler (j : Json) : Except String Json := do
  Codec.object ["profileCount", "productCount"] j
  let profileCount : Nat ← OracleDecode.decode (← j.getObjVal? "profileCount")
  let productCount : Nat ← OracleDecode.decode (← j.getObjVal? "productCount")
  if profileCount > 2 || productCount > 2 then throw "at most two credential types per scope"
  let choice := NokoSpec.Plugins.Productivity.OcrOps.selectProvider profileCount productCount
  return Json.str (match choice with | .profile => "profile" | .product => "product" | .fallback => "fallback" | .conflict => "conflict")

private def executableAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["executable", "tier"] j
  let executable : OcrExecutable ← OracleDecode.decode (← j.getObjVal? "executable")
  let tier : OcrExecutable ← OracleDecode.decode (← j.getObjVal? "tier")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.executableAllows executable tier)

private def discoveryExtraMethodAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["extraMethod"] j
  let extraMethod : Bool ← OracleDecode.decode (← j.getObjVal? "extraMethod")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.discoveryExtraMethodAccepted extraMethod)

private def validPathParameterHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.validPathParameter value)

private def serviceAccountAllowedHandler (j : Json) : Except String Json := do
  Codec.object ["email", "tokenUri"] j
  let email : String ← OracleDecode.decode (← j.getObjVal? "email")
  let tokenUri : Option String ← OracleDecode.decode (← j.getObjVal? "tokenUri")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.serviceAccountAllowed email tokenUri)

private def trustedTokenUriHandler (j : Json) : Except String Json := do
  Codec.object ["tokenUri"] j
  let tokenUri : Option String ← OracleDecode.decode (← j.getObjVal? "tokenUri")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.trustedTokenUri tokenUri)

private def diagnosticSensitiveKeyHandler (j : Json) : Except String Json := do
  Codec.object ["key"] j
  let key : String ← OracleDecode.decode (← j.getObjVal? "key")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.diagnosticSensitiveKey key)

private def diagnosticBearerMessageHandler (j : Json) : Except String Json := do
  Codec.object ["token"] j
  let token : String ← OracleDecode.decode (← j.getObjVal? "token")
  if token.isEmpty || !(token.toList.all (fun c => c.isAlphanum && c.toNat < 128)) then
    throw "token must be nonempty ASCII alphanumeric"
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.diagnosticBearerMessage token)

private def diagnosticBearerContextHandler (j : Json) : Except String Json := do
  Codec.object ["prefix", "token", "suffix"] j
  let before : String ← OracleDecode.decode (← j.getObjVal? "prefix")
  let token : String ← OracleDecode.decode (← j.getObjVal? "token")
  let suffix : String ← OracleDecode.decode (← j.getObjVal? "suffix")
  if token.isEmpty || !(before.toList.all (fun c => c != 'b' && c != 'B')) ||
      !([before, token, suffix].all (fun s => s.toList.all (fun c => c.isAlphanum && c.toNat < 128))) then
    throw "context requires ASCII alphanumeric words and a nonempty token"
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.diagnosticBearerContext before token suffix)

private def errorEnvelopeOutcomeHandler (j : Json) : Except String Json := do
  Codec.object ["cap", "failure"] j
  let cap : OcrCapability ← OracleDecode.decode (← j.getObjVal? "cap")
  let failure : Bool ← OracleDecode.decode (← j.getObjVal? "failure")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.errorEnvelopeOutcome cap failure)

private def deleteAllowsHandler (j : Json) : Except String Json := do
  Codec.object ["cap"] j
  let cap : OcrCapability ← OracleDecode.decode (← j.getObjVal? "cap")
  return OracleEncode.encode (NokoSpec.Plugins.Productivity.OcrOps.deleteAllows cap)

private def variant (name : String) : Json :=
  Json.mkObj [("kind", Json.str name), ("fields", Json.mkObj [])]

private def input (executable tier : String) : Json :=
  Json.mkObj [("executable", variant executable), ("tier", variant tier)]

def entries : List OracleEntry := [
  ⟨"Plugins.Productivity.OcrOps", "diagnosticBearerContext",
    ``NokoSpec.Plugins.Productivity.OcrOps.diagnosticBearerContext, diagnosticBearerContextHandler,
    [(Json.mkObj [("prefix", Json.str "failure"), ("token", Json.str "abc123"), ("suffix", Json.str "retry")], Json.str "failure Bearer [REDACTED] retry"),
     (Json.mkObj [("prefix", Json.str ""), ("token", Json.str "X"), ("suffix", Json.str "")], Json.str " Bearer [REDACTED] ")]⟩,
  ⟨"Plugins.Productivity.OcrOps", "claimsValid",
    ``NokoSpec.Plugins.Productivity.OcrOps.claimsValid, claimsValidHandler,
    [(Json.mkObj [("issued", Json.str "0"), ("expiry", Json.str "3600")], toJson true),
     (Json.mkObj [("issued", Json.str "1"), ("expiry", Json.str "3600")], toJson false)]⟩,
  ⟨"Plugins.Productivity.OcrOps", "trustedTokenUri",
    ``NokoSpec.Plugins.Productivity.OcrOps.trustedTokenUri, trustedTokenUriHandler,
    [(Json.mkObj [("tokenUri", Json.null)], toJson true),
     (Json.mkObj [("tokenUri", Json.str "https://oauth2.googleapis.com/token")], toJson true),
     (Json.mkObj [("tokenUri", Json.str "http://oauth2.googleapis.com/token")], toJson false),
     (Json.mkObj [("tokenUri", Json.str "https://other.invalid/token")], toJson false)]⟩,
  ⟨"Plugins.Productivity.OcrOps", "selectProvider",
    ``NokoSpec.Plugins.Productivity.OcrOps.selectProvider, selectProviderHandler,
    [(Json.mkObj [("profileCount", Json.str "1"), ("productCount", Json.str "1")], Json.str "profile"),
     (Json.mkObj [("profileCount", Json.str "0"), ("productCount", Json.str "2")], Json.str "conflict")]⟩,
  ⟨"Plugins.Productivity.OcrOps", "discoveryExtraMethodAccepted",
    ``NokoSpec.Plugins.Productivity.OcrOps.discoveryExtraMethodAccepted, discoveryExtraMethodAcceptedHandler,
    [(Json.mkObj [("extraMethod", toJson false)], toJson true),
     (Json.mkObj [("extraMethod", toJson true)], toJson false)]⟩,
  ⟨"Plugins.Productivity.OcrOps", "deleteAllows",
    ``NokoSpec.Plugins.Productivity.OcrOps.deleteAllows, deleteAllowsHandler,
    [(Json.mkObj [("cap", variant "reader")], toJson false),
     (Json.mkObj [("cap", variant "deleter")], toJson true)]⟩,
  ⟨"Plugins.Productivity.OcrOps", "validPathParameter",
    ``NokoSpec.Plugins.Productivity.OcrOps.validPathParameter, validPathParameterHandler,
    [(Json.mkObj [("value", Json.str "../secret")], toJson false),
     (Json.mkObj [("value", Json.str "%2F")], toJson true)]⟩,
  ⟨"Plugins.Productivity.OcrOps", "diagnosticBearerMessage",
    ``NokoSpec.Plugins.Productivity.OcrOps.diagnosticBearerMessage, diagnosticBearerMessageHandler,
    [(Json.mkObj [("token", Json.str "abc123")], Json.str "Bearer [REDACTED]"),
     (Json.mkObj [("token", Json.str "XYZ")], Json.str "Bearer [REDACTED]")]⟩,
  ⟨"Plugins.Productivity.OcrOps", "errorEnvelopeOutcome",
    ``NokoSpec.Plugins.Productivity.OcrOps.errorEnvelopeOutcome, errorEnvelopeOutcomeHandler,
    [(Json.mkObj [("cap", variant "reader"), ("failure", toJson true)], toJson false),
     (Json.mkObj [("cap", variant "writer"), ("failure", toJson true)], toJson true)]⟩,
  ⟨"Plugins.Productivity.OcrOps", "diagnosticSensitiveKey",
    ``NokoSpec.Plugins.Productivity.OcrOps.diagnosticSensitiveKey, diagnosticSensitiveKeyHandler,
    [(Json.mkObj [("key", Json.str "Authorization")], toJson true),
     (Json.mkObj [("key", Json.str "access_token")], toJson true),
     (Json.mkObj [("key", Json.str "message")], toJson false)]⟩,
  ⟨"Plugins.Productivity.OcrOps", "serviceAccountAllowed",
    ``NokoSpec.Plugins.Productivity.OcrOps.serviceAccountAllowed, serviceAccountAllowedHandler,
    [(Json.mkObj [("email", Json.str "service@example.invalid"), ("tokenUri", Json.null)], toJson true),
     (Json.mkObj [("email", Json.str "service@example.invalid"), ("tokenUri", Json.str "https://oauth2.googleapis.com/token")], toJson true),
     (Json.mkObj [("email", Json.str "service@example.invalid"), ("tokenUri", Json.str "https://other.invalid/token")], toJson false),
     (Json.mkObj [("email", Json.str "service@example.invalid"), ("tokenUri", Json.str "http://oauth2.googleapis.com/token")], toJson false),
     (Json.mkObj [("email", Json.str ""), ("tokenUri", Json.null)], toJson false)]⟩,
  ⟨"Plugins.Productivity.OcrOps", "executableAllows",
    ``NokoSpec.Plugins.Productivity.OcrOps.executableAllows, executableAllowsHandler,
    [(input "ocrReader" "ocrReader", toJson true),
     (input "ocrReader" "ocrWriter", toJson false)]⟩
]
end Oracle.Groups.PluginsGP.OcrOps
