namespace NokoSpec.Plugins.Storage.AnydocParsers

/-- Output admission abstracts decompression while preserving its resource bound. -/
def admitInflated (output : List UInt8) (cap : Nat) : Option (List UInt8) :=
  if output.length ≤ cap then some output else none

theorem inflate_output_bounded (output result : List UInt8) (cap : Nat)
    (h : admitInflated output cap = some result) : result.length ≤ cap := by
  simp only [admitInflated] at h
  split at h
  · rename_i bound
    cases h
    exact bound
  · contradiction

/-- The native central-directory loop rejects counts above 10,000. -/
def archiveCountAllowed (count : Nat) : Bool := decide (count ≤ 10000)

theorem zip_rejects_over_count (count : Nat) (h : count > 10000) :
    archiveCountAllowed count = false := by
  simp [archiveCountAllowed, Nat.not_le_of_gt h]

/-- A single final RFC 1951 stored block, restricted to a complete payload. -/
def storedPayload : List UInt8 → Option (List UInt8)
  | header :: lo :: hi :: nlo :: nhi :: bytes =>
    let size := lo.toNat + 256 * hi.toNat
    let inverse := nlo.toNat + 256 * nhi.toNat
    if header == 1 && size + inverse == 65535 && bytes.length == size then some bytes
    else none
  | _ => none

def inflateStored (input : List UInt8) (cap : Nat) : Except String (List UInt8) :=
  match storedPayload input with
  | none => .error "malformed"
  | some bytes => if bytes.length ≤ cap then .ok bytes else .error "limit"

/-- Central-directory metadata must satisfy every bound before extraction. -/
structure ZipBounds where
  count : Nat
  countLimit : Nat
  compressed : Nat
  expanded : Nat
  sizeLimit : Nat
  ratioLimit : Nat
  crcValid : Bool

def zipAllowed (z : ZipBounds) : Bool :=
  decide (z.count ≤ z.countLimit ∧ z.expanded ≤ z.sizeLimit ∧
    z.expanded ≤ z.compressed * z.ratioLimit) && z.crcValid

theorem zip_rejects_over_ratio_and_count (z : ZipBounds)
    (h : z.count > z.countLimit ∨ z.expanded > z.compressed * z.ratioLimit) :
    zipAllowed z = false := by
  simp only [zipAllowed, Bool.and_eq_false_iff, decide_eq_false_iff_not]
  left
  omega

/-- Fuel counts available sector visits, with explicit cycle and range checks. -/
def walkChain (next : Nat → Option Nat) (sectorCap : Nat) : Nat → List Nat → Nat → Bool
  | 0, _, _ => false
  | fuel + 1, visited, sector =>
    if sector ≥ sectorCap || visited.contains sector then false
    else match next sector with
      | none => true
      | some n => walkChain next sectorCap fuel (sector :: visited) n

/-- A revisit may occur after any number of transitions within the fuel budget. -/
inductive ChainRevisits (next : Nat → Option Nat) : Nat → List Nat → Nat → Prop where
  | here {fuel visited sector} : sector ∈ visited → ChainRevisits next (fuel + 1) visited sector
  | later {fuel visited sector following} : next sector = some following →
      ChainRevisits next fuel (sector :: visited) following →
      ChainRevisits next (fuel + 1) visited sector

theorem cfb_chain_terminates_and_rejects_cycle (next : Nat → Option Nat)
    (cap fuel sector : Nat) (visited : List Nat) (h : ChainRevisits next fuel visited sector) :
    walkChain next cap fuel visited sector = false := by
  induction h with
  | here hm => simp [walkChain, hm]
  | @later fuel visited sector following hn _ ih =>
    simp only [walkChain]
    split
    · rfl
    · rw [hn]
      exact ih

def rtfDepthAllowed (depth cap : Nat) : Bool := decide (depth ≤ cap)

/-- Hypothetical fixture: nesting 10,000 levels with an illustrative cap of 1,000; no cap has been specified for the product. -/
def rtfDepthFixture (caseName : String) : Option Bool :=
  if caseName == "fixed" then some (rtfDepthAllowed 10000 1000) else none

theorem rtf_depth_bounded (depth cap : Nat) (h : rtfDepthAllowed depth cap = true) :
    depth ≤ cap := by simpa [rtfDepthAllowed] using h

def cellsAllowed (count cap : Nat) : Bool := decide (count ≤ cap)

/-- Only predefined and valid numeric references expand; external names never do. -/
inductive XmlEntity where
  | predefined (text : String) | numeric (codepoint : Nat) | external (name : String)

def decodeEntity : XmlEntity → Option String
  | .predefined text => some text
  | .numeric n => if n > 0 && n ≤ 0x10ffff && !(n ≥ 0xd800 && n ≤ 0xdfff)
      then some (String.singleton (Char.ofNat n)) else none
  | .external _ => none


/-- PDF 32000 7.3.4.2: escape names map to their literal byte values. -/
def pdfLiteralEscape : Char → Option Char
  | 'n' => some '\n' | 'r' => some '\r' | 't' => some '\t'
  | 'b' => some (Char.ofNat 8) | 'f' => some (Char.ofNat 12)
  | '(' => some '(' | ')' => some ')' | '\\' => some '\\'
  | _ => none

/-- The three-digit octal subset of PDF literal escapes. -/
def pdfOctalEscape (digits : String) : Option Char := do
  match digits.toList with
  | [a, b, c] =>
    if a ≥ '0' && a ≤ '7' && b ≥ '0' && b ≤ '7' && c ≥ '0' && c ≤ '7' then
      let n := (a.toNat - 48) * 64 + (b.toNat - 48) * 8 + (c.toNat - 48)
      if n < 128 then some (Char.ofNat n) else none
    else none
  | _ => none

