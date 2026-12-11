import Lean

/-! Web strategy decisions. Parsing and URL resolution are represented by their
    externally parsed results; the XML declaration check is modeled on bytes. -/
namespace NokoSpec.Plugins.Web.Strategy

/-- Candidate JSON documents, in the same order as the streaming Rust parser:
the complete input first, then prefixes beginning at each object or array. -/
def jsonCandidates (input : String) : List String :=
  let chars := input.toList
  input.trimAscii.toString :: ((List.range chars.length).flatMap fun i =>
    let suffix := chars.drop i
    if suffix.head? == some '{' || suffix.head? == some '[' then
      (List.range suffix.length).map fun n => String.ofList (suffix.take (n + 1))
    else [])

def firstParsedJson : List String → Option (String × Lean.Json)
  | [] => none
  | candidate :: rest =>
    match Lean.Json.parse candidate with
    | .ok value => some (candidate, value)
    | .error _ => firstParsedJson rest

def extractJsonPayload (input : String) : Option (String × Lean.Json) :=
  firstParsedJson (jsonCandidates input)

theorem firstParsedJson_valid (candidates : List String) (text : String) (value : Lean.Json)
    (h : firstParsedJson candidates = some (text, value)) :
    Lean.Json.parse text = .ok value := by
  induction candidates with
  | nil => simp [firstParsedJson] at h
  | cons candidate rest ih =>
    simp only [firstParsedJson] at h
    cases hp : Lean.Json.parse candidate with
    | error err =>
      rw [hp] at h
      exact ih h
    | ok parsed =>
      rw [hp] at h
      simp only [Option.some.injEq, Prod.mk.injEq] at h
      obtain ⟨rfl, rfl⟩ := h
      exact hp

theorem extract_json_payload_returns_valid_json_or_none (input text : String) (value : Lean.Json)
    (h : extractJsonPayload input = some (text, value)) : Lean.Json.parse text = .ok value :=
  firstParsedJson_valid _ _ _ h

/-- Rust's `to_ascii_uppercase`, which leaves every non-ASCII byte unchanged. -/
def asciiUpper (b : UInt8) : UInt8 :=
  if b.toNat ≥ 97 && b.toNat ≤ 122 then b - 32 else b

def containsBytes (needle input : List UInt8) : Bool := decide (needle <:+: input)

def validateFeedXml (input : List UInt8) : Bool :=
  let upper := input.map asciiUpper
  !(containsBytes "<!DOCTYPE".toUTF8.data.toList upper || containsBytes "<!ENTITY".toUTF8.data.toList upper)

theorem feed_xml_rejects_doctype_and_entities (input : List UInt8)
    (h : containsBytes "<!DOCTYPE".toUTF8.data.toList (input.map asciiUpper) = true ∨
      containsBytes "<!ENTITY".toUTF8.data.toList (input.map asciiUpper) = true) :
    validateFeedXml input = false := by
  unfold validateFeedXml
  dsimp only
  rcases h with h | h
  · rw [h]; rfl
  · rw [h, Bool.or_true]; rfl

/-- `normalize_items` truncates the sorted, deduplicated result to a limit.
    The argument is the list after sorting and deduplication. -/
def normalizeItems (sortedUnique : List α) (limit : Nat) : List α :=
  sortedUnique.take limit

theorem normalized_items_bounded (items : List α) (limit : Nat) :
    (normalizeItems items limit).length ≤ limit := by
  simp [normalizeItems, Nat.min_le_left]

/-- `discover_feeds` filters joined URLs to HTTP(S), after extracting alternate
    feed links. URL parsing and joining are represented by the parsed scheme. -/
def feedSchemeAllowed (scheme : String) : Bool := scheme == "http" || scheme == "https"

def discoverFeeds (candidates : List (String × String)) : List (String × String) :=
  candidates.filter (fun candidate => feedSchemeAllowed candidate.1)

theorem discovered_feeds_scheme_safe (candidates : List (String × String)) (url : String × String)
    (h : url ∈ discoverFeeds candidates) : url.1 = "http" ∨ url.1 = "https" := by
  have p := (List.mem_filter.mp h).2
  simpa [feedSchemeAllowed, Bool.or_eq_true] using p

/-- A successful bounded learning run chooses a validated candidate among the
    first `rounds` proposals; provider failures are projected to absence. -/
def learn (proposals : List α) (valid : α → Bool) (rounds : Nat) : Option α :=
  (proposals.take rounds).find? valid

theorem learn_selects_valid (proposals : List α) (valid : α → Bool) (rounds : Nat) (candidate : α)
    (h : learn proposals valid rounds = some candidate) : valid candidate = true := by
  exact List.find?_some h

/-- Projection of URL joining after the URL library has parsed the base and link.
The URL library accepts schemes other than HTTP(S); the caller must check them. -/
def resolveUrl (joined : Option (String × String)) : Option (String × String) := joined

theorem resolve_url_scheme_safe_given_safe_join (joined : Option (String × String)) (url : String × String)
    (ok : resolveUrl joined = some url) (safe : ∀ v ∈ joined, feedSchemeAllowed v.1 = true) :
    url.1 = "http" ∨ url.1 = "https" := by
  have hs : feedSchemeAllowed url.1 = true := safe url (by simpa [resolveUrl] using ok)
  simpa [feedSchemeAllowed, Bool.or_eq_true] using hs

theorem resolve_url_unsafe_scheme_counterexample :
    resolveUrl (some ("javascript", "alert(1)")) = some ("javascript", "alert(1)") := rfl

/-- Discovery checks schemes but does not check origin; the origin condition is
therefore an explicit premise, not a property of the Rust function. -/
theorem discovered_feeds_same_or_declared_origin_scheme_safe_given_origin
    (candidates : List (String × String)) (url : String × String)
    (h : url ∈ discoverFeeds candidates) (originAllowed : url.2 = "same" ∨ url.2 = "declared") :
    (url.1 = "http" ∨ url.1 = "https") ∧ (url.2 = "same" ∨ url.2 = "declared") :=
  ⟨discovered_feeds_scheme_safe candidates url h, originAllowed⟩

theorem discovered_feeds_cross_origin_counterexample :
    ("https", "other") ∈ discoverFeeds [("https", "other")] := by
  simp [discoverFeeds, feedSchemeAllowed]

/-- Feed and CSS extraction truncate the resulting list to the given limit. -/
def boundedExtract (items : List α) (limit : Nat) : List α := items.take limit

theorem bounded_extract_length (items : List α) (limit : Nat) :
    (boundedExtract items limit).length ≤ limit := List.length_take_le _ _

/-- Parsed JSON-path traversal. `lookup` implements JSON object/array lookup;
syntax errors occur before traversal and missing children yield `none`. -/
def jsonPath (lookup : α → β → Option α) : α → List β → Option α
  | value, [] => some value
  | value, key :: rest => (lookup value key).bind (fun child => jsonPath lookup child rest)

def jsonPathSteps (lookup : α → β → Option α) : α → List β → Nat
  | _, [] => 0
  | value, key :: rest => match lookup value key with
    | none => 1
    | some child => 1 + jsonPathSteps lookup child rest

theorem json_path_total_and_bounded (lookup : α → β → Option α) (value : α) (path : List β) :
    jsonPathSteps lookup value path ≤ path.length := by
  induction path generalizing value with
  | nil => simp [jsonPathSteps]
  | cons key rest ih =>
    simp only [jsonPathSteps, List.length_cons]
    cases h : lookup value key with
    | none => simp
    | some child => simp only; have bound := ih child; omega

end NokoSpec.Plugins.Web.Strategy
