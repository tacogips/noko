import Std

/-! Decisions used by the X core cache and environment. The modeled scanner
    classifies any document with a mutation conservatively. -/
namespace NokoSpec.Plugins.Social.XCore

/-- Lexical states used to ignore GraphQL comments and quoted values. -/
inductive ScanMode where
  | normal | comment | quoted | block
  deriving BEq

/-- Collect operation keywords, skipping comments, strings and selection contents.
    The `expectOp` flag prevents an operation name from becoming a keyword. -/
def scanChars : List Char → ScanMode → Nat → Bool → String → List String
  | [], _, depth, expectOp, word =>
      if depth == 0 && expectOp && !word.isEmpty then [word] else []
  | c :: cs, mode, depth, expectOp, word =>
    match mode with
    | .comment => if c == '\n' || c == '\r' then scanChars cs .normal depth expectOp ""
                  else scanChars cs .comment depth expectOp ""
    | .quoted =>
      if c == '\\' then scanChars (cs.drop 1) .quoted depth expectOp ""
      else if c == '"' then scanChars cs .normal depth expectOp ""
      else scanChars cs .quoted depth expectOp ""
    | .block =>
      if c == '\\' && cs.take 3 == ['"', '"', '"'] then scanChars (cs.drop 3) .block depth expectOp ""
      else if c == '"' && cs.take 2 == ['"', '"'] then scanChars (cs.drop 2) .normal depth expectOp ""
      else scanChars cs .block depth expectOp ""
    | .normal =>
      if c.isAlphanum || c == '_' then scanChars cs .normal depth expectOp (word.push c)
      else
        let operation := depth == 0 && expectOp && !word.isEmpty
        let words := if operation then [word] else []
        let expecting := expectOp && !operation
        let next := if c == '#' then scanChars cs .comment depth expecting ""
          else if c == '"' then
            if cs.take 2 == ['"', '"'] then scanChars (cs.drop 2) .block depth expecting ""
            else scanChars cs .quoted depth expecting ""
          else if c == '{' || c == '(' || c == '[' then
            scanChars cs .normal (depth + 1) false ""
          else if c == '}' || c == ')' || c == ']' then
            scanChars cs .normal (depth - 1) (depth == 1 && c == '}') ""
          else scanChars cs .normal depth expecting ""
        words ++ next
termination_by chars => chars.length

/-- Recognized operation keywords, excluding text inside comments and strings. -/
def scanOperations (document : String) : List String :=
  scanChars document.toList .normal 0 true ""

def scanMutation (document : String) : Bool := (scanOperations document).contains "mutation"

theorem scan_detects_mutation_despite_comments_and_strings (document : String)
    (h : "mutation" ∈ scanOperations document) : scanMutation document = true := by
  simpa [scanMutation] using h

theorem multiple_operations_conservative (document : String)
    (before after : List String)
    (h : scanOperations document = before ++ "mutation" :: after) :
    scanMutation document = true := by
  simp [scanMutation, h]

/-- Lexical regression cases exercise comments, quoted values, and a block string. -/
theorem scan_hostile_lexical_cases :
    scanMutation "# mutation\nquery { a }" = false ∧
    scanMutation "query { f(arg: \"mutation\") }" = false ∧
    scanMutation "query { f(arg: \"\"\"mutation\"\"\") }" = false ∧
    scanMutation "\uFEFFquery { a }" = false := by
  decide +kernel

theorem scan_two_operations_detects_mutation :
    scanMutation "query { a } mutation { b }" = true := by
  decide +kernel


def validUserId (id : String) : Bool :=
  1 ≤ id.utf8ByteSize && id.utf8ByteSize ≤ 32 &&
    id.toList.all (fun c => c ≥ '0' && c ≤ '9')

theorem valid_user_id_digits_bounded (id : String) (h : validUserId id = true) :
    1 ≤ id.utf8ByteSize ∧ id.utf8ByteSize ≤ 32 ∧
      id.toList.all (fun c => c ≥ '0' && c ≤ '9') = true := by
  simpa [validUserId, Bool.and_eq_true, and_assoc] using h

/-- The cache budget assumes a previously validated cache. Natural subtraction
    matches the saturating remainder at the boundary. -/
def lookupCapacity (rows bytes : Nat) : Nat :=
  min (10000 - rows) ((800000 - bytes) / 768)

theorem lookup_capacity_bounded (rows bytes : Nat) :
    lookupCapacity rows bytes ≤ 10000 - rows ∧
    lookupCapacity rows bytes ≤ (800000 - bytes) / 768 := by
  exact ⟨Nat.min_le_left _ _, Nat.min_le_right _ _⟩

def unknownIds (known candidates : List String) : Option (List String) :=
  if candidates.all validUserId then
    some (((candidates.filter fun id => !known.contains id).eraseDups).mergeSort)
  else none

/-- Each cached row is serialized with the fixed username `u` and no name. -/
def memoryCapacity (known : List String) : Nat :=
  let unique := known.eraseDups
  let rowBytes := (unique.map (fun id => 24 + id.utf8ByteSize)).sum
  lookupCapacity unique.length (2 + rowBytes + (unique.length - 1))

/-- Valid rows learned through repeated `remember` calls, in cache order. -/
def rememberedIds (known candidates : List String) : List String :=
  (((candidates.filter (fun id => validUserId id && !known.contains id)).eraseDups).mergeSort)

