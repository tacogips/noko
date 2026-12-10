import NokoSpec.Plugins.Google.CalendarDocsApis
import Oracle.Codec.Combinators
import Oracle.Entry
import Oracle.Groups.PluginsGP.Codecs.CalendarDocsApis

namespace Oracle.Groups.PluginsGP.CalendarDocsApis
open Lean Oracle NokoSpec.Plugins.Google.CalendarDocsApis

private def calendarEndpointSegmentHandler (j : Json) : Except String Json := do
  Codec.object ["calendar"] j
  let calendar : String ← OracleDecode.decode (← j.getObjVal? "calendar")
  return OracleEncode.encode (calendarEndpointSegment calendar)

private def exhaustedProviderFailureSpecHandler (j : Json) : Except String Json := do
  Codec.object ["notDispatched"] j
  let notDispatched : Bool ← OracleDecode.decode (← j.getObjVal? "notDispatched")
  return OracleEncode.encode (exhaustedProviderFailureSpec notDispatched)

private def readerRejectsMutationHandler (j : Json) : Except String Json := do
  Codec.object ["args"] j
  let args : List String ← OracleDecode.decode (← j.getObjVal? "args")
  return OracleEncode.encode (readerRejectsMutation args)

private def inlineLimitsHandler (j : Json) : Except String Json := do
  Codec.object ["concurrency", "queue", "responseBytes"] j
  let concurrency : Nat ← OracleDecode.decode (← j.getObjVal? "concurrency")
  let queue : Nat ← OracleDecode.decode (← j.getObjVal? "queue")
  let responseBytes : Nat ← OracleDecode.decode (← j.getObjVal? "responseBytes")
  return OracleEncode.encode (inlineLimits concurrency queue responseBytes)

private def pageLimitHandler (j : Json) : Except String Json := do
  Codec.object ["n"] j
  let n : Nat ← OracleDecode.decode (← j.getObjVal? "n")
  return OracleEncode.encode (pageLimit n)

private def defaultPageLimitHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode defaultPageLimit

private def ioCauseHandler (j : Json) : Except String Json := do
  let kind ← Codecs.CalendarDocsApis.decodeIoKind j
  return OracleEncode.encode (ioCause kind)

private def nextOffsetHandler (j : Json) : Except String Json := do
  Codec.object ["range", "offset", "total"] j
  let range : Option String ← OracleDecode.decode (← j.getObjVal? "range")
  let offset : Nat ← OracleDecode.decode (← j.getObjVal? "offset")
  let total : Nat ← OracleDecode.decode (← j.getObjVal? "total")
  return OracleEncode.encode (nextOffset range offset total)

private def calendarBaseAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["scheme", "loopback", "hasHost", "clean"] j
  let scheme : String ← OracleDecode.decode (← j.getObjVal? "scheme")
  let loopback : Bool ← OracleDecode.decode (← j.getObjVal? "loopback")
  let hasHost : Bool ← OracleDecode.decode (← j.getObjVal? "hasHost")
  let clean : Bool ← OracleDecode.decode (← j.getObjVal? "clean")
  return OracleEncode.encode (calendarBaseAccepted scheme loopback hasHost clean)

private def calendarBaseSpecHandler (j : Json) : Except String Json := do
  Codec.object ["scheme", "host", "loopback", "hasHost", "clean"] j
  let scheme : String ← OracleDecode.decode (← j.getObjVal? "scheme")
  let host : String ← OracleDecode.decode (← j.getObjVal? "host")
  let loopback : Bool ← OracleDecode.decode (← j.getObjVal? "loopback")
  let hasHost : Bool ← OracleDecode.decode (← j.getObjVal? "hasHost")
  let clean : Bool ← OracleDecode.decode (← j.getObjVal? "clean")
  return OracleEncode.encode (calendarBaseSpec scheme host loopback hasHost clean)

private def freeBusySpecHandler (j : Json) : Except String Json := do
  Codec.object ["start", "finish", "items", "maximum", "itemsValid", "optionsValid"] j
  let start : Nat ← OracleDecode.decode (← j.getObjVal? "start")
  let finish : Nat ← OracleDecode.decode (← j.getObjVal? "finish")
  let items : Nat ← OracleDecode.decode (← j.getObjVal? "items")
  let maximum : Nat ← OracleDecode.decode (← j.getObjVal? "maximum")
  let itemsValid : Bool ← OracleDecode.decode (← j.getObjVal? "itemsValid")
  let optionsValid : Bool ← OracleDecode.decode (← j.getObjVal? "optionsValid")
  return OracleEncode.encode (freeBusySpec start finish items maximum itemsValid optionsValid)

