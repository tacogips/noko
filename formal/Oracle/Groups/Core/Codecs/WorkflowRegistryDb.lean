import Oracle.Groups.Core.Codecs

namespace Oracle.Groups.Core.WorkflowRegistryDb
open Lean Oracle NokoSpec.Core.WorkflowRegistryDb

def decodeScope (j : Json) : Except String PackageScope := do
  match (← fromJson? j : String) with
  | "user" => pure .user
  | "project" => pure .project
  | _ => throw "unknown package scope"

def encodeScope : PackageScope → Json
  | .user => toJson "user"
  | .project => toJson "project"

def decodeOwner (j : Json) : Except String WorkflowOwner := do
  let kind : String ← j.getObjValAs? String "kind"
  match kind with
  | "user" =>
    Codec.object ["kind"] j
    pure .user
  | "package" =>
    Codec.object ["kind", "scope", "storeRoot", "package"] j
    return .package (← decodeScope (← j.getObjVal? "scope"))
      (← j.getObjValAs? String "storeRoot") (← j.getObjValAs? String "package")
  | _ => throw "unknown workflow owner"

def encodeOwner : WorkflowOwner → Json
  | .user => Json.mkObj [("kind", toJson "user")]
  | .package scope root pkg => Json.mkObj [("kind", toJson "package"),
      ("scope", encodeScope scope), ("storeRoot", toJson root), ("package", toJson pkg)]

def decodeRow (j : Json) : Except String WorkflowRow := do
  Codec.object ["id", "definitionJson", "payloadsJson", "digest", "owner", "active", "revision"] j
  return ⟨← j.getObjValAs? String "id", ← j.getObjValAs? String "definitionJson",
    ← j.getObjValAs? String "payloadsJson", ← j.getObjValAs? String "digest",
    ← decodeOwner (← j.getObjVal? "owner"), ← j.getObjValAs? Bool "active",
    ← Codec.u64 (← j.getObjVal? "revision")⟩

def encodeRow (r : WorkflowRow) : Json := Json.mkObj [
  ("id", toJson r.id), ("definitionJson", toJson r.definitionJson),
  ("payloadsJson", toJson r.payloadsJson), ("digest", toJson r.digest),
  ("owner", encodeOwner r.owner), ("active", toJson r.active), ("revision", Codec.encodeU64 r.revision)]

def decodeNode (j : Json) : Except String WorkflowNode := do
  Codec.object ["id", "kind"] j
  return ⟨← j.getObjValAs? String "id", ← j.getObjValAs? String "kind"⟩

def decodeStep (j : Json) : Except String WorkflowStep := do
  Codec.object ["id", "nodeId"] j
  return ⟨← j.getObjValAs? String "id", ← j.getObjValAs? String "nodeId"⟩

def decodeDoc (j : Json) : Except String WorkflowDoc := do
  Codec.object ["id", "nodes", "steps"] j
  return ⟨← j.getObjValAs? String "id", ← Codec.list decodeNode (← j.getObjVal? "nodes"),
    ← Codec.list decodeStep (← j.getObjVal? "steps")⟩

/-- Fuel bounds recursive conversion of JSON inputs. -/
def decodeJsonFuel : Nat → Json → Except String JsonVal
  | 0, _ => .error "JSON nesting exceeds limit"
  | fuel + 1, j =>
    match j with
    | .null => .ok .null
    | .bool b => .ok (.bool b)
    | .num n => .ok (.num (toString n))
    | .str s => .ok (.str s)
    | .arr xs => .arr <$> xs.toList.mapM (decodeJsonFuel fuel)
    | .obj xs => .obj <$> xs.toList.mapM (fun (k, v) => do return (k, ← decodeJsonFuel fuel v))

def decodeJson (j : Json) : Except String JsonVal := decodeJsonFuel 128 j

def decodePayloads (j : Json) : Except String (List (String × JsonVal)) := do
  let fields ← j.getObj?
  fields.toList.mapM (fun (key, value) => do return (key, ← decodeJson value))

end Oracle.Groups.Core.WorkflowRegistryDb
