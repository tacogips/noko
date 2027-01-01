import WrikeVariables

namespace WrikeVariables

open WrikeDocument

-- Object readback uses separate preflight and allocating-parser walks.
-- Both start from the source bytes. The shared lexer models the tokenizer
-- projection, leaving unsupported tokens and their lookahead errors outside.
structure C where
  offset : Nat
  rest : Bytes

inductive TokenError where
  | eof
  deriving DecidableEq

structure Look where
  token : Tok
  after : C
  error : Option TokenError

inductive Site where
  | empty | limit | utf8 | bom | token | nodes | depth | key
  | keyWidth | keyCount | keyUtf8 | duplicate | colon | separator | close
  | finish | object
  deriving DecidableEq

inductive Step (α : Type) where
  | success (value : α)
  | refuse (site : Site) (offset : Nat)
  | outside

def Step.bind (x : Step α) (f : α → Step β) : Step β :=
  match x with
  | .success a => f a
  | .refuse site offset => .refuse site offset
  | .outside => .outside

instance stepMonad : Monad Step where
  pure := Step.success
  bind := Step.bind

private def jsonSpace (c : UInt8) : Bool :=
  c == 32 || c == 9 || c == 13 || c == 10

def splitSpace : Bytes → Bytes × Bytes
  | [] => ([], [])
  | c :: rest =>
    if jsonSpace c then
      let (ws, suffix) := splitSpace rest
      (c :: ws, suffix)
    else ([], c :: rest)

def tokenLook (tok : Tok) (rest : Bytes) (err : Option TokenError := none) : Look :=
  ⟨tok, ⟨tok.stop, rest⟩, err⟩

private def nextBare (offset : Nat) : Bytes → Step Look
  | [] => .success (tokenLook ⟨.eof, [], offset⟩ [] (some .eof))
  | c :: rest =>
    if c = 0 then .success (tokenLook ⟨.eof, [0], offset⟩ rest (some .eof))
    else if c = 123 then .success (tokenLook ⟨.openBrace, [123], offset⟩ rest)
    else if c = 125 then .success (tokenLook ⟨.closeBrace, [125], offset⟩ rest)
    else if c = 58 then .success (tokenLook ⟨.colon, [58], offset⟩ rest)
    else if c = 44 then .success (tokenLook ⟨.comma, [44], offset⟩ rest)
    else if c = 34 then
      match scanQ (c :: rest) with
      | some (raw, tail) => .success (tokenLook ⟨.str, raw, offset⟩ tail)
      | none => .outside
    else
      match scanDec offset (c :: rest) with
      | .success tok tail => .success (tokenLook tok tail)
      | .invalidNumber _ _ | .outside => .outside

def next (cursor : C) : Step Look :=
  let (ws, suffix) := splitSpace cursor.rest
  nextBare (cursor.offset + ws.length) suffix

def bom (b : Bytes) : Bool :=
  b.take 3 == [239, 187, 191]

def tokenizerStart (b : Bytes) : C :=
  if bom b then ⟨3, b.drop 3⟩ else ⟨0, b⟩

structure EntryEvent where
  level : Nat
  key : Bytes
  count : Nat

structure W where
  nodes : Nat
  peak : Nat
  events : List EntryEvent

structure P where
  depth : Nat
  peak : Nat
  events : List EntryEvent

def wireToken (look : Look) : Step Look :=
  if look.error = none then .success look else .refuse .token look.token.start

def wireKey (look : Look) (keys : List Bytes) : Step Bytes :=
  let tok := look.token
  if look.error ≠ none ∨ tok.kind ≠ .str ∨ wireString tok.raw = false then
    .refuse .key tok.start
  else if 512 < tok.raw.length then .refuse .keyWidth tok.start
  else if keys.length = 128 then .refuse .keyCount tok.start
  else
    match coreRead tok.raw with
    | none => .outside
    | some key =>
      if !frozenUtf8Valid key then .refuse .keyUtf8 tok.start
      else if key ∈ keys then .refuse .duplicate tok.start
      else .success key

-- Fuel bounds the recursion along a path. Each member transition passes a
-- strictly smaller budget to its child and to any following member.
mutual
def wireValue : Nat → Nat → Nat → Look → Step (W × C)
  | 0, _, _, _ => .outside
  | fuel + 1, depth, nodes, first => do
    let first ← wireToken first
    if nodes = 200000 then .refuse .nodes first.token.start
    else
      let done : Step (W × C) := .success (⟨nodes + 1, depth, []⟩, first.after)
      match first.token.kind with
      | .str =>
        if wireString first.token.raw then done else .refuse .token first.token.start
      | .integer =>
        if wireInteger first.token.raw then done else .refuse .token first.token.start
      | .openBrace =>
        if depth = 32 then .refuse .depth first.token.start
        else
          let key ← next first.after
          if key.token.kind = .closeBrace then
            .success (⟨nodes + 1, depth + 1, []⟩, key.after)
          else wireMembers fuel (depth + 1) (nodes + 1) [] key
      | .float => .outside
      | _ => .refuse .token first.token.start

private def wireMembers : Nat → Nat → Nat → List Bytes → Look → Step (W × C)
  | 0, _, _, _, _ => .outside
  | fuel + 1, level, nodes, keys, current => do
    let key ← wireKey current keys
    let colon ← next current.after
    if colon.token.kind ≠ .colon then .refuse .colon colon.token.start
    else
      let first ← next colon.after
      let (child, rest) ← wireValue fuel level nodes first
      let sep ← next rest
      let entry : EntryEvent := ⟨level, key, keys.length + 1⟩
      if sep.token.kind = .closeBrace then
        .success (⟨child.nodes, child.peak, entry :: child.events⟩, sep.after)
      else if sep.token.kind = .comma then
        let following ← next sep.after
        let (tail, after) ← wireMembers fuel level child.nodes (key :: keys) following
        .success (⟨tail.nodes, max child.peak tail.peak, entry :: (child.events ++ tail.events)⟩,
          after)
      else .refuse .separator sep.token.start
end

def preflight (limit : Nat) (b : Bytes) : Step (W × Tok) := do
  if b.isEmpty then .refuse .empty 0
  else if b.length > limit then .refuse .limit 0
  else if !frozenUtf8Valid b then .refuse .utf8 0
  else if bom b then .refuse .bom 0
  else
    let first ← next (tokenizerStart b)
    let (walk, rest) ← wireValue (b.length + 1) 0 0 first
    let last ← next rest
    if last.error = some .eof ∧ last.token.start = b.length then
      .success (walk, last.token)
    else .refuse .finish last.token.start

-- A successful core insert is recorded in source order. Its duplicate check
-- happens after the child, using the independently decoded key.
def coreInsert (key : Bytes) (value : J) (entries : List (Bytes × J))
    (offset : Nat) : Step (List (Bytes × J)) :=
  if key ∈ entries.map Prod.fst then .refuse .duplicate offset
  else .success (entries ++ [(key, value)])

