import Oracle.Codec.Combinators
import Oracle.Entry
import NokoSpec.Plugins.Google.GmailMailbox

namespace Oracle.Groups.PluginsGP.GmailMailbox
open Lean Oracle NokoSpec.Plugins.Google.GmailMailbox

private def confirmHandler (j : Json) : Except String Json := do
  let fields ← j.getObj?
  if fields.toList.any (fun field => field.1 != "value") then
    throw "unexpected object field"
  let value : Option Bool := match j.getObjVal? "value" with
    | .ok (.bool b) => some b
    | _ => none
  return OracleEncode.encode (confirm value)

private def fixedGetAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["length", "cancelled"] j
  let length : Nat ← OracleDecode.decode (← j.getObjVal? "length")
  let cancelled : Bool ← OracleDecode.decode (← j.getObjVal? "cancelled")
  return OracleEncode.encode (fixedGetAccepted length cancelled)

private def systemLabelHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  return OracleEncode.encode (systemLabel id)

private def canDeleteLabelHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  return OracleEncode.encode (canDeleteLabel id)

private def validIdsHandler (j : Json) : Except String Json := do
  Codec.object ["ids", "max", "required"] j
  let ids : List String ← OracleDecode.decode (← j.getObjVal? "ids")
  let max : Nat ← OracleDecode.decode (← j.getObjVal? "max")
  let required : Bool ← OracleDecode.decode (← j.getObjVal? "required")
  return OracleEncode.encode (validIds ids max required)

private def rateLimited403Handler (j : Json) : Except String Json := do
  Codec.object ["reasons"] j
  let reasons : List String ← OracleDecode.decode (← j.getObjVal? "reasons")
  return OracleEncode.encode (rateLimited403 reasons)

private def planLabelHandler (j : Json) : Except String Json := do
  Codec.object ["update", "id"] j
  let update : Bool ← OracleDecode.decode (← j.getObjVal? "update")
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  return OracleEncode.encode (planLabel update id)

private def confirmedLabelPolicyHandler (j : Json) : Except String Json := do
  Codec.object ["update", "id", "confirmed"] j
  let update : Bool ← OracleDecode.decode (← j.getObjVal? "update")
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  let confirmed : Bool ← OracleDecode.decode (← j.getObjVal? "confirmed")
  return OracleEncode.encode (confirmedLabelPolicy update id confirmed)

private def ingestIdsAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["thread", "labels"] j
  let thread : Option String ← OracleDecode.decode (← j.getObjVal? "thread")
  let labels : List String ← OracleDecode.decode (← j.getObjVal? "labels")
  return OracleEncode.encode (ingestIdsAccepted thread labels)

private def planMailboxAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["operation", "id", "ids", "add", "remove", "confirmed"] j
  let operation : String ← OracleDecode.decode (← j.getObjVal? "operation")
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  let ids : List String ← OracleDecode.decode (← j.getObjVal? "ids")
  let add : List String ← OracleDecode.decode (← j.getObjVal? "add")
  let remove : List String ← OracleDecode.decode (← j.getObjVal? "remove")
  let confirmed : Bool ← OracleDecode.decode (← j.getObjVal? "confirmed")
  return OracleEncode.encode (planMailboxAccepted operation id ids add remove confirmed)

private def malformedPlannerRejectedHandler (j : Json) : Except String Json := do
  Codec.object ["kind", "args"] j
  let kind : String ← OracleDecode.decode (← j.getObjVal? "kind")
  let args ← j.getObjVal? "args"
  let key := if kind == "mailboxId" then "id"
    else if kind == "mailboxIds" then "ids"
    else if kind == "mailboxLabels" then "addLabelIds"
    else if kind == "ingestFile" then "filePath"
    else if kind == "ingestThread" then "threadId" else "labelIds"
  let value := args.getObjVal? key
  let wellTyped := if kind == "mailboxIds" || kind == "mailboxLabels" || kind == "ingestLabels" then
      match value with
      | .ok (.arr xs) => xs.toList.all (fun x => match x with | .str _ => true | _ => false)
      | .ok .null => kind != "mailboxIds"
      | .error _ => kind != "mailboxIds"
      | _ => false
    else match value with
      | .ok (.str _) => true
      | .ok .null => kind == "ingestThread"
      | .error _ => kind == "ingestThread"
      | _ => false
  return OracleEncode.encode (malformedPlannerRejected kind wellTyped)

private def readPathAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["components", "absolute", "symlinks", "isPdf", "size"] j
  let components : List String ← OracleDecode.decode (← j.getObjVal? "components")
  let absolute : Bool ← OracleDecode.decode (← j.getObjVal? "absolute")
  let symlinks : List Bool ← OracleDecode.decode (← j.getObjVal? "symlinks")
  let isPdf : Bool ← OracleDecode.decode (← j.getObjVal? "isPdf")
  let size : Nat ← OracleDecode.decode (← j.getObjVal? "size")
  return OracleEncode.encode (readPathAccepted ⟨"root", components, absolute, symlinks, isPdf, size, 15000000⟩)