/-- The newly learned identifiers are disjoint from the initial cache. -/
def delta (known learned : List String) : List String :=
  learned.filter (fun id => !known.contains id)

theorem delta_disjoint_from_known (known learned : List String) (id : String)
    (h : id ∈ delta known learned) : id ∉ known := by
  simp_all [delta, List.mem_filter]

def envAllowed (primary legacy : Option String) : Bool :=
  match primary, legacy with
  | some a, some b => a.isEmpty || b.isEmpty || a == b
  | _, _ => true

theorem env_conflict_rejected (a b : String) (ha : a.isEmpty = false)
    (hb : b.isEmpty = false) (hne : a ≠ b) :
    envAllowed (some a) (some b) = false := by
  simp [envAllowed, ha, hb, hne]

/-- OAuth encoding operates on UTF-8 bytes, not Unicode code points. -/
def unreserved (b : UInt8) : Bool :=
  (65 ≤ b.toNat && b.toNat ≤ 90) || (97 ≤ b.toNat && b.toNat ≤ 122) ||
  (48 ≤ b.toNat && b.toNat ≤ 57) || [45, 46, 95, 126].contains b.toNat

def hexDigit (n : Nat) : Char :=
  Char.ofNat (if n < 10 then n + 48 else n - 10 + 65)

def encodeByte (b : UInt8) : String :=
  if unreserved b then String.singleton (Char.ofNat b.toNat)
  else String.ofList ['%', hexDigit (b.toNat / 16), hexDigit (b.toNat % 16)]

def percentEncode (input : String) : String :=
  String.join (input.toUTF8.data.toList.map encodeByte)

theorem percent_encode_only_unreserved_literal (b : UInt8)
    (h : unreserved b = false) :
    encodeByte b = String.ofList ['%', hexDigit (b.toNat / 16), hexDigit (b.toNat % 16)] := by
  simp [encodeByte, h]

theorem percent_encode_unreserved_literal (b : UInt8)
    (h : unreserved b = true) :
    encodeByte b = String.singleton (Char.ofNat b.toNat) := by
  simp [encodeByte, h]

def encodeRequestQuery (parameters : List (String × String)) : String :=
  String.intercalate "&" (parameters.map (fun (k, v) => percentEncode k ++ "=" ++ percentEncode v))

def oauthPairLE (a b : String × String) : Bool :=
  a.1 < b.1 || (a.1 == b.1 && a.2 ≤ b.2)

theorem oauthPairLE_trans (a b c : String × String)
    (h : oauthPairLE a b) (h' : oauthPairLE b c) : oauthPairLE a c := by
  simp only [oauthPairLE, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq] at *
  rcases h with h | ⟨h, h2⟩ <;> rcases h' with h' | ⟨h', h2'⟩
  · left; exact Std.lt_trans h h'
  · left; simpa [h'] using h
  · left; simpa [h] using h'
  · right; exact ⟨h.trans h', Std.le_trans h2 h2'⟩

theorem oauthPairLE_total (a b : String × String) : oauthPairLE a b || oauthPairLE b a := by
  simp only [oauthPairLE, Bool.or_eq_true, Bool.and_eq_true, decide_eq_true_eq, beq_iff_eq]
  rcases Std.lt_trichotomy a.1 b.1 with h | h | h
  · exact Or.inl (Or.inl h)
  · rcases (Std.le_total : a.2 ≤ b.2 ∨ b.2 ≤ a.2) with h' | h'
    · exact Or.inl (Or.inr ⟨h, h'⟩)
    · exact Or.inr (Or.inr ⟨h.symm, h'⟩)
  · exact Or.inr (Or.inl h)

def normalizedPairs (parameters : List (String × String)) : List (String × String) :=
  ((parameters.filter (fun (k, _) => k != "oauth_signature")).map
    (fun (k, v) => (percentEncode k, percentEncode v))).mergeSort
      oauthPairLE

def oauthBaseString (method uri : String) (parameters : List (String × String)) : String :=
  let normalized := String.intercalate "&" ((normalizedPairs parameters).map
    (fun (k, v) => k ++ "=" ++ v))
  method.toUpper ++ "&" ++ percentEncode uri ++ "&" ++ percentEncode normalized

theorem oauth_params_sorted_and_encoded (parameters : List (String × String)) :
    (normalizedPairs parameters).Pairwise (fun a b => oauthPairLE a b = true) ∧
    ∀ pair ∈ normalizedPairs parameters, ∃ k v, (k, v) ∈ parameters ∧
      k ≠ "oauth_signature" ∧ pair = (percentEncode k, percentEncode v) := by
  constructor
  · exact List.pairwise_mergeSort oauthPairLE_trans oauthPairLE_total _
  · intro pair h
    have hm := (List.mem_mergeSort).mp h
    simp only [List.mem_map, List.mem_filter, bne_iff_ne] at hm
    obtain ⟨⟨k, v⟩, ⟨hin, hk⟩, hp⟩ := hm
    exact ⟨k, v, hin, hk, hp.symm⟩

example : percentEncode "~*+ é" = "~%2A%2B%20%C3%A9" := by decide
example : encodeRequestQuery [("b", "+"), ("a", "~")] = "b=%2B&a=~" := by decide

end NokoSpec.Plugins.Social.XCore