def coreClose (close : Look) (afterComma : Bool) : Step Look :=
  if afterComma || decide (close.token.kind ≠ .closeBrace) then
    .refuse .close close.token.start
  else next close.after

mutual
def coreValue : Nat → Nat → Look → Step (J × P × Look)
  | 0, _, _ => .outside
  | fuel + 1, depth, first => do
    match first.token.kind with
    | .str =>
      let following ← next first.after
      match coreRead first.token.raw with
      | some value => .success (.str value, ⟨depth, depth, []⟩, following)
      | none => .outside
    | .integer =>
      let following ← next first.after
      match coreInt first.token.raw with
      | some value => .success (value, ⟨depth, depth, []⟩, following)
      | none => .outside
    | .openBrace =>
      let key ← next first.after
      let level := depth + 1
      if level > 128 then .refuse .depth first.token.start
      else
        let (entries, peak, events, close, afterComma) ← coreMembers fuel level [] false key
        let following ← coreClose close afterComma
        .success (.obj entries, ⟨depth, peak, events⟩, following)
    | .float => .outside
    | _ => .refuse .token first.token.start

private def coreMembers : Nat → Nat → List (Bytes × J) → Bool → Look →
    Step (List (Bytes × J) × Nat × List EntryEvent × Look × Bool)
  | 0, _, _, _, _ => .outside
  | fuel + 1, level, entries, afterComma, current => do
    if current.token.kind = .closeBrace then
      .success (entries, level, [], current, afterComma)
    else if current.token.kind ≠ .str then .refuse .key current.token.start
    else
      let colon ← next current.after
      match coreRead current.token.raw with
      | none => .outside
      | some key =>
        let entry : EntryEvent := ⟨level, key, entries.length + 1⟩
        let first ← next colon.after
        if colon.token.kind ≠ .colon then .refuse .colon colon.token.start
        else
          let (value, child, sep) ← coreValue fuel level first
          let inserted ← coreInsert key value entries sep.token.start
          if sep.token.kind = .comma then
            let following ← next sep.after
            let (tail, peak, events, close, trailingComma) ←
              coreMembers fuel child.depth inserted true following
            .success (tail, max child.peak peak, entry :: (child.events ++ events),
              close, trailingComma)
          else .success (inserted, child.peak, entry :: child.events, sep, false)
end

def coreAtEnd (b : Bytes) (last : Look) : Bool :=
  decide (last.token.kind = .eof) && (b.drop last.token.start).all (· == 0)

def parseCore (b : Bytes) : Step (J × P × Tok) := do
  let first ← next (tokenizerStart b)
  let (value, walk, last) ← coreValue (b.length + 1) 0 first
  if coreAtEnd b last then .success (value, walk, last.token)
  else .refuse .finish last.token.start

def wireObject (limit : Nat) (b : Bytes) : Step J := do
  let _ ← preflight limit b
  let (value, _, last) ← parseCore b
  match value with
  | .obj _ => .success value
  | _ => .refuse .object last.start

private theorem splitSpaceExact (b : Bytes) :
    b = (splitSpace b).1 ++ (splitSpace b).2 ∧
    (splitSpace b).1.all jsonSpace = true ∧
    (∀ c rest, (splitSpace b).2 = c :: rest → jsonSpace c = false) := by
  induction b with
  | nil => exact ⟨rfl, rfl, by intro c rest h; cases h⟩
  | cons c rest ih =>
    by_cases white : jsonSpace c = true
    · cases h : splitSpace rest with
      | mk ws suffix =>
        rw [h] at ih
        obtain ⟨parts, all, stop⟩ := ih
        have split : splitSpace (c :: rest) = (c :: ws, suffix) := by
          rw [splitSpace, ite_eq_left white, h]
        rw [split]
        refine ⟨congrArg (List.cons c) parts, ?_, stop⟩
        change (jsonSpace c && ws.all jsonSpace) = true
        rw [white]
        exact all
    · have stop : jsonSpace c = false := Bool.eq_false_iff.mpr white
      rw [splitSpace, ite_eq_right white]
      refine ⟨rfl, rfl, ?_⟩
      intro a tail eq
      cases eq
      exact stop

private theorem nextWithoutSpace (offset : Nat) (c : UInt8) (rest : Bytes)
    (stop : jsonSpace c = false) :
    next ⟨offset, c :: rest⟩ = nextBare offset (c :: rest) := by
  simp [next, splitSpace, stop]

theorem nextBracesAndSeparators (a : Nat) (z : Bytes) :
    next ⟨a, 123 :: z⟩ = .success (tokenLook ⟨.openBrace, [123], a⟩ z) ∧
    next ⟨a, 125 :: z⟩ = .success (tokenLook ⟨.closeBrace, [125], a⟩ z) ∧
    next ⟨a, 58 :: z⟩ = .success (tokenLook ⟨.colon, [58], a⟩ z) ∧
    next ⟨a, 44 :: z⟩ = .success (tokenLook ⟨.comma, [44], a⟩ z) :=
  ⟨rfl, rfl, rfl, rfl⟩

theorem nextEnd (a : Nat) (z : Bytes) :
    next ⟨a, []⟩ = .success (tokenLook ⟨.eof, [], a⟩ [] (some .eof)) ∧
    next ⟨a, 0 :: z⟩ = .success (tokenLook ⟨.eof, [0], a⟩ z (some .eof)) :=
  ⟨rfl, rfl⟩

private theorem nextQuote (a : Nat) (raw z : Bytes) (begins : raw.head? = some 34)
    (scanned : scanQ (raw ++ z) = some (raw, z)) :
    next ⟨a, raw ++ z⟩ = .success (tokenLook ⟨.str, raw, a⟩ z) := by
  cases raw with
  | nil => cases begins
  | cons first rest =>
    have h : first = 34 := Option.some.inj begins
    subst first
    rw [List.cons_append, nextWithoutSpace a 34 _ rfl]
    change (match scanQ ((34 :: rest) ++ z) with
      | some (token, suffix) => Step.success (tokenLook ⟨.str, token, a⟩ suffix)
      | none => Step.outside) = _
    rw [scanned]

