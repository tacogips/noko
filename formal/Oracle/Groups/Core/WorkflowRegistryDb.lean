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
private def encodeError : RegistryError → Json
  | .notFound => s "notFound"
  | .ownershipConflict => s "ownershipConflict"
  | .invalidInput => s "invalidInput"
private def encodeDbResult : Except RegistryError WorkflowDb → Json
  | .ok rows => obj [("ok", encodeRows rows)]
  | .error err => obj [("error", encodeError err)]
private def encodeAdmitResult : Except RegistryError (String × String × String × String) → Json
  | .ok (id, defJson, payJson, digest) => obj [("ok", obj [
      ("id", s id), ("definitionJson", s defJson), ("payloadsJson", s payJson), ("digest", s digest)])]
  | .error err => obj [("error", encodeError err)]
private def compactHandler (j : Json) : Except String Json := do
  Codec.object ["raw"] j
  return toJson (isCompactJson (← j.getObjValAs? String "raw"))
private def admitHandler (j : Json) : Except String Json := do
  Codec.object ["rawDef", "rawPayloads", "digest"] j
  let digest ← j.getObjValAs? String "digest"
  return encodeAdmitResult (admitWorkflow (← j.getObjValAs? String "rawDef")
    (← j.getObjValAs? String "rawPayloads") (fun _ => digest))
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
private def registerHandler (j : Json) : Except String Json := do
  Codec.object ["db", "rawDef", "rawPayloads", "overwrite", "digest"] j
  let digest ← j.getObjValAs? String "digest"
  return encodeDbResult (registerUserWorkflow (← decodeRows (← j.getObjVal? "db"))
    (← j.getObjValAs? String "rawDef") (← j.getObjValAs? String "rawPayloads")
    (← j.getObjValAs? Bool "overwrite") (fun _ => digest))
private def updateHandler (j : Json) : Except String Json := do
  Codec.object ["db", "rawDef", "rawPayloads", "digest"] j
  let digest ← j.getObjValAs? String "digest"
  return encodeDbResult (updateUserWorkflow (← decodeRows (← j.getObjVal? "db"))
    (← j.getObjValAs? String "rawDef") (← j.getObjValAs? String "rawPayloads")
    (fun _ => digest))
private def deleteHandler (j : Json) : Except String Json := do
  Codec.object ["db", "id"] j
  return encodeDbResult (deleteUserWorkflow (← decodeRows (← j.getObjVal? "db"))
    (← j.getObjValAs? String "id"))
private def installHandler (j : Json) : Except String Json := do
  Codec.object ["db", "scope", "storeRoot", "package", "batch", "overwrite", "digest"] j
  let digest ← j.getObjValAs? String "digest"
  return encodeDbResult (syncPackageInstall (← decodeRows (← j.getObjVal? "db"))
    (← decodeScope (← j.getObjVal? "scope")) (← j.getObjValAs? String "storeRoot")
    (← j.getObjValAs? String "package") (← Codec.list decodeBatchEntry (← j.getObjVal? "batch"))
    (← j.getObjValAs? Bool "overwrite") (fun _ => digest))
private def pkgUpdateHandler (j : Json) : Except String Json := do
  Codec.object ["db", "scope", "storeRoot", "package", "batch", "digest"] j
  let digest ← j.getObjValAs? String "digest"
  return encodeDbResult (syncPackageUpdate (← decodeRows (← j.getObjVal? "db"))
    (← decodeScope (← j.getObjVal? "scope")) (← j.getObjValAs? String "storeRoot")
    (← j.getObjValAs? String "package") (← Codec.list decodeBatchEntry (← j.getObjVal? "batch"))
    (fun _ => digest))
private def removeHandler (j : Json) : Except String Json := do
  Codec.object ["db", "scope", "storeRoot", "package"] j
  return encodeRows (syncPackageRemove (← decodeRows (← j.getObjVal? "db"))
    (← decodeScope (← j.getObjVal? "scope")) (← j.getObjValAs? String "storeRoot")
    (← j.getObjValAs? String "package"))
private def user : Json := obj [("kind", s "user")]
private def pkg (root : String) : Json := obj [("kind", s "package"), ("scope", s "project"),
  ("storeRoot", s root), ("package", s "demo")]
private def hex0 : String := "0000000000000000000000000000000000000000000000000000000000000000"
private def compactDef : String :=
  "{\"id\":\"demo\",\"nodes\":[{\"id\":\"n\",\"kind\":\"agent\"}],\"steps\":[{\"id\":\"s\",\"nodeId\":\"n\"}]}"
private def row (id : String) (owner : Json) : Json := obj [("id", s id), ("definitionJson", s compactDef),
  ("payloadsJson", s "{}"), ("digest", s hex0), ("owner", owner), ("active", toJson true), ("revision", s "1")]
private def batchItem (rawDef rawPayloads : String) : Json :=
  obj [("rawDef", s rawDef), ("rawPayloads", s rawPayloads)]

