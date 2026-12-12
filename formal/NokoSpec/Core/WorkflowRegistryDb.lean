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

private def upsertField : List (String × JsonVal) → String → JsonVal → List (String × JsonVal)
  | [], k, v => [(k, v)]
  | (k', v') :: rest, k, v =>
    if k == k' then (k, v) :: rest
    else if k < k' then (k, v) :: (k', v') :: rest
    else (k', v') :: upsertField rest k v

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
    | _ + 1, '}' :: rest, acc => some (.obj acc, rest)
    | fuel + 1, '"' :: rest, acc => do
      let (key, afterKey) ← parseStringChars rest []
      match skipJsonWs afterKey with
      | ':' :: afterColon => do
        let (value, rest) ← parseValueFuel fuel afterColon
        let nextAcc := upsertField acc key value
        match skipJsonWs rest with
        | '}' :: tail => some (.obj nextAcc, tail)
        | ',' :: tail =>
          let tail := skipJsonWs tail
          if tail.head? == some '}' then none else parseObjectFuel fuel tail nextAcc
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
  deriving DecidableEq, Repr

inductive WorkflowOwner where
  | user
  | package (scope : PackageScope) (storeRoot pkg : String)
  deriving DecidableEq, Repr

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

/-- Parse both objects, verify compact roundtrip, admit their joint semantics,
    and return compact bytes and digest. -/
def admitWorkflow (rawDef rawPayloads : String) (digestFn : String → String) :
    Except RegistryError (String × String × String × String) :=
  match parseJson rawDef, parseJson rawPayloads with
  | some (definition@(.obj _)), some (payloadValue@(.obj _)) =>
    let compactDef := renderCompact definition
    let compactPayloads := renderCompact payloadValue
    match parseJson compactDef, parseJson compactPayloads with
    | some parsedDef, some (parsedPayloads@(.obj payloads)) =>
      if compactDef != renderCompact parsedDef || compactPayloads != renderCompact parsedPayloads then
        .error .invalidInput
      else
        match decodeWorkflow parsedDef with
        | some doc =>
          if !semanticValidWithPayloads doc payloads then
            .error .invalidInput
          else
            let digest := digestFn compactDef
            if !isHex64 digest then
              .error .invalidInput
            else
              .ok (doc.id, compactDef, compactPayloads, digest)
        | none => .error .invalidInput
    | _, _ => .error .invalidInput
  | _, _ => .error .invalidInput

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

def registerUserWorkflow (db : WorkflowDb) (rawDef rawPayloads : String)
    (overwrite : Bool) (digestFn : String → String) : Except RegistryError WorkflowDb :=
  match admitWorkflow rawDef rawPayloads digestFn with
  | .error err => .error err
  | .ok (id, definitionJson, payloadsJson, digest) =>
    match db.find? (fun r => r.id == id) with
    | some existing =>
      if existing.owner != .user || !overwrite then
        .error .ownershipConflict
      else
        .ok (db.map fun r =>
          if r.id == id then
            { r with definitionJson := definitionJson, payloadsJson := payloadsJson,
                     digest := digest, revision := r.revision + 1 }
          else r)
    | none =>
      .ok (db ++ [{ id := id, definitionJson := definitionJson, payloadsJson := payloadsJson,
                     digest := digest, owner := .user, active := true, revision := 1 }])

def updateUserWorkflow (db : WorkflowDb) (rawDef rawPayloads : String)
    (digestFn : String → String) : Except RegistryError WorkflowDb :=
  match admitWorkflow rawDef rawPayloads digestFn with
  | .error err => .error err
  | .ok (id, definitionJson, payloadsJson, digest) =>
    match db.find? (fun r => r.id == id) with
    | none => .error .notFound
    | some existing =>
      if existing.owner != .user then
        .error .ownershipConflict
      else
        .ok (db.map fun r =>
          if r.id == id then
            { r with definitionJson := definitionJson, payloadsJson := payloadsJson,
                     digest := digest, revision := r.revision + 1 }
          else r)

def deleteUserWorkflow (db : WorkflowDb) (id : String) : Except RegistryError WorkflowDb :=
  if db.any (fun row => row.id == id && decide (row.owner ≠ .user)) then
    .error .ownershipConflict
  else
    match db.find? (fun row => row.id == id) with
    | none => .error .notFound
    | some _ => .ok (db.filter fun row => row.id != id)