private theorem nextDigits (a : Nat) (c : UInt8) (rest z : Bytes)
    (digit : decimalByte c)
    (scanned : scanDec a ((c :: rest) ++ z) = .success ⟨.integer, c :: rest, a⟩ z) :
    next ⟨a, (c :: rest) ++ z⟩ = .success (tokenLook ⟨.integer, c :: rest, a⟩ z) := by
  have different (v : UInt8) (small : v.toNat < 48 ∨ 57 < v.toNat) : c ≠ v := by
    intro eq
    subst c
    unfold decimalByte at digit
    omega
  have stop : jsonSpace c = false := by
    have n32 := different 32 (Or.inl (by decide))
    have n9 := different 9 (Or.inl (by decide))
    have n13 := different 13 (Or.inl (by decide))
    have n10 := different 10 (Or.inl (by decide))
    simp [jsonSpace, beq_eq_false_iff_ne.mpr n32, beq_eq_false_iff_ne.mpr n9,
      beq_eq_false_iff_ne.mpr n13, beq_eq_false_iff_ne.mpr n10]
  rw [List.cons_append, nextWithoutSpace a c _ stop]
  have n0 := different 0 (Or.inl (by decide))
  have n123 := different 123 (Or.inr (by decide))
  have n125 := different 125 (Or.inr (by decide))
  have n58 := different 58 (Or.inr (by decide))
  have n44 := different 44 (Or.inl (by decide))
  have n34 := different 34 (Or.inl (by decide))
  rw [nextBare, ite_eq_right n0, ite_eq_right n123, ite_eq_right n125,
    ite_eq_right n58, ite_eq_right n44, ite_eq_right n34]
  change (match scanDec a ((c :: rest) ++ z) with
    | .success tok tail => Step.success (tokenLook tok tail)
    | .invalidNumber _ _ | .outside => Step.outside) = _
  rw [scanned]

-- Exact source slice at a cursor already known to be following the prefix.
-- The caller supplies the observed raw token, never an expected key or value
-- to the reader.
private theorem tokenLookSlice (written raw suffix : Bytes) (kind : K)
    (err : Option TokenError) :
    let b := written ++ raw ++ suffix
    let look := tokenLook ⟨kind, raw, written.length⟩ suffix err
    (b.drop written.length).take look.token.raw.length = look.token.raw ∧
    b.drop look.after.offset = look.after.rest ∧
    look.after.offset = look.token.stop ∧
    look.after.offset ≤ b.length := by
  dsimp [tokenLook, Tok.stop]
  refine ⟨?_, ?_, rfl, ?_⟩
  · rw [List.append_assoc, dropWrittenPrefix written (raw ++ suffix), takeWrittenPrefix]
  · have offset : written.length + raw.length = (written ++ raw).length := by
      simp only [List.length_append]
    rw [offset, dropWrittenPrefix]
  · simp only [List.length_append]
    omega

private theorem canonicalAppend {x y : Bytes} (left : CanonicalUtf8 x)
    (right : CanonicalUtf8 y) : CanonicalUtf8 (x ++ y) := by
  induction left with
  | empty => exact right
  | @next a rest v k head _ ih =>
    have combined := canonicalPrepend head ih
    change CanonicalUtf8 (a :: (rest.take k ++ (rest.drop k ++ y))) at combined
    rw [← List.append_assoc, List.take_append_drop] at combined
    exact combined

private theorem hexUnitCanonical (n : Nat) : CanonicalUtf8 (hexUnit n) := by
  apply asciiCanonical
  have bound (d : Nat) (small : d < 16) : (hexDigit d).toNat < 128 := by
    -- A hex digit is formed by adding either the ASCII zero or 'a' bias.
    by_cases first : d < 10
    · have repr : (hexDigit d).toNat = (48 + d) % 256 := by simp [hexDigit, first]
      rw [repr, Nat.mod_eq_of_lt (by omega)]
      omega
    · have repr : (hexDigit d).toNat = (87 + d) % 256 := by simp [hexDigit, first]
      rw [repr, Nat.mod_eq_of_lt (by omega)]
      omega
  apply List.all_eq_true.mpr
  intro c mem
  simp only [hexUnit, List.mem_cons, List.not_mem_nil, or_false] at mem
  rcases mem with h | h | h | h | h | h <;> subst c
  · rfl
  · rfl
  all_goals exact decide_eq_true (bound _ (by omega))

theorem quotedInteriorCanonical {body decoded : Bytes}
    (interior : QuotedInterior body decoded) : CanonicalUtf8 body := by
  induction interior with
  | empty => exact .empty
  | @raw a span body out v head _ _ ih =>
    have extended := canonicalPrepend head ih
    rwa [List.take_of_length_le (Nat.le_refl span.length)] at extended
  | @short e b body out _ ascii _ _ _ _ ih =>
    have escaped : CanonicalUtf8 [92, e] :=
      asciiCanonical _ (by simp [ascii])
    exact canonicalAppend escaped ih
  | @unit v body out _ _ _ ih => exact canonicalAppend (hexUnitCanonical v) ih
  | @pair hi lo body out _ _ _ ih =>
    exact canonicalAppend (hexUnitCanonical hi) (canonicalAppend (hexUnitCanonical lo) ih)

private theorem quotedCanonical (t : Ranges) (x : Bytes) : CanonicalUtf8 (quoted t x) := by
  rw [quoted, List.append_assoc]
  exact canonicalAppend (asciiCanonical [34] rfl)
    (canonicalAppend (quotedInteriorCanonical (quoteBodyInterior t x.length x))
      (asciiCanonical [34] rfl))

private theorem decimalCanonical (n : Nat) (positive : 0 < n) : CanonicalUtf8 (decimal n) := by
  apply asciiCanonical
  have digits := (decimalLoopValue (n + 1) n (by omega) positive).1
  apply List.all_eq_true.mpr
  intro c mem
  have digit : decimalByte c := digits c mem
  unfold decimalByte at digit
  exact decide_eq_true (by omega)

private theorem wireGuardPass (b : Bytes) (limit : Nat) (canonical : CanonicalUtf8 b)
    (starts : b.head? = some 123) (bound : b.length ≤ limit) :
    preflight limit b = (do
      let first ← next ⟨0, b⟩
      let (walk, rest) ← wireValue (b.length + 1) 0 0 first
      let last ← next rest
      if last.error = some .eof ∧ last.token.start = b.length then
        .success (walk, last.token)
      else .refuse .finish last.token.start) := by
  cases b with
  | nil => cases starts
  | cons c rest =>
    have h : c = 123 := Option.some.inj starts
    subst c
    have valid := (frozenUtf8Validity (123 :: rest)).2 canonical
    have noBOM : bom (123 :: rest) = false := rfl
    have within : ¬limit < rest.length + 1 := Nat.not_lt.mpr bound
    simp [preflight, tokenizerStart, valid, noBOM, within]

theorem nextSavedQuote {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u)
    (x : Bytes) (used : x ∈ usedStrings r) (z : Bytes) (a : Nat) :
    let q := quoted t x
    next ⟨a, q ++ z⟩ = .success (tokenLook ⟨.str, q, a⟩ z) ∧
    wireString q = true ∧ coreRead q = some x := by
  obtain ⟨scan, wire, core⟩ := savedRead t saved sound x used z
  rw [(qExact t x).1] at scan wire core
  exact ⟨nextQuote a (quoted t x) z rfl scan, wire, core⟩

