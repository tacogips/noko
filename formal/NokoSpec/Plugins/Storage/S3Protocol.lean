import NokoSpec.Plugins.Storage.S3Gateway

/-! Routing decisions corresponding to `s3/protocol::route_request`. -/
namespace NokoSpec.Plugins.Storage.S3Protocol

inductive Operation where
  | listBuckets | headBucket | listObjectsV2 | headObject | getObject | putObject | deleteObject
  deriving DecidableEq, Repr

def routeRequest (method : String) (hasBucket hasKey listV2 : Bool) : Option Operation :=
  match method, hasBucket, hasKey, listV2 with
  | "GET", false, false, _ => some .listBuckets
  | "HEAD", true, false, _ => some .headBucket
  | "GET", true, false, true => some .listObjectsV2
  | "HEAD", true, true, _ => some .headObject
  | "GET", true, true, _ => some .getObject
  | "PUT", true, true, _ => some .putObject
  | "DELETE", true, true, _ => some .deleteObject
  | _, _, _, _ => none

theorem route_deterministic_and_total (method : String) (bucket key listV2 : Bool)
    (op : Operation) :
    routeRequest method bucket key listV2 = some op ↔
      (method = "GET" ∧ bucket = false ∧ key = false ∧ op = .listBuckets) ∨
      (method = "HEAD" ∧ bucket = true ∧ key = false ∧ op = .headBucket) ∨
      (method = "GET" ∧ bucket = true ∧ key = false ∧ listV2 = true ∧ op = .listObjectsV2) ∨
      (method = "HEAD" ∧ bucket = true ∧ key = true ∧ op = .headObject) ∨
      (method = "GET" ∧ bucket = true ∧ key = true ∧ op = .getObject) ∨
      (method = "PUT" ∧ bucket = true ∧ key = true ∧ op = .putObject) ∨
      (method = "DELETE" ∧ bucket = true ∧ key = true ∧ op = .deleteObject) := by
  cases bucket <;> cases key <;> cases listV2 <;>
    by_cases h1 : method = "GET" <;> by_cases h2 : method = "HEAD" <;>
    by_cases h3 : method = "PUT" <;> by_cases h4 : method = "DELETE" <;>
    simp_all [routeRequest, eq_comm]

theorem route_rejects_key_without_bucket (method : String) (listV2 : Bool) :
    routeRequest method false true listV2 = none := by
  simp [routeRequest]

end NokoSpec.Plugins.Storage.S3Protocol

namespace NokoSpec.Plugins.Storage.S3Protocol

structure Target where
  bucket : Option String
  key : Option String
  deriving DecidableEq, Repr

theorem route_rejects_ambiguous (method : String) (bucket key listV2 : Bool)
    (h : ∀ op : Operation, ¬ ((method = "GET" ∧ bucket = false ∧ key = false ∧ op = .listBuckets) ∨
      (method = "HEAD" ∧ bucket = true ∧ key = false ∧ op = .headBucket) ∨
      (method = "GET" ∧ bucket = true ∧ key = false ∧ listV2 = true ∧ op = .listObjectsV2) ∨
      (method = "HEAD" ∧ bucket = true ∧ key = true ∧ op = .headObject) ∨
      (method = "GET" ∧ bucket = true ∧ key = true ∧ op = .getObject) ∨
      (method = "PUT" ∧ bucket = true ∧ key = true ∧ op = .putObject) ∨
      (method = "DELETE" ∧ bucket = true ∧ key = true ∧ op = .deleteObject))) :
    routeRequest method bucket key listV2 = none := by
  cases hr : routeRequest method bucket key listV2 with
  | none => rfl
  | some op => exact False.elim (h op ((route_deterministic_and_total method bucket key listV2 op).mp hr))

/-- Escaped text is represented as XML text and entity tokens. Raw XML markup
characters are always emitted as entities; this representation omits serialization. -/
inductive XmlToken where
  | text (c : Char)
  | amp | lt | gt | quot | apos
  deriving DecidableEq, Repr

def escapeChar (c : Char) : XmlToken :=
  if c = '&' then .amp else if c = '<' then .lt else if c = '>' then .gt
  else if c = '"' then .quot else if c = '\'' then .apos else .text c

def unescapeChar : XmlToken → Char
  | .text c => c | .amp => '&' | .lt => '<' | .gt => '>' | .quot => '"' | .apos => '\''

