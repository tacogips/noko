import Oracle.Groups.PluginsGP.Codecs.ServiceOps
namespace Oracle.Groups.PluginsGP.ServiceOps
open Lean Oracle NokoSpec.Plugins.Google.ServiceOps
private def obj := Json.mkObj
private def s := Json.str
private def quotaHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : Int ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (quotaAllowed value)
private def failureHandler (j : Json) : Except String Json := do
  Codec.object ["status", "exhausted"] j
  let status : Nat ← OracleDecode.decode (← j.getObjVal? "status")
  let exhausted : Bool ← OracleDecode.decode (← j.getObjVal? "exhausted")
  return OracleEncode.encode (classifyApiKeysFailure status exhausted)
private def segmentHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (validSegment value)
private def allowedHandler (j : Json) : Except String Json := do
  Codec.object ["flags", "allowed"] j
  let flags : List String ← OracleDecode.decode (← j.getObjVal? "flags")
  let allowed : List String ← OracleDecode.decode (← j.getObjVal? "allowed")
  return OracleEncode.encode (checkAllowed flags allowed)
private def scrubHandler (j : Json) : Except String Json := do
  Codec.object ["text", "token"] j
  let text : String ← OracleDecode.decode (← j.getObjVal? "text")
  let token : String ← OracleDecode.decode (← j.getObjVal? "token")
  return OracleEncode.encode (scrubText text token)
private def billingReplayHandler (j : Json) : Except String Json := do
  Codec.object ["tampered", "replay"] j
  let tampered : Bool ← OracleDecode.decode (← j.getObjVal? "tampered")
  let replay : Bool ← OracleDecode.decode (← j.getObjVal? "replay")
  return OracleEncode.encode (billingReplayAllowed tampered replay)
private def credentialHandler (j : Json) : Except String Json := do
  Codec.object ["explicit", "canonical", "legacy", "revoked"] j
  let e : Bool ← OracleDecode.decode (← j.getObjVal? "explicit")
  let c : Bool ← OracleDecode.decode (← j.getObjVal? "canonical")
  let l : Bool ← OracleDecode.decode (← j.getObjVal? "legacy")
  let r : Bool ← OracleDecode.decode (← j.getObjVal? "revoked")
  return OracleEncode.encode (credentialName e c l r)
private def requestHandler (j : Json) : Except String Json := do
  Codec.object ["tier", "project", "tokenPresent"] j
  let tier : String ← OracleDecode.decode (← j.getObjVal? "tier")
  let project : String ← OracleDecode.decode (← j.getObjVal? "project")
  let token : Bool ← OracleDecode.decode (← j.getObjVal? "tokenPresent")
  return OracleEncode.encode (requestSummary tier project token)
private def iamHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  return OracleEncode.encode (iamProjectValid id)
private def inlineHandler (j : Json) : Except String Json := do
  Codec.object ["name", "value"] j
  let name : String ← OracleDecode.decode (← j.getObjVal? "name")
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (inlineFlagValid name value)
private def operationHandler (j : Json) : Except String Json := do
  Codec.object ["name"] j
  let name : String ← OracleDecode.decode (← j.getObjVal? "name")
  return toJson (validOperationName name)
private def pollingHandler (j : Json) : Except String Json := do
  Codec.object ["committed", "pollSucceeded"] j
  let committed : Bool ← OracleDecode.decode (← j.getObjVal? "committed")
  let succeeded : Bool ← OracleDecode.decode (← j.getObjVal? "pollSucceeded")
  return s (match pollingOutcome committed succeeded with
    | .succeeded => "succeeded" | .rejected => "rejected" | .outcomeUnknown => "outcomeUnknown")