theorem nextPageDecimal (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000)
    (a : Nat) (z : Bytes) (endOfNumber : PageNumberEnd z) :
    let raw := decimal n.toNat
    next ⟨a, raw ++ z⟩ = .success (tokenLook ⟨.integer, raw, a⟩ z) ∧
    wireInteger raw = true ∧ coreInt raw = some (.integer n) := by
  obtain ⟨_, _, _, scan, reads⟩ := pageNumberWithEnd n lo hi a z endOfNumber
  have readWire := reads.2.2.2.1
  have readCore := reads.2.2.2.2.2.2.2
  have digits := decimalLoopValue (n.toNat + 1) n.toNat (by omega) (by omega)
  change (∀ c ∈ decimal n.toNat, decimalByte c) ∧
    decimalFold 0 (decimal n.toNat) = n.toNat ∧
    (∃ c rest, decimal n.toNat = c :: rest ∧ 48 < c.toNat) at digits
  obtain ⟨all, _, first, rest, eq, _⟩ := digits
  refine ⟨?_, readWire, readCore⟩
  rw [eq] at scan ⊢
  rw [eq] at all
  exact nextDigits a first rest z (all first (List.mem_cons.mpr (Or.inl rfl))) scan

theorem stringPasses (fuel depth nodes a : Nat) (raw value z : Bytes) (look : Look)
    (room : nodes ≠ 200000) (wire : wireString raw = true) (read : coreRead raw = some value)
    (following : next ⟨a + raw.length, z⟩ = .success look) :
    wireValue (fuel + 1) depth nodes (tokenLook ⟨.str, raw, a⟩ z) =
      .success (⟨nodes + 1, depth, []⟩, ⟨a + raw.length, z⟩) ∧
    coreValue (fuel + 1) depth (tokenLook ⟨.str, raw, a⟩ z) =
      .success (.str value, ⟨depth, depth, []⟩, look) := by
  constructor
  · rw [wireValue]
    change (if nodes = 200000 then Step.refuse .nodes a
      else if wireString raw then Step.success (W.mk (nodes + 1) depth [], C.mk (a + raw.length) z)
      else Step.refuse .token a) = _
    rw [ite_eq_right room, ite_eq_left wire]
  · rw [coreValue]
    change Step.bind (next ⟨a + raw.length, z⟩) (fun followingLook =>
      match coreRead raw with
      | some text => Step.success (J.str text, P.mk depth depth [], followingLook)
      | none => Step.outside) = _
    rw [following, read] <;> rfl

theorem integerPasses (fuel depth nodes a : Nat) (raw z : Bytes) (n : Int) (look : Look)
    (room : nodes ≠ 200000) (wire : wireInteger raw = true)
    (read : coreInt raw = some (.integer n))
    (following : next ⟨a + raw.length, z⟩ = .success look) :
    wireValue (fuel + 1) depth nodes (tokenLook ⟨.integer, raw, a⟩ z) =
      .success (⟨nodes + 1, depth, []⟩, ⟨a + raw.length, z⟩) ∧
    coreValue (fuel + 1) depth (tokenLook ⟨.integer, raw, a⟩ z) =
      .success (.integer n, ⟨depth, depth, []⟩, look) := by
  constructor
  · rw [wireValue]
    change (if nodes = 200000 then Step.refuse .nodes a
      else if wireInteger raw then Step.success (W.mk (nodes + 1) depth [], C.mk (a + raw.length) z)
      else Step.refuse .token a) = _
    rw [ite_eq_right room, ite_eq_left wire]
  · rw [coreValue]
    change Step.bind (next ⟨a + raw.length, z⟩) (fun followingLook =>
      match coreInt raw with
      | some value => Step.success (value, P.mk depth depth [], followingLook)
      | none => Step.outside) = _
    rw [following, read] <;> rfl

private def expectedScopeKey : ReadOp → Kind → Option Bytes
  | .tasksList, .account | .foldersList, .account | .attachmentsList, .account =>
    some (literal "accountId")
  | .tasksList, .folder | .foldersList, .folder | .attachmentsList, .folder =>
    some (literal "folderId")
  | .tasksList, .project | .attachmentsList, .project => some (literal "projectId")
  | .tasksList, .space | .foldersList, .space => some (literal "spaceId")
  | .attachmentsList, .task => some (literal "taskId")
  | _, _ => none

def expected (op : ReadOp) (r : R) : J :=
  match op with
  | .tasksGet | .foldersGet | .attachmentsGet => .obj [(literal "id", .str r.id)]
  | .attachmentsDownload => .obj [(literal "id", .str r.id),
    (literal "destination", .str r.destination)]
  | .tasksList | .foldersList | .attachmentsList =>
    match expectedScopeKey op r.kind with
    | none => .obj [] -- Unreachable for a saved listing.
    | some key =>
      let scope : Bytes × J := (literal "scope", .obj [(key, .str r.id)])
      let size := if 0 < r.size then [(literal "pageSize", J.integer r.size)] else []
      let cursor := if r.cursor = [] then [] else [(literal "nextPageToken", J.str r.cursor)]
      if op = .tasksList ∧ (0 < r.size ∨ r.cursor ≠ []) then
        .obj [scope, (literal "page", .obj (size ++ cursor))]
      else .obj [scope]

theorem expectedScopeReachable (op : ReadOp) (r : R) (facts : Facts op r)
    (listOp : listing op = true) :
    ∃ name, scopeKey r.kind = some name ∧ expectedScopeKey op r.kind = some (literal name) := by
  have target := facts.target
  cases op <;> cases kind : r.kind <;>
    simp_all [listing, validTarget, scopeKey, expectedScopeKey]

private def measureMembers (measureChild : J → Option (W × List Bytes))
    (level : Nat) : Nat → List (Bytes × J) → Option (W × List Bytes)
  | _, [] => some (⟨0, level, []⟩, [])
  | count, (key, child) :: rest => do
    let (first, leaves) ← measureChild child
    let (tail, others) ← measureMembers measureChild level (count + 1) rest
    let entry : EntryEvent := ⟨level, key, count + 1⟩
    some (⟨first.nodes + tail.nodes, max first.peak tail.peak,
      entry :: (first.events ++ tail.events)⟩, leaves ++ others)

-- Independent tree measurement takes a structural depth allowance. Saved
-- shapes have at most two containers on a path and one terminal value.
def measureTree : Nat → Nat → J → Option (W × List Bytes)
  | 0, _, _ => none
  | fuel + 1, level, j =>
    match j with
    | .str value => some (⟨1, level, []⟩, [value])
    | .integer _ => some (⟨1, level, []⟩, [])
    | .obj entries => do
      let (members, leaves) ← measureMembers (measureTree fuel (level + 1))
        (level + 1) 0 entries
      some ({ members with nodes := members.nodes + 1 }, leaves)