def escapeXml (s : List Char) : List XmlToken := s.map escapeChar
def unescapeXml (s : List XmlToken) : List Char := s.map unescapeChar

theorem unescape_escape_char (c : Char) : unescapeChar (escapeChar c) = c := by
  by_cases h₁ : c = '&' <;> by_cases h₂ : c = '<' <;>
    by_cases h₃ : c = '>' <;> by_cases h₄ : c = '"' <;>
    by_cases h₅ : c = '\'' <;> simp_all [escapeChar, unescapeChar]

theorem escape_xml_roundtrip (s : List Char) : unescapeXml (escapeXml s) = s := by
  simp only [unescapeXml, escapeXml, List.map_map]
  have h : (unescapeChar ∘ escapeChar) = id := by
    funext c
    exact unescape_escape_char c
  simp [h]

def isRawMarkup : XmlToken → Bool
  | .text c => c == '&' || c == '<' || c == '>' || c == '"' || c == '\''
  | _ => false

theorem escaped_has_no_markup_chars (s : List Char) :
    (escapeXml s).all (fun t => !isRawMarkup t) = true := by
  simp only [escapeXml, List.all_map]
  apply List.all_eq_true.mpr
  intro c _
  dsimp only [Function.comp_apply]
  by_cases h₁ : c = '&' <;> by_cases h₂ : c = '<' <;>
    by_cases h₃ : c = '>' <;> by_cases h₄ : c = '"' <;>
    by_cases h₅ : c = '\'' <;> simp_all [escapeChar, isRawMarkup]

/-- XML response fields represented by escaped text nodes. The parser discards
empty text nodes, as does the Rust parser. -/
structure ListObjectsV2 where
  keys : List (List Char)
  prefixes : List (List Char)
  token : Option (List Char)
  truncated : Bool
  deriving DecidableEq, Repr

structure EncodedList where
  keys : List (List XmlToken)
  prefixes : List (List XmlToken)
  token : Option (List XmlToken)
  truncated : Bool

def encodeListObjectsV2 (x : ListObjectsV2) : EncodedList :=
  ⟨x.keys.map escapeXml, x.prefixes.map escapeXml, x.token.map escapeXml, x.truncated⟩

def parseListObjectsV2Xml (x : EncodedList) : ListObjectsV2 :=
  ⟨(x.keys.map unescapeXml).filter (· != []),
   (x.prefixes.map unescapeXml).filter (· != []),
   x.token.map unescapeXml |>.filter (· != []), x.truncated⟩

theorem list_v2_roundtrip (x : ListObjectsV2)
    (hk : x.keys.all (· != []) = true) (hp : x.prefixes.all (· != []) = true)
    (ht : x.token.all (· != []) = true) :
    parseListObjectsV2Xml (encodeListObjectsV2 x) = x := by
  cases x with
  | mk keys prefixes token truncated =>
    simp only [encodeListObjectsV2, parseListObjectsV2Xml, List.map_map,
      escape_xml_roundtrip, Function.comp_def]
    simp only at hk hp ht
    have hkeys : keys.filter (· != []) = keys := List.filter_eq_self.mpr (List.all_eq_true.mp hk)
    have hprefix : prefixes.filter (· != []) = prefixes := List.filter_eq_self.mpr (List.all_eq_true.mp hp)
    cases token <;> simp_all [Option.map, Option.filter, escape_xml_roundtrip]

/-- Input is tokenized into literal bytes, complete escapes and malformed escapes.
UTF-8 validity is decided separately, matching the final Rust conversion. -/
inductive PercentToken where
  | literal (byte : UInt8)
  | escape (high low : Nat)
  | invalid
  deriving DecidableEq, Repr

def decodePercentToken : PercentToken → Option UInt8
  | .literal b => some b
  | .escape h l => if h < 16 ∧ l < 16 then some (UInt8.ofNat (h * 16 + l)) else none
  | .invalid => none

def percentDecode (tokens : List PercentToken) (validUtf8 : Bool) : Option (List UInt8) :=
  if validUtf8 then tokens.mapM decodePercentToken else none

theorem percent_decode_rejects_invalid_escape (pre suffix : List PercentToken)
    (validUtf8 : Bool) :
    percentDecode (pre ++ [.invalid] ++ suffix) validUtf8 = none := by
  cases validUtf8 <;> simp [percentDecode, List.mapM_append, decodePercentToken]

