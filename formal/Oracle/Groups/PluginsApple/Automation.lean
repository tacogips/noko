import Oracle.Entry
import NokoSpec.Plugins.Apple.Automation

namespace Oracle.Groups.PluginsApple.Automation
open Lean Oracle NokoSpec.Plugins.Apple.Automation

private def osaPreDispatchHandler (j : Json) : Except String Json := do
  Codec.object ["launchTransient", "signaled", "marker", "errorNumber"] j
  let launchTransient : Bool ← OracleDecode.decode (← j.getObjVal? "launchTransient")
  let signaled : Bool ← OracleDecode.decode (← j.getObjVal? "signaled")
  let marker : Bool ← OracleDecode.decode (← j.getObjVal? "marker")
  let errorNumber : Int ← OracleDecode.decode (← j.getObjVal? "errorNumber")
  return OracleEncode.encode (osaPreDispatch launchTransient signaled marker errorNumber)

private def frameWriteScriptHandler (j : Json) : Except String Json := do
  Codec.object ["script"] j
  let script : String ← OracleDecode.decode (← j.getObjVal? "script")
  return OracleEncode.encode (frameWriteScript script)

private def permissionStateHandler (j : Json) : Except String Json := do
  Codec.object ["code"] j
  let code : Int ← OracleDecode.decode (← j.getObjVal? "code")
  return OracleEncode.encode (permissionState code)

private def notifierVersionAcceptedHandler (j : Json) : Except String Json := do
  Codec.object ["jsonValid", "version"] j
  let valid : Bool ← OracleDecode.decode (← j.getObjVal? "jsonValid")
  let version : Nat ← fromJson? (← j.getObjVal? "version")
  return OracleEncode.encode (notifierVersionAccepted valid version)

private def audioDirectoryPrivateHandler (j : Json) : Except String Json := do
  Codec.object ["symlinkFixture"] j
  let fixture : Bool ← OracleDecode.decode (← j.getObjVal? "symlinkFixture")
  return OracleEncode.encode (audioCreationPrivate fixture)

private def listenerExistingBytesHandler (j : Json) : Except String Json := do
  Codec.object ["events", "chunks"] j
  let events : Nat ← fromJson? (← j.getObjVal? "events")
  let chunks : List Nat ← fromJson? (← j.getObjVal? "chunks")
  return toJson (listenerExistingBytes events chunks)

private def notesScriptHandler (j : Json) : Except String Json := do
  Codec.object ["operation", "a", "b", "c"] j
  let operation : String ← OracleDecode.decode (← j.getObjVal? "operation")
  let a : String ← OracleDecode.decode (← j.getObjVal? "a")
  let b : String ← OracleDecode.decode (← j.getObjVal? "b")
  let c : String ← OracleDecode.decode (← j.getObjVal? "c")
  return toJson (notesScript operation a b c)

private def notesCreateNoteHandler (j : Json) : Except String Json := do
  Codec.object ["folder", "name", "body"] j
  let folder : String ← OracleDecode.decode (← j.getObjVal? "folder")
  let name : String ← OracleDecode.decode (← j.getObjVal? "name")
  let body : String ← OracleDecode.decode (← j.getObjVal? "body")
  return toJson (notesCreateNote folder name body)

private def clockEnabledHandler (j : Json) : Except String Json := do
  Codec.object ["configured"] j
  let configured : Bool ← OracleDecode.decode (← j.getObjVal? "configured")
  return toJson (clockEnabled configured)

private def scriptLiteralHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return toJson (scriptLiteral value)

private def notesFoldersHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : String ← OracleDecode.decode (← j.getObjVal? "value")
  return toJson (notesFolders value)

private def helperCandidatesHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson helperCandidates

def entries : List OracleEntry := [
  ⟨"Plugins.Apple.Automation", "notesScript", ``notesScript, notesScriptHandler,
    [(Json.mkObj [("operation", toJson "accounts"), ("a", toJson ""), ("b", toJson ""), ("c", toJson "")], toJson (notesScript "accounts" "" "" ""))]⟩,
  ⟨"Plugins.Apple.Automation", "notesCreateNote", ``notesCreateNote, notesCreateNoteHandler,
    [(Json.mkObj [("folder", toJson ""), ("name", toJson ""), ("body", toJson "")], toJson (notesCreateNote "" "" ""))]⟩,
  ⟨"Plugins.Apple.Automation", "clockEnabled", ``clockEnabled, clockEnabledHandler,
    [(Json.mkObj [("configured", toJson true)], toJson true)]⟩,
  ⟨"Plugins.Apple.Automation", "scriptLiteral", ``scriptLiteral, scriptLiteralHandler,
    [(Json.mkObj [("value", toJson "")], toJson (scriptLiteral ""))]⟩,
  ⟨"Plugins.Apple.Automation", "notesFolders", ``notesFolders, notesFoldersHandler,
    [(Json.mkObj [("value", toJson "")], toJson (notesFolders ""))]⟩,
  ⟨"Plugins.Apple.Automation", "helperCandidates", ``helperCandidates, helperCandidatesHandler,
    [(Json.mkObj [], toJson helperCandidates)]⟩,
  ⟨"Plugins.Apple.Automation", "osaPreDispatch", ``osaPreDispatch, osaPreDispatchHandler,
    [(Json.mkObj [("launchTransient", toJson false), ("signaled", toJson false),
      ("marker", toJson false), ("errorNumber", Json.str "-1712")], toJson true)]⟩,
  ⟨"Plugins.Apple.Automation", "frameWriteScript", ``frameWriteScript, frameWriteScriptHandler,
    [(Json.mkObj [("script", Json.str "")], Json.str "function appleGatewayWillWrite() { console.log('appleGatewayWillWrite'); }\n")]⟩,
  ⟨"Plugins.Apple.Automation", "permissionState", ``permissionState, permissionStateHandler,
    [(Json.mkObj [("code", Json.str "0")], Json.str "undetermined")]⟩,
  ⟨"Plugins.Apple.Automation", "notifierVersionAccepted", ``notifierVersionAccepted, notifierVersionAcceptedHandler,
    [(Json.mkObj [("jsonValid", toJson true), ("version", toJson (1 : Nat))], toJson true)]⟩,
  ⟨"Plugins.Apple.Automation", "audioDirectoryPrivate", ``audioCreationPrivate, audioDirectoryPrivateHandler,
    [(Json.mkObj [("symlinkFixture", toJson false)], toJson true)]⟩,
  ⟨"Plugins.Apple.Automation", "listenerExistingBytes", ``listenerExistingBytes, listenerExistingBytesHandler,
    [(Json.mkObj [("events", toJson (3 : Nat)), ("chunks", toJson ([2, 4] : List Nat))], toJson (9 : Nat))]⟩
]
end Oracle.Groups.PluginsApple.Automation
