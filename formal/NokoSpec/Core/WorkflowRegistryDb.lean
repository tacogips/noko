import NokoSpec.Foundation.ConfigPaths

namespace NokoSpec.Core.WorkflowRegistryDb

inductive JsonVal where
  | null
  | bool (value : Bool)
  | num (value : String)
  | str (value : String)
  | arr (values : List JsonVal)
  | obj (fields : List (String × JsonVal))
  deriving Repr


private def skipJsonWs (xs : List Char) : List Char :=
  xs.dropWhile (fun c => c == ' ' || c == '\n' || c == '\r' || c == '\t')

private def jsonDigit (c : Char) : Bool := '0' ≤ c && c ≤ '9'

private def takeDigits (xs : List Char) : List Char × List Char :=
  (xs.takeWhile jsonDigit, xs.dropWhile jsonDigit)

private def parseNumber (input : List Char) : Option (String × List Char) := do
  let (sign, xs) := match input with
    | '-' :: rest => (['-'], rest)
    | _ => ([], input)
  let (integer, xs) ← match xs with
    | '0' :: rest => some (['0'], rest)
    | c :: rest =>
      if '1' ≤ c && c ≤ '9' then
        let (digits, tail) := takeDigits rest
        some (c :: digits, tail)
      else none
    | [] => none
  let (fraction, xs) ← match xs with
    | '.' :: rest =>
      let (digits, tail) := takeDigits rest
      if digits.isEmpty then none else some ('.' :: digits, tail)
    | _ => some ([], xs)
  let (exponent, xs) ← match xs with
    | e :: rest =>
      if e == 'e' || e == 'E' then
        let (expSign, remaining) := match rest with
          | '+' :: tail => (['+'], tail)
          | '-' :: tail => (['-'], tail)
          | _ => ([], rest)
        let (digits, tail) := takeDigits remaining
        if digits.isEmpty then none else some (e :: expSign ++ digits, tail)
      else some ([], xs)
    | [] => some ([], [])
  pure (String.ofList (sign ++ integer ++ fraction ++ exponent), xs)

private def hexDigit (c : Char) : Option Nat :=
  if '0' ≤ c && c ≤ '9' then some (c.toNat - '0'.toNat)
  else if 'a' ≤ c && c ≤ 'f' then some (c.toNat - 'a'.toNat + 10)
  else if 'A' ≤ c && c ≤ 'F' then some (c.toNat - 'A'.toNat + 10)
  else none

private def hexCode (a b c d : Char) : Option Nat := do
  pure ((← hexDigit a) * 4096 + (← hexDigit b) * 256 + (← hexDigit c) * 16 + (← hexDigit d))

private def parseStringChars : List Char → List Char → Option (String × List Char)
  | [], _ => none
  | '"' :: rest, acc => some (String.ofList acc.reverse, rest)
  | '\\' :: 'u' :: a :: b :: c :: d :: rest, acc => do
    let code ← hexCode a b c d
    if 0xD800 ≤ code && code ≤ 0xDBFF then
      match rest with
      | '\\' :: 'u' :: e :: f :: g :: h :: tail => do
        let low ← hexCode e f g h
        if 0xDC00 ≤ low && low ≤ 0xDFFF then
          parseStringChars tail (Char.ofNat (0x10000 + (code - 0xD800) * 1024 + (low - 0xDC00)) :: acc)
        else none
      | _ => none
    else if 0xDC00 ≤ code && code ≤ 0xDFFF then none
    else parseStringChars rest (Char.ofNat code :: acc)
  | '\\' :: escaped :: rest, acc =>
    let c? := match escaped with
      | '"' => some '"'
      | '\\' => some '\\'
      | '/' => some '/'
      | 'b' => some '\x08'
      | 'f' => some '\x0c'
      | 'n' => some '\n'
      | 'r' => some '\r'
      | 't' => some '\t'
      | _ => none
    c?.bind (fun c => parseStringChars rest (c :: acc))
  | c :: rest, acc =>
    if c.toNat < 32 || c == '\\' then none else parseStringChars rest (c :: acc)

