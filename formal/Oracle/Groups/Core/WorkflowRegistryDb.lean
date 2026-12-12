import Oracle.Groups.Core.Codecs.WorkflowRegistryDb

namespace Oracle.Groups.Core.WorkflowRegistryDb
open Lean Oracle NokoSpec.Core.WorkflowRegistryDb
private def idHandler (j : Json) : Except String Json := do
  Codec.object ["id"] j
  return toJson (validWorkflowId (← j.getObjValAs? String "id"))
private def digestHandler (j : Json) : Except String Json := do
  Codec.object ["digest"] j
  return toJson (isHex64 (← j.getObjValAs? String "digest"))
private def obj := Json.mkObj
private def s := Json.str
private def list (xs : List Json) : Json := .arr xs.toArray
private def decodeRows (j : Json) := Codec.list decodeRow j
private def decodeRequested (j : Json) := Codec.optional decodeScope j
private def encodeRows (rows : WorkflowDb) := Codec.encodeList encodeRow rows
private def encodeDbResult : Except RegistryError WorkflowDb → Json
  | .ok rows => obj [("ok", encodeRows rows)]
  | .error err => obj [("error", s (match err with
      | .notFound => "notFound" | .ownershipConflict => "ownershipConflict" | .invalidInput => "invalidInput"))]
private def ownerHandler (j : Json) : Except String Json := do
  Codec.object ["owner"] j
  return toJson (ownerValid (← decodeOwner (← j.getObjVal? "owner")))
private def visibleHandler (j : Json) : Except String Json := do
  Codec.object ["callerProjectStore", "requestedScope", "row"] j
  return toJson (isVisibleTo (← j.getObjValAs? (Option String) "callerProjectStore")
    (← decodeRequested (← j.getObjVal? "requestedScope")) (← decodeRow (← j.getObjVal? "row")))
private def lookupHandler (j : Json) : Except String Json := do
  Codec.object ["db", "id", "callerProjectStore", "requestedScope"] j
  let result := lookupActiveWorkflow (← decodeRows (← j.getObjVal? "db")) (← j.getObjValAs? String "id")
    (← j.getObjValAs? (Option String) "callerProjectStore") (← decodeRequested (← j.getObjVal? "requestedScope"))
  return Codec.encodeOptional encodeRow result
private def deleteHandler (j : Json) : Except String Json := do
  Codec.object ["db", "id"] j
  return encodeDbResult (deleteUserWorkflow (← decodeRows (← j.getObjVal? "db"))
    (← j.getObjValAs? String "id"))
private def removeHandler (j : Json) : Except String Json := do
  Codec.object ["db", "scope", "storeRoot", "package"] j
  return encodeRows (syncPackageRemove (← decodeRows (← j.getObjVal? "db"))
    (← decodeScope (← j.getObjVal? "scope")) (← j.getObjValAs? String "storeRoot")
    (← j.getObjValAs? String "package"))
private def semanticHandler (j : Json) : Except String Json := do
  Codec.object ["doc", "payloads"] j
  return toJson (semanticValidWithPayloads (← decodeDoc (← j.getObjVal? "doc"))
    (← decodePayloads (← j.getObjVal? "payloads")))
private def shapeHandler (j : Json) : Except String Json := do
  Codec.object ["doc"] j
  return toJson (validWorkflowShape (← decodeDoc (← j.getObjVal? "doc")))
private def fieldHandler (j : Json) : Except String Json := do
  Codec.object ["key", "value"] j
  return toJson (validSimplePayloadField (← j.getObjValAs? String "key")
    (← decodeJson (← j.getObjVal? "value")))
private def user : Json := obj [("kind", s "user")]
private def pkg (root : String) : Json := obj [("kind", s "package"), ("scope", s "project"),
  ("storeRoot", s root), ("package", s "demo")]
private def row (id : String) (owner : Json) : Json := obj [("id", s id), ("definitionJson", s "{}"),
  ("payloadsJson", s "{}"), ("digest", s ""), ("owner", owner), ("active", toJson true), ("revision", s "1")]
private def wf : Json := obj [("id", s "demo"), ("nodes", list [obj [("id", s "n"), ("kind", s "command")]]),
  ("steps", list [obj [("id", s "s"), ("nodeId", s "n")]])]

def entries : List OracleEntry := [
  ⟨"Core.WorkflowRegistryDb", "validWorkflowId", ``NokoSpec.Core.WorkflowRegistryDb.validWorkflowId,
    idHandler, [(Json.mkObj [("id", Json.str "demo")], toJson true),
      (Json.mkObj [("id", Json.str "a..b")], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "ownerValid", ``NokoSpec.Core.WorkflowRegistryDb.ownerValid,
    ownerHandler, [(obj [("owner", user)], toJson true), (obj [("owner", pkg "relative")], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "isVisibleTo", ``NokoSpec.Core.WorkflowRegistryDb.isVisibleTo,
    visibleHandler, [(obj [("callerProjectStore", s "/a"), ("requestedScope", .null), ("row", row "a" (pkg "/a"))], toJson true),
      (obj [("callerProjectStore", s "/b"), ("requestedScope", .null), ("row", row "a" (pkg "/a"))], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "lookupActiveWorkflow", ``NokoSpec.Core.WorkflowRegistryDb.lookupActiveWorkflow,
    lookupHandler, [(obj [("db", list [row "a" (pkg "/a")]), ("id", s "a"), ("callerProjectStore", s "/b"), ("requestedScope", .null)], .null)]⟩,
  ⟨"Core.WorkflowRegistryDb", "deleteUserWorkflow", ``NokoSpec.Core.WorkflowRegistryDb.deleteUserWorkflow,
    deleteHandler, [(obj [("db", list [row "a" (pkg "/a")]), ("id", s "a")], obj [("error", s "ownershipConflict")]),
      (obj [("db", list [row "u" user]), ("id", s "u")], obj [("ok", list [])])]⟩,
  ⟨"Core.WorkflowRegistryDb", "syncPackageRemove", ``NokoSpec.Core.WorkflowRegistryDb.syncPackageRemove,
    removeHandler, [(obj [("db", list [row "a" (pkg "/a"), row "b" (pkg "/b")]), ("scope", s "project"),
      ("storeRoot", s "/b"), ("package", s "demo")], list [row "a" (pkg "/a")])]⟩,
  ⟨"Core.WorkflowRegistryDb", "validWorkflowShape", ``NokoSpec.Core.WorkflowRegistryDb.validWorkflowShape,
    shapeHandler, [(obj [("doc", wf)], toJson true)]⟩,
  ⟨"Core.WorkflowRegistryDb", "validSimplePayloadField", ``NokoSpec.Core.WorkflowRegistryDb.validSimplePayloadField,
    fieldHandler, [(obj [("key", s "provider"), ("value", s "x")], toJson false),
      (obj [("key", s "description"), ("value", s "text")], toJson true)]⟩,
  ⟨"Core.WorkflowRegistryDb", "semanticValidWithPayloads", ``NokoSpec.Core.WorkflowRegistryDb.semanticValidWithPayloads,
    semanticHandler, [(obj [("doc", wf), ("payloads", obj [("n", obj [("id", s "n")])])], toJson true),
      (obj [("doc", wf), ("payloads", obj [("other", obj [])])], toJson false),
      (obj [("doc", wf), ("payloads", obj [("n", obj [("provider", s "x")])])], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "isHex64", ``NokoSpec.Core.WorkflowRegistryDb.isHex64,
    digestHandler, [(Json.mkObj [("digest", Json.str "bad")], toJson false)]⟩]
end Oracle.Groups.Core.WorkflowRegistryDb
