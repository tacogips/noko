/-! Core role, validation, and resource-bound decisions for Apple GraphQL.

This module describes role-aware catalog, coercion, and validation decisions.
The lexical resource guard is modeled; full GraphQL syntax parsing remains separate work.
-/
namespace NokoSpec.Plugins.Apple.GqlSchema

inductive Role where
  | reader | full | helper
  deriving Repr, DecidableEq, BEq
inductive Kind where
  | query | mutation
  deriving Repr, DecidableEq, BEq
structure Operation where
  name : String
  kind : Kind
  deriving Repr, DecidableEq, BEq

def forRole (role : Role) (catalog : List Operation) : List Operation :=
  if role = .reader then catalog.filter (fun op => decide (op.kind = .query)) else catalog

theorem reader_schema_has_no_mutations (catalog : List Operation) (op : Operation)
    (h : op ∈ forRole .reader catalog) : op.kind ≠ .mutation := by
  simp only [forRole, ↓reduceIte, List.mem_filter] at h
  have hk : op.kind = .query := of_decide_eq_true h.2
  rw [hk]
  decide

theorem for_role_monotone (catalog : List Operation) (op : Operation)
    (h : op ∈ forRole .reader catalog) : op ∈ forRole .full catalog := by
  simp only [forRole, ↓reduceIte, List.mem_filter] at h
  simpa [forRole] using h.1

/-- All occurrences include occurrences in arbitrarily nested argument values. -/
def validate (role : Role) (kind : Kind) (declared occurrences : List String)
    (fieldsKnown : Bool) : Bool :=
  if role = .reader ∧ kind = .mutation then false else
    fieldsKnown && occurrences.all (fun name => declared.contains name)

theorem validate_rejects_mutation_for_reader (declared occurrences : List String) (known : Bool) :
    validate .reader .mutation declared occurrences known = false := by
  simp [validate]

/-- Argument values preserve nested list and object occurrences. -/
inductive ArgumentValue where
  | literal
  | variable (name : String)
  | list (values : List ArgumentValue)
  | object (fields : List (String × ArgumentValue))
  deriving Repr

def variableOccurrences : Nat → ArgumentValue → List String
  | 0, _ => []
  | _ + 1, .literal => []
  | _ + 1, .variable name => [name]
  | fuel + 1, .list values => values.flatMap (variableOccurrences fuel)
  | fuel + 1, .object fields => fields.flatMap (fun field => variableOccurrences fuel field.2)

#guard variableOccurrences 4 (.object [("filter", .list [.variable "missing"])]) == ["missing"]

theorem undeclared_variable_rejected_anywhere (role : Role) (kind : Kind)
    (declared : List String) (value : ArgumentValue) (fuel : Nat) (known : Bool) (name : String)
    (hmem : name ∈ variableOccurrences fuel value) (hmissing : declared.contains name = false) :
    validate role kind declared (variableOccurrences fuel value) known = false := by
  have ha : (variableOccurrences fuel value).all (fun n => declared.contains n) = false := by
    apply Bool.eq_false_iff.mpr
    intro h
    have := List.all_eq_true.mp h name hmem
    simp_all
  simp only [validate, ha, Bool.and_false, ite_self]

/-- A selection retains its arguments as a tree, including nested variables. -/
structure DocumentSelection where
  fieldName : String
  arguments : List ArgumentValue
  deriving Repr

structure DocumentModel where
  kind : Kind
  variables : List String
  selections : List DocumentSelection
  deriving Repr

def documentOccurrences (fuel : Nat) (doc : DocumentModel) : List String :=
  doc.selections.flatMap fun field => field.arguments.flatMap (variableOccurrences fuel)

/-- Role, root-field, and variable checks over an entire document. -/
def validateDocument (role : Role) (knownFields : List String) (fuel : Nat)
    (doc : DocumentModel) : Bool :=
  validate role doc.kind doc.variables (documentOccurrences fuel doc)
    (doc.selections.all fun field => knownFields.contains field.fieldName)

#guard !validateDocument .full ["notes"] 8
  ⟨.query, [], [⟨"notes", [.object [("filter", .list [.variable "missing"])]]⟩]⟩

