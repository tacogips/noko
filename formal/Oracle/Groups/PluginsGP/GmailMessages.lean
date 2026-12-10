import Oracle.Codec.Combinators
import Oracle.Entry
import NokoSpec.Plugins.Google.GmailMessages

namespace Oracle.Groups.PluginsGP.GmailMessages
open Lean Oracle NokoSpec.Plugins.Google.GmailMessages

private def validIdTextHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  let id : String ← OracleDecode.decode (← j.getObjVal? "id")
  return OracleEncode.encode (validIdText id)

private def validHeaderHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (validHeader value)

private def validateAsciiHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (validateAscii value)

private def replyHeadersHandler (j : Json) : Except String Json := do
  Codec.object ["subject", "messageId", "references"] j
  let subject : String ← OracleDecode.decode (← j.getObjVal? "subject")
  let messageId : String ← OracleDecode.decode (← j.getObjVal? "messageId")
  let references : List String ← OracleDecode.decode (← j.getObjVal? "references")
  match replyHeaders subject messageId references with
  | none => return Json.null
  | some (s, i, r) => return Json.mkObj [("subject", toJson s), ("messageId", toJson i),
      ("references", toJson r)]

private def forwardSubjectHandler (j : Json) : Except String Json := do
  Codec.object ["subject"] j
  let subject : String ← OracleDecode.decode (← j.getObjVal? "subject")
  return match forwardSubject subject with
    | none => Json.null
    | some result => toJson result

private def splitMessageHandler (j : Json) : Except String Json := do
  Codec.object ["raw"] j
  let raw : List UInt8 ← OracleDecode.decode (← j.getObjVal? "raw")
  return match splitMessage raw with
    | none => Json.null
    | some (headers, _, body) => Json.mkObj [("headers", OracleEncode.encode headers),
        ("body", OracleEncode.encode body)]

private def applyReplyMetadataHandler (j : Json) : Except String Json := do
  Codec.object ["thread", "subject", "messageId", "references"] j
  let thread : String ← OracleDecode.decode (← j.getObjVal? "thread")
  let subject : String ← OracleDecode.decode (← j.getObjVal? "subject")
  let messageId : String ← OracleDecode.decode (← j.getObjVal? "messageId")
  let references : List String ← OracleDecode.decode (← j.getObjVal? "references")
  return match applyReplyMetadata thread subject messageId references with
    | none => Json.null
    | some (t, s, id, refs) => Json.mkObj [("thread", toJson t), ("subject", toJson s),
        ("messageId", toJson id), ("references", toJson refs)]

private def plainMimeSizeHandler (j : Json) : Except String Json := do
  Codec.object ["subject", "bodyBytes"] j
  let subject : String ← OracleDecode.decode (← j.getObjVal? "subject")
  let bodyBytes : Nat ← OracleDecode.decode (← j.getObjVal? "bodyBytes")
  return match plainMimeSize subject bodyBytes with
    | none => Json.null
    | some size => OracleEncode.encode size

private def multipartArgs (j : Json) : Except String (String × Nat × List Nat) := do
  Codec.object ["subject", "bodyBytes", "attachments"] j
  let subject : String ← OracleDecode.decode (← j.getObjVal? "subject")
  let body : Nat ← OracleDecode.decode (← j.getObjVal? "bodyBytes")
  let attachments : List Nat ← OracleDecode.decode (← j.getObjVal? "attachments")
  return (subject, body, attachments)

private def mimeTotalSizeHandler (j : Json) : Except String Json := do
  let (subject, body, attachments) ← multipartArgs j
  return OracleEncode.encode (mimeTotalSize subject body attachments)

private def boundedMimeSizeHandler (j : Json) : Except String Json := do
  let (subject, body, attachments) ← multipartArgs j
  return match boundedMimeSize subject body attachments with
    | none => Json.null
    | some size => OracleEncode.encode size

