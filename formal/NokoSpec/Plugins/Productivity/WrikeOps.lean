import NokoSpec.Plugins.Productivity.WrikeTier

/-! Models of selected Wrike operations.  The GraphQL model assumes the SDK
    parser has already accepted the document; sizes are measured in bytes. -/
namespace NokoSpec.Plugins.Productivity.WrikeOps
open NokoSpec.Plugins.Productivity.WrikeTier

def graphqlAccepted (parserAccepted : Bool) (bytes roots depth : Nat) : Bool :=
  parserAccepted && validWrikeGraphQL bytes roots depth

/-- URL form encoding leaves only ASCII alphanumerics and `* - . _`
    unescaped. Spaces are encoded as `%20` in path parameters. -/
def pathByteUnescaped (v : Nat) : Bool :=
  (v ≥ 48 && v ≤ 57) || (v ≥ 65 && v ≤ 90) ||
    (v ≥ 97 && v ≤ 122) || v == 42 || v == 45 || v == 46 || v == 95

def hexDigit (n : Nat) : Nat := if n < 10 then 48 + n else 55 + n

def encodePathByte (v : Nat) : List Nat :=
  if pathByteUnescaped v then [v] else [37, hexDigit (v / 16), hexDigit (v % 16)]

def encodedPath (id : String) : List Nat :=
  id.toUTF8.data.toList.flatMap (fun b => encodePathByte b.toNat)

def requestPathAccepted (id : String) : Bool :=
  !id.isEmpty && id != "." && id != ".." &&
    id.toUTF8.data.toList.foldl (fun n b =>
      n + if pathByteUnescaped b.toNat then 1 else 3) 37 ≤ 65534

private theorem hexDigit_ne_slash (n : Nat) : hexDigit n ≠ 47 := by
  unfold hexDigit
  split <;> omega

private theorem unescaped_ne_slash (v : Nat) (h : pathByteUnescaped v = true) : v ≠ 47 := by
  simp [pathByteUnescaped] at h
  omega

private theorem encodePathByte_no_slash (v : Nat) : 47 ∉ encodePathByte v := by
  unfold encodePathByte
  split
  · rename_i h
    simpa using Ne.symm (unescaped_ne_slash v h)
  · simp [Ne.symm (hexDigit_ne_slash (v / 16)), Ne.symm (hexDigit_ne_slash (v % 16))]

/-- The encoded identifier remains a single path segment beneath the fixed
    API/tasks prefix; no input byte can encode to a path separator. -/
theorem request_path_contained (id : String)
    (h : requestPathAccepted id = true) :
    id ≠ "" ∧ id ≠ "." ∧ id ≠ ".." ∧
    47 ∉ encodedPath id ∧
    id.toUTF8.data.toList.foldl (fun n b =>
      n + if pathByteUnescaped b.toNat then 1 else 3) 37 ≤ 65534 := by
  have hs : 47 ∉ encodedPath id := by
    simp only [encodedPath, List.mem_flatMap, not_exists, not_and]
    intro b _
    exact encodePathByte_no_slash b.toNat
  simp only [requestPathAccepted, Bool.and_eq_true] at h
  have hv : id ≠ "" ∧ id ≠ "." ∧ id ≠ ".." ∧
      id.toUTF8.data.toList.foldl (fun n b =>
        n + if pathByteUnescaped b.toNat then 1 else 3) 37 ≤ 65534 := by
    simpa [String.isEmpty_iff, and_assoc] using h
  exact ⟨hv.1, hv.2.1, hv.2.2.1, hs, hv.2.2.2⟩

theorem graphql_parse_limits (p : Bool) (bytes roots depth : Nat)
    (h : graphqlAccepted p bytes roots depth = true) :
    bytes ≤ 65536 ∧ roots ≤ 10 ∧ depth ≤ 8 := by
  simp [graphqlAccepted, validWrikeGraphQL] at h
  exact ⟨h.2.1.1, h.2.1.2, h.2.2⟩

/-- Resource admission for syntactically valid, small generated documents with
    positive root count and depth.  The oracle restricts this projection to
    documents far smaller than the byte limit. -/
def graphqlLimits (roots depth : Nat) : Bool := validWrikeGraphQL 0 roots depth

/-- The sequence of cursor-bearing page results examined before termination.
    A repeated cursor stops traversal; ten requests are the hard bound. -/
def scanCursors : Nat → List String → List String → List String
  | 0, _, _ => []
  | _, _, [] => []
  | fuel + 1, seen, cursor :: rest =>
      if seen.contains cursor then []
      else cursor :: scanCursors fuel (cursor :: seen) rest

theorem scanCursors_length_le (fuel : Nat) (seen cursors : List String) :
    (scanCursors fuel seen cursors).length ≤ fuel := by
  induction fuel generalizing seen cursors with
  | zero => simp [scanCursors]
  | succ fuel ih =>
    cases cursors with
    | nil => simp [scanCursors]
    | cons cursor rest =>
      simp only [scanCursors]
      split
      · simp
      · simp only [List.length_cons, Nat.add_le_add_iff_right]
        exact ih (cursor :: seen) rest

theorem traverse_terminates_within_limit (cursors : List String) :
    (scanCursors 10 [] cursors).length ≤ 10 := scanCursors_length_le 10 [] cursors