def lookupEntry (name : Bytes) : List (Bytes × J) → Option J
  | [] => none
  | (key, value) :: rest => if name = key then some value else lookupEntry name rest

private theorem lookupEntryAppend (name : Bytes) (entries tail : List (Bytes × J)) :
    lookupEntry name (entries ++ tail) = (lookupEntry name entries).orElse
      (fun _ => lookupEntry name tail) := by
  induction entries with
  | nil => rfl
  | cons entry rest ih =>
    rcases entry with ⟨key, value⟩
    by_cases eq : name = key
    · simp [lookupEntry, eq]
    · simpa [lookupEntry, eq] using ih

theorem lookupEntryAbsent (name : Bytes) (entries : List (Bytes × J))
    (fresh : name ∉ entries.map Prod.fst) : lookupEntry name entries = none := by
  induction entries with
  | nil => rfl
  | cons entry rest ih =>
    rcases entry with ⟨key, value⟩
    have different : name ≠ key := fun eq => fresh (List.mem_cons.mpr (Or.inl eq))
    have tail : name ∉ rest.map Prod.fst := fun mem => fresh (List.mem_cons.mpr (Or.inr mem))
    simpa [lookupEntry, different] using ih tail

private theorem freshCoreInsert (key : Bytes) (value : J) (entries : List (Bytes × J))
    (offset : Nat) (fresh : key ∉ entries.map Prod.fst) :
    let inserted := entries ++ [(key, value)]
    coreInsert key value entries offset = .success inserted ∧
    inserted.length = entries.length + 1 ∧
    lookupEntry key inserted = some value ∧
    ∀ name, name ≠ key → lookupEntry name inserted = lookupEntry name entries := by
  dsimp only
  refine ⟨by simp [coreInsert, fresh], by simp, ?_, ?_⟩
  · rw [lookupEntryAppend, lookupEntryAbsent key entries fresh]
    simp [lookupEntry]
  · intro name other
    rw [lookupEntryAppend]
    cases h : lookupEntry name entries <;> simp [Option.orElse, lookupEntry, other]

def namedEvent (level : Nat) (key : String) (count : Nat) : EntryEvent :=
  ⟨level, literal key, count⟩

theorem wireKeyAccepted (a : Nat) (raw key z : Bytes) (keys : List Bytes)
    (well : wireString raw = true) (width : raw.length ≤ 512) (room : keys.length ≠ 128)
    (read : coreRead raw = some key) (text : CanonicalUtf8 key) (fresh : key ∉ keys) :
    wireKey (tokenLook ⟨.str, raw, a⟩ z) keys = .success key := by
  have valid := (frozenUtf8Validity key).2 text
  simp [wireKey, tokenLook, Nat.not_lt.mpr width, room, well, read, valid, fresh]

theorem literalKeyBounds (name : String) (mem : name ∈ literalKeyNames) :
    (keyToken name).head? = some 34 ∧ (keyToken name).length ≤ 15 ∧
    CanonicalUtf8 (keyToken name ++ [58]) ∧ CanonicalUtf8 (literal name) := by
  simp only [literalKeyNames, List.mem_cons, List.not_mem_nil, or_false] at mem
  rcases mem with h | h | h | h | h | h | h | h | h | h | h <;> subst name <;>
    exact ⟨rfl, by decide, asciiCanonical _ rfl, asciiCanonical _ rfl⟩

theorem nextLiteralKey (name : String) (mem : name ∈ literalKeyNames) (a : Nat)
    (z : Bytes) :
    next ⟨a, keyToken name ++ (58 :: z)⟩ =
      .success (tokenLook ⟨.str, keyToken name, a⟩ (58 :: z)) ∧
    wireString (keyToken name) = true ∧ coreRead (keyToken name) = some (literal name) := by
  obtain ⟨scan, wire, core⟩ := literalKeysRead z name mem
  exact ⟨nextQuote a (keyToken name) (58 :: z) (literalKeyBounds name mem).1 scan, wire, core⟩

private def rawPieceCanonical : FramePiece → Prop
  | .raw b => CanonicalUtf8 b
  | _ => True

private theorem savedRawPiecesCanonical (op : ReadOp) (r : R) :
    ∀ piece ∈ savedFrame op r, rawPieceCanonical piece := by
  have opening := asciiCanonical [123] rfl
  have closing := asciiCanonical [125] rfl
  have comma := asciiCanonical [44] rfl
  cases op
  case tasksList =>
    by_cases positive : 0 < r.size
    · have digits : CanonicalUtf8 (decimal r.size.toNat) := decimalCanonical _ (by omega)
      have followed := canonicalAppend digits comma
      by_cases cursor : r.cursor = [] <;>
        simp [savedFrame, pageFrame, listing, positive, cursor,
          rawPieceCanonical, opening, closing, comma, digits, followed]
    · by_cases cursor : r.cursor = [] <;>
        simp [savedFrame, pageFrame, listing, positive, cursor,
          rawPieceCanonical, opening, closing, comma]
  all_goals
    simp [savedFrame, listing, rawPieceCanonical, opening, closing]

private theorem canonicalFrame (t : Ranges) (pieces : List FramePiece)
    (raw : ∀ p ∈ pieces, rawPieceCanonical p)
    (keys : ∀ n ∈ pieces.filterMap FramePiece.name, n ∈ literalKeyNames) :
    CanonicalUtf8 (frameBytes t pieces) := by
  induction pieces with
  | nil => exact .empty
  | cons p rest ih =>
    have first : CanonicalUtf8 (FramePiece.bytes t p) := by
      cases p with
      | raw b => exact raw (.raw b) (List.mem_cons.mpr (Or.inl rfl))
      | key name =>
        have mem := keys name (List.mem_cons.mpr (Or.inl rfl))
        exact (literalKeyBounds name mem).2.2.1
      | value text e =>
        have sep : CanonicalUtf8 [e.byte] := by
          cases e <;> exact asciiCanonical _ rfl
        exact canonicalAppend (quotedCanonical t text) sep
    apply canonicalAppend first
    apply ih
    · intro p h
      exact raw p (List.mem_cons.mpr (Or.inr h))
    · intro name h
      apply keys name
      cases p
      case key => exact List.mem_cons.mpr (Or.inr h)
      all_goals exact h

private theorem savedFrameCanonical (t : Ranges) (op : ReadOp) (r : R) (facts : Facts op r) :
    CanonicalUtf8 (frameBytes t (savedFrame op r)) ∧
    (frameBytes t (savedFrame op r)).head? = some 123 := by
  constructor
  · apply canonicalFrame t _ (savedRawPiecesCanonical op r)
    intro name mem
    rw [savedFrameKeys] at mem
    exact savedKeyAllowed op r facts name mem
  · cases op <;> rfl

