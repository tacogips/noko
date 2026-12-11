import Oracle.Entry
import Oracle.Groups.PluginsMessaging.Codecs.Resend

namespace Oracle.Groups.PluginsMessaging.Resend
open Lean Oracle NokoSpec.Plugins.Messaging.Resend
private def obj := Json.mkObj
private def emailHandler (j : Json) : Except String Json := do
  Codec.object ["recipient"] j
  return toJson (emailFixtureAccepted (← j.getObjValAs? String "recipient"))
private def csvHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  return toJson (csvFieldPart (← j.getObjValAs? String "value"))
private def emailEx (s : String) := obj [("recipient", toJson s)]
private def csvEx (s : String) := obj [("value", toJson s)]
private def headersHandler (j : Json) : Except String Json := do
  Codec.object ["id", "timestamp", "signature", "webhookId", "webhookTimestamp", "webhookSignature", "now"] j
  return toJson (syntheticHeaderFamilies (← j.getObjValAs? (Option String) "id")
    (← j.getObjValAs? (Option String) "timestamp") (← j.getObjValAs? (Option String) "signature")
    (← j.getObjValAs? (Option String) "webhookId") (← j.getObjValAs? (Option String) "webhookTimestamp")
    (← j.getObjValAs? (Option String) "webhookSignature") (← j.getObjValAs? Int "now"))
private def headersEx (signature : Option String) := obj [("id", toJson (some "id")),
  ("timestamp", toJson (some "0")), ("signature", toJson signature), ("webhookId", Json.null),
  ("webhookTimestamp", Json.null), ("webhookSignature", Json.null), ("now", toJson (0 : Int))]
private def verifyHandler (j : Json) : Except String Json := do
  Codec.object ["timestamp", "now", "secretValid", "candidates"] j
  return toJson (verifyWebhook (← j.getObjValAs? Int "timestamp")
    (← j.getObjValAs? Int "now") (← j.getObjValAs? Bool "secretValid")
    (← j.getObjValAs? (List (String × Bool)) "candidates"))
private def readerHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson (readerOperations.map (fun (name, path) => obj [("name", toJson name), ("method", toJson "GET"), ("path", toJson path)]))
private def writerHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson (writerOperations.map (fun (name, method, path) =>
    obj [("name", toJson name), ("method", toJson method), ("path", toJson path)]))
private def contactHandler (j : Json) : Except String Json := do
  Codec.object ["identifier", "segment", "audience"] j
  return toJson (contactPath (← j.getObjValAs? (Option String) "identifier")
    (← j.getObjValAs? (Option String) "segment") (← j.getObjValAs? (Option String) "audience"))
private def matchHandler (j : Json) : Except String Json := do
  Codec.object ["words"] j
  return toJson (matchCommand (← j.getObjValAs? (List String) "words"))
private def issuedHandler (j : Json) : Except String Json := do
  Codec.object ["operation", "success", "redactIssued", "field", "activeMatches"] j
  return toJson (issuedSecret (← j.getObjValAs? String "operation")
    (← j.getObjValAs? Bool "success") (← j.getObjValAs? Bool "redactIssued")
    (← j.getObjValAs? String "field") (← j.getObjValAs? Bool "activeMatches"))
private def redactHandler (j : Json) : Except String Json := do
  Codec.object ["secret", "encoded"] j
  return toJson (redactExact (← j.getObjValAs? String "secret") (← j.getObjValAs? Bool "encoded"))
private def environmentHandler (j : Json) : Except String Json := do
  Codec.object ["explicit", "environment"] j
  return toJson (environmentKey (← j.getObjValAs? (Option String) "explicit")
    (← j.getObjValAs? (Option String) "environment"))
private def batchHandler (j : Json) : Except String Json := do
  Codec.object ["recipients", "batch"] j
  return toJson (batchLimits (← j.getObjValAs? Nat "recipients") (← j.getObjValAs? Nat "batch"))
private def verifyEx (now : Int) := obj [("timestamp", toJson (0 : Int)), ("now", toJson now),
  ("secretValid", toJson true), ("candidates", toJson ([("v1", true)] : List (String × Bool)))]