/-- Serialized form of the five named entities emitted by Rust's encoder. -/
def serializeXmlToken : XmlToken → List Char
  | .text c => [c]
  | .amp => "&amp;".toList
  | .lt => "&lt;".toList
  | .gt => "&gt;".toList
  | .quot => "&quot;".toList
  | .apos => "&apos;".toList

def escapeXmlText (s : String) : String :=
  String.ofList ((escapeXml s.toList).flatMap serializeXmlToken)

/-- Serialized S3 error document, with both text fields XML escaped. -/
def encodeError (code message : String) : String :=
  "<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>" ++ escapeXmlText code ++
  "</Code><Message>" ++ escapeXmlText message ++ "</Message></Error>"

/-- Rust's serialized ListObjectsV2 response for the modeled fields. -/
def encodeListObjectsXml (x : ListObjectsV2) : String :=
  "<?xml version=\"1.0\" encoding=\"UTF-8\"?><ListBucketResult>" ++
  String.join (x.keys.map fun key => "<Contents><Key>" ++ escapeXmlText (String.ofList key) ++ "</Key></Contents>") ++
  String.join (x.prefixes.map fun key => "<CommonPrefixes><Prefix>" ++ escapeXmlText (String.ofList key) ++ "</Prefix></CommonPrefixes>") ++
  (if x.truncated then "<IsTruncated>true</IsTruncated>" else "<IsTruncated>false</IsTruncated>") ++
  (match x.token with
    | none => ""
    | some token => "<NextContinuationToken>" ++ escapeXmlText (String.ofList token) ++ "</NextContinuationToken>") ++
  "</ListBucketResult>"

/-- Expected parse result for an encoder-produced document; empty text fields
are omitted by the Rust parser. This is not a parser for arbitrary XML. -/
def roundtripListObjectsV2 (x : ListObjectsV2) : ListObjectsV2 :=
  parseListObjectsV2Xml (encodeListObjectsV2 x)

/-- Named entity parser. Numeric entities accepted by Rust are excluded from
this named-entity subset, but are never emitted by `escapeXmlText`. -/
def unescapeNamedXmlChars : Nat → List Char → Option (List Char)
  | 0, [] => some []
  | 0, _ => none
  | _ + 1, [] => some []
  | fuel + 1, '&' :: 'a' :: 'm' :: 'p' :: ';' :: rest =>
      (unescapeNamedXmlChars fuel rest).map ('&' :: ·)
  | fuel + 1, '&' :: 'l' :: 't' :: ';' :: rest =>
      (unescapeNamedXmlChars fuel rest).map ('<' :: ·)
  | fuel + 1, '&' :: 'g' :: 't' :: ';' :: rest =>
      (unescapeNamedXmlChars fuel rest).map ('>' :: ·)
  | fuel + 1, '&' :: 'q' :: 'u' :: 'o' :: 't' :: ';' :: rest =>
      (unescapeNamedXmlChars fuel rest).map ('"' :: ·)
  | fuel + 1, '&' :: 'a' :: 'p' :: 'o' :: 's' :: ';' :: rest =>
      (unescapeNamedXmlChars fuel rest).map ('\'' :: ·)
  | _ + 1, '&' :: _ => none
  | fuel + 1, c :: rest => (unescapeNamedXmlChars fuel rest).map (c :: ·)

def unescapeNamedXmlText (s : String) : Option String :=
  (unescapeNamedXmlChars s.length s.toList).map String.ofList

theorem unescape_serialized_aux (s : List Char) (fuel : Nat) (h : s.length ≤ fuel) :
    unescapeNamedXmlChars fuel ((s.map escapeChar).flatMap serializeXmlToken) = some s := by
  induction s generalizing fuel with
  | nil => cases fuel <;> simp [unescapeNamedXmlChars]
  | cons c cs ih =>
    cases fuel with
    | zero => simp at h
    | succ fuel =>
      have hf : cs.length ≤ fuel := by simpa using h
      have hrec := ih fuel hf
      by_cases h₁ : c = '&' <;> by_cases h₂ : c = '<' <;>
        by_cases h₃ : c = '>' <;> by_cases h₄ : c = '"' <;>
        by_cases h₅ : c = '\'' <;>
        simp_all [escapeChar, serializeXmlToken, unescapeNamedXmlChars]