-- Carry the actual byte witness used by occurrence and decimal readback.
private theorem savedObjectStart {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} {op : ReadOp} (t : Ranges) (b : Bytes)
    (saved : D (upstream u) v s r) (operation : r.readerOp = some op)
    (image : varImage (specifiedScalar t) r = some b) :
    b = frameBytes t (savedFrame op r.tail) ∧ CanonicalUtf8 b ∧ b.head? = some 123 := by
  obtain ⟨_, _, _, valid, sink⟩ := savedGuard saved
  have facts := savedFacts operation valid sink
  have bytes := Option.some.inj (image.symm.trans (savedFrameImage t r op operation facts))
  refine ⟨bytes, ?_⟩
  rw [bytes]
  exact savedFrameCanonical t op r.tail facts

-- Reduce the bind emitted by do notation once its reader has succeeded.
private theorem readerJoinBindSuccess {α β : Type} (value : α) (f : α → Step β) :
    (Step.success value >>= f) = f value := rfl

-- One member consumes its key and colon, the child's complete source span,
-- then the closing delimiter. The remaining cursor belongs to the close.
theorem wireLastMember (fuel level nodes : Nat) (keys : List Bytes)
    (current colon first close : Look) (key : Bytes) (child : W) (rest : C)
    (readKey : wireKey current keys = .success key)
    (readColon : next current.after = .success colon) (isColon : colon.token.kind = .colon)
    (readFirst : next colon.after = .success first)
    (readChild : wireValue fuel level nodes first = .success (child, rest))
    (readClose : next rest = .success close) (isClose : close.token.kind = .closeBrace) :
    wireMembers (fuel + 1) level nodes keys current =
      .success (⟨child.nodes, child.peak, ⟨level, key, keys.length + 1⟩ :: child.events⟩,
        close.after) := by
  simp [wireMembers, readerJoinBindSuccess, readKey, readColon, isColon, readFirst,
    readChild, readClose, isClose]

-- After a comma the loop keeps the parent's keys and the child's node total.
-- Instantiating the tail by wireLastMember gives the two-member case.
theorem wireMoreMembers (fuel level nodes : Nat) (keys : List Bytes)
    (current colon first comma following : Look) (key : Bytes) (child tail : W) (rest after : C)
    (readKey : wireKey current keys = .success key)
    (readColon : next current.after = .success colon) (isColon : colon.token.kind = .colon)
    (readFirst : next colon.after = .success first)
    (readChild : wireValue fuel level nodes first = .success (child, rest))
    (readComma : next rest = .success comma) (isComma : comma.token.kind = .comma)
    (readFollowing : next comma.after = .success following)
    (readTail : wireMembers fuel level child.nodes (key :: keys) following = .success (tail, after)) :
    wireMembers (fuel + 1) level nodes keys current =
      .success (⟨tail.nodes, max child.peak tail.peak,
        ⟨level, key, keys.length + 1⟩ :: (child.events ++ tail.events)⟩, after) := by
  simp [wireMembers, readerJoinBindSuccess, readKey, readColon, isColon, readFirst,
    readChild, readComma, isComma, readFollowing, readTail]

-- Core already holds the close as the child's lookahead. The body returns
-- that token without consuming it, and the caller advances at restored depth.
theorem coreLastMember (fuel level : Nat) (entries : List (Bytes × J)) (afterComma : Bool)
    (current colon first close : Look) (key : Bytes) (value : J) (child : P)
    (isKey : current.token.kind = .str) (readKey : coreRead current.token.raw = some key)
    (readColon : next current.after = .success colon) (isColon : colon.token.kind = .colon)
    (readFirst : next colon.after = .success first)
    (readChild : coreValue fuel level first = .success (value, child, close))
    (isClose : close.token.kind = .closeBrace) (fresh : key ∉ entries.map Prod.fst) :
    coreMembers (fuel + 1) level entries afterComma current =
      .success (entries ++ [(key, value)], child.peak,
        ⟨level, key, entries.length + 1⟩ :: child.events, close, false) := by
  simp [coreMembers, readerJoinBindSuccess, isKey, readKey, readColon, isColon, readFirst,
    readChild, isClose, coreInsert, fresh]

theorem coreMoreMembers (fuel level : Nat) (entries tail : List (Bytes × J))
    (afterComma trailingComma : Bool) (current colon first comma following close : Look)
    (key : Bytes) (value : J) (child : P) (peak : Nat) (events : List EntryEvent)
    (isKey : current.token.kind = .str) (readKey : coreRead current.token.raw = some key)
    (readColon : next current.after = .success colon) (isColon : colon.token.kind = .colon)
    (readFirst : next colon.after = .success first)
    (readChild : coreValue fuel level first = .success (value, child, comma))
    (isComma : comma.token.kind = .comma) (fresh : key ∉ entries.map Prod.fst)
    (readFollowing : next comma.after = .success following)
    (readTail : coreMembers fuel child.depth (entries ++ [(key, value)]) true following =
      .success (tail, peak, events, close, trailingComma)) :
    coreMembers (fuel + 1) level entries afterComma current =
      .success (tail, max child.peak peak,
        ⟨level, key, entries.length + 1⟩ :: (child.events ++ events), close, trailingComma) := by
  simp [coreMembers, readerJoinBindSuccess, isKey, readKey, readColon, isColon, readFirst,
    readChild, isComma, coreInsert, fresh, readFollowing, readTail]

theorem wireNonemptyObject (fuel depth nodes a : Nat) (z : Bytes)
    (firstKey : Look) (walk : W) (after : C)
    (nodeRoom : nodes ≠ 200000) (depthRoom : depth ≠ 32)
    (readKey : next ⟨a + 1, z⟩ = .success firstKey)
    (notClose : firstKey.token.kind ≠ .closeBrace)
    (body : wireMembers fuel (depth + 1) (nodes + 1) [] firstKey = .success (walk, after)) :
    wireValue (fuel + 1) depth nodes (tokenLook ⟨.openBrace, [123], a⟩ z) =
      .success (walk, after) := by
  simp [wireValue, wireToken, tokenLook, Tok.stop, readerJoinBindSuccess, nodeRoom,
    depthRoom, readKey, notClose, body]

theorem coreObject (fuel depth a : Nat) (z : Bytes) (firstKey close following : Look)
    (entries : List (Bytes × J)) (peak : Nat) (events : List EntryEvent) (depthRoom : depth < 128)
    (readKey : next ⟨a + 1, z⟩ = .success firstKey)
    (body : coreMembers fuel (depth + 1) [] false firstKey =
      .success (entries, peak, events, close, false))
    (isClose : close.token.kind = .closeBrace) (advance : next close.after = .success following) :
    coreValue (fuel + 1) depth (tokenLook ⟨.openBrace, [123], a⟩ z) =
      .success (.obj entries, ⟨depth, peak, events⟩, following) := by
  have within : ¬ depth + 1 > 128 := by omega
  have readFollowing : coreClose close false = .success following := by
    simpa [coreClose, isClose] using advance
  simp [coreValue, tokenLook, Tok.stop, readerJoinBindSuccess, readKey, within, body,
    readFollowing]