def entries : List OracleEntry := [
  ⟨"Plugins.Google.ServiceOps", "validOperationName", ``NokoSpec.Plugins.Google.ServiceOps.validOperationName, operationHandler,
    [(obj [("name", s "operations/../evil")], toJson false), (obj [("name", s "operations/x")], toJson true)]⟩,
  ⟨"Plugins.Google.ServiceOps", "pollingOutcome", ``NokoSpec.Plugins.Google.ServiceOps.pollingOutcome, pollingHandler,
    [(obj [("committed", toJson true), ("pollSucceeded", toJson false)], s "outcomeUnknown")]⟩,
  ⟨"Plugins.Google.ServiceOps", "requestSummary", ``NokoSpec.Plugins.Google.ServiceOps.requestSummary, requestHandler,
    [(obj [("tier", s "read"), ("project", s "p"), ("tokenPresent", toJson true)], s "GET https://serviceusage.googleapis.com/v1/projects/p/services"),
     (obj [("tier", s "remove"), ("project", s ".."), ("tokenPresent", toJson true)], s "invalid")]⟩,
  ⟨"Plugins.Google.ServiceOps", "iamProjectValid", ``NokoSpec.Plugins.Google.ServiceOps.iamProjectValid, iamHandler,
    [(obj [("id", s "project-1")], toJson true), (obj [("id", s "../evil")], toJson false)]⟩,
  ⟨"Plugins.Google.ServiceOps", "inlineFlagValid", ``NokoSpec.Plugins.Google.ServiceOps.inlineFlagValid, inlineHandler,
    [(obj [("name", s "--project"), ("value", s "p")], toJson true), (obj [("name", s "--no-browser"), ("value", s "p")], toJson false)]⟩,
  ⟨"Plugins.Google.ServiceOps", "credentialName", ``NokoSpec.Plugins.Google.ServiceOps.credentialName, credentialHandler,
    [(obj [("explicit", toJson true), ("canonical", toJson true), ("legacy", toJson true), ("revoked", toJson false)], s "explicit"),
     (obj [("explicit", toJson false), ("canonical", toJson false), ("legacy", toJson true), ("revoked", toJson true)], s "missing")]⟩,
  ⟨"Plugins.Google.ServiceOps", "billingReplayAllowed", ``NokoSpec.Plugins.Google.ServiceOps.billingReplayAllowed, billingReplayHandler,
    [(obj [("tampered", toJson false), ("replay", toJson false)], toJson true),
     (obj [("tampered", toJson false), ("replay", toJson true)], toJson false)]⟩,
  ⟨"Plugins.Google.ServiceOps", "scrubText", ``NokoSpec.Plugins.Google.ServiceOps.scrubText, scrubHandler,
    [(obj [("text", s "token=secret"), ("token", s "secret")], s ""),
     (obj [("text", s "public"), ("token", s "secret")], s "public")]⟩,
  ⟨"Plugins.Google.ServiceOps", "checkAllowed", ``NokoSpec.Plugins.Google.ServiceOps.checkAllowed, allowedHandler,
    [(obj [("flags", toJson (["--project"] : List String)), ("allowed", toJson (["--project"] : List String))], toJson true),
     (obj [("flags", toJson (["--scope"] : List String)), ("allowed", toJson ([] : List String))], toJson false)]⟩,
  ⟨"Plugins.Google.ServiceOps", "validSegment", ``NokoSpec.Plugins.Google.ServiceOps.validSegment, segmentHandler,
    [(obj [("value", s "project-1")], toJson true), (obj [("value", s "..")], toJson false)]⟩,
  ⟨"Plugins.Google.ServiceOps", "quotaAllowed", ``NokoSpec.Plugins.Google.ServiceOps.quotaAllowed, quotaHandler,
    [(obj [("value", s "0")], toJson true), (obj [("value", s "-2")], toJson false)]⟩,
  ⟨"Plugins.Google.ServiceOps", "classifyApiKeysFailure", ``NokoSpec.Plugins.Google.ServiceOps.classifyApiKeysFailure, failureHandler,
    [(obj [("status", s "503"), ("exhausted", toJson false)], s "providerError"),
     (obj [("status", s "400"), ("exhausted", toJson true)], s "rateLimited")]⟩]
end Oracle.Groups.PluginsGP.ServiceOps