theorem serialized_length_bound (s : List Char) :
    s.length ≤ ((s.map escapeChar).flatMap serializeXmlToken).length := by
  induction s with
  | nil => simp
  | cons c cs ih =>
    by_cases h₁ : c = '&' <;> by_cases h₂ : c = '<' <;>
      by_cases h₃ : c = '>' <;> by_cases h₄ : c = '"' <;>
      by_cases h₅ : c = '\'' <;>
      simp_all [escapeChar, serializeXmlToken] <;> omega

theorem escape_xml_serialized_roundtrip (s : String) :
    unescapeNamedXmlText (escapeXmlText s) = some s := by
  unfold unescapeNamedXmlText escapeXmlText escapeXml
  simp only [String.length_ofList, String.toList_ofList]
  rw [unescape_serialized_aux _ _ (serialized_length_bound s.toList)]
  simp

/-- Hexadecimal byte value, including both uppercase and lowercase ASCII. -/
def hexValue (b : UInt8) : Option Nat :=
  let n := b.toNat
  if 48 ≤ n ∧ n ≤ 57 then some (n - 48)
  else if 65 ≤ n ∧ n ≤ 70 then some (n - 55)
  else if 97 ≤ n ∧ n ≤ 102 then some (n - 87)
  else none

/-- Byte-level percent decoder, before Rust's UTF-8 conversion. -/
def percentDecodeBytes : Nat → List UInt8 → Option (List UInt8)
  | 0, [] => some []
  | 0, _ => none
  | _ + 1, [] => some []
  | fuel + 1, b :: rest =>
    if b = 37 then
      match rest with
      | hi :: lo :: tail => do
        let h ← hexValue hi
        let l ← hexValue lo
        let decoded ← percentDecodeBytes fuel tail
        pure (UInt8.ofNat (h * 16 + l) :: decoded)
      | _ => none
    else (percentDecodeBytes fuel rest).map (b :: ·)

def percentDecodeRaw (bytes : List UInt8) : Option (List UInt8) :=
  percentDecodeBytes bytes.length bytes

theorem percent_decode_short_escape_rejected :
    percentDecodeRaw [37] = none ∧ percentDecodeRaw [37, 50] = none := by
  decide

/-- Complete byte decoding followed by the same UTF-8 validity check as Rust. -/
def percentDecodeUtf8 (bytes : List UInt8) : Option String := do
  let decoded ← percentDecodeRaw bytes
  String.fromUTF8? ⟨decoded.toArray⟩

theorem percent_decode_utf8_short_escape_rejected :
    percentDecodeUtf8 [37] = none ∧ percentDecodeUtf8 [37, 50] = none := by
  decide

theorem percent_decode_invalid_utf8_rejected :
    percentDecodeUtf8 [37, 70, 70] = none := by
  decide

/-- Raw address resolution, including percent decoding and the same bucket and
key validators used by the gateway. A virtual-host path remains an object key. -/
def resolveTargetRaw (host path : String) (suffixes : List String) : Option Target := do
  let path ← (path.dropPrefix? "/").map String.Slice.toString
  let host := (host.splitOn ":").headD ""
  let host := String.ofList (host.toList.reverse.dropWhile (· == '.') |>.reverse)
  let virtualBucket := suffixes.findSome? fun suffix => do
    let hostPrefix ← host.dropSuffix? ("." ++ suffix)
    let name := hostPrefix.toString
    if name.isEmpty then none else some name
  let (bucket, rawKey) := match virtualBucket with
    | some b => (some b, path)
    | none =>
      if path.isEmpty then (none, "") else
        match path.splitOn "/" with
        | [] => (none, "")
        | b :: rest => (some b, String.intercalate "/" rest)
  if !bucket.all (fun b => S3Gateway.validBucketName b.toUTF8.toList) then none else do
    let key ← if rawKey.isEmpty then some none else do
      let decoded ← percentDecodeUtf8 rawKey.toUTF8.toList
      if S3Gateway.validObjectKey decoded.toUTF8.toList then some (some decoded) else none
    pure ⟨bucket, key⟩

/-- The route entry point composes address resolution with method dispatch. -/
def routeRaw (host path : String) (suffixes : List String) (method : String)
    (listV2 : Bool) : Option Operation := do
  let target ← resolveTargetRaw host path suffixes
  routeRequest method target.bucket.isSome target.key.isSome listV2

theorem raw_route_deterministic_and_total (host path : String) (suffixes : List String)
    (method : String) (listV2 : Bool) :
    ∃ result, routeRaw host path suffixes method listV2 = result := ⟨_, rfl⟩

end NokoSpec.Plugins.Storage.S3Protocol