private def admitBatch (db : WorkflowDb) (owner : WorkflowOwner)
    (allowOverwrite : Bool) (digestFn : String → String) :
    List (String × String) → List String →
    Except RegistryError (List (String × String × String × String))
  | [], _ => .ok []
  | (rawDef, rawPayloads) :: rest, seen =>
    match admitWorkflow rawDef rawPayloads digestFn with
    | .error err => .error err
    | .ok entry =>
      let id := entry.1
      if seen.contains id then
        .error .ownershipConflict
      else
        let conflict := match db.find? (fun r => r.id == id) with
          | some existing => existing.owner != owner || !allowOverwrite
          | none => false
        if conflict then
          .error .ownershipConflict
        else
          match admitBatch db owner allowOverwrite digestFn rest (id :: seen) with
          | .error err => .error err
          | .ok tail => .ok (entry :: tail)

private def updateFirst (id definitionJson payloadsJson digest : String) : WorkflowDb → WorkflowDb
  | [] => []
  | r :: rest =>
    if r.id == id then
      { r with definitionJson := definitionJson, payloadsJson := payloadsJson,
               digest := digest, revision := r.revision + 1 } :: rest
    else
      r :: updateFirst id definitionJson payloadsJson digest rest

private def applyAdmittedEntries (owner : WorkflowOwner) :
    WorkflowDb → List (String × String × String × String) → WorkflowDb
  | db, [] => db
  | db, (id, definitionJson, payloadsJson, digest) :: rest =>
    let next :=
      if db.any (fun r => r.id == id) then
        updateFirst id definitionJson payloadsJson digest db
      else
        db ++ [{ id := id, definitionJson := definitionJson, payloadsJson := payloadsJson,
                 digest := digest, owner := owner, active := true, revision := 1 }]
    applyAdmittedEntries owner next rest

def syncPackageInstall (db : WorkflowDb) (scope : PackageScope) (storeRoot pkg : String)
    (batch : List (String × String)) (overwrite : Bool) (digestFn : String → String) :
    Except RegistryError WorkflowDb :=
  let owner := WorkflowOwner.package scope storeRoot pkg
  if !ownerValid owner then
    .error .invalidInput
  else
    match admitBatch db owner overwrite digestFn batch [] with
    | .error err => .error err
    | .ok admitted => .ok (applyAdmittedEntries owner db admitted)

def syncPackageUpdate (db : WorkflowDb) (scope : PackageScope) (storeRoot pkg : String)
    (batch : List (String × String)) (digestFn : String → String) :
    Except RegistryError WorkflowDb :=
  let owner := WorkflowOwner.package scope storeRoot pkg
  if !ownerValid owner then
    .error .invalidInput
  else
    match admitBatch db owner true digestFn batch [] with
    | .error err => .error err
    | .ok admitted =>
      let admittedIds := admitted.map (·.1)
      let retained := db.filter fun r => r.owner != owner || admittedIds.contains r.id
      .ok (applyAdmittedEntries owner retained admitted)

def syncPackageRemove (db : WorkflowDb) (scope : PackageScope) (root pkg : String) : WorkflowDb :=
  db.filter fun row => decide (row.owner ≠ .package scope root pkg)

def AdmittedRow (r : WorkflowRow) : Prop :=
  validWorkflowId r.id = true ∧
  isHex64 r.digest = true ∧
  ownerValid r.owner = true ∧
  (∃ v doc pv,
    parseJson r.definitionJson = some v ∧
    r.definitionJson = renderCompact v ∧
    decodeWorkflow v = some doc ∧
    parseJson r.payloadsJson = some (.obj pv) ∧
    r.payloadsJson = renderCompact (.obj pv) ∧
    semanticValidWithPayloads doc pv = true)

def UniqueIds (db : WorkflowDb) : Prop :=
  (db.map (·.id)).Nodup

