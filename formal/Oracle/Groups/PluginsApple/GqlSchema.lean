import Oracle.Entry

namespace Oracle.Groups.PluginsApple.GqlSchema
open Lean Oracle NokoSpec.Plugins.Apple.GqlSchema

private def catalogNamesHandler (j : Json) : Except String Json := do
  Codec.object ["role"] j
  let role : String ← OracleDecode.decode (← j.getObjVal? "role")
  if role != "reader" && role != "full" && role != "helper" then
    throw "unsupported Apple schema role"
  return OracleEncode.encode (catalogNames role)

private def searchSchemaNamesHandler (j : Json) : Except String Json := do
  Codec.object ["role", "query"] j
  let role : String ← OracleDecode.decode (← j.getObjVal? "role")
  let query : String ← OracleDecode.decode (← j.getObjVal? "query")
  if role != "reader" && role != "full" && role != "helper" then
    throw "unsupported Apple schema role"
  return OracleEncode.encode (searchSchemaNames role query)

private def coerceFloatIntHandler (j : Json) : Except String Json := do
  Codec.object ["value"] j
  let value : Int ← OracleDecode.decode (← j.getObjVal? "value")
  return OracleEncode.encode (coerceFloatInt value)

private def decodeInputValue : Nat → Json → Option InputValue
  | 0, _ => none
  | _ + 1, .null => some .null
  | _ + 1, .bool b => some (.boolean b)
  | _ + 1, .str s => some (.text s)
  | _ + 1, .num n =>
      match (Json.num n).getInt? with
      | .ok i => some (.integer i)
      | .error _ => some .floating
  | fuel + 1, .arr xs =>
      (xs.toList.mapM (decodeInputValue fuel)).map InputValue.array
  | fuel + 1, .obj xs =>
      match xs.toList with
      | [("$float", .str _)] => some .floating
      | fields => (fields.mapM (fun (entry : String × Json) => (decodeInputValue fuel entry.2).map (entry.1, ·))).map InputValue.object

private def schemaInputType (name : String) : Option InputType :=
  match name with
  | "Int" => some .int
  | "Float" => some .float
  | "String" => some .string
  | "Boolean" => some .boolean
  | "ID" => some .id
  | "IntList" => some (.list .int)
  | "SampleInput" => some (.object [("name", .nonNull .string), ("count", .int)])
  | "Color" => some (.enumType ["RED", "GREEN"])
  | _ => none

private def validSchemaTypeHandler (j : Json) : Except String Json := do
  Codec.object ["type", "value"] j
  let name : String ← OracleDecode.decode (← j.getObjVal? "type")
  let value ← j.getObjVal? "value"
  let some ty := schemaInputType name | throw "unsupported input type"
  let some input := decodeInputValue 32 value | throw "input too deep"
  return toJson (coerceInput 32 ty input)

private def nestedVariableValidation (nested : Bool) (name : String) : Bool :=
  let argument := if nested then ArgumentValue.object [("filter", .list [.variable name]) ]
    else ArgumentValue.literal
  validateDocument .full ["notes"] 8 ⟨.query, [], [⟨"notes", [argument]⟩]⟩

private def nestedVariableValidationHandler (j : Json) : Except String Json := do
  Codec.object ["nested", "name"] j
  let nested : Bool ← OracleDecode.decode (← j.getObjVal? "nested")
  let name : String ← OracleDecode.decode (← j.getObjVal? "name")
  return toJson (nestedVariableValidation nested name)

def entries : List OracleEntry := [
  ⟨"Plugins.Apple.GqlSchema", "nestedVariableValidation", ``validateDocument,
    nestedVariableValidationHandler,
    [(Json.mkObj [("nested", Json.bool true), ("name", Json.str "missing")], toJson false),
     (Json.mkObj [("nested", Json.bool false), ("name", Json.str "other")], toJson true)]⟩,
  ⟨"Plugins.Apple.GqlSchema", "validSchemaType", ``coerceInput, validSchemaTypeHandler,
    [(Json.mkObj [("type", Json.str "Int"), ("value", toJson (1 : Int))], toJson true),
     (Json.mkObj [("type", Json.str "Boolean"), ("value", Json.str "no")], toJson false)]⟩,
  ⟨"Plugins.Apple.GqlSchema", "catalogNames", ``catalogNames, catalogNamesHandler,
    [(Json.mkObj [("role", Json.str "reader")], toJson (catalogNames "reader")),
     (Json.mkObj [("role", Json.str "helper")], toJson (catalogNames "helper"))]⟩,
  ⟨"Plugins.Apple.GqlSchema", "coerceFloatInt", ``coerceFloatInt, coerceFloatIntHandler,
    [(Json.mkObj [("value", Json.str "1")], toJson true),
     (Json.mkObj [("value", Json.str "-1")], toJson true)]⟩,
  ⟨"Plugins.Apple.GqlSchema", "searchSchemaNames", ``searchSchemaNames, searchSchemaNamesHandler,
    [(Json.mkObj [("role", Json.str "reader"), ("query", Json.str "note")],
      toJson (["note", "notes", "notesAccounts", "notesFolders", "searchNotes"] : List String)),
     (Json.mkObj [("role", Json.str "full"), ("query", Json.str "deleteAlarm")],
      toJson (["deleteAlarm"] : List String))]⟩
]
end Oracle.Groups.PluginsApple.GqlSchema