private def freeBusyAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["start", "finish", "items", "itemsValid", "optionsValid"] j
  let start : Nat ← OracleDecode.decode (← j.getObjVal? "start")
  let finish : Nat ← OracleDecode.decode (← j.getObjVal? "finish")
  let items : Nat ← OracleDecode.decode (← j.getObjVal? "items")
  let itemsValid : Bool ← OracleDecode.decode (← j.getObjVal? "itemsValid")
  let optionsValid : Bool ← OracleDecode.decode (← j.getObjVal? "optionsValid")
  return OracleEncode.encode (freeBusyAccepted start finish items itemsValid optionsValid)

private def docScopeHandler (j : Json) : Except String Json := do
  Codec.object ["product", "role"] j
  let product : String ← OracleDecode.decode (← j.getObjVal? "product")
  let role : String ← OracleDecode.decode (← j.getObjVal? "role")
  return OracleEncode.encode (docScope product role)

private def docCommandsHandler (j : Json) : Except String Json := do
  Codec.object ["product", "role"] j
  let product : String ← OracleDecode.decode (← j.getObjVal? "product")
  let role : String ← OracleDecode.decode (← j.getObjVal? "role")
  return OracleEncode.encode (docCommands product role)

private def authorizeCommandHandler (j : Json) : Except String Json := do
  Codec.object ["catalog", "command"] j
  let catalog : List String ← OracleDecode.decode (← j.getObjVal? "catalog")
  let command : String ← OracleDecode.decode (← j.getObjVal? "command")
  return OracleEncode.encode (authorizeCommand catalog command)

private def pagesFromSourceHandler (j : Json) : Except String Json := do
  Codec.object ["pages", "limit"] j
  let pages : List String ← OracleDecode.decode (← j.getObjVal? "pages")
  let limit : Nat ← OracleDecode.decode (← j.getObjVal? "limit")
  return OracleEncode.encode (pagesFromSource pages limit)

private def uploadSessionAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["scheme", "host", "clean"] j
  let scheme : String ← OracleDecode.decode (← j.getObjVal? "scheme")
  let host : String ← OracleDecode.decode (← j.getObjVal? "host")
  let clean : Bool ← OracleDecode.decode (← j.getObjVal? "clean")
  return OracleEncode.encode (uploadSessionAccepted scheme host clean)