theorem document_rejects_undeclared_variable (role : Role) (known : List String)
    (fuel : Nat) (doc : DocumentModel) (name : String)
    (hmem : name ∈ documentOccurrences fuel doc)
    (hmissing : doc.variables.contains name = false) :
    validateDocument role known fuel doc = false := by
  have ha : (documentOccurrences fuel doc).all (fun n => doc.variables.contains n) = false := by
    apply Bool.eq_false_iff.mpr
    intro h
    have hm := List.all_eq_true.mp h name hmem
    simp_all
  simp only [validateDocument, validate, ha, Bool.and_false, ite_self]

/-- A structural witness identifies a variable through arbitrary list and object
    nesting. The index counts nodes on the path, including the variable itself. -/
inductive NestedOccurrence (name : String) : Nat → ArgumentValue → Prop where
  | variable : NestedOccurrence name 1 (.variable name)
  | list {d value values} : value ∈ values → NestedOccurrence name d value →
      NestedOccurrence name (d + 1) (.list values)
  | object {d value key fields} : (key, value) ∈ fields → NestedOccurrence name d value →
      NestedOccurrence name (d + 1) (.object fields)

theorem nestedOccurrence_mem {name : String} {depth : Nat} {value : ArgumentValue}
    (h : NestedOccurrence name depth value) :
    ∀ fuel, depth ≤ fuel → name ∈ variableOccurrences fuel value := by
  induction h with
  | «variable» =>
    intro fuel h
    cases fuel with
    | zero => simp at h
    | succ fuel => simp [variableOccurrences]
  | list hmem hocc ih =>
    intro fuel h
    cases fuel with
    | zero => simp at h
    | succ fuel =>
      simp only [variableOccurrences, List.mem_flatMap]
      exact ⟨_, hmem, ih fuel (Nat.le_of_succ_le_succ h)⟩
  | object hmem hocc ih =>
    intro fuel h
    cases fuel with
    | zero => simp at h
    | succ fuel =>
      simp only [variableOccurrences, List.mem_flatMap]
      exact ⟨_, hmem, ih fuel (Nat.le_of_succ_le_succ h)⟩

theorem bounded_document_rejects_nested (role : Role) (known : List String)
    (doc : DocumentModel) (selection : DocumentSelection) (value : ArgumentValue)
    (name : String) (depth : Nat) (hsel : selection ∈ doc.selections)
    (harg : value ∈ selection.arguments) (hnested : NestedOccurrence name depth value)
    (hdepth : depth ≤ 17) (hmissing : doc.variables.contains name = false) :
    validateDocument role known 17 doc = false := by
  apply document_rejects_undeclared_variable (name := name)
  · simp only [documentOccurrences, List.mem_flatMap]
    exact ⟨selection, hsel, value, harg, nestedOccurrence_mem hnested 17 hdepth⟩
  · exact hmissing

/-- A variable inside an object inside a list is rejected at the document level.
    Three traversal steps are sufficient for this particular argument shape. -/
theorem document_rejects_nested_object_list_variable
    (role : Role) (known declared : List String) (kind : Kind)
    (field key name : String) (hmissing : declared.contains name = false) :
    validateDocument role known 3
      ⟨kind, declared, [⟨field, [.list [.object [(key, .variable name)]] ]⟩]⟩ = false := by
  apply document_rejects_undeclared_variable (name := name)
  · simp [documentOccurrences, variableOccurrences]
  · exact hmissing

/-- State used by the native pre-parser's string/comment masking and nesting scan. -/
structure ScanState where
  inString : Bool := false
  escaped : Bool := false
  inComment : Bool := false
  depth : Nat := 0
  maxDepth : Nat := 0
  deriving Repr

def scanChar (state : ScanState) (c : Char) : ScanState :=
  if state.inComment then
    if c == '\n' || c == '\r' then { state with inComment := false } else state
  else if state.inString then
    if state.escaped then { state with escaped := false }
    else if c == '\\' then { state with escaped := true }
    else if c == '"' then { state with inString := false }
    else state
  else if c == '#' then { state with inComment := true }
  else if c == '"' then { state with inString := true }
  else if c == '{' || c == '[' || c == '(' then
    let next := state.depth + 1
    { state with depth := next, maxDepth := max state.maxDepth next }
  else if c == '}' || c == ']' || c == ')' then
    { state with depth := state.depth - 1 }
  else state

def scanDocument (source : String) : ScanState :=
  source.toList.foldl scanChar {}

/-- Necessary, but not sufficient, for native parse success: the shared parser
    must separately accept the document grammar. -/
