import Oracle.Entry
import NokoSpec.Plugins.Apple.Services

namespace Oracle.Groups.PluginsApple.Services
open Lean Oracle NokoSpec.Plugins.Apple.Services

private def selectOccurrenceHandler (j : Json) : Except String Json := do
  Codec.object ["matchingCount", "seriesTarget", "hasDate"] j
  let count : Nat ← fromJson? (← j.getObjVal? "matchingCount")
  let series : Bool ← OracleDecode.decode (← j.getObjVal? "seriesTarget")
  let date : Bool ← OracleDecode.decode (← j.getObjVal? "hasDate")
  return OracleEncode.encode (selectOccurrence count series date)

private def readLimitHandler (j : Json) : Except String Json := do
  Codec.object ["first", "maxItems"] j
  let first : Nat ← fromJson? (← j.getObjVal? "first")
  let maximum : Nat ← fromJson? (← j.getObjVal? "maxItems")
  return toJson (readLimit first maximum)

private def mutationArgumentsValidHandler (j : Json) : Except String Json := do
  Codec.object ["requiresInput", "inputIsObject", "requiresNumber", "numberIsString"] j
  let a : Bool ← OracleDecode.decode (← j.getObjVal? "requiresInput")
  let b : Bool ← OracleDecode.decode (← j.getObjVal? "inputIsObject")
  let c : Bool ← OracleDecode.decode (← j.getObjVal? "requiresNumber")
  let d : Bool ← OracleDecode.decode (← j.getObjVal? "numberIsString")
  return toJson (mutationArgumentsValid a b c d)

private def calendarCursorAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["expectedScope", "cursorScope", "expectedCursor", "actualCursor"] j
  let expectedScope : String ← OracleDecode.decode (← j.getObjVal? "expectedScope")
  let cursorScope : String ← OracleDecode.decode (← j.getObjVal? "cursorScope")
  let expectedCursor : String ← OracleDecode.decode (← j.getObjVal? "expectedCursor")
  let actualCursor : String ← OracleDecode.decode (← j.getObjVal? "actualCursor")
  return toJson (calendarCursorAccepted expectedScope cursorScope expectedCursor actualCursor)

private def validateTelUriHandler (j : Json) : Except String Json := do
  Codec.object ["uri"] j
  let uri : String ← OracleDecode.decode (← j.getObjVal? "uri")
  return toJson (validateTelUri uri)

private def matchAxButtonHandler (j : Json) : Except String Json := do
  Codec.object ["role", "title", "action"] j
  let role : String ← OracleDecode.decode (← j.getObjVal? "role")
  let title : String ← OracleDecode.decode (← j.getObjVal? "title")
  let action : String ← OracleDecode.decode (← j.getObjVal? "action")
  return toJson (matchAxButton role title action)

private def encodeWithSecretHandler (j : Json) : Except String Json := do
  Codec.object ["secret", "value"] j
  let secret : String ← OracleDecode.decode (← j.getObjVal? "secret")
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return toJson (encodeWithSecret secret value)

private def redactionSafeHandler (j : Json) : Except String Json := do
  Codec.object ["secret", "value"] j
  let secret : String ← OracleDecode.decode (← j.getObjVal? "secret")
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return toJson (redactionSafe secret value)

private def readPageHandler (j : Json) : Except String Json := do
  Codec.object ["first", "maxItems", "count", "offset", "sameScope"] j
  let first : Nat ← fromJson? (← j.getObjVal? "first")
  let maximum : Nat ← fromJson? (← j.getObjVal? "maxItems")
  let count : Nat ← fromJson? (← j.getObjVal? "count")
  let offset : Nat ← fromJson? (← j.getObjVal? "offset")
  let same : Bool ← OracleDecode.decode (← j.getObjVal? "sameScope")
  match readPage first maximum count offset same with
  | none => return Json.null
  | some (items, next) => return Json.mkObj [("items", toJson items), ("nextOffset", toJson next)]

private def calendarPageHandler (j : Json) : Except String Json := do
  Codec.object ["first", "maxItems", "count", "offset", "sameScope"] j
  let first : Nat ← fromJson? (← j.getObjVal? "first")
  let maximum : Nat ← fromJson? (← j.getObjVal? "maxItems")
  let count : Nat ← fromJson? (← j.getObjVal? "count")
  let offset : Nat ← fromJson? (← j.getObjVal? "offset")
  let same : Bool ← OracleDecode.decode (← j.getObjVal? "sameScope")
  match calendarPage first maximum count offset same with
  | none => return Json.null
  | some (items, next) => return Json.mkObj [("items", toJson items), ("nextOffset", toJson next)]

private def planSearchWindowsHandler (j : Json) : Except String Json := do
  Codec.object ["start", "finish", "width"] j
  let start : Nat ← fromJson? (← j.getObjVal? "start")
  let finish : Nat ← fromJson? (← j.getObjVal? "finish")
  let width : Nat ← fromJson? (← j.getObjVal? "width")
  return toJson (planSearchWindows start finish width)