def entries : List OracleEntry := [
  ⟨"Plugins.Google.CalendarDocsApis", "calendarBaseSpec", ``NokoSpec.Plugins.Google.CalendarDocsApis.calendarBaseSpec,
    calendarBaseSpecHandler,
    [(Json.mkObj [("scheme", Json.str "https"), ("host", Json.str "googleapis.com.evil"), ("loopback", toJson false), ("hasHost", toJson true), ("clean", toJson true)], toJson false)]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "freeBusySpec", ``NokoSpec.Plugins.Google.CalendarDocsApis.freeBusySpec,
    freeBusySpecHandler,
    [(Json.mkObj [("start", Json.str "0"), ("finish", Json.str "11"), ("items", Json.str "1"), ("maximum", Json.str "10"), ("itemsValid", toJson true), ("optionsValid", toJson true)], toJson false)]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "docScope", ``NokoSpec.Plugins.Google.CalendarDocsApis.docScope,
    docScopeHandler,
    [(Json.mkObj [("product", Json.str "docs"), ("role", Json.str "writer")],
      OracleEncode.encode (some "https://www.googleapis.com/auth/documents" : Option String))]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "docCommands", ``NokoSpec.Plugins.Google.CalendarDocsApis.docCommands,
    docCommandsHandler,
    [(Json.mkObj [("product", Json.str "docs"), ("role", Json.str "reader")],
      toJson (["document get"] : List String))]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "exhaustedProviderFailureSpec", ``NokoSpec.Plugins.Google.CalendarDocsApis.exhaustedProviderFailureSpec,
    exhaustedProviderFailureSpecHandler,
    [(Json.mkObj [("notDispatched", toJson true)], Json.str "provider_error"),
     (Json.mkObj [("notDispatched", toJson false)], Json.str "outcome_unknown")]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "calendarEndpointSegment", ``NokoSpec.Plugins.Google.CalendarDocsApis.calendarEndpointSegment,
    calendarEndpointSegmentHandler,
    [(Json.mkObj [("calendar", Json.str "a/b")], OracleEncode.encode (some "a%2Fb" : Option String)),
     (Json.mkObj [("calendar", Json.str "..")], OracleEncode.encode (none : Option String))]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "calendarBaseAccepted", ``NokoSpec.Plugins.Google.CalendarDocsApis.calendarBaseAccepted,
    calendarBaseAcceptedHandler,
    [(Json.mkObj [("scheme", Json.str "https"), ("loopback", toJson false), ("hasHost", toJson true), ("clean", toJson true)], toJson true)]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "freeBusyAccepted", ``NokoSpec.Plugins.Google.CalendarDocsApis.freeBusyAccepted,
    freeBusyAcceptedHandler,
    [(Json.mkObj [("start", Json.str "0"), ("finish", Json.str "1"), ("items", Json.str "1"), ("itemsValid", toJson true), ("optionsValid", toJson true)], toJson true)]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "authorizeCommand", ``NokoSpec.Plugins.Google.CalendarDocsApis.authorizeCommand,
    authorizeCommandHandler,
    [(Json.mkObj [("catalog", toJson (["document get"] : List String)), ("command", Json.str "document get")], toJson true)]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "pagesFromSource", ``NokoSpec.Plugins.Google.CalendarDocsApis.pagesFromSource,
    pagesFromSourceHandler,
    [(Json.mkObj [("pages", toJson (["a", "b"] : List String)), ("limit", Json.str "1")], toJson (["a"] : List String))]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "uploadSessionAccepted", ``NokoSpec.Plugins.Google.CalendarDocsApis.uploadSessionAccepted,
    uploadSessionAcceptedHandler,
    [(Json.mkObj [("scheme", Json.str "https"), ("host", Json.str "upload.googleapis.com"), ("clean", toJson true)], toJson true)]⟩,

  ⟨"Plugins.Google.CalendarDocsApis", "readerRejectsMutation", ``NokoSpec.Plugins.Google.CalendarDocsApis.readerRejectsMutation,
    readerRejectsMutationHandler,
    [(Json.mkObj [("args", toJson (["delete", "calendar", "event"] : List String))], toJson true)]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "inlineLimits", ``NokoSpec.Plugins.Google.CalendarDocsApis.inlineLimits,
    inlineLimitsHandler,
    [(Json.mkObj [("concurrency", Json.str "0"), ("queue", Json.str "300"),
      ("responseBytes", Json.str "0")], OracleEncode.encode (inlineLimits 0 300 0))]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "ioCause", ``NokoSpec.Plugins.Google.CalendarDocsApis.ioCause,
    ioCauseHandler,
    [(Json.mkObj [("kind", Json.str "timedOut")], Json.str "timeout"),
     (Json.mkObj [("kind", Json.str "nonIo")], Json.str "other")]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "defaultPageLimit", ``NokoSpec.Plugins.Google.CalendarDocsApis.defaultPageLimit,
    defaultPageLimitHandler,
    [(Json.mkObj [], OracleEncode.encode defaultPageLimit)]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "pageLimit", ``NokoSpec.Plugins.Google.CalendarDocsApis.pageLimit,
    pageLimitHandler,
    [(Json.mkObj [("n", Json.str "0")], OracleEncode.encode (none : Option Nat)),
     (Json.mkObj [("n", Json.str "10")], OracleEncode.encode (some 10 : Option Nat))]⟩,
  ⟨"Plugins.Google.CalendarDocsApis", "nextOffset", ``NokoSpec.Plugins.Google.CalendarDocsApis.nextOffset,
    nextOffsetHandler,
    [(Json.mkObj [("range", Json.null), ("offset", Json.str "0"), ("total", Json.str "10")], OracleEncode.encode (some 0 : Option Nat)),
     (Json.mkObj [("range", Json.str "bytes=0-9"), ("offset", Json.str "0"), ("total", Json.str "10")], OracleEncode.encode (none : Option Nat))]⟩
]
end Oracle.Groups.PluginsGP.CalendarDocsApis
