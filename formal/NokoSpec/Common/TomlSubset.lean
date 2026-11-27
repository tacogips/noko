import Lean

/-! A deliberately small TOML configuration language. Keys and table names
are bare ASCII identifiers; values are decimal integers, booleans, or quoted
strings without escapes. Unsupported syntax is rejected rather than guessed. -/
namespace NokoSpec.Common.TomlSubset

inductive Value where
  | text (value : String)
  | integer (value : Int)
  | boolean (value : Bool)
  deriving Repr, BEq, DecidableEq

inductive Token where
  | ignore
  | section (name : String)
  | assignment (key : String) (value : Value)
  deriving Repr, BEq, DecidableEq

abbrev Table := List (String × String × Value)

def trim (s : String) : String := s.trimAscii.toString

def keyChar (c : Char) : Bool :=
  c.isAlphanum || c == '_' || c == '-'

def validKey (s : String) : Bool :=
  !s.isEmpty && s.toList.all keyChar

def parseValue (s : String) : Except String Value :=
  let s := trim s
  if s == "true" then .ok (.boolean true)
  else if s == "false" then .ok (.boolean false)
  else match s.toList with
    | '"' :: rest =>
      match rest.reverse with
      | '"' :: contents =>
        if contents.any (fun c => c == '"' || c == '\\' || c == '\n' || c == '\r') then
          .error "unsupported string character"
        else .ok (.text (String.ofList contents.reverse))
      | _ => .error "unterminated string"
    | _ => match s.toInt? with
      | some n => .ok (.integer n)
      | none => .error "unsupported value"

def tokenize (line : String) : Except String Token :=
  let s := trim line
  if s.isEmpty || s.startsWith "#" then .ok .ignore
  else match s.toList with
    | '[' :: rest =>
      match rest.reverse with
      | ']' :: name =>
        let key := trim (String.ofList name.reverse)
        if validKey key then .ok (.section key) else .error "invalid section"
      | _ => .error "invalid section"
    | _ =>
      match s.splitOn "=" with
      | [key, value] =>
        let key := trim key
        if validKey key then do
          let value ← parseValue value
          pure (.assignment key value)
        else .error "invalid key"
      | _ => .error "invalid assignment"

def add (table : Table) (sec key : String) (value : Value) : Except String Table :=
  if table.any (fun (s, k, _) => s == sec && k == key) then
    .error "duplicate key"
  else .ok (table ++ [(sec, key, value)])

def step (state : String × Table) (line : String) : Except String (String × Table) := do
  match ← tokenize line with
  | .ignore => pure state
  | .section name => pure (name, state.2)
  | .assignment key value => pure (state.1, ← add state.2 state.1 key value)

def parse (input : String) : Except String Table := do
  let (_, table) ← (input.splitOn "\n").foldlM step ("", [])
  pure table

theorem add_empty (sec key : String) (value : Value) :
    add [] sec key value = .ok [(sec, key, value)] := by rfl

#guard match parse "" with | .ok [] => true | _ => false

theorem duplicate_key (table : Table) (sec key : String) (value : Value)
    (h : table.any (fun (s, k, _) => s == sec && k == key) = true) :
    add table sec key value = .error "duplicate key" := by
  simp [add, h]

#guard match parse "name = \"vemna\"\n[retry]\ncount = 3\nenabled = true" with
  | .ok table => table == [("", "name", .text "vemna"), ("retry", "count", .integer 3),
    ("retry", "enabled", .boolean true)]
  | .error _ => false
#guard match parse "a=1\na=2" with | .error _ => true | .ok _ => false
#guard match parse "a = [1, 2]" with | .error _ => true | .ok _ => false

end NokoSpec.Common.TomlSubset