private theorem admitWorkflow_ok_props {rawDef rawPayloads : String} {digestFn : String → String}
    {id compactDef compactPayloads digest : String}
    (h : admitWorkflow rawDef rawPayloads digestFn = .ok (id, compactDef, compactPayloads, digest)) :
    validWorkflowId id = true ∧
    isHex64 digest = true ∧
    (∃ v doc pv,
      parseJson compactDef = some v ∧
      compactDef = renderCompact v ∧
      decodeWorkflow v = some doc ∧
      parseJson compactPayloads = some (.obj pv) ∧
      compactPayloads = renderCompact (.obj pv) ∧
      semanticValidWithPayloads doc pv = true) := by
  unfold admitWorkflow at h
  cases hDef : parseJson rawDef with
  | none => simp [hDef] at h
  | some defVal =>
    cases defVal with
    | obj defFields =>
      cases hPay : parseJson rawPayloads with
      | none => simp [hDef, hPay] at h
      | some payVal =>
        cases payVal with
        | obj payFields =>
          simp only [hDef, hPay] at h
          cases hPDef : parseJson (renderCompact (.obj defFields)) with
          | none => simp [hPDef] at h
          | some parsedDef =>
            cases hPPay : parseJson (renderCompact (.obj payFields)) with
            | none => simp [hPDef, hPPay] at h
            | some parsedPay =>
              cases parsedPay with
              | obj payloads =>
                simp only [hPDef, hPPay] at h
                by_cases hCmp : (renderCompact (.obj defFields) != renderCompact parsedDef ||
                    renderCompact (.obj payFields) != renderCompact (.obj payloads)) = true
                · simp [hCmp] at h
                · simp only [hCmp, Bool.false_eq_true, ↓reduceIte] at h
                  cases hDoc : decodeWorkflow parsedDef with
                  | none => simp [hDoc] at h
                  | some doc =>
                    simp only [hDoc] at h
                    by_cases hSem : semanticValidWithPayloads doc payloads = true
                    · simp only [hSem, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at h
                      by_cases hHex : isHex64 (digestFn (renderCompact (.obj defFields))) = true
                      · simp only [hHex, Bool.not_true, Bool.false_eq_true, ↓reduceIte,
                          Except.ok.injEq, Prod.mk.injEq] at h
                        rcases h with ⟨rfl, rfl, rfl, rfl⟩
                        have hCmpFalse : (renderCompact (.obj defFields) != renderCompact parsedDef) = false ∧
                            (renderCompact (.obj payFields) != renderCompact (.obj payloads)) = false := by
                          simpa [Bool.or_eq_true] using hCmp
                        have hEqDef : renderCompact (.obj defFields) = renderCompact parsedDef := by
                          simpa [bne_eq_false_iff_eq] using hCmpFalse.1
                        have hEqPay : renderCompact (.obj payFields) = renderCompact (.obj payloads) := by
                          simpa [bne_eq_false_iff_eq] using hCmpFalse.2
                        have hValidId : validWorkflowId doc.id = true := by
                          unfold semanticValidWithPayloads validWorkflowShape at hSem
                          simp only [Bool.and_eq_true] at hSem
                          exact hSem.1.1.1.1.1.1
                        exact ⟨hValidId, hHex, parsedDef, doc, payloads,
                          hPDef, hEqDef, hDoc, hPPay, hEqPay, hSem⟩
                      · simp [hHex] at h
                    · simp [hSem] at h
              | _ => simp [hPDef, hPPay] at h
        | _ => simp [hDef, hPay] at h
    | _ => simp [hDef] at h

private theorem updateFirst_preserves_admitted {id defJson payJson digest : String} {db : WorkflowDb}
    (hDb : ∀ r ∈ db, AdmittedRow r)
    (hHex : isHex64 digest = true)
    (hJson : ∃ v doc pv,
      parseJson defJson = some v ∧ defJson = renderCompact v ∧
      decodeWorkflow v = some doc ∧ parseJson payJson = some (.obj pv) ∧
      payJson = renderCompact (.obj pv) ∧ semanticValidWithPayloads doc pv = true) :
    ∀ r ∈ updateFirst id defJson payJson digest db, AdmittedRow r := by
  induction db with
  | nil => intro r hr; cases hr
  | cons hd tl ih =>
    intro r hr
    unfold updateFirst at hr
    split at hr
    · cases hr with
      | head =>
        have hHd := hDb hd List.mem_cons_self
        exact ⟨hHd.1, hHex, hHd.2.2.1, hJson⟩
      | tail _ hMem => exact hDb r (List.mem_cons_of_mem hd hMem)
    · cases hr with
      | head => exact hDb hd List.mem_cons_self
      | tail _ hMem =>
        exact ih (fun x hx => hDb x (List.mem_cons_of_mem hd hx)) r hMem

private theorem updateFirst_map_id (id defJson payJson digest : String) (db : WorkflowDb) :
    (updateFirst id defJson payJson digest db).map (·.id) = db.map (·.id) := by
  induction db with
  | nil => rfl
  | cons hd tl ih =>
    unfold updateFirst
    split <;> simp [ih]

private theorem applyAdmittedEntries_preserves {owner : WorkflowOwner} (hOwner : ownerValid owner = true)
    {entries : List (String × String × String × String)} {db : WorkflowDb}
    (hDb : ∀ r ∈ db, AdmittedRow r) (hUniq : UniqueIds db)
    (hEntries : ∀ e ∈ entries,
      validWorkflowId e.1 = true ∧ isHex64 e.2.2.2 = true ∧
      (∃ v doc pv,
        parseJson e.2.1 = some v ∧ e.2.1 = renderCompact v ∧
        decodeWorkflow v = some doc ∧ parseJson e.2.2.1 = some (.obj pv) ∧
        e.2.2.1 = renderCompact (.obj pv) ∧ semanticValidWithPayloads doc pv = true)) :
    (∀ r ∈ applyAdmittedEntries owner db entries, AdmittedRow r) ∧
    UniqueIds (applyAdmittedEntries owner db entries) := by
  induction entries generalizing db with
  | nil => exact ⟨hDb, hUniq⟩
  | cons e rest ih =>
    rcases e with ⟨id, defJson, payJson, digest⟩
    have hE := hEntries (id, defJson, payJson, digest) List.mem_cons_self
    have hRest : ∀ x ∈ rest, _ := fun x hx => hEntries x (List.mem_cons_of_mem _ hx)
    unfold applyAdmittedEntries
    split
    · apply ih
      · exact updateFirst_preserves_admitted hDb hE.2.1 hE.2.2
      · unfold UniqueIds; rw [updateFirst_map_id]; exact hUniq
      · exact hRest
    · rename_i hNotAny
      have hNotMemId : id ∉ db.map (·.id) := by
        intro hMem
        rw [List.mem_map] at hMem
        rcases hMem with ⟨r, hr, rfl⟩
        apply hNotAny
        exact List.any_eq_true.mpr ⟨r, hr, beq_self_eq_true r.id⟩
      apply ih
      · intro r hr
        rw [List.mem_append] at hr
        cases hr with
        | inl hIn => exact hDb r hIn
        | inr hSingle =>
          simp only [List.mem_singleton] at hSingle
          subst hSingle
          exact ⟨hE.1, hE.2.1, hOwner, hE.2.2⟩
      · unfold UniqueIds
        rw [List.map_append, List.map_singleton, List.nodup_append]
        refine ⟨hUniq, by simp, ?_⟩
        intro a ha b hb
        simp only [List.mem_singleton] at hb
        subst hb
        intro hEq
        subst hEq
        exact hNotMemId ha
      · exact hRest

private theorem find?_eq_some_of_unique {db : WorkflowDb} (hUniq : UniqueIds db)
    {id : String} {existing r : WorkflowRow}
    (hFind : db.find? (fun x => x.id == id) = some existing)
    (hMem : r ∈ db) (hId : r.id = id) : r = existing := by
  induction db with
  | nil => cases hMem
  | cons hd tl ih =>
    unfold UniqueIds at hUniq
    simp only [List.map_cons, List.nodup_cons] at hUniq
    simp only [List.find?_cons] at hFind
    cases hHd : (hd.id == id)
    · rw [hHd] at hFind
      cases hMem with
      | head =>
        simp [hId] at hHd
      | tail _ hTl =>
        exact ih hUniq.2 hFind hTl
    · rw [hHd] at hFind
      simp only [Option.some.injEq] at hFind
      subst hFind
      have hHdId : hd.id = id := by simpa [beq_iff_eq] using hHd
      cases hMem with
      | head => rfl
      | tail _ hTl =>
        exfalso
        apply hUniq.1
        rw [hHdId, ← hId]
        exact List.mem_map_of_mem hTl

private theorem admitBatch_props {db : WorkflowDb} (hUniq : UniqueIds db) {owner : WorkflowOwner}
    {allowOverwrite : Bool} {digestFn : String → String}
    {batch : List (String × String)} {seen : List String}
    {admitted : List (String × String × String × String)}
    (h : admitBatch db owner allowOverwrite digestFn batch seen = .ok admitted) :
    (∀ e ∈ admitted,
      validWorkflowId e.1 = true ∧ isHex64 e.2.2.2 = true ∧
      (∃ v doc pv,
        parseJson e.2.1 = some v ∧ e.2.1 = renderCompact v ∧
        decodeWorkflow v = some doc ∧ parseJson e.2.2.1 = some (.obj pv) ∧
        e.2.2.1 = renderCompact (.obj pv) ∧ semanticValidWithPayloads doc pv = true)) ∧
    (∀ e ∈ admitted, ∀ r ∈ db, r.id = e.1 → r.owner = owner) := by
  induction batch generalizing seen admitted with
  | nil =>
    simp only [admitBatch, Except.ok.injEq] at h
    subst h
    exact ⟨(fun _ hm => nomatch hm), (fun _ hm => nomatch hm)⟩
  | cons hd tl ih =>
    rcases hd with ⟨rawDef, rawPayloads⟩
    unfold admitBatch at h
    cases hAdm : admitWorkflow rawDef rawPayloads digestFn with
    | error err => simp [hAdm] at h
    | ok entry =>
      rcases entry with ⟨id, defJson, payJson, digest⟩
      simp only [hAdm] at h
      split at h
      · cases h
      · cases hFind : db.find? (fun r => r.id == id) with
        | none =>
          simp only [hFind, Bool.false_eq_true, ↓reduceIte] at h
          cases hTail : admitBatch db owner allowOverwrite digestFn tl (id :: seen) with
          | error err => simp [hTail] at h
          | ok tail =>
            simp only [hTail, Except.ok.injEq] at h
            subst h
            have hTailProps := ih hTail
            constructor
            · intro e he
              cases he with
              | head => exact admitWorkflow_ok_props hAdm
              | tail _ hm => exact hTailProps.1 e hm
            · intro e he r hr hEq
              cases he with
              | head =>
                have hNone := List.find?_eq_none.mp hFind r hr
                simp [hEq] at hNone
              | tail _ hm => exact hTailProps.2 e hm r hr hEq
        | some existing =>
          simp only [hFind] at h
          by_cases hConf : (existing.owner != owner || !allowOverwrite) = true
          · simp [hConf] at h
          · simp only [hConf, Bool.false_eq_true, ↓reduceIte] at h
            cases hTail : admitBatch db owner allowOverwrite digestFn tl (id :: seen) with
            | error err => simp [hTail] at h
            | ok tail =>
              simp only [hTail, Except.ok.injEq] at h
              subst h
              have hTailProps := ih hTail
              have hOwnEq : existing.owner = owner := by
                have hPair : (existing.owner != owner) = false ∧ (!allowOverwrite) = false := by
                  simpa [Bool.or_eq_true] using hConf
                simpa [bne_eq_false_iff_eq] using hPair.1
              constructor
              · intro e he
                cases he with
                | head => exact admitWorkflow_ok_props hAdm
                | tail _ hm => exact hTailProps.1 e hm
              · intro e he r hr hEq
                cases he with
                | head =>
                  have hREq := find?_eq_some_of_unique hUniq hFind hr hEq
                  rw [hREq, hOwnEq]
                | tail _ hm => exact hTailProps.2 e hm r hr hEq

private theorem updateFirst_preserves_other {id defJson payJson digest : String} {db : WorkflowDb}
    {r : WorkflowRow} (hMem : r ∈ db) (hNe : r.id ≠ id) :
    r ∈ updateFirst id defJson payJson digest db := by
  induction db with
  | nil => cases hMem
  | cons hd tl ih =>
    unfold updateFirst
    cases hMem with
    | head =>
      have hBne : (r.id == id) = false := by simpa [beq_eq_false_iff_ne] using hNe
      simp [hBne]
    | tail _ hTl =>
      split
      · exact List.mem_cons_of_mem _ hTl
      · exact List.mem_cons_of_mem _ (ih hTl)

private theorem applyAdmittedEntries_preserves_other {owner : WorkflowOwner}
    {entries : List (String × String × String × String)} {db : WorkflowDb}
    {r : WorkflowRow} (hMem : r ∈ db) (hDisjoint : ∀ e ∈ entries, r.id ≠ e.1) :
    r ∈ applyAdmittedEntries owner db entries := by
  induction entries generalizing db with
  | nil => exact hMem
  | cons e rest ih =>
    rcases e with ⟨id, defJson, payJson, digest⟩
    have hNe : r.id ≠ id := hDisjoint (id, defJson, payJson, digest) List.mem_cons_self
    have hRest : ∀ x ∈ rest, r.id ≠ x.1 := fun x hx => hDisjoint x (List.mem_cons_of_mem _ hx)
    unfold applyAdmittedEntries
    split
    · exact ih (updateFirst_preserves_other hMem hNe) hRest
    · exact ih (List.mem_append_left _ hMem) hRest

private theorem filter_preserves_unique {db : WorkflowDb} (hUniq : UniqueIds db) (p : WorkflowRow → Bool) :
    UniqueIds (db.filter p) := by
  unfold UniqueIds at *
  induction db with
  | nil => exact List.nodup_nil
  | cons hd tl ih =>
    simp only [List.map_cons, List.nodup_cons] at hUniq
    simp only [List.filter_cons]
    split
    · simp only [List.map_cons, List.nodup_cons]
      refine ⟨?_, ih hUniq.2⟩
      intro hIn
      apply hUniq.1
      rw [List.mem_map] at hIn
      rcases hIn with ⟨x, hx, hEq⟩
      exact List.mem_map.mpr ⟨x, (List.mem_filter.mp hx).1, hEq⟩
    · exact ih hUniq.2

theorem package_scope_isolation (db : WorkflowDb) (hUniq : UniqueIds db)
    (scope : PackageScope) (root pkg : String) (batch : List (String × String))
    (digestFn : String → String) (row : WorkflowRow) (member : row ∈ db)
    (different : row.owner ≠ .package scope root pkg) :
    (row ∈ syncPackageRemove db scope root pkg) ∧
    (∀ db', syncPackageUpdate db scope root pkg batch digestFn = .ok db' → row ∈ db') := by
  constructor
  · simp [syncPackageRemove, member, different]
  · intro db' hUpd
    unfold syncPackageUpdate at hUpd
    by_cases hOwn : ownerValid (.package scope root pkg) = true
    · simp only [hOwn, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hUpd
      cases hBatch : admitBatch db (.package scope root pkg) true digestFn batch [] with
      | error err => simp [hBatch] at hUpd
      | ok admitted =>
        simp only [hBatch, Except.ok.injEq] at hUpd
        subst hUpd
        have hProps := admitBatch_props hUniq hBatch
        have hRetained : row ∈ db.filter (fun r => r.owner != .package scope root pkg || (admitted.map (·.1)).contains r.id) := by
          rw [List.mem_filter]
          refine ⟨member, ?_⟩
          have hBne : (row.owner != .package scope root pkg) = true := by
            simpa [bne_iff_ne] using different
          simp [hBne]
        apply applyAdmittedEntries_preserves_other hRetained
        intro e he hIdEq
        exact different (hProps.2 e he row member hIdEq)
    · simp [hOwn] at hUpd

theorem mutations_preserve_admitted_row_invariant (db : WorkflowDb)
    (hDb : ∀ r ∈ db, AdmittedRow r) (hUniq : UniqueIds db) :
    (∀ rawDef rawPayloads overwrite digestFn db',
      registerUserWorkflow db rawDef rawPayloads overwrite digestFn = .ok db' →
      (∀ r ∈ db', AdmittedRow r) ∧ UniqueIds db') ∧
    (∀ rawDef rawPayloads digestFn db',
      updateUserWorkflow db rawDef rawPayloads digestFn = .ok db' →
      (∀ r ∈ db', AdmittedRow r) ∧ UniqueIds db') ∧
    (∀ id db',
      deleteUserWorkflow db id = .ok db' →
      (∀ r ∈ db', AdmittedRow r) ∧ UniqueIds db') ∧
    (∀ scope root pkg batch overwrite digestFn db',
      syncPackageInstall db scope root pkg batch overwrite digestFn = .ok db' →
      (∀ r ∈ db', AdmittedRow r) ∧ UniqueIds db') ∧
    (∀ scope root pkg batch digestFn db',
      syncPackageUpdate db scope root pkg batch digestFn = .ok db' →
      (∀ r ∈ db', AdmittedRow r) ∧ UniqueIds db') ∧
    (∀ scope root pkg,
      (∀ r ∈ syncPackageRemove db scope root pkg, AdmittedRow r) ∧
      UniqueIds (syncPackageRemove db scope root pkg)) := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
  · intro rawDef rawPayloads overwrite digestFn db' hReg
    unfold registerUserWorkflow at hReg
    cases hAdm : admitWorkflow rawDef rawPayloads digestFn with
    | error err => simp [hAdm] at hReg
    | ok entry =>
      rcases entry with ⟨id, defJson, payJson, digest⟩
      have hProps := admitWorkflow_ok_props hAdm
      simp only [hAdm] at hReg
      cases hFind : db.find? (fun r => r.id == id) with
      | none =>
        simp only [hFind, Except.ok.injEq] at hReg
        subst hReg
        have hNotMem : id ∉ db.map (·.id) := by
          intro hm
          rw [List.mem_map] at hm
          rcases hm with ⟨r, hr, hEq⟩
          have hNone := List.find?_eq_none.mp hFind r hr
          simp [hEq] at hNone
        constructor
        · intro r hr
          rw [List.mem_append] at hr
          cases hr with
          | inl hIn => exact hDb r hIn
          | inr hSingle =>
            simp only [List.mem_singleton] at hSingle
            subst hSingle
            exact ⟨hProps.1, hProps.2.1, rfl, hProps.2.2⟩
        · unfold UniqueIds
          rw [List.map_append, List.map_singleton, List.nodup_append]
          refine ⟨hUniq, by simp, ?_⟩
          intro a ha b hb
          simp only [List.mem_singleton] at hb
          subst hb
          intro hEq; subst hEq; exact hNotMem ha
      | some existing =>
        simp only [hFind] at hReg
        by_cases hConf : (existing.owner != .user || !overwrite) = true
        · simp [hConf] at hReg
        · simp only [hConf, Bool.false_eq_true, ↓reduceIte, Except.ok.injEq] at hReg
          subst hReg
          constructor
          · intro r hr
            rw [List.mem_map] at hr
            rcases hr with ⟨orig, hOrig, rfl⟩
            split
            · have hO := hDb orig hOrig
              exact ⟨hO.1, hProps.2.1, hO.2.2.1, hProps.2.2⟩
            · exact hDb orig hOrig
          · unfold UniqueIds
            have hMap : (db.map fun r => if r.id == id then
                { r with definitionJson := defJson, payloadsJson := payJson,
                         digest := digest, revision := r.revision + 1 }
                else r).map (·.id) = db.map (·.id) := by
              rw [List.map_map]
              apply List.map_congr_left
              intro r _
              simp only [Function.comp_apply]
              split <;> rfl
            rw [hMap]
            exact hUniq
  · intro rawDef rawPayloads digestFn db' hUpd
    unfold updateUserWorkflow at hUpd
    cases hAdm : admitWorkflow rawDef rawPayloads digestFn with
    | error err => simp [hAdm] at hUpd
    | ok entry =>
      rcases entry with ⟨id, defJson, payJson, digest⟩
      have hProps := admitWorkflow_ok_props hAdm
      simp only [hAdm] at hUpd
      cases hFind : db.find? (fun r => r.id == id) with
      | none => simp [hFind] at hUpd
      | some existing =>
        simp only [hFind] at hUpd
        by_cases hConf : (existing.owner != .user) = true
        · simp [hConf] at hUpd
        · simp only [hConf, Bool.false_eq_true, ↓reduceIte, Except.ok.injEq] at hUpd
          subst hUpd
          constructor
          · intro r hr
            rw [List.mem_map] at hr
            rcases hr with ⟨orig, hOrig, rfl⟩
            split
            · have hO := hDb orig hOrig
              exact ⟨hO.1, hProps.2.1, hO.2.2.1, hProps.2.2⟩
            · exact hDb orig hOrig
          · unfold UniqueIds
            have hMap : (db.map fun r => if r.id == id then
                { r with definitionJson := defJson, payloadsJson := payJson,
                         digest := digest, revision := r.revision + 1 }
                else r).map (·.id) = db.map (·.id) := by
              rw [List.map_map]
              apply List.map_congr_left
              intro r _
              simp only [Function.comp_apply]
              split <;> rfl
            rw [hMap]
            exact hUniq
  · intro id db' hDel
    unfold deleteUserWorkflow at hDel
    split at hDel
    · cases hDel
    · cases hFind : db.find? (fun row => row.id == id) with
      | none => simp [hFind] at hDel
      | some _ =>
        simp only [hFind, Except.ok.injEq] at hDel
        subst hDel
        exact ⟨fun r hr => hDb r (List.mem_filter.mp hr).1, filter_preserves_unique hUniq _⟩
  · intro scope root pkg batch overwrite digestFn db' hInst
    unfold syncPackageInstall at hInst
    by_cases hOwn : ownerValid (.package scope root pkg) = true
    · simp only [hOwn, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hInst
      cases hBatch : admitBatch db (.package scope root pkg) overwrite digestFn batch [] with
      | error err => simp [hBatch] at hInst
      | ok admitted =>
        simp only [hBatch, Except.ok.injEq] at hInst
        subst hInst
        exact applyAdmittedEntries_preserves hOwn hDb hUniq (admitBatch_props hUniq hBatch).1
    · simp [hOwn] at hInst
  · intro scope root pkg batch digestFn db' hUpd
    unfold syncPackageUpdate at hUpd
    by_cases hOwn : ownerValid (.package scope root pkg) = true
    · simp only [hOwn, Bool.not_true, Bool.false_eq_true, ↓reduceIte] at hUpd
      cases hBatch : admitBatch db (.package scope root pkg) true digestFn batch [] with
      | error err => simp [hBatch] at hUpd
      | ok admitted =>
        simp only [hBatch, Except.ok.injEq] at hUpd
        subst hUpd
        exact applyAdmittedEntries_preserves hOwn
          (fun r hr => hDb r (List.mem_filter.mp hr).1)
          (filter_preserves_unique hUniq _)
          (admitBatch_props hUniq hBatch).1
    · simp [hOwn] at hUpd
  · intro scope root pkg
    exact ⟨fun r hr => hDb r (List.mem_filter.mp hr).1, filter_preserves_unique hUniq _⟩

theorem renderCompact_preserves_and_compacts (v : JsonVal)
    (h : parseJson (renderCompact v) = some v) :
    parseJson (renderCompact v) = some v ∧ isCompactJson (renderCompact v) = true := by
  refine ⟨h, ?_⟩
  simp [isCompactJson, h]

theorem malformed_and_invalid_rejected_atomically (db : WorkflowDb) (overwrite : Bool)
    (digestFn : String → String) :
    (registerUserWorkflow db "x" "{}" overwrite digestFn = .error .invalidInput) ∧
    (registerUserWorkflow db "{bad}" "{}" overwrite digestFn = .error .invalidInput) ∧
    (validWorkflowId "a\x00b" = false) ∧
    (isHex64 "not-a-hex-digest" = false) ∧
    (∀ doc nodeId payload rest,
      (doc.nodes.map (·.id)).contains nodeId = false →
      semanticValidWithPayloads doc ((nodeId, payload) :: rest) = false) ∧
    (∀ doc nodeId v fields rest,
      semanticValidWithPayloads doc ((nodeId, .obj (("provider", v) :: fields)) :: rest) = false) := by
  have hx : parseJson "x" = none := by decide
  have hbad : parseJson "{bad}" = none := by decide
  refine ⟨?_, ?_, by decide, by decide, ?_, ?_⟩
  · simp [registerUserWorkflow, admitWorkflow, hx]
  · simp [registerUserWorkflow, admitWorkflow, hbad]
  · intro doc nodeId payload rest hMissing
    rw [semanticValidWithPayloads, List.all_cons]
    dsimp only
    rw [hMissing]
    simp
  · intro doc nodeId v fields rest
    simp [semanticValidWithPayloads, validSimplePayloadField]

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

theorem project_visibility_enforced (db : WorkflowDb) (id root other pkg : String)
    (scope : Option PackageScope) (different : other ≠ root) :
    (∀ row, lookupActiveWorkflow db id (some other) scope = some row →
      row.owner ≠ .package .project root pkg) ∧
    (∀ row, row.owner = .user → isVisibleTo (some other) scope row = isVisibleTo none scope row) ∧
    (∀ row storeRoot p, row.owner = .package .user storeRoot p →
      isVisibleTo (some other) scope row = isVisibleTo none scope row) := by
  refine ⟨?_, ?_, ?_⟩
  · intro row hLookup hOwner
    have hPred := List.find?_some hLookup
    simp only [Bool.and_eq_true] at hPred
    have hVis := hPred.2
    simp [isVisibleTo, hOwner, different] at hVis
  · intro row hOwner
    simp [isVisibleTo, hOwner]
  · intro row storeRoot p hOwner
    simp [isVisibleTo, hOwner]

theorem package_install_all_or_nothing (db : WorkflowDb) (scope : PackageScope)
    (root pkg rawDef rawPayloads : String) (rest : List (String × String))
    (overwrite : Bool) (digestFn : String → String) (err : RegistryError)
    (hFail : admitWorkflow rawDef rawPayloads digestFn = .error err) :
    ∃ e, syncPackageInstall db scope root pkg ((rawDef, rawPayloads) :: rest) overwrite digestFn = .error e := by
  unfold syncPackageInstall
  by_cases hOwn : ownerValid (.package scope root pkg) = true
  · simp [hOwn, admitBatch, hFail]
  · simp [hOwn]

end NokoSpec.Core.WorkflowRegistryDb