def entries : List OracleEntry := [
  ⟨"Plugins.Google.GmailMessages", "mimeTotalSize", ``mimeTotalSize, mimeTotalSizeHandler,
    [(Json.mkObj [("subject", toJson ("" : String)), ("bodyBytes", OracleEncode.encode (0 : Nat)),
      ("attachments", OracleEncode.encode ([0] : List Nat))], OracleEncode.encode (472 : Nat))]⟩,
  ⟨"Plugins.Google.GmailMessages", "boundedMimeSize", ``boundedMimeSize, boundedMimeSizeHandler,
    [(Json.mkObj [("subject", toJson ("" : String)), ("bodyBytes", OracleEncode.encode (0 : Nat)),
      ("attachments", OracleEncode.encode ([0] : List Nat))], OracleEncode.encode (472 : Nat))]⟩,
  ⟨"Plugins.Google.GmailMessages", "plainMimeSize", ``plainMimeSize, plainMimeSizeHandler,
    [(Json.mkObj [("subject", toJson ("" : String)), ("bodyBytes", OracleEncode.encode (0 : Nat))],
      OracleEncode.encode (124 : Nat))]⟩,
  ⟨"Plugins.Google.GmailMessages", "applyReplyMetadata", ``applyReplyMetadata,
    applyReplyMetadataHandler,
    [(Json.mkObj [("thread", toJson ("t" : String)), ("subject", toJson ("" : String)),
        ("messageId", toJson ("id" : String)), ("references", toJson ([] : List String))],
      Json.mkObj [("thread", toJson ("t" : String)), ("subject", toJson ("Re: " : String)),
        ("messageId", toJson ("id" : String)), ("references", toJson (["id"] : List String))])]⟩,
  ⟨"Plugins.Google.GmailMessages", "splitMessage", ``splitMessage, splitMessageHandler,
    [(Json.mkObj [("raw", OracleEncode.encode ([97, 10, 10, 98] : List UInt8))],
      Json.mkObj [("headers", OracleEncode.encode ([97] : List UInt8)),
                  ("body", OracleEncode.encode ([98] : List UInt8))]),
     (Json.mkObj [("raw", OracleEncode.encode ([97] : List UInt8))], Json.null)]⟩,
  ⟨"Plugins.Google.GmailMessages", "forwardSubject", ``forwardSubject, forwardSubjectHandler,
    [(Json.mkObj [("subject", Json.str "hello")], toJson ("Fwd: hello" : String)),
     (Json.mkObj [("subject", Json.str "Fwd: Fwd: hello")], toJson ("Fwd: Fwd: hello" : String))]⟩,
  ⟨"Plugins.Google.GmailMessages", "replyHeaders", ``replyHeaders, replyHeadersHandler,
    [(Json.mkObj [("subject", Json.str "hello"), ("messageId", Json.str "id"),
      ("references", toJson ([] : List String))],
      Json.mkObj [("subject", Json.str "Re: hello"), ("messageId", Json.str "id"),
      ("references", toJson (["id"] : List String))])]⟩,
  ⟨"Plugins.Google.GmailMessages", "validHeader", ``validHeader, validHeaderHandler,
    [(Json.mkObj [("value", Json.str "hello")], toJson true),
     (Json.mkObj [("value", Json.str "bad\nheader")], toJson false)]⟩,
  ⟨"Plugins.Google.GmailMessages", "validateAscii", ``validateAscii, validateAsciiHandler,
    [(Json.mkObj [("value", Json.str "hello")], toJson true),
     (Json.mkObj [("value", Json.str "")], toJson false)]⟩,
  ⟨"Plugins.Google.GmailMessages", "validIdText", ``validIdText, validIdTextHandler,
    [(Json.mkObj [("id", Json.str "abc_123-DEF")], toJson true),
     (Json.mkObj [("id", Json.str "../")], toJson false)]⟩
]
end Oracle.Groups.PluginsGP.GmailMessages