mutual
  private def parseValueFuel : Nat → List Char → Option (JsonVal × List Char)
    | 0, _ => none
    | fuel + 1, input =>
      let xs := skipJsonWs input
      match xs with
      | 'n' :: 'u' :: 'l' :: 'l' :: rest => some (.null, rest)
      | 't' :: 'r' :: 'u' :: 'e' :: rest => some (.bool true, rest)
      | 'f' :: 'a' :: 'l' :: 's' :: 'e' :: rest => some (.bool false, rest)
      | '"' :: rest => (parseStringChars rest []).map (fun (s, tail) => (.str s, tail))
      | '[' :: rest => parseArrayFuel fuel (skipJsonWs rest) []
      | '{' :: rest => parseObjectFuel fuel (skipJsonWs rest) []
      | _ => (parseNumber xs).map (fun (s, tail) => (.num s, tail))
  private def parseArrayFuel : Nat → List Char → List JsonVal → Option (JsonVal × List Char)
    | 0, _, _ => none
    | _ + 1, ']' :: rest, acc => some (.arr acc.reverse, rest)
    | fuel + 1, input, acc => do
      let (value, rest) ← parseValueFuel fuel input
      match skipJsonWs rest with
      | ']' :: tail => some (.arr (value :: acc).reverse, tail)
      | ',' :: tail =>
        let tail := skipJsonWs tail
        if tail.head? == some ']' then none else parseArrayFuel fuel tail (value :: acc)
      | _ => none
  private def parseObjectFuel : Nat → List Char → List (String × JsonVal) → Option (JsonVal × List Char)
    | 0, _, _ => none
    | _ + 1, '}' :: rest, acc => some (.obj acc.reverse, rest)
    | fuel + 1, '"' :: rest, acc => do
      let (key, afterKey) ← parseStringChars rest []
      match skipJsonWs afterKey with
      | ':' :: afterColon => do
        let (value, rest) ← parseValueFuel fuel afterColon
        match skipJsonWs rest with
        | '}' :: tail => some (.obj ((key, value) :: acc).reverse, tail)
        | ',' :: tail =>
          let tail := skipJsonWs tail
          if tail.head? == some '}' then none else parseObjectFuel fuel tail ((key, value) :: acc)
        | _ => none
      | _ => none
    | _ + 1, _, _ => none
end

/-- Fuel is bounded by twice the source character count, sufficient for each
    consumed array/object delimiter and value step. -/
def parseJson (raw : String) : Option JsonVal := do
  let (value, rest) ← parseValueFuel (raw.length * 2 + 2) raw.toList
  if (skipJsonWs rest).isEmpty then some value else none


private def escapedChar (c : Char) : String :=
  match c with
  | '"' => "\\\""
  | '\\' => "\\\\"
  | '\n' => "\\n"
  | '\r' => "\\r"
  | '\t' => "\\t"
  | '\x08' => "\\b"
  | '\x0c' => "\\f"
  | _ => if c.toNat < 32 then "\\u00" ++ String.ofList [
      "0123456789abcdef".toList[c.toNat / 16]!,
      "0123456789abcdef".toList[c.toNat % 16]!] else String.singleton c

private def jsonStringLiteral (value : String) : String :=
  "\"" ++ String.join (value.toList.map escapedChar) ++ "\""

def renderCompact : JsonVal → String
  | .null => "null"
  | .bool true => "true"
  | .bool false => "false"
  | .num number => number
  | .str value => jsonStringLiteral value
  | .arr values => "[" ++ String.intercalate "," (values.map renderCompact) ++ "]"
  | .obj fields => "{" ++ String.intercalate "," (fields.map fun field =>
      jsonStringLiteral field.1 ++ ":" ++ renderCompact field.2) ++ "}"