def entries : List OracleEntry := [
  ⟨"Core.WorkflowRegistryDb", "validWorkflowId", ``NokoSpec.Core.WorkflowRegistryDb.validWorkflowId,
    idHandler, [(Json.mkObj [("id", Json.str "demo")], toJson true),
      (Json.mkObj [("id", Json.str "a..b")], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "isHex64", ``NokoSpec.Core.WorkflowRegistryDb.isHex64,
    digestHandler, [(Json.mkObj [("digest", Json.str hex0)], toJson true),
      (Json.mkObj [("digest", Json.str "bad")], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "isCompactJson", ``NokoSpec.Core.WorkflowRegistryDb.isCompactJson,
    compactHandler, [(obj [("raw", s "{\"msg\":\"hello   world\"}")], toJson true),
      (obj [("raw", s "{ \"msg\": \"hello   world\" }")], toJson false),
      (obj [("raw", s "x")], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "admitWorkflow", ``NokoSpec.Core.WorkflowRegistryDb.admitWorkflow,
    admitHandler, [
      (obj [("rawDef", s compactDef), ("rawPayloads", s "{}"), ("digest", s hex0)],
        obj [("ok", obj [("id", s "demo"), ("definitionJson", s compactDef),
          ("payloadsJson", s "{}"), ("digest", s hex0)])]),
      (obj [("rawDef", s compactDef), ("rawPayloads", s "{\"n\":{\"provider\":\"x\"}}"), ("digest", s hex0)],
        obj [("error", s "invalidInput")])]⟩,
  ⟨"Core.WorkflowRegistryDb", "ownerValid", ``NokoSpec.Core.WorkflowRegistryDb.ownerValid,
    ownerHandler, [(obj [("owner", user)], toJson true), (obj [("owner", pkg "relative")], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "isVisibleTo", ``NokoSpec.Core.WorkflowRegistryDb.isVisibleTo,
    visibleHandler, [(obj [("callerProjectStore", s "/a"), ("requestedScope", .null), ("row", row "a" (pkg "/a"))], toJson true),
      (obj [("callerProjectStore", s "/b"), ("requestedScope", .null), ("row", row "a" (pkg "/a"))], toJson false)]⟩,
  ⟨"Core.WorkflowRegistryDb", "lookupActiveWorkflow", ``NokoSpec.Core.WorkflowRegistryDb.lookupActiveWorkflow,
    lookupHandler, [(obj [("db", list [row "a" (pkg "/a")]), ("id", s "a"), ("callerProjectStore", s "/b"), ("requestedScope", .null)], .null)]⟩,
  ⟨"Core.WorkflowRegistryDb", "registerUserWorkflow", ``NokoSpec.Core.WorkflowRegistryDb.registerUserWorkflow,
    registerHandler, [
      (obj [("db", list []), ("rawDef", s compactDef), ("rawPayloads", s "{}"),
        ("overwrite", toJson false), ("digest", s hex0)],
        obj [("ok", list [row "demo" user])]),
      (obj [("db", list []), ("rawDef", s "x"), ("rawPayloads", s "{}"),
        ("overwrite", toJson false), ("digest", s hex0)],
        obj [("error", s "invalidInput")])]⟩,
  ⟨"Core.WorkflowRegistryDb", "updateUserWorkflow", ``NokoSpec.Core.WorkflowRegistryDb.updateUserWorkflow,
    updateHandler, [
      (obj [("db", list []), ("rawDef", s compactDef), ("rawPayloads", s "{}"), ("digest", s hex0)],
        obj [("error", s "notFound")])]⟩,
  ⟨"Core.WorkflowRegistryDb", "deleteUserWorkflow", ``NokoSpec.Core.WorkflowRegistryDb.deleteUserWorkflow,
    deleteHandler, [(obj [("db", list [row "a" (pkg "/a")]), ("id", s "a")], obj [("error", s "ownershipConflict")]),
      (obj [("db", list [row "u" user]), ("id", s "u")], obj [("ok", list [])])]⟩,
  ⟨"Core.WorkflowRegistryDb", "syncPackageInstall", ``NokoSpec.Core.WorkflowRegistryDb.syncPackageInstall,
    installHandler, [
      (obj [("db", list []), ("scope", s "project"), ("storeRoot", s "/a"), ("package", s "demo"),
        ("batch", list [batchItem compactDef "{}"]), ("overwrite", toJson false), ("digest", s hex0)],
        obj [("ok", list [row "demo" (pkg "/a")])]),
      (obj [("db", list []), ("scope", s "project"), ("storeRoot", s "/a"), ("package", s "demo"),
        ("batch", list [batchItem compactDef "{\"missing\":{}}"]), ("overwrite", toJson false), ("digest", s hex0)],
        obj [("error", s "invalidInput")])]⟩,
  ⟨"Core.WorkflowRegistryDb", "syncPackageUpdate", ``NokoSpec.Core.WorkflowRegistryDb.syncPackageUpdate,
    pkgUpdateHandler, [
      (obj [("db", list [row "demo" (pkg "/a"), row "b" (pkg "/b")]), ("scope", s "project"),
        ("storeRoot", s "/a"), ("package", s "demo"), ("batch", list []), ("digest", s hex0)],
        obj [("ok", list [row "b" (pkg "/b")])])]⟩,
  ⟨"Core.WorkflowRegistryDb", "syncPackageRemove", ``NokoSpec.Core.WorkflowRegistryDb.syncPackageRemove,
    removeHandler, [(obj [("db", list [row "a" (pkg "/a"), row "b" (pkg "/b")]), ("scope", s "project"),
      ("storeRoot", s "/b"), ("package", s "demo")], list [row "a" (pkg "/a")])]⟩]
end Oracle.Groups.Core.WorkflowRegistryDb