private theorem scanCursors_disjoint (fuel : Nat) (seen cursors : List String)
    (item : String) (h : item ∈ seen) : item ∉ scanCursors fuel seen cursors := by
  induction fuel generalizing seen cursors with
  | zero => simp [scanCursors]
  | succ fuel ih =>
    cases cursors with
    | nil => simp [scanCursors]
    | cons cursor rest =>
      simp only [scanCursors]
      split
      · simp
      · rename_i hn
        simp only [List.mem_cons, not_or]
        constructor
        · intro he
          subst item
          simp [h] at hn
        · exact ih (cursor :: seen) rest (by simp [h])

theorem scanCursors_nodup (fuel : Nat) (seen cursors : List String) :
    (scanCursors fuel seen cursors).Nodup := by
  induction fuel generalizing seen cursors with
  | zero => simp [scanCursors]
  | succ fuel ih =>
    cases cursors with
    | nil => simp [scanCursors]
    | cons cursor rest =>
      simp only [scanCursors]
      split
      · simp
      · simp only [List.nodup_cons]
        constructor
        · exact scanCursors_disjoint fuel (cursor :: seen) rest cursor (by simp)
        · exact ih (cursor :: seen) rest

theorem traverse_terminates_no_duplicate_cursor (cursors : List String) :
    (scanCursors 10 [] cursors).length ≤ 10 ∧ (scanCursors 10 [] cursors).Nodup :=
  ⟨scanCursors_length_le 10 [] cursors, scanCursors_nodup 10 [] cursors⟩

/-- Correlation marker rules, including Unicode C0 and C1 control characters. -/
def correlationMarker (eventId : String) : Option String :=
  if eventId.isEmpty || eventId.toList.any (fun c => c.toNat < 32 || (c.toNat ≥ 127 && c.toNat ≤ 159) || c == ']') then none
  else some ("[noko-correlation:" ++ eventId ++ "]")

def hasCorrelation (description eventId : String) : Bool :=
  match correlationMarker eventId with
  | none => false
  | some marker => description.contains marker ||
      description.contains ("[riela-correlation:" ++ eventId ++ "]")

theorem correlation_marker_roundtrip_and_injective (x y marker : String)
    (hx : correlationMarker x = some marker) (hy : correlationMarker y = some marker) :
    hasCorrelation marker x = true ∧ x = y := by
  constructor
  · simp [hasCorrelation, hx]
  · unfold correlationMarker at hx hy
    split at hx <;> simp_all
    have h := hx.trans hy.2.symm
    simpa using h

/-- Required-field and unknown-field checks shared by the three resolver tiers.
    This is a narrow projection; type and nested-value checks are separate. -/
def resolverFieldAdmission (required present unknown : Bool) : Bool :=
  !unknown && (!required || present)

/-- The current file sink fails closed with Unsupported, even for absent paths. -/
def writeExclusive (_existing : Bool) : Bool := false

/-- A filesystem observation distinguishes an absent target, a regular file,
    and a symbolic link.  The implementation currently returns Unsupported
    before performing any filesystem operation, preserving the observation. -/
inductive Destination
  | absent
  | file (contents : List UInt8)
  | symlink (target : String)
  deriving Repr, DecidableEq

def writeExclusiveState (before : Destination) (_data : List UInt8) : Destination × Bool :=
  (before, false)

theorem write_exclusive_never_overwrites (before : Destination) (data : List UInt8) :
    (writeExclusiveState before data).1 = before ∧
    (writeExclusiveState before data).2 = false := by
  cases before <;> simp [writeExclusiveState]

/-- The returned response identifier need not equal the request identifier.
    Only a reviewed empty response may substitute the validated request ID. -/
def confirmedIdentifier (responseId : Option String) (dataEmpty allowEmpty : Bool)
    (requestId : String) : Option String :=
  match responseId with
  | some id => if id.isEmpty then none else some id
  | none => if dataEmpty && allowEmpty && !requestId.isEmpty then some requestId else none

/-- A response identifier is accepted even when it differs from the request.
    Consequently exact request/response matching is not an implementation invariant. -/
theorem admin_exact_confirmation_counterexample :
    confirmedIdentifier (some "different") false false "requested" = some "different" ∧
    "different" ≠ "requested" := by
  decide

/-- Specification: a deletion response confirms only the requested identifier. -/
def exactConfirmation (responseId requestId : String) : Bool :=
  !responseId.isEmpty && responseId == requestId

theorem admin_requires_exact_confirmation (responseId requestId : String)
    (h : exactConfirmation responseId requestId = true) : responseId = requestId := by
  simp [exactConfirmation] at h
  exact h.2

theorem empty_response_confirmation_requires_policy (id : String)
    (h : confirmedIdentifier none true false id = some id) : False := by
  simp [confirmedIdentifier] at h

inductive FailureClass | retry | terminal | denied deriving Repr, DecidableEq
/-- Desired classification, distinct from the known implementation divergences. -/
def classifyBodyLimit : FailureClass := .terminal
def classifyAccessDenied : FailureClass := .denied

theorem get_body_limit_terminal_not_transient : classifyBodyLimit = .terminal := rfl
theorem access_denied_is_denied : classifyAccessDenied = .denied := rfl

/-- Observable specification for an oversized GET response. -/
def bodyLimitTerminalSpec : Bool :=
  match classifyBodyLimit with | .terminal => true | _ => false

/-- Observable specification for an access-denied callback. -/
def oauthDeniedSpec : Bool :=
  match classifyAccessDenied with | .denied => true | _ => false
end NokoSpec.Plugins.Productivity.WrikeOps