private def pageLimitHandler (j : Json) : Except String Json := do
  Codec.object ["first", "maxItems"] j
  let first : Nat ← fromJson? (← j.getObjVal? "first")
  let maximum : Nat ← fromJson? (← j.getObjVal? "maxItems")
  return toJson (pageLimit first maximum)

private def readCursorAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["expectedScope", "cursorScope", "offset", "itemCount"] j
  let expected : String ← OracleDecode.decode (← j.getObjVal? "expectedScope")
  let actual : String ← OracleDecode.decode (← j.getObjVal? "cursorScope")
  let offset : Nat ← fromJson? (← j.getObjVal? "offset")
  let count : Nat ← fromJson? (← j.getObjVal? "itemCount")
  return OracleEncode.encode (readCursorAccepted expected actual offset count)

private def shouldRetryReadbackHandler (j : Json) : Except String Json := do
  Codec.object ["code"] j
  let code : String ← OracleDecode.decode (← j.getObjVal? "code")
  return OracleEncode.encode (shouldRetryReadback code)

private def validPhoneNumberHandler (j : Json) : Except String Json := do
  Codec.object ["number"] j
  let number : String ← OracleDecode.decode (← j.getObjVal? "number")
  return OracleEncode.encode (validPhoneNumber number)

private def buildTelUriHandler (j : Json) : Except String Json := do
  Codec.object ["number"] j
  let number : String ← OracleDecode.decode (← j.getObjVal? "number")
  return toJson (buildTelUri number)

private def resolveAudioDeviceHandler (j : Json) : Except String Json := do
  Codec.object ["names", "preferred"] j
  let names : List String ← fromJson? (← j.getObjVal? "names")
  let preferred : String ← OracleDecode.decode (← j.getObjVal? "preferred")
  return toJson (resolveAudioDevice names preferred)

private def placeCallHasNumberHandler (j : Json) : Except String Json := do
  Codec.object ["valueIsString"] j
  let value : Bool ← OracleDecode.decode (← j.getObjVal? "valueIsString")
  return OracleEncode.encode (placeCallHasNumber value)

private def errorExitCodeHandler (j : Json) : Except String Json := do
  Codec.object ["code"] j
  let code : String ← OracleDecode.decode (← j.getObjVal? "code")
  return toJson (errorExitCode code)

private def phonePreDispatchOutcomeHandler (j : Json) : Except String Json := do
  Codec.object ["code"] j
  let code : String ← OracleDecode.decode (← j.getObjVal? "code")
  let result := phonePreDispatchOutcome code
  return Json.mkObj [("writeOutcome", toJson result.1), ("retrySafe", toJson result.2)]