private theorem readerJoinBindRefuse {α β : Type} (s : Site) (i : Nat)
    (k : α → Step β) :
    (Step.refuse s i >>= k) = Step.refuse s i := rfl

theorem wireMemberKeyRefuses (f l n : Nat) (ks : List Bytes)
    (cur : Look) (s : Site) (i : Nat)
    (bad : wireKey cur ks = .refuse s i) :
    wireMembers (f + 1) l n ks cur = .refuse s i := by
  rewrite [wireMembers]
  simp only [bad, readerJoinBindRefuse]

theorem wireMoreRefuses (f l n : Nat) (ks : List Bytes)
    (cur col x sep y : Look) (k : Bytes) (m peak : Nat)
    (ev : List EntryEvent) (r : C) (s : Site) (i : Nat)
    (key : wireKey cur ks = .success k)
    (colon : next cur.after = .success col) (kind : col.token.kind = .colon)
    (first : next col.after = .success x)
    (child : wireValue f l n x = .success (⟨m, peak, ev⟩, r))
    (comma : next r = .success sep) (tag : sep.token.kind = .comma)
    (following : next sep.after = .success y)
    (tail : wireMembers f l m (k :: ks) y = .refuse s i) :
    wireMembers (f + 1) l n ks cur = .refuse s i := by
  have colonOK : ¬ col.token.kind ≠ .colon := fun wrong => wrong kind
  have notClose : sep.token.kind ≠ .closeBrace := by
    rw [tag]
    decide
  rewrite [wireMembers]
  simp only [key, readerJoinBindSuccess, colon, ite_eq_right colonOK, first, child,
    comma, ite_eq_right notClose, ite_eq_left tag, following, tail, readerJoinBindRefuse]

theorem wireObjectRefuses (f d n a : Nat) (z : Bytes) (cur : Look)
    (s : Site) (i : Nat) (room : n ≠ 200000) (depth : d ≠ 32)
    (first : next ⟨a + 1, z⟩ = .success cur)
    (nonempty : cur.token.kind ≠ .closeBrace)
    (body : wireMembers f (d + 1) (n + 1) [] cur = .refuse s i) :
    wireValue (f + 1) d n (tokenLook ⟨.openBrace, [123], a⟩ z) = .refuse s i := by
  have opener : wireToken (tokenLook ⟨.openBrace, [123], a⟩ z) =
      .success (tokenLook ⟨.openBrace, [123], a⟩ z) := rfl
  rewrite [wireValue, opener, readerJoinBindSuccess]
  simp only [ite_eq_right room, tokenLook, Tok.stop, List.length_cons, List.length_nil,
    ite_eq_right depth, first, readerJoinBindSuccess, ite_eq_right nonempty, body]

theorem coreMemberInsertRefuses (f l : Nat) (es : List (Bytes × J))
    (ac : Bool) (cur col x sep : Look) (k : Bytes) (v : J) (p : P)
    (s : Site) (i : Nat) (str : cur.token.kind = .str)
    (colon : next cur.after = .success col) (key : coreRead cur.token.raw = some k)
    (first : next col.after = .success x) (kind : col.token.kind = .colon)
    (child : coreValue f l x = .success (v, p, sep))
    (bad : coreInsert k v es sep.token.start = .refuse s i) :
    coreMembers (f + 1) l es ac cur = .refuse s i := by
  have notClose : cur.token.kind ≠ .closeBrace := by
    rw [str]
    decide
  have stringKey : ¬ cur.token.kind ≠ .str := fun wrong => wrong str
  have colonOK : ¬ col.token.kind ≠ .colon := fun wrong => wrong kind
  rewrite [coreMembers]
  simp only [ite_eq_right notClose, ite_eq_right stringKey, colon, readerJoinBindSuccess,
    key, first, ite_eq_right colonOK, child, bad, readerJoinBindRefuse]

theorem coreMoreRefuses (f l : Nat) (es : List (Bytes × J))
    (ac : Bool) (cur col x sep y : Look) (k : Bytes) (v : J)
    (d peak : Nat) (ev : List EntryEvent) (ins : List (Bytes × J))
    (s : Site) (i : Nat) (str : cur.token.kind = .str)
    (colon : next cur.after = .success col) (key : coreRead cur.token.raw = some k)
    (first : next col.after = .success x) (kind : col.token.kind = .colon)
    (child : coreValue f l x = .success (v, ⟨d, peak, ev⟩, sep))
    (insert : coreInsert k v es sep.token.start = .success ins)
    (tag : sep.token.kind = .comma) (following : next sep.after = .success y)
    (tail : coreMembers f d ins true y = .refuse s i) :
    coreMembers (f + 1) l es ac cur = .refuse s i := by
  have notClose : cur.token.kind ≠ .closeBrace := by
    rw [str]
    decide
  have stringKey : ¬ cur.token.kind ≠ .str := fun wrong => wrong str
  have colonOK : ¬ col.token.kind ≠ .colon := fun wrong => wrong kind
  rewrite [coreMembers]
  simp only [ite_eq_right notClose, ite_eq_right stringKey, colon, readerJoinBindSuccess,
    key, first, ite_eq_right colonOK, child, insert, ite_eq_left tag, following, tail,
    readerJoinBindRefuse]

theorem coreObjectRefuses (f d a : Nat) (z : Bytes) (cur : Look)
    (s : Site) (i : Nat) (depth : d < 128)
    (first : next ⟨a + 1, z⟩ = .success cur)
    (body : coreMembers f (d + 1) [] false cur = .refuse s i) :
    coreValue (f + 1) d (tokenLook ⟨.openBrace, [123], a⟩ z) = .refuse s i := by
  have within : ¬ d + 1 > 128 := by omega
  rewrite [coreValue]
  simp only [tokenLook, Tok.stop, List.length_cons, List.length_nil, first,
    readerJoinBindSuccess, ite_eq_right within, body, readerJoinBindRefuse]

-- The prefix uses the same witnesses as the accepted occurrence and
-- decimal theorems. Both passes obtain the opening brace at byte zero.
theorem savedObjectPrefix {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u) :
    ∃ op i b, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u (scalar t) r = some b ∧ varImage (scalar t) r = some b ∧
      buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 ∧
      let pieces := locateFrame t [] (savedFrame op r.tail)
      ((pieces.filterMap LocatedPiece.stringPlacement).map StringPlacement.original =
        usedStrings r) ∧
      pieces.filterMap (fun p => p.piece.name) = savedKeyOrder op r.tail ∧
      FrameOffsets t 0 pieces ∧ (∀ p ∈ pieces, LocatedRead t b p) ∧
      SavedPageNumber t op r.tail b ∧
      b = frameBytes t (savedFrame op r.tail) ∧ CanonicalUtf8 b ∧ b.head? = some 123 ∧
      next (tokenizerStart b) = .success (tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)) := by
  obtain ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, keys, offsets, reads, number⟩ := savedOccurrenceWithPageNumber t saved sound
  obtain ⟨bytes, canonical, starts⟩ := savedObjectStart t b saved operation image
  refine ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, keys, offsets, reads, number, bytes, canonical, starts, ?_⟩
  cases b with
  | nil => cases starts
  | cons head tail =>
    have brace : head = 123 := Option.some.inj starts
    subst head
    rfl