private def readOutcomeHandler (j : Json) : Except String Json := do
  Codec.object ["scenario"] j
  let scenario : String ← OracleDecode.decode (← j.getObjVal? "scenario")
  return OracleEncode.encode (readOutcome scenario)

private def ingestFileOutcomeHandler (j : Json) : Except String Json := do
  Codec.object ["operation", "thread", "labels", "length", "separator"] j
  let operation : String ← OracleDecode.decode (← j.getObjVal? "operation")
  let thread : Option String ← OracleDecode.decode (← j.getObjVal? "thread")
  let labels : List String ← OracleDecode.decode (← j.getObjVal? "labels")
  let length : Nat ← OracleDecode.decode (← j.getObjVal? "length")
  let separator : Bool ← OracleDecode.decode (← j.getObjVal? "separator")
  return OracleEncode.encode (ingestFileOutcome operation thread labels length separator)

def entries : List OracleEntry := [
  ⟨"Plugins.Google.GmailMailbox", "malformedPlannerRejected", ``malformedPlannerRejected, malformedPlannerRejectedHandler,
    [(Json.mkObj [("kind", toJson "mailboxId"), ("args", Json.mkObj [])], toJson true)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "readPathAccepted", ``readPathAccepted, readPathAcceptedHandler,
    [(Json.mkObj [("components", toJson ["mail.pdf"]), ("absolute", toJson false),
      ("symlinks", toJson [false]), ("isPdf", toJson true), ("size", OracleEncode.encode (1 : Nat))], toJson true)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "fixedGetAccepted", ``fixedGetAccepted, fixedGetAcceptedHandler,
    [(Json.mkObj [("length", OracleEncode.encode (2 : Nat)), ("cancelled", toJson false)], toJson true),
     (Json.mkObj [("length", OracleEncode.encode (2 : Nat)), ("cancelled", toJson true)], toJson false)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "confirmedLabelPolicy", ``confirmedLabelPolicy, confirmedLabelPolicyHandler,
    [(Json.mkObj [("update", toJson true), ("id", toJson "INBOX"),
      ("confirmed", toJson false)], toJson false)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "ingestFileOutcome", ``ingestFileOutcome, ingestFileOutcomeHandler,
    [(Json.mkObj [("operation", toJson "insertMessage"), ("thread", Json.null),
      ("labels", toJson ([] : List String)), ("length", OracleEncode.encode (4 : Nat)),
      ("separator", toJson true)], toJson "json")]⟩,
  ⟨"Plugins.Google.GmailMailbox", "readOutcome", ``readOutcome, readOutcomeHandler,
    [(Json.mkObj [("scenario", toJson "symlink")], toJson "rejected")]⟩,
  ⟨"Plugins.Google.GmailMailbox", "planMailboxAccepted", ``planMailboxAccepted, planMailboxAcceptedHandler,
    [(Json.mkObj [("operation", toJson "trashMessage"), ("id", toJson "one"),
       ("ids", toJson ([] : List String)), ("add", toJson ([] : List String)),
       ("remove", toJson ([] : List String)), ("confirmed", toJson false)], toJson true)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "planLabel", ``planLabel, planLabelHandler,
    [(Json.mkObj [("update", toJson true), ("id", toJson "INBOX")], toJson false),
     (Json.mkObj [("update", toJson false), ("id", toJson "INBOX")], toJson false)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "ingestIdsAccepted", ``ingestIdsAccepted, ingestIdsAcceptedHandler,
    [(Json.mkObj [("thread", Json.null), ("labels", toJson ["INBOX"])], toJson true)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "confirm", ``confirm, confirmHandler,
    [(Json.mkObj [("value", toJson true)], toJson true),
     (Json.mkObj [("value", Json.null)], toJson false),
     (Json.mkObj [("value", toJson ("true" : String))], toJson false)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "systemLabel", ``systemLabel, systemLabelHandler,
    [(Json.mkObj [("id", toJson "INBOX")], toJson true)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "canDeleteLabel", ``canDeleteLabel, canDeleteLabelHandler,
    [(Json.mkObj [("id", toJson "INBOX")], toJson false)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "validIds", ``validIds, validIdsHandler,
    [(Json.mkObj [("ids", toJson ["one"]), ("max", OracleEncode.encode (1 : Nat)),
                  ("required", toJson true)], toJson true)]⟩,
  ⟨"Plugins.Google.GmailMailbox", "rateLimited403", ``rateLimited403, rateLimited403Handler,
    [(Json.mkObj [("reasons", toJson ["rateLimitExceeded"])], toJson true),
     (Json.mkObj [("reasons", toJson ["rateLimitExceeded", "insufficientPermissions"])], toJson false)]⟩
]
end Oracle.Groups.PluginsGP.GmailMailbox