def entries : List OracleEntry := [
  ⟨"Plugins.Apple.Services", "mutationArgumentsValid", ``mutationArgumentsValid, mutationArgumentsValidHandler,
    [(Json.mkObj [("requiresInput", toJson true), ("inputIsObject", toJson false), ("requiresNumber", toJson false), ("numberIsString", toJson false)], toJson false)]⟩,
  ⟨"Plugins.Apple.Services", "calendarCursorAccepted", ``calendarCursorAccepted, calendarCursorAcceptedHandler,
    [(Json.mkObj [("expectedScope", toJson "a"), ("cursorScope", toJson "b"), ("expectedCursor", toJson "x"), ("actualCursor", toJson "x")], toJson false)]⟩,
  ⟨"Plugins.Apple.Services", "validateTelUri", ``validateTelUri, validateTelUriHandler,
    [(Json.mkObj [("uri", toJson "tel:+12*#")], toJson true), (Json.mkObj [("uri", toJson "tel:12%0A")], toJson false)]⟩,
  ⟨"Plugins.Apple.Services", "matchAxButton", ``matchAxButton, matchAxButtonHandler,
    [(Json.mkObj [("role", toJson "AXButton"), ("title", toJson "発信"), ("action", toJson "place")], toJson true)]⟩,
  ⟨"Plugins.Apple.Services", "encodeWithSecret", ``encodeWithSecret, encodeWithSecretHandler,
    [(Json.mkObj [("secret", toJson "abcd"), ("value", toJson "before abcd after")], toJson "before [REDACTED] after")]⟩,
  ⟨"Plugins.Apple.Services", "redactionSafe", ``redactionSafe, redactionSafeHandler,
    [(Json.mkObj [("secret", toJson "ab"), ("value", toJson "ab")], toJson true)]⟩,
  ⟨"Plugins.Apple.Services", "calendarPage", ``calendarPage, calendarPageHandler,
    [(Json.mkObj [("first", toJson (2 : Nat)), ("maxItems", toJson (3 : Nat)), ("count", toJson (4 : Nat)), ("offset", toJson (0 : Nat)), ("sameScope", toJson true)], Json.mkObj [("items", toJson ([0, 1] : List Nat)), ("nextOffset", toJson (2 : Nat))])]⟩,
  ⟨"Plugins.Apple.Services", "readPage", ``readPage, readPageHandler,
    [(Json.mkObj [("first", toJson (2 : Nat)), ("maxItems", toJson (3 : Nat)), ("count", toJson (4 : Nat)), ("offset", toJson (0 : Nat)), ("sameScope", toJson true)], Json.mkObj [("items", toJson ([0, 1] : List Nat)), ("nextOffset", toJson (2 : Nat))])]⟩,
  ⟨"Plugins.Apple.Services", "planSearchWindows", ``planSearchWindows, planSearchWindowsHandler,
    [(Json.mkObj [("start", toJson (0 : Nat)), ("finish", toJson (3 : Nat)), ("width", toJson (2 : Nat))], toJson ([(0, 2), (2, 3)] : List (Nat × Nat))),
     (Json.mkObj [("start", toJson (0 : Nat)), ("finish", toJson (3 : Nat)), ("width", toJson (0 : Nat))], Json.null)]⟩,
  ⟨"Plugins.Apple.Services", "resolveAudioDevice", ``resolveAudioDevice, resolveAudioDeviceHandler,
    [(Json.mkObj [("names", toJson (["speaker", "Speaker"] : List String)), ("preferred", toJson "Speaker")], toJson "Speaker")]⟩,
  ⟨"Plugins.Apple.Services", "buildTelUri", ``buildTelUri, buildTelUriHandler,
    [(Json.mkObj [("number", toJson "+12*#")], toJson "tel:+12*#"),
     (Json.mkObj [("number", toJson "1%0A")], Json.null)]⟩,
  ⟨"Plugins.Apple.Services", "pageLimit", ``pageLimit, pageLimitHandler,
    [(Json.mkObj [("first", toJson (0 : Nat)), ("maxItems", toJson (2 : Nat))], Json.null),
     (Json.mkObj [("first", toJson (3 : Nat)), ("maxItems", toJson (2 : Nat))], toJson (2 : Nat))]⟩,
  ⟨"Plugins.Apple.Services", "phonePreDispatchOutcome", ``phonePreDispatchOutcome, phonePreDispatchOutcomeHandler,
    [(Json.mkObj [("code", toJson "PERMISSION_DENIED")],
      Json.mkObj [("writeOutcome", toJson "none"), ("retrySafe", toJson true)])]⟩,
  ⟨"Plugins.Apple.Services", "errorExitCode", ``errorExitCode, errorExitCodeHandler,
    [(Json.mkObj [("code", toJson "INVALID_ARGUMENT")], toJson (2 : Nat)),
     (Json.mkObj [("code", toJson "NATIVE_FAILURE")], toJson (6 : Nat))]⟩,
  ⟨"Plugins.Apple.Services", "validPhoneNumber", ``validPhoneNumber, validPhoneNumberHandler,
    [(Json.mkObj [("number", toJson "+12*#")], toJson true),
     (Json.mkObj [("number", toJson "1%0A")], toJson false)]⟩,
  ⟨"Plugins.Apple.Services", "placeCallHasNumber", ``placeCallHasNumber, placeCallHasNumberHandler,
    [(Json.mkObj [("valueIsString", toJson false)], toJson false)]⟩,
  ⟨"Plugins.Apple.Services", "selectOccurrence", ``selectOccurrence, selectOccurrenceHandler,
    [(Json.mkObj [("matchingCount", toJson (1 : Nat)), ("seriesTarget", toJson true), ("hasDate", toJson false)], toJson true),
     (Json.mkObj [("matchingCount", toJson (2 : Nat)), ("seriesTarget", toJson true), ("hasDate", toJson false)], toJson false)]⟩,
  ⟨"Plugins.Apple.Services", "readLimit", ``readLimit, readLimitHandler,
    [(Json.mkObj [("first", toJson (9 : Nat)), ("maxItems", toJson (2 : Nat))], toJson (2 : Nat))]⟩,
  ⟨"Plugins.Apple.Services", "readCursorAccepted", ``readCursorAccepted, readCursorAcceptedHandler,
    [(Json.mkObj [("expectedScope", toJson "a"), ("cursorScope", toJson "b"), ("offset", toJson (0 : Nat)), ("itemCount", toJson (4 : Nat))], toJson false)]⟩,
  ⟨"Plugins.Apple.Services", "shouldRetryReadback", ``shouldRetryReadback, shouldRetryReadbackHandler,
    [(Json.mkObj [("code", toJson "TIMEOUT")], toJson true),
     (Json.mkObj [("code", toJson "PERMISSION_DENIED")], toJson false)]⟩
]
end Oracle.Groups.PluginsApple.Services