theorem parseFinishFromWalks (b : Bytes) (limit : Nat) (first : Look)
    (walk : W) (core : P) (entries : List (Bytes × J))
    (starts : b.head? = some 123) (canonical : CanonicalUtf8 b) (bound : b.length ≤ limit)
    (begin : next ⟨0, b⟩ = .success first)
    (wire : wireValue (b.length + 1) 0 0 first = .success (walk, ⟨b.length, []⟩))
    (parsed : coreValue (b.length + 1) 0 first =
      .success (.obj entries, core, tokenLook ⟨.eof, [], b.length⟩ [] (some .eof))) :
    preflight limit b = .success (walk, ⟨.eof, [], b.length⟩) ∧
    parseCore b = .success (.obj entries, core, ⟨.eof, [], b.length⟩) ∧
    wireObject limit b = .success (.obj entries) := by
  have pf : preflight limit b = .success (walk, ⟨.eof, [], b.length⟩) := by
    rw [wireGuardPass b limit canonical starts bound]
    simp [readerJoinBindSuccess, begin, wire, (nextEnd b.length []).1, tokenLook]
  have start : tokenizerStart b = ⟨0, b⟩ := by
    cases b with
    | nil => cases starts
    | cons head tail =>
      have brace : head = 123 := Option.some.inj starts
      subst head
      rfl
  have suffix : b.drop b.length = [] := by simp
  have endOfCore : coreAtEnd b (tokenLook ⟨.eof, [], b.length⟩ [] (some .eof)) = true := by
    change (decide (K.eof = K.eof) && (b.drop b.length).all (· == 0)) = true
    rw [suffix]
    rfl
  have pc : parseCore b = .success (.obj entries, core, ⟨.eof, [], b.length⟩) := by
    simp [parseCore, readerJoinBindSuccess, start, begin, parsed, endOfCore]
    rfl
  exact ⟨pf, pc, by simp [wireObject, readerJoinBindSuccess, pf, pc]⟩

theorem wireColonRefuses (f l n : Nat) (ks : List Bytes) (cur col : Look) (k : Bytes)
    (key : wireKey cur ks = .success k)
    (colon : next cur.after = .success col) (notColon : col.token.kind ≠ .colon) :
    wireMembers (f + 1) l n ks cur = .refuse .colon col.token.start := by
  rewrite [wireMembers]
  simp only [key, readerJoinBindSuccess, colon, ite_eq_left notColon]

theorem coreColonRefuses (f l : Nat) (es : List (Bytes × J)) (ac : Bool)
    (cur col x : Look) (k : Bytes) (str : cur.token.kind = .str)
    (colon : next cur.after = .success col) (key : coreRead cur.token.raw = some k)
    (first : next col.after = .success x) (notColon : col.token.kind ≠ .colon) :
    coreMembers (f + 1) l es ac cur = .refuse .colon col.token.start := by
  have notClose : cur.token.kind ≠ .closeBrace := by
    rw [str]
    decide
  have stringKey : ¬ cur.token.kind ≠ .str := fun wrong => wrong str
  rewrite [coreMembers]
  simp only [ite_eq_right notClose, ite_eq_right stringKey, colon, readerJoinBindSuccess,
    key, first, ite_eq_left notColon]

theorem wireSeparatorRefuses (f l n : Nat) (ks : List Bytes) (cur col x sep : Look)
    (k : Bytes) (w : W) (r : C)
    (key : wireKey cur ks = .success k) (colon : next cur.after = .success col)
    (kind : col.token.kind = .colon) (first : next col.after = .success x)
    (child : wireValue f l n x = .success (w, r)) (separator : next r = .success sep)
    (notClose : sep.token.kind ≠ .closeBrace) (notComma : sep.token.kind ≠ .comma) :
    wireMembers (f + 1) l n ks cur = .refuse .separator sep.token.start := by
  have colonOK : ¬ col.token.kind ≠ .colon := fun wrong => wrong kind
  rewrite [wireMembers]
  simp only [key, readerJoinBindSuccess, colon, ite_eq_right colonOK, first, child,
    separator, ite_eq_right notClose, ite_eq_right notComma]

theorem coreNonCommaMember (f l : Nat) (es ins : List (Bytes × J)) (ac : Bool)
    (cur col x sep : Look) (k : Bytes) (v : J) (p : P) (str : cur.token.kind = .str)
    (colon : next cur.after = .success col) (key : coreRead cur.token.raw = some k)
    (first : next col.after = .success x) (kind : col.token.kind = .colon)
    (child : coreValue f l x = .success (v, p, sep))
    (insert : coreInsert k v es sep.token.start = .success ins)
    (notComma : sep.token.kind ≠ .comma) :
    coreMembers (f + 1) l es ac cur =
      .success (ins, p.peak, ⟨l, k, es.length + 1⟩ :: p.events, sep, false) := by
  have notClose : cur.token.kind ≠ .closeBrace := by
    rw [str]
    decide
  have stringKey : ¬ cur.token.kind ≠ .str := fun wrong => wrong str
  have colonOK : ¬ col.token.kind ≠ .colon := fun wrong => wrong kind
  rewrite [coreMembers]
  simp only [ite_eq_right notClose, ite_eq_right stringKey, colon, readerJoinBindSuccess,
    key, first, ite_eq_right colonOK, child, insert, ite_eq_right notComma]

theorem coreObjectCloseRefuses (f d a : Nat) (z : Bytes) (cur close : Look)
    (es : List (Bytes × J)) (peak : Nat) (ev : List EntryEvent) (ac : Bool)
    (depth : d < 128) (first : next ⟨a + 1, z⟩ = .success cur)
    (body : coreMembers f (d + 1) [] false cur = .success (es, peak, ev, close, ac))
    (badClose : coreClose close ac = .refuse .close close.token.start) :
    coreValue (f + 1) d (tokenLook ⟨.openBrace, [123], a⟩ z) =
      .refuse .close close.token.start := by
  have within : ¬ d + 1 > 128 := by omega
  rewrite [coreValue]
  simp only [tokenLook, Tok.stop, List.length_cons, List.length_nil, first,
    readerJoinBindSuccess, ite_eq_right within, body, badClose, readerJoinBindRefuse]

end WrikeVariables