def documentPreflight (source : String) (maxBytes maxNesting : Nat) : Bool :=
  source.utf8ByteSize ≤ min maxBytes 65536 &&
    (scanDocument source).maxDepth ≤ min maxNesting 16

def depthAllowed (depth configured : Nat) : Bool := depth ≤ min configured 16

/-- Sources admitted by the modeled preflight satisfy the native nesting limit. -/
theorem parse_depth_bounded (source : String) (maxBytes maxNesting : Nat)
    (h : documentPreflight source maxBytes maxNesting = true) :
    (scanDocument source).maxDepth ≤ min maxNesting 16 := by
  simp only [documentPreflight, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.2

theorem parse_size_bounded (source : String) (maxBytes maxNesting : Nat)
    (h : documentPreflight source maxBytes maxNesting = true) :
    source.utf8ByteSize ≤ min maxBytes 65536 := by
  simp only [documentPreflight, Bool.and_eq_true, decide_eq_true_eq] at h
  exact h.1

#guard documentPreflight "query { notes }" 65536 16
#guard (scanDocument "query { notes(arg: \"[{\") # [\n }").maxDepth == 2
#guard !documentPreflight "{{}}" 65536 1

inductive ScalarValue where
  | integer (value : Int) | floating | string | boolean | null
  deriving Repr, DecidableEq

def acceptsFloat : ScalarValue → Bool
  | .integer _ | .floating | .null => true
  | _ => false

theorem coerce_float_accepts_int_per_spec (n : Int) : acceptsFloat (.integer n) = true := rfl

/-- Input types and JSON-shaped values for scalar and list coercion. -/
inductive InputType where
  | int | float | string | boolean | id | enumType (members : List String)
  | list (element : InputType) | nonNull (element : InputType)
  | object (fields : List (String × InputType))
  deriving Repr
inductive InputValue where
  | null | integer (value : Int) | floating | text (value : String) | boolean (value : Bool)
  | array (values : List InputValue) | object (fields : List (String × InputValue))
  deriving Repr

/-- Fuel keeps recursive coercion explicit and bounded for untrusted inputs. -/
def coerceInput : Nat → InputType → InputValue → Bool
  | 0, _, _ => false
  | fuel + 1, .nonNull inner, value =>
      match value with
      | .null => false
      | _ => coerceInput fuel inner value
  | _ + 1, _, .null => true
  | _ + 1, .int, .integer _ => true
  | _ + 1, .float, .integer _ => true
  | _ + 1, .float, .floating => true
  | _ + 1, .string, .text _ => true
  | _ + 1, .id, .text _ => true
  | _ + 1, .boolean, .boolean _ => true
  | _ + 1, .enumType members, .text value => members.contains value
  | fuel + 1, .list inner, .array values => values.all (coerceInput fuel inner)
  | fuel + 1, .object types, .object values =>
      values.all (fun (name, _) => types.any (fun field => field.1 == name)) &&
      types.all (fun (name, ty) =>
        match values.find? (fun field => field.1 == name) with
        | some (_, value) => coerceInput fuel ty value
        | none => match ty with | .nonNull _ => false | _ => true)
  | _, _, _ => false

/-- Schema-free coercion performed by `coerce_variables`. Named input objects
    and enums are accepted here and checked later by `valid_schema_type`. -/
def matchesVariableType : Nat → InputType → InputValue → Bool
  | 0, _, _ => false
  | fuel + 1, .nonNull inner, value =>
      match value with
      | .null => false
      | _ => matchesVariableType fuel inner value
  | _ + 1, _, .null => true
  | _ + 1, .int, .integer _ => true
  | _ + 1, .float, .floating => true
  | _ + 1, .string, .text _ => true
  | _ + 1, .id, .text _ => true
  | _ + 1, .boolean, .boolean _ => true
  | _ + 1, .enumType _, _ => true
  | _ + 1, .object _, _ => true
  | fuel + 1, .list inner, .array values => values.all (matchesVariableType fuel inner)
  | _, _, _ => false

structure VariableDefinition where
  name : String
  ty : InputType
  defaultValue : Option InputValue
  deriving Repr

/-- The result preserves only declared, supplied or defaulted variables. `none`
    represents a missing non-null value or a type mismatch. -/
def coerceVariables (fuel : Nat) (defs : List VariableDefinition)
    (raw : List (String × InputValue)) : Option (List (String × InputValue)) :=
  defs.foldr (fun defn result => do
    let rest ← result
    let value := (raw.find? (fun entry => entry.1 == defn.name)).map Prod.snd
    match value.orElse (fun _ => defn.defaultValue) with
    | some v =>
      if matchesVariableType fuel defn.ty v then some ((defn.name, v) :: rest) else none
    | none =>
      match defn.ty with
      | .nonNull _ => none
      | _ => some rest) (some [])

#guard matchesVariableType 4 (.list .int) (.array [.integer 1, .integer 2])
#guard matchesVariableType 2 (.enumType ["ONE"]) (.text "OTHER")
#guard !coerceInput 2 (.enumType ["ONE"]) (.text "OTHER")
#guard !matchesVariableType 2 .float (.integer 1)
#guard (coerceVariables 2 [⟨"x", .nonNull .int, none⟩] []).isNone

/-- The native coercer rejects integer JSON for Float even though the
    specification accepts it (P9-DIV-APPLE-GQL-FLOAT). -/
theorem native_float_integer_diverges (n : Int) :
    matchesVariableType 1 .float (.integer n) = false ∧
      coerceInput 1 .float (.integer n) = true := by
  constructor <;> rfl

/-- GraphQL Float accepts integer-valued input without a loss of type validity. -/
def coerceFloatInt (value : Int) : Bool := coerceInput 1 .float (.integer value)

#guard coerceInput 2 .float (.integer 2)
#guard !coerceInput 2 (.nonNull .string) .null
#guard coerceInput 2 (.enumType ["one", "two"]) (.text "one")
#guard coerceInput 4 (.object [("name", .string)]) (.object [("name", .text "test")])
#guard !coerceInput 4 (.object [("name", .string)]) (.object [("other", .text "test")])

/-- Metadata used by the static role-aware search catalog. -/
structure SearchEntry where
  name : String
  description : String
  kind : Kind
  deriving Repr, DecidableEq

def searchCatalog : List SearchEntry := [
  ⟨"permissionsStatus", "List permission states.", .query⟩,
  ⟨"calendarSources", "List calendar sources.", .query⟩,
  ⟨"calendars", "List calendars.", .query⟩,
  ⟨"calendarEvents", "List calendar events.", .query⟩,
  ⟨"reminders", "List reminders.", .query⟩,
  ⟨"notesAccounts", "List notes accounts.", .query⟩,
  ⟨"notesFolders", "List notes folders.", .query⟩,
  ⟨"notes", "List notes in a folder.", .query⟩,
  ⟨"note", "Get a note.", .query⟩,
  ⟨"searchNotes", "Search notes.", .query⟩,
  ⟨"mailAccounts", "List mail accounts.", .query⟩,
  ⟨"mailboxes", "List mailboxes.", .query⟩,
  ⟨"mailMessages", "List messages in a mailbox.", .query⟩,
  ⟨"mailMessage", "Get a mail message.", .query⟩,
  ⟨"notifications", "List notifications.", .query⟩,
  ⟨"notificationSettings", "Get notification settings.", .query⟩,
  ⟨"alarms", "List alarms.", .query⟩,
  ⟨"contacts", "Search contacts.", .query⟩,
  ⟨"audioDevices", "List audio devices.", .query⟩,
  ⟨"requestPermissions", "Request permission for domains.", .mutation⟩,
  ⟨"saveCalendarEvent", "Save a calendar event.", .mutation⟩,
  ⟨"removeCalendarEvent", "Remove a calendar event.", .mutation⟩,
  ⟨"saveReminder", "Save a reminder.", .mutation⟩,
  ⟨"removeReminder", "Remove a reminder.", .mutation⟩,
  ⟨"createNote", "Create a note.", .mutation⟩,
  ⟨"replaceNote", "Replace a note.", .mutation⟩,
  ⟨"moveNote", "Move a note.", .mutation⟩,
  ⟨"deleteNote", "Delete a note.", .mutation⟩,
  ⟨"createNotesFolder", "Create a notes folder.", .mutation⟩,
  ⟨"deleteNotesFolder", "Delete a notes folder.", .mutation⟩,
  ⟨"setMailRead", "Set a message read state.", .mutation⟩,
  ⟨"setMailFlagged", "Set a message flagged state.", .mutation⟩,
  ⟨"moveMailMessage", "Move a mail message.", .mutation⟩,
  ⟨"deleteMailMessage", "Delete a mail message.", .mutation⟩,
  ⟨"postNotification", "Post a notification.", .mutation⟩,
  ⟨"dismissNotification", "Dismiss a notification.", .mutation⟩,
  ⟨"dismissAllNotifications", "Dismiss all notifications.", .mutation⟩,
  ⟨"createAlarm", "Create an alarm.", .mutation⟩,
  ⟨"toggleAlarm", "Toggle an alarm.", .mutation⟩,
  ⟨"updateAlarm", "Update an alarm.", .mutation⟩,
  ⟨"deleteAlarm", "Delete an alarm.", .mutation⟩,
  ⟨"placeCall", "Place a phone call.", .mutation⟩,
  ⟨"answerCall", "Answer a phone call.", .mutation⟩,
  ⟨"declineCall", "Decline a phone call.", .mutation⟩,
  ⟨"endCall", "End a phone call.", .mutation⟩,
  ⟨"muteCall", "Mute a phone call.", .mutation⟩,
  ⟨"unmuteCall", "Unmute a phone call.", .mutation⟩,
  ⟨"holdCall", "Hold a phone call.", .mutation⟩,
  ⟨"resumeCall", "Resume a phone call.", .mutation⟩
]

def containsText (text needle : String) : Bool :=
  decide (needle.toList <:+: text.toList)

/-- Rank in the native order: exact, prefix, substring, then description. -/
def searchRank (needle : String) (entry : SearchEntry) : Option Nat :=
  let name := entry.name.toLower
  if name == needle then some 0
  else if name.startsWith needle then some 1
  else if containsText name needle then some 2
  else if containsText entry.description.toLower needle then some 3
  else none

def orderedCatalog (role : Role) : List SearchEntry :=
  (searchCatalog.filter (fun e => role != .reader || e.kind == .query)).mergeSort
    (fun a b => a.name ≤ b.name)

def catalogNames (role : String) : List String :=
  let selected := if role == "reader" then Role.reader else if role == "helper" then Role.helper else Role.full
  (orderedCatalog selected).map SearchEntry.name

/-- Lookup preserves the distinction between unknown and forbidden operations. -/
inductive DescribeResult where
  | found (entry : SearchEntry) | notFound | writeDisabled
  deriving Repr, DecidableEq, BEq

def describeOperation (role : Role) (name : String) : DescribeResult :=
  match (orderedCatalog .full).find? (fun entry => entry.name == name) with
  | none => .notFound
  | some entry =>
      if role == .reader && entry.kind == .mutation then .writeDisabled
      else .found entry

#guard describeOperation .reader "deleteNote" == .writeDisabled
#guard describeOperation .helper "deleteNote" != .writeDisabled

def searchBucket (role : Role) (query : String) (rank : Nat) : List SearchEntry :=
  (orderedCatalog role).filter (fun e => searchRank query.toLower e == some rank)

def searchSchema (role : Role) (query : String) : List SearchEntry :=
  searchBucket role query 0 ++ searchBucket role query 1 ++ searchBucket role query 2 ++ searchBucket role query 3

def searchSchemaNames (role query : String) : List String :=
  let selected := if role == "reader" then Role.reader else if role == "helper" then Role.helper else Role.full
  (searchSchema selected query).map SearchEntry.name

/-- Every rank is emitted in increasing priority and each bucket is sorted by name. -/
theorem search_order_total_and_stable (role : Role) (query : String) :
    searchSchema role query = searchBucket role query 0 ++ searchBucket role query 1 ++
      searchBucket role query 2 ++ searchBucket role query 3 ∧
    ∀ rank, List.Pairwise (fun a b : SearchEntry => a.name ≤ b.name) (searchBucket role query rank) := by
  constructor
  · rfl
  · intro rank
    apply List.Pairwise.filter
    have h := List.pairwise_mergeSort (le := fun a b : SearchEntry => decide (a.name ≤ b.name))
      (by intro a b c hab hbc; exact decide_eq_true (Std.le_trans (of_decide_eq_true hab) (of_decide_eq_true hbc)))
      (by intro a b; simp only [Bool.or_eq_true, decide_eq_true_eq]; exact Std.le_total)
      (searchCatalog.filter (fun e => role != .reader || e.kind == .query))
    simpa only [orderedCatalog, decide_eq_true_eq] using h

#guard searchSchemaNames "reader" "note" == ["note", "notes", "notesAccounts", "notesFolders", "searchNotes"]

end NokoSpec.Plugins.Apple.GqlSchema