def hexDigit (c : Char) : Option Nat :=
  if c ≥ '0' && c ≤ '9' then some (c.toNat - 48)
  else if c ≥ 'A' && c ≤ 'F' then some (c.toNat - 55)
  else if c ≥ 'a' && c ≤ 'f' then some (c.toNat - 87)
  else none

/-- Parse a numeric XML reference as an unsigned scalar value. -/
def xmlNumber (radix : Nat) (digits : String) : Option Nat :=
  if digits.isEmpty then none else
    digits.toList.foldl (fun acc c => do
      let n ← acc
      let d ← hexDigit c
      if d < radix && n * radix + d ≤ 0xffffffff then some (n * radix + d) else none) (some 0)

/-- XML 1.0 Char production. -/
def xmlChar (n : Nat) : Bool :=
  n == 0x9 || n == 0xa || n == 0xd ||
  (n ≥ 0x20 && n ≤ 0xd7ff) || (n ≥ 0xe000 && n ≤ 0xfffd) ||
  (n ≥ 0x10000 && n ≤ 0x10ffff)

def xmlEntityText (entity : String) : Except String String :=
  match entity with
  | "lt" => .ok "<" | "gt" => .ok ">" | "amp" => .ok "&"
  | "quot" => .ok "\"" | "apos" => .ok "'"
  | _ =>
    if entity.startsWith "#" then
      let digits := String.ofList (entity.toList.drop 1)
      let (radix, ds) := if digits.startsWith "x" then (16, String.ofList (digits.toList.drop 1)) else (10, digits)
      match xmlNumber radix ds with
      | some n => if xmlChar n then .ok (String.singleton (Char.ofNat n)) else .error "Malformed"
      | none => .error "Malformed"
    else .ok ("&" ++ entity ++ ";")

theorem xml_entities_no_external_expansion (name : String)
    (hlt : name ≠ "lt") (hgt : name ≠ "gt") (hamp : name ≠ "amp")
    (hquot : name ≠ "quot") (hapos : name ≠ "apos")
    (hnumeric : name.startsWith "#" = false) :
    xmlEntityText name = .ok ("&" ++ name ++ ";") := by
  simp [xmlEntityText, hnumeric]

/-- A successful numeric conversion requires an XML 1.0 character. -/
theorem xml_numeric_success_valid (n : Nat) (result : String)
    (h : (if xmlChar n then Except.ok (String.singleton (Char.ofNat n))
          else Except.error "Malformed") = Except.ok result) : xmlChar n = true := by
  split at h
  · assumption
  · contradiction

def xmlChunks : List String → Except String String
  | [] => .ok ""
  | [last] => .ok last
  | chunk :: next :: rest => do
    let decoded ← match chunk.splitOn "&" with
      | [] => .ok (chunk ++ ";")
      | [plain] => .ok (plain ++ ";")
      | leading :: entityParts => do
        let entity ← xmlEntityText (String.intercalate "&" entityParts)
        pure (leading ++ entity)
    let later ← xmlChunks (next :: rest)
    pure (decoded ++ later)

def decodeXmlEntities (text : String) : Except String String :=
  xmlChunks (text.splitOn ";")

/-- A complete two-digit hexadecimal byte in a PDF hex string. -/
def pdfHexByte (digits : String) : Option Char := do
  match digits.toList with
  | [a, b] =>
    let x ← hexDigit a
    let y ← hexDigit b
    let n := x * 16 + y
    if n < 128 then some (Char.ofNat n) else none
  | _ => none

theorem pdf_text_literal_escape_spec :
    pdfLiteralEscape 'n' = some '\n' ∧ pdfLiteralEscape 'r' = some '\r' ∧
    pdfLiteralEscape 't' = some '\t' ∧ pdfLiteralEscape '(' = some '(' ∧
    pdfLiteralEscape ')' = some ')' ∧ pdfLiteralEscape '\\' = some '\\' := by
  decide

/-- Expected outcomes for fixed replay fixtures. The adapter constructs each
fixture and checks its named property; these outcomes are not a general parser
safety claim. The empty ZIP fixture expects the native MissingPart result.
ZIP traversal and overlap are observed extraction behavior, not a claim that
entry names are sanitized or overlaps rejected. -/
def hostileParser (caseName : String) : Option String :=
  if ["zipTraversal", "zipOverlap", "xmlExternal", "zipCountLimit", "malformedOctal", "oddToUnicode", "billionXml"].contains caseName then some "ok"
  else if caseName == "emptyZip" then some "MissingPart"
  else if ["zipCount", "zipBomb", "flateLimit", "flateBomb"].contains caseName then some "ResourceLimit"
  else if ["cfbCycle", "cfbOutOfRange", "cfbSingleSector", "billionXmlDocxOdt"].contains caseName then some "Malformed"
  else none

def zipRatioFixture (caseName : String) : Option Bool :=
  if caseName == "fixed" then some (decide (4096 ≤ 22 * 100)) else none

def cellCapFixture (caseName : String) : Option Bool :=
  if caseName == "fixed" then some (cellsAllowed 2 1) else none

/-- The simple ToUnicode fixture maps character code 01 to Unicode U+0041. -/
def pdfToUnicode (caseName : String) : Option String :=
  if caseName == "simple" then some "A" else none

end NokoSpec.Plugins.Storage.AnydocParsers
