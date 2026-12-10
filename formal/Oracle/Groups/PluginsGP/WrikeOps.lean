import Oracle.Groups.PluginsGP.Codecs.WrikeOps
import Oracle.Entry

namespace Oracle.Groups.PluginsGP.WrikeOps
open Lean Oracle NokoSpec.Plugins.Productivity.WrikeOps

private def resolverFieldAdmissionHandler (j : Json) : Except String Json := do
  Codec.object ["required", "present", "unknown"] j
  let required : Bool ← OracleDecode.decode (← j.getObjVal? "required")
  let present : Bool ← OracleDecode.decode (← j.getObjVal? "present")
  let unknown : Bool ← OracleDecode.decode (← j.getObjVal? "unknown")
  return OracleEncode.encode (resolverFieldAdmission required present unknown)

private def requestPathAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  return OracleEncode.encode (requestPathAccepted id)

private def exactConfirmationHandler (j : Json) : Except String Json := do
  Codec.object ["responseId", "requestId"] j
  let responseId : String ← OracleDecode.decode (← j.getObjVal? "responseId")
  let requestId : String ← OracleDecode.decode (← j.getObjVal? "requestId")
  return OracleEncode.encode (exactConfirmation responseId requestId)

private def writeExclusiveHandler (j : Json) : Except String Json := do
  Codec.object ["existing"] j
  let existing : Bool ← OracleDecode.decode (← j.getObjVal? "existing")
  return OracleEncode.encode (writeExclusive existing)

private def graphqlLimitsHandler (j : Json) : Except String Json := do
  Codec.object ["roots", "depth"] j
  let roots : Nat ← OracleDecode.decode (← j.getObjVal? "roots")
  let depth : Nat ← OracleDecode.decode (← j.getObjVal? "depth")
  if roots < 1 || roots > 12 || depth < 1 || depth > 10 then
    throw "roots must be 1..12 and depth 1..10"
  return OracleEncode.encode (graphqlLimits roots depth)

private def correlationMarkerHandler (j : Json) : Except String Json := do
  Codec.object ["eventId"] j
  let eventId : String ← OracleDecode.decode (← j.getObjVal? "eventId")
  return OracleEncode.encode (correlationMarker eventId)

private def hasCorrelationHandler (j : Json) : Except String Json := do
  Codec.object ["description", "eventId"] j
  let description : String ← OracleDecode.decode (← j.getObjVal? "description")
  let eventId : String ← OracleDecode.decode (← j.getObjVal? "eventId")
  return OracleEncode.encode (hasCorrelation description eventId)

private def bodyLimitTerminalSpecHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode bodyLimitTerminalSpec

private def oauthDeniedSpecHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode oauthDeniedSpec

def entries : List OracleEntry := [
  ⟨"Plugins.Productivity.WrikeOps", "resolverFieldAdmission",
    ``NokoSpec.Plugins.Productivity.WrikeOps.resolverFieldAdmission, resolverFieldAdmissionHandler,
    [(Json.mkObj [("required", toJson true), ("present", toJson true), ("unknown", toJson false)], toJson true),
     (Json.mkObj [("required", toJson true), ("present", toJson false), ("unknown", toJson false)], toJson false)]⟩,
  ⟨"Plugins.Productivity.WrikeOps", "bodyLimitTerminalSpec",
    ``NokoSpec.Plugins.Productivity.WrikeOps.bodyLimitTerminalSpec, bodyLimitTerminalSpecHandler,
    [(Json.mkObj [], toJson true), (Json.mkObj [], toJson true)]⟩,
  ⟨"Plugins.Productivity.WrikeOps", "oauthDeniedSpec",
    ``NokoSpec.Plugins.Productivity.WrikeOps.oauthDeniedSpec, oauthDeniedSpecHandler,
    [(Json.mkObj [], toJson true), (Json.mkObj [], toJson true)]⟩,
  ⟨"Plugins.Productivity.WrikeOps", "requestPathAccepted",
    ``NokoSpec.Plugins.Productivity.WrikeOps.requestPathAccepted, requestPathAcceptedHandler,
    [(Json.mkObj [("id", Json.str "a/b")], toJson true),
     (Json.mkObj [("id", Json.str "..")], toJson false)]⟩,
  ⟨"Plugins.Productivity.WrikeOps", "exactConfirmation",
    ``NokoSpec.Plugins.Productivity.WrikeOps.exactConfirmation, exactConfirmationHandler,
    [(Json.mkObj [("responseId", Json.str "requested"), ("requestId", Json.str "requested")], toJson true),
     (Json.mkObj [("responseId", Json.str "different"), ("requestId", Json.str "requested")], toJson false)]⟩,
  ⟨"Plugins.Productivity.WrikeOps", "correlationMarker",
    ``NokoSpec.Plugins.Productivity.WrikeOps.correlationMarker, correlationMarkerHandler,
    [(Json.mkObj [("eventId", Json.str "abc")], Json.str "[noko-correlation:abc]"),
     (Json.mkObj [("eventId", Json.str "")], Json.null)]⟩,
  ⟨"Plugins.Productivity.WrikeOps", "hasCorrelation",
    ``NokoSpec.Plugins.Productivity.WrikeOps.hasCorrelation, hasCorrelationHandler,
    [(Json.mkObj [("description", Json.str "before [noko-correlation:abc] after"), ("eventId", Json.str "abc")], toJson true),
     (Json.mkObj [("description", Json.str "[noko-correlation:abcd]"), ("eventId", Json.str "abc")], toJson false)]⟩,
  ⟨"Plugins.Productivity.WrikeOps", "graphqlLimits",
    ``NokoSpec.Plugins.Productivity.WrikeOps.graphqlLimits, graphqlLimitsHandler,
    [(Json.mkObj [("roots", Json.str "10"), ("depth", Json.str "8")], toJson true),
     (Json.mkObj [("roots", Json.str "11"), ("depth", Json.str "8")], toJson false),
     (Json.mkObj [("roots", Json.str "1"), ("depth", Json.str "9")], toJson false)]⟩,
  ⟨"Plugins.Productivity.WrikeOps", "writeExclusive",
    ``NokoSpec.Plugins.Productivity.WrikeOps.writeExclusive, writeExclusiveHandler,
    [(Json.mkObj [("existing", toJson true)], toJson false),
     (Json.mkObj [("existing", toJson false)], toJson false)]⟩]
end Oracle.Groups.PluginsGP.WrikeOps