termination_by value => sizeOf value
decreasing_by
  all_goals simp_wf
  · exact Nat.lt_trans (List.sizeOf_lt_of_mem (by assumption)) (by omega)
  · have h : sizeOf field < sizeOf fields := List.sizeOf_lt_of_mem (by assumption)
    cases field with
    | mk key value => simp_all <;> omega

def isCompactJson (raw : String) : Bool :=
  match parseJson raw with
  | none => false
  | some value => raw == renderCompact value

#guard (match parseJson "{\"msg\":\"hello  world\"}" with | some (.obj _) => true | _ => false)
#guard (match parseJson "{bad}" with | none => true | _ => false)
#guard (match parseJson "\"\\u0000\"" with | some (.str s) => s == String.singleton '\x00' | _ => false)
#guard (match parseJson "\"\\ud83d\\ude00\"" with | some (.str s) => s == String.singleton (Char.ofNat 0x1F600) | _ => false)
#guard isCompactJson "{\"msg\":\"hello  world\"}"
#guard !isCompactJson "{ \"msg\":\"hello  world\"}"

private def asciiAlphanumeric (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('A' ≤ c && c ≤ 'Z') || ('0' ≤ c && c ≤ '9')

private def workflowIdChar (c : Char) : Bool :=
  asciiAlphanumeric c || c == '.' || c == '_' || c == '-'

/-- Workflow IDs are ASCII, nonempty, bounded, and cannot contain a traversal marker. -/
def validWorkflowId (s : String) : Bool :=
  let chars := s.toList
  match chars with
  | [] => false
  | first :: _ =>
    chars.length ≤ 128 && asciiAlphanumeric first && chars.all workflowIdChar &&
      !(s.splitOn "..").length > 1

def isHex64 (s : String) : Bool :=
  s.toList.length == 64 && s.toList.all (fun c => ('0' ≤ c && c ≤ '9') || ('a' ≤ c && c ≤ 'f'))

structure WorkflowNode where
  id : String
  kind : String
  deriving Repr

structure WorkflowStep where
  id : String
  nodeId : String
  deriving Repr

structure WorkflowDoc where
  id : String
  nodes : List WorkflowNode
  steps : List WorkflowStep
  deriving Repr

private def uniqueStrings : List String → Bool
  | [] => true
  | first :: rest => !rest.contains first && uniqueStrings rest

private def concreteNodeKind (kind : String) : Bool :=
  ["agent", "command", "container", "sleep", "plugin", "addon", "projection"].contains kind

/-- Checks workflow identity, distinct node and step IDs, concrete node kinds,
    and step references. Further semantic checks still belong to the full model. -/
def validWorkflowShape (doc : WorkflowDoc) : Bool :=
  validWorkflowId doc.id && !doc.steps.isEmpty &&
    uniqueStrings (doc.nodes.map (·.id)) && uniqueStrings (doc.steps.map (·.id)) &&
    doc.nodes.all (fun node => concreteNodeKind node.kind) &&
    doc.steps.all (fun step => (doc.nodes.map (·.id)).contains step.nodeId)

private def jsonString : JsonVal → Bool
  | .str _ => true
  | _ => false

/-- A conservative subset of payload field validation: complex schema fields
    are rejected until their corresponding Rust validation is represented. -/
def validSimplePayloadField (key : String) (value : JsonVal) : Bool :=
  if ["id", "description", "prompt", "systemPrompt", "promptTemplate", "systemPromptTemplate",
      "model", "workingDirectory", "baseURL", "apiKeyEnvironment", "systemPromptTemplateFile",
      "promptTemplateFile", "sessionStartPromptTemplate", "sessionStartPromptTemplateFile"].contains key then
    jsonString value
  else if key == "requiredEnvironment" then
    match value with
    | .arr values => values.all jsonString
    | _ => false
  else if key == "includeRuntimeVariablesInPrompt" || key == "modelFreeze" then
    match value with
    | .bool _ => true
    | _ => false
  else if key == "nodeType" then
    match value with
    | .null => true
    | .str name => ["agent", "command", "container", "sleep", "user-action", "plugin", "addon"].contains name
    | _ => false
  else false

/-- Checks every payload against a declared node and its admitted scalar field subset.
    The full complex-field schema and the remainder of workflow semantics remain open. -/
def semanticValidWithPayloads (doc : WorkflowDoc) (payloads : List (String × JsonVal)) : Bool :=
  validWorkflowShape doc && payloads.all (fun (nodeId, payload) =>
    (doc.nodes.map (·.id)).contains nodeId &&
      match payload with
      | .obj fields => fields.all (fun (key, value) =>
          if key == "id" then match value with
            | .str id => id == nodeId
            | _ => false
          else validSimplePayloadField key value)
      | _ => false)

#guard validSimplePayloadField "provider" (.str "unsupported") == false
#guard validSimplePayloadField "description" (.str "text") == true
#guard validSimplePayloadField "requiredEnvironment" (.arr [.str "TOKEN"]) == true
#guard validSimplePayloadField "requiredEnvironment" (.arr [.bool true]) == false

inductive PackageScope where
  | user | project
  deriving DecidableEq, BEq, Repr

inductive WorkflowOwner where
  | user
  | package (scope : PackageScope) (storeRoot pkg : String)
  deriving DecidableEq, BEq, Repr

def ownerValid (owner : WorkflowOwner) : Bool :=
  match owner with
  | .user => true
  | .package _ root pkg =>
    NokoSpec.Foundation.ConfigPaths.isValidAbsPath root && !pkg.isEmpty

structure WorkflowRow where
  id : String
  definitionJson : String
  payloadsJson : String
  digest : String
  owner : WorkflowOwner
  active : Bool
  revision : Nat
  deriving DecidableEq, Repr

abbrev WorkflowDb := List WorkflowRow

inductive RegistryError where
  | notFound | ownershipConflict | invalidInput
  deriving DecidableEq, Repr


private def field (fields : List (String × JsonVal)) (key : String) : Option JsonVal :=
  (fields.find? fun entry => entry.1 == key).map Prod.snd

private def stringField (fields : List (String × JsonVal)) (key : String) : Option String := do
  match ← field fields key with
  | .str value => some value
  | _ => none

private def decodeNode : JsonVal → Option WorkflowNode
  | .obj fields => do
    pure ⟨← stringField fields "id", ← stringField fields "kind"⟩
  | _ => none

private def decodeStep : JsonVal → Option WorkflowStep
  | .obj fields => do
    pure ⟨← stringField fields "id", ← stringField fields "nodeId"⟩
  | _ => none

private def arrayField (fields : List (String × JsonVal)) (key : String) : Option (List JsonVal) := do
  match ← field fields key with
  | .arr values => some values
  | _ => none

/-- Decode the concrete authored ID, node IDs and kinds, and step references.
    Other authored fields are checked by the surrounding semantic model. -/
def decodeWorkflow : JsonVal → Option WorkflowDoc
  | .obj fields => do
    let id ← (stringField fields "id").orElse (fun _ => stringField fields "workflowId")
    let nodes ← (← arrayField fields "nodes").mapM decodeNode
    let steps ← (← arrayField fields "steps").mapM decodeStep
    pure ⟨id, nodes, steps⟩
  | _ => none

private def orInvalid {α : Type} : Option α → Except RegistryError α
  | none => .error .invalidInput
  | some value => .ok value

/-- Parse both objects, admit their joint semantics, and return compact bytes and digest.
    Until the full payload schema is modeled this deliberately fails closed. -/
def admitWorkflow (rawDef rawPayloads : String) (digestFn : String → String) :
    Except RegistryError (String × String × String × String) := do
  let definition ← orInvalid (parseJson rawDef)
  let .obj _ := definition | throw .invalidInput
  let doc ← orInvalid (decodeWorkflow definition)
  let payloadValue ← orInvalid (parseJson rawPayloads)
  let .obj payloads := payloadValue | throw .invalidInput
  if !semanticValidWithPayloads doc payloads then throw .invalidInput
  let compactDef := renderCompact definition
  let compactPayloads := renderCompact payloadValue
  let digest := digestFn compactDef
  if !isHex64 digest then throw .invalidInput
  pure (doc.id, compactDef, compactPayloads, digest)


private def exampleDefinition : String :=
  "{\"id\":\"demo\",\"nodes\":[{\"id\":\"n\",\"kind\":\"agent\"}],\"steps\":[{\"id\":\"s\",\"nodeId\":\"n\"}]}"
private def exampleDigest (_ : String) : String :=
  "0000000000000000000000000000000000000000000000000000000000000000"
#guard (match admitWorkflow exampleDefinition "{}" exampleDigest with | .ok _ => true | _ => false)
#guard (match admitWorkflow exampleDefinition "{\"missing\":{}}" exampleDigest with | .error _ => true | _ => false)
#guard (match admitWorkflow exampleDefinition "{\"n\":{\"provider\":\"x\"}}" exampleDigest with | .error _ => true | _ => false)

def isVisibleTo (callerProjectStore : Option String) (requestedScope : Option PackageScope)
    (row : WorkflowRow) : Bool :=
  match row.owner with
  | .user => requestedScope.isNone
  | .package .user _ _ => requestedScope.isNone || requestedScope == some .user
  | .package .project root _ =>
    (requestedScope.isNone || requestedScope == some .project) && callerProjectStore == some root

def lookupActiveWorkflow (db : WorkflowDb) (id : String) (callerProjectStore : Option String)
    (requestedScope : Option PackageScope) : Option WorkflowRow :=
  db.find? fun row => row.id == id && row.active && isVisibleTo callerProjectStore requestedScope row

def deleteUserWorkflow (db : WorkflowDb) (id : String) : Except RegistryError WorkflowDb :=
  if db.any (fun row => row.id == id && decide (row.owner ≠ .user)) then
    .error .ownershipConflict
  else
    match db.find? (fun row => row.id == id) with
    | none => .error .notFound
    | some _ => .ok (db.filter fun row => row.id != id)

def syncPackageRemove (db : WorkflowDb) (scope : PackageScope) (root pkg : String) : WorkflowDb :=
  db.filter fun row => decide (row.owner ≠ .package scope root pkg)

theorem user_delete_cannot_delete_package_workflow (db : WorkflowDb) (row : WorkflowRow)
    (scope : PackageScope) (root pkg : String) (member : row ∈ db)
    (owner : row.owner = .package scope root pkg) :
    deleteUserWorkflow db row.id = .error .ownershipConflict := by
  have conflict : db.any (fun r => r.id == row.id && decide (r.owner ≠ .user)) = true := by
    apply List.any_eq_true.mpr
    refine ⟨row, member, ?_⟩
    simp [owner]
  unfold deleteUserWorkflow
  rw [conflict]
  rfl

theorem project_owner_not_visible_to_other_project (row : WorkflowRow) (root other pkg : String)
    (scope : Option PackageScope) (owner : row.owner = .package .project root pkg)
    (different : other ≠ root) : isVisibleTo (some other) scope row = false := by
  simp [isVisibleTo, owner, different]

theorem package_remove_preserves_other_owner (db : WorkflowDb) (row : WorkflowRow)
    (scope : PackageScope) (root pkg : String) (member : row ∈ db)
    (different : row.owner ≠ .package scope root pkg) :
    row ∈ syncPackageRemove db scope root pkg := by
  simp [syncPackageRemove, member, different]

end NokoSpec.Core.WorkflowRegistryDb