private def batchEx (n : Nat) := obj [("recipients", toJson (1 : Nat)), ("batch", toJson n)]
private def environmentEx (explicit : Option String) := obj [("explicit", toJson explicit), ("environment", toJson (some "env"))]
private def contactEx (s : String) := obj [("identifier", toJson (some s)), ("segment", Json.null), ("audience", Json.null)]
private def matchEx (words : List String) := obj [("words", toJson words)]
private def issuedEx (active : Bool) := obj [("operation", toJson "api-keys create"),
  ("success", toJson true), ("redactIssued", toJson false), ("field", toJson "token"), ("activeMatches", toJson active)]
private def redactEx (encoded : Bool) := obj [("secret", toJson (if encoded then "key" else "42")), ("encoded", toJson encoded)]
def entries : List OracleEntry := [
  ⟨"Plugins.Messaging.Resend", "emailFixtureAccepted", ``NokoSpec.Plugins.Messaging.Resend.emailFixtureAccepted,
    emailHandler, [(emailEx "", toJson false), (emailEx "a@example.invalid", toJson true)]⟩,
  ⟨"Plugins.Messaging.Resend", "csvFieldPart", ``NokoSpec.Plugins.Messaging.Resend.csvFieldPart,
    csvHandler, [(csvEx "", toJson (csvFieldPart "")), (csvEx "a,b", toJson (csvFieldPart "a,b"))]⟩,
  ⟨"Plugins.Messaging.Resend", "verifyHeaders", ``NokoSpec.Plugins.Messaging.Resend.syntheticHeaderFamilies,
    headersHandler, [(headersEx (some "v1,GOOD"), toJson true), (headersEx none, toJson false)]⟩,
  ⟨"Plugins.Messaging.Resend", "writerOperations", ``NokoSpec.Plugins.Messaging.Resend.writerOperations,
    writerHandler, [(obj [], toJson (writerOperations.map (fun (name, method, path) =>
      obj [("name", toJson name), ("method", toJson method), ("path", toJson path)])))]⟩,
  ⟨"Plugins.Messaging.Resend", "issuedSecret", ``NokoSpec.Plugins.Messaging.Resend.issuedSecret,
    issuedHandler, [(issuedEx false, toJson "re_issued"), (issuedEx true, toJson "[REDACTED]")]⟩,
  ⟨"Plugins.Messaging.Resend", "redactExact", ``NokoSpec.Plugins.Messaging.Resend.redactExact,
    redactHandler, [(redactEx false, toJson "x[REDACTED]y"), (redactEx true, toJson "x[REDACTED]y")]⟩,
  ⟨"Plugins.Messaging.Resend", "readerOperations", ``NokoSpec.Plugins.Messaging.Resend.readerOperations,
    readerHandler, [(obj [], toJson (readerOperations.map (fun (name, path) => obj [("name", toJson name), ("method", toJson "GET"), ("path", toJson path)])))]⟩,
  ⟨"Plugins.Messaging.Resend", "contactPath", ``NokoSpec.Plugins.Messaging.Resend.contactPath,
    contactHandler, [(contactEx "a/b", toJson (some "contacts/a%2Fb")), (contactEx "..", Json.null)]⟩,
  ⟨"Plugins.Messaging.Resend", "matchCommand", ``NokoSpec.Plugins.Messaging.Resend.matchCommand,
    matchHandler, [(matchEx ["emails", "get"], toJson (some (("emails get", 2) : String × Nat))), (matchEx ["unknown"], Json.null)]⟩,
  ⟨"Plugins.Messaging.Resend", "environmentKey", ``NokoSpec.Plugins.Messaging.Resend.environmentKey,
    environmentHandler, [(environmentEx none, toJson (some "env")), (environmentEx (some "explicit"), toJson (some "explicit"))]⟩,
  ⟨"Plugins.Messaging.Resend", "verifyWebhook", ``NokoSpec.Plugins.Messaging.Resend.verifyWebhook,
    verifyHandler, [(verifyEx 300, toJson true), (verifyEx 301, toJson false)]⟩,
  ⟨"Plugins.Messaging.Resend", "batchLimits", ``NokoSpec.Plugins.Messaging.Resend.batchLimits,
    batchHandler, [(batchEx 100, toJson true), (batchEx 101, toJson false)]⟩]
end Oracle.Groups.PluginsMessaging.Resend
