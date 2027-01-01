import WrikeReaders
import WrikeMap

namespace WrikeVariables

open WrikeDocument

-- The budgets are relative to the incoming counters. A wire value leaves
-- the cursor before the separator and a core value returns that lookahead.
structure WalkShape where
  need : Nat
  nodes : Nat
  peak : Nat
  events : Nat → List EntryEvent

private def atomShape : WalkShape := ⟨1, 1, 0, fun _ => []⟩

private def singleShape (name : String) (child : WalkShape) : WalkShape :=
  ⟨child.need + 2, child.nodes + 1, child.peak + 1,
    fun depth => namedEvent (depth + 1) name 1 :: child.events (depth + 1)⟩

private def pairShape (name₁ name₂ : String) (one two : WalkShape) : WalkShape :=
  ⟨max (one.need + 2) (two.need + 3), 1 + one.nodes + two.nodes,
    max one.peak two.peak + 1, fun depth =>
      namedEvent (depth + 1) name₁ 1 ::
        (one.events (depth + 1) ++ namedEvent (depth + 1) name₂ 2 :: two.events (depth + 1))⟩

-- Each edge consumes a nonempty token with no skipped bytes. Its endpoint
-- supplies the untouched suffix used for the next edge.
private inductive TokenChain : C → C → List Tok → Prop where
  | done (cursor : C) : TokenChain cursor cursor []
  | step (a : Nat) (raw z : Bytes) (kind : K) (last : C) (tokens : List Tok)
      (width : 0 < raw.length)
      (lexed : next ⟨a, raw ++ z⟩ = .success (tokenLook ⟨kind, raw, a⟩ z))
      (tail : TokenChain ⟨a + raw.length, z⟩ last tokens) :
      TokenChain ⟨a, raw ++ z⟩ last (⟨kind, raw, a⟩ :: tokens)

private theorem appendTokenChains {first mid last : C} {head tail : List Tok}
    (left : TokenChain first mid head) (right : TokenChain mid last tail) :
    TokenChain first last (head ++ tail) := by
  induction left with
  | done => exact right
  | step a raw z kind _ tokens width lexed _ ih =>
    exact .step a raw z kind last (tokens ++ tail) width lexed (ih right)

private def TokenSlice (b : Bytes) (tok : Tok) : Prop :=
  ∃ z, next ⟨tok.start, b.drop tok.start⟩ = .success (tokenLook tok z) ∧
    (b.drop tok.start).take tok.raw.length = tok.raw ∧ b.drop tok.stop = z ∧
    tok.start < tok.stop ∧ tok.stop ≤ b.length

private theorem tokenChainSource {first last : C} {tokens : List Tok}
    (chain : TokenChain first last tokens) (b : Bytes) :
    ∀ p : Bytes, first.offset = p.length → b = p ++ first.rest →
      b = (p ++ (tokens.map Tok.raw).flatten) ++ last.rest ∧
      last.offset = p.length + (tokens.map Tok.raw).flatten.length ∧
      ∀ tok ∈ tokens, TokenSlice b tok := by
  induction chain with
  | done cursor =>
    intro p offset bytes
    simpa using (show b = p ++ cursor.rest ∧ cursor.offset = p.length ∧
      ∀ tok ∈ ([] : List Tok), TokenSlice b tok from ⟨bytes, offset, by simp⟩)
  | step a raw z kind last tokens width lexed tail ih =>
    intro p offset bytes
    change a = p.length at offset
    subst a
    have state : (⟨p.length + raw.length, z⟩ : C).offset = (p ++ raw).length := by
      simp
    have atTail : b = (p ++ raw) ++ z := by
      simpa only [List.append_assoc] using bytes
    obtain ⟨joined, endAt, slices⟩ := ih (p ++ raw) state atTail
    change b = (p ++ (raw ++ (tokens.map Tok.raw).flatten)) ++ last.rest ∧
      last.offset = p.length + (raw ++ (tokens.map Tok.raw).flatten).length ∧
      ∀ tok ∈ (⟨kind, raw, p.length⟩ : Tok) :: tokens, TokenSlice b tok
    refine ⟨by simpa only [List.append_assoc] using joined, ?_, ?_⟩
    · simpa only [List.length_append, Nat.add_assoc] using endAt
    · intro tok mem
      rcases List.mem_cons.mp mem with first | later
      · subst tok
        have atToken : b.drop p.length = raw ++ z := by rw [bytes, dropWrittenPrefix]
        have stopped : b.drop (p.length + raw.length) = z := by
          rw [atTail, ← List.length_append, dropWrittenPrefix]
        have total := congrArg List.length atTail
        simp only [List.length_append] at total
        refine ⟨z, ?_, ?_, stopped, ?_, ?_⟩
        · change next ⟨p.length, b.drop p.length⟩ = _
          rw [atToken]
          exact lexed
        · change (b.drop p.length).take raw.length = raw
          rw [atToken, takeWrittenPrefix]
        · change p.length < p.length + raw.length
          omega
        · change p.length + raw.length ≤ b.length
          omega
      · exact slices tok later

private theorem appendNoLF {x y : Bytes} (left : 10 ∉ x) (right : 10 ∉ y) :
    10 ∉ x ++ y := by
  intro mem
  exact (List.mem_append.mp mem).elim left right

private theorem hexUnitNoLF (n : Nat) : (10 : UInt8) ∉ hexUnit n := by
  have noDigit (d : Nat) (small : d < 16) : hexDigit d ≠ 10 := by
    intro eq
    have value := congrArg UInt8.toNat eq
    change (hexDigit d).toNat = 10 at value
    by_cases low : d < 10
    · have repr : (hexDigit d).toNat = (48 + d) % 256 := by simp [hexDigit, low]
      rw [repr, Nat.mod_eq_of_lt (by omega)] at value
      omega
    · have repr : (hexDigit d).toNat = (87 + d) % 256 := by simp [hexDigit, low]
      rw [repr, Nat.mod_eq_of_lt (by omega)] at value
      omega
  intro mem
  simp only [hexUnit, List.mem_cons, List.not_mem_nil, or_false] at mem
  rcases mem with h | h | h | h | h | h
  · exact (by decide : (10 : UInt8) ≠ 92) h
  · exact (by decide : (10 : UInt8) ≠ 117) h
  all_goals exact noDigit _ (by omega) h.symm

private theorem quotedInteriorNoLF {body out : Bytes} (form : QuotedInterior body out) :
    10 ∉ body := by
  induction form with
  | empty => simp
  | raw _ safe _ ih =>
    apply appendNoLF _ ih
    intro mem
    exact (by decide : ¬ 32 ≤ (10 : UInt8).toNat) (safe 10 mem).1
  | @short e b body out code _ _ _ _ _ ih =>
    have notLF : (10 : UInt8) ≠ e := by
      intro eq
      subst e
      cases code
    simp [notLF, ih]
  | unit _ _ _ ih => exact appendNoLF (hexUnitNoLF _) ih
  | pair _ _ _ ih => exact appendNoLF (hexUnitNoLF _) (appendNoLF (hexUnitNoLF _) ih)

private theorem quotedNoLF (t : Ranges) (x : Bytes) : (10 : UInt8) ∉ quoted t x := by
  apply appendNoLF (by decide : (10 : UInt8) ∉ [34])
  exact appendNoLF (quotedInteriorNoLF (quoteBodyInterior t x.length x)) (by decide)

private theorem decimalNoLF (n : Nat) (positive : 0 < n) : (10 : UInt8) ∉ decimal n := by
  intro mem
  have digits := (decimalLoopValue (n + 1) n (by omega) positive).1
  exact (by decide : ¬ decimalByte 10) (digits 10 mem)

private theorem savedFrameNoLF (t : Ranges) (op : ReadOp) (r : R) (facts : Facts op r) :
    (10 : UInt8) ∉ frameBytes t (savedFrame op r) := by
  have keyNoLF (name : String) (known : name ∈ literalKeyNames) :
      (10 : UInt8) ∉ keyToken name := by
    simp only [literalKeyNames, List.mem_cons, List.not_mem_nil, or_false] at known
    rcases known with h | h | h | h | h | h | h | h | h | h | h <;> subst name <;> decide
  have assemble (pieces : List FramePiece)
      (raw : ∀ bytes, FramePiece.raw bytes ∈ pieces → (10 : UInt8) ∉ bytes)
      (keys : ∀ name ∈ pieces.filterMap FramePiece.name, name ∈ literalKeyNames) :
      (10 : UInt8) ∉ frameBytes t pieces := by
    induction pieces with
    | nil => simp [frameBytes]
    | cons p tail ih =>
      have first : (10 : UInt8) ∉ FramePiece.bytes t p := by
        cases p with
        | raw b => exact raw b (List.mem_cons.mpr (Or.inl rfl))
        | key name =>
          exact appendNoLF (keyNoLF name (keys name (List.mem_cons.mpr (Or.inl rfl)))) (by decide)
        | value x ending =>
          exact appendNoLF (quotedNoLF t x) (by cases ending <;> decide)
      refine appendNoLF first (ih ?_ ?_)
      · intro bytes mem
        exact raw bytes (List.mem_cons.mpr (Or.inr mem))
      · intro name mem
        apply keys name
        cases p
        case key => exact List.mem_cons.mpr (Or.inr mem)
        all_goals exact mem
  apply assemble
  · intro bytes
    have opening : (10 : UInt8) ∉ [123] := by decide
    have closing : (10 : UInt8) ∉ [125] := by decide
    have comma : (10 : UInt8) ∉ [44] := by decide
    -- The raw pieces are either punctuation or the page decimal and its comma.
    let rawNoLF (p : FramePiece) : Prop :=
      match p with
      | .raw b => (10 : UInt8) ∉ b
      | _ => True
    suffices pieces : ∀ p ∈ savedFrame op r, rawNoLF p by
      exact pieces (.raw bytes)
    cases op
    case tasksList =>
      by_cases positive : 0 < r.size
      · have digits : (10 : UInt8) ∉ decimal r.size.toNat := decimalNoLF _ (by omega)
        have followed := appendNoLF digits comma
        by_cases cursor : r.cursor = [] <;>
          simp [savedFrame, pageFrame, listing, positive, cursor,
            rawNoLF, opening, closing, comma, digits, followed]
      · by_cases cursor : r.cursor = [] <;>
          simp [savedFrame, pageFrame, listing, positive, cursor,
            rawNoLF, opening, closing, comma]
    all_goals simp [savedFrame, listing, rawNoLF, opening, closing]
  · intro name mem
    rw [savedFrameKeys] at mem
    exact savedKeyAllowed op r facts name mem

private theorem savedTokenArithmetic (b : Bytes) (bound : b.length ≤ 65536)
    (tok : Tok) (slice : TokenSlice b tok) :
    tok.start + 1 ≤ 65537 ∧ tok.stop + 1 ≤ 65537 ∧
    tok.start + 8 ≤ 65544 ∧ tok.stop + 8 ≤ 65544 ∧
    (∀ malformed : Nat, malformed ≤ tok.raw.length - 2 →
      (tok.raw.length - 2) + 8 + 2 * malformed ≤ 196616) := by
  obtain ⟨_, _, _, _, progress, stop⟩ := slice
  have length : tok.raw.length ≤ b.length := by
    unfold Tok.stop at stop
    omega
  refine ⟨by omega, by omega, by omega, by omega, ?_⟩
  intro malformed count
  omega

private theorem wholeTokenPartition (b : Bytes) (bound : b.length ≤ 65536)
    (tokens : List Tok) (chain : TokenChain ⟨0, b⟩ ⟨b.length, []⟩ tokens) :
    (tokens.map Tok.raw).flatten = b ∧
    ∀ tok ∈ tokens, TokenSlice b tok ∧
      tok.start + 1 ≤ 65537 ∧ tok.stop + 1 ≤ 65537 ∧
      tok.start + 8 ≤ 65544 ∧ tok.stop + 8 ≤ 65544 ∧
      (∀ malformed : Nat, malformed ≤ tok.raw.length - 2 →
        (tok.raw.length - 2) + 8 + 2 * malformed ≤ 196616) := by
  obtain ⟨joined, _, slices⟩ := tokenChainSource chain b [] rfl rfl
  refine ⟨?_, ?_⟩
  · simpa using joined.symm
  · intro tok mem
    exact ⟨slices tok mem, savedTokenArithmetic b bound tok (slices tok mem)⟩

private theorem keyTokenPositive (name : String) (known : name ∈ literalKeyNames) :
    0 < (keyToken name).length := by
  have head := (literalKeyBounds name known).1
  cases eq : keyToken name with
  | nil => simp [eq] at head
  | cons => simp

-- Rows describe semantic actions with a token as their anchor. Core's
-- expect_token fetches the first key before make(Object), and the colon
-- before unquoting a key. Consuming a scalar or a nested close fetches
-- the parent's separator as lookahead. The parent inserts after the
-- value returns, before acting on that separator. A close row combines
-- that object's last insertion and depth restoration before consuming
-- its already fetched close.
structure WireTransition where
  token : Tok
  nodesBefore : Nat
  nodesAfter : Nat
  depthBefore : Nat
  depthAfter : Nat
  keysBefore : Nat
  keysAfter : Nat

structure CoreTransition where
  token : Tok
  depthBefore : Nat
  depthAfter : Nat
  entriesBefore : Nat
  entriesAfter : Nat

private def SavedStringToken (tok : Tok) : Prop :=
  ∃ body out, tok.raw = 34 :: (body ++ [34]) ∧ QuotedInterior body out

private theorem savedKeyInterior (name : String) (known : name ∈ literalKeyNames) :
    SavedStringToken ⟨.str, keyToken name, a⟩ := by
  have ascii (bs : Bytes) (safe : bs.all (fun c =>
      decide (c.toNat < 128 ∧ 32 ≤ c.toNat ∧ c ≠ 34 ∧ c ≠ 92)) = true) : QuotedInterior bs bs := by
    induction bs with
    | nil => exact .empty
    | cons c rest ih =>
      simp only [List.all_cons, Bool.and_eq_true, decide_eq_true_eq] at safe
      exact .raw (span := []) (v := c.toNat) (by simp [canonicalHead, safe.1.1])
        (by simpa [RawStringByte] using safe.1.2) (ih safe.2)
  refine ⟨literal name, literal name, ?_, ascii _ ?_⟩
  all_goals
    simp only [literalKeyNames, List.mem_cons, List.not_mem_nil, or_false] at known
    rcases known with h | h | h | h | h | h | h | h | h | h | h <;> subst name
  all_goals first | rfl | decide

inductive SavedTransitions : WalkShape → Type where
  | atom (tok : Tok) (string : tok.kind = .str → SavedStringToken tok) :
      SavedTransitions atomShape
  | single (name : String) (known : name ∈ literalKeyNames) (openAt closeAt : Nat)
      {child : WalkShape} (value : SavedTransitions child) :
      SavedTransitions (singleShape name child)
  | pair (name₁ name₂ : String) (known₁ : name₁ ∈ literalKeyNames)
      (known₂ : name₂ ∈ literalKeyNames) (openAt commaAt closeAt : Nat)
      {one two : WalkShape} (left : SavedTransitions one) (right : SavedTransitions two) :
      SavedTransitions (pairShape name₁ name₂ one two)

def opening (atByte : Nat) : Tok := ⟨.openBrace, [123], atByte⟩
def closing (atByte : Nat) : Tok := ⟨.closeBrace, [125], atByte⟩
def commaAt (atByte : Nat) : Tok := ⟨.comma, [44], atByte⟩
def memberKey (name : String) (previous : Tok) : Tok :=
  ⟨.str, keyToken name, previous.stop⟩
def memberColon (name : String) (previous : Tok) : Tok :=
  ⟨.colon, [58], (memberKey name previous).stop⟩

private def SavedTransitions.tokens : {shape : WalkShape} → SavedTransitions shape → List Tok
  | _, .atom tok _ => [tok]
  | _, .single name _ start stop value =>
    [opening start, memberKey name (opening start), memberColon name (opening start)] ++
      value.tokens ++ [closing stop]
  | _, .pair n₁ n₂ _ _ start mid stop left right =>
    [opening start, memberKey n₁ (opening start), memberColon n₁ (opening start)] ++
      left.tokens ++ [commaAt mid, memberKey n₂ (commaAt mid), memberColon n₂ (commaAt mid)] ++
      right.tokens ++ [closing stop]

def SavedTransitions.wire : {shape : WalkShape} → SavedTransitions shape →
    Nat → Nat → List WireTransition
  | _, .atom tok _, depth, nodes => [⟨tok, nodes, nodes + 1, depth, depth, 0, 0⟩]
  | _, @SavedTransitions.single name _ start stop child value, depth, nodes =>
    let level := depth + 1
    let root := opening start
    let total := nodes + 1 + child.nodes
    [⟨root, nodes, nodes + 1, depth, level, 0, 0⟩,
     ⟨memberKey name root, nodes + 1, nodes + 1, level, level, 0, 1⟩,
     ⟨memberColon name root, nodes + 1, nodes + 1, level, level, 1, 1⟩] ++
      value.wire level (nodes + 1) ++ [⟨closing stop, total, total, level, depth, 1, 1⟩]
  | _, @SavedTransitions.pair n₁ n₂ _ _ start mid stop one two left right, depth, nodes =>
    let level := depth + 1
    let root := opening start
    let sep := commaAt mid
    let afterLeft := nodes + 1 + one.nodes
    let total := afterLeft + two.nodes
    [⟨root, nodes, nodes + 1, depth, level, 0, 0⟩,
     ⟨memberKey n₁ root, nodes + 1, nodes + 1, level, level, 0, 1⟩,
     ⟨memberColon n₁ root, nodes + 1, nodes + 1, level, level, 1, 1⟩] ++
      left.wire level (nodes + 1) ++
      [⟨sep, afterLeft, afterLeft, level, level, 1, 1⟩,
       ⟨memberKey n₂ sep, afterLeft, afterLeft, level, level, 1, 2⟩,
       ⟨memberColon n₂ sep, afterLeft, afterLeft, level, level, 2, 2⟩] ++
      right.wire level afterLeft ++ [⟨closing stop, total, total, level, depth, 2, 2⟩]

def SavedTransitions.core : {shape : WalkShape} → SavedTransitions shape →
    Nat → List CoreTransition
  | _, .atom tok _, depth => [⟨tok, depth, depth, 0, 0⟩]
  | _, .single name _ start stop value, depth =>
    let level := depth + 1
    let root := opening start
    [⟨root, depth, level, 0, 0⟩, ⟨memberKey name root, level, level, 0, 0⟩,
     ⟨memberColon name root, level, level, 0, 0⟩] ++ value.core level ++
      [⟨closing stop, level, depth, 0, 1⟩]
  | _, .pair n₁ n₂ _ _ start mid stop left right, depth =>
    let level := depth + 1
    let root := opening start
    let sep := commaAt mid
    [⟨root, depth, level, 0, 0⟩, ⟨memberKey n₁ root, level, level, 0, 0⟩,
     ⟨memberColon n₁ root, level, level, 0, 0⟩] ++ left.core level ++
      [⟨sep, level, level, 0, 1⟩, ⟨memberKey n₂ sep, level, level, 1, 1⟩,
       ⟨memberColon n₂ sep, level, level, 1, 1⟩] ++ right.core level ++
      [⟨closing stop, level, depth, 1, 2⟩]

private theorem wireTransitionTokens {shape : WalkShape} (trace : SavedTransitions shape)
    (depth nodes : Nat) : (trace.wire depth nodes).map WireTransition.token = trace.tokens := by
  induction trace generalizing depth nodes with
  | atom => rfl
  | single _ _ _ _ _ ih =>
    simp only [SavedTransitions.wire, SavedTransitions.tokens, List.map_append, List.map_cons,
      List.map_nil, ih]
  | pair _ _ _ _ _ _ _ _ _ left right =>
    simp only [SavedTransitions.wire, SavedTransitions.tokens, List.map_append, List.map_cons,
      List.map_nil, left, right]

private theorem coreTransitionTokens {shape : WalkShape} (trace : SavedTransitions shape)
    (depth : Nat) : (trace.core depth).map CoreTransition.token = trace.tokens := by
  induction trace generalizing depth with
  | atom => rfl
  | single _ _ _ _ _ ih =>
    simp only [SavedTransitions.core, SavedTransitions.tokens, List.map_append, List.map_cons,
      List.map_nil, ih]
  | pair _ _ _ _ _ _ _ _ _ left right =>
    simp only [SavedTransitions.core, SavedTransitions.tokens, List.map_append, List.map_cons,
      List.map_nil, left, right]

private def WireTransition.bounded (row : WireTransition) (nodes depth : Nat) : Prop :=
  row.nodesBefore ≤ row.nodesAfter ∧ row.nodesAfter ≤ row.nodesBefore + 1 ∧
  row.nodesAfter ≤ nodes ∧ row.depthBefore ≤ depth ∧ row.depthAfter ≤ depth ∧
  row.keysBefore ≤ row.keysAfter ∧ row.keysAfter ≤ row.keysBefore + 1 ∧ row.keysAfter ≤ 2

private def CoreTransition.bounded (row : CoreTransition) (depth : Nat) : Prop :=
  row.depthBefore ≤ depth ∧ row.depthAfter ≤ depth ∧
  row.entriesBefore ≤ row.entriesAfter ∧ row.entriesAfter ≤ row.entriesBefore + 1 ∧
  row.entriesAfter ≤ 2

private theorem WireTransition.weaken {row : WireTransition} {n d n' d' : Nat}
    (h : row.bounded n d) (nodes : n ≤ n') (depth : d ≤ d') : row.bounded n' d' :=
  ⟨h.1, h.2.1, Nat.le_trans h.2.2.1 nodes, Nat.le_trans h.2.2.2.1 depth,
    Nat.le_trans h.2.2.2.2.1 depth, h.2.2.2.2.2⟩

private theorem CoreTransition.weaken {row : CoreTransition} {d d' : Nat}
    (h : row.bounded d) (depth : d ≤ d') : row.bounded d' :=
  ⟨Nat.le_trans h.1 depth, Nat.le_trans h.2.1 depth, h.2.2⟩

private theorem wireTransitionBounds {shape : WalkShape} (trace : SavedTransitions shape)
    (depth nodes : Nat) :
    ∀ row ∈ trace.wire depth nodes, row.bounded (nodes + shape.nodes) (depth + shape.peak) := by
  induction trace generalizing depth nodes with
  | atom tok _ =>
    intro row mem
    change row ∈ [_] at mem
    have eq := List.mem_singleton.mp mem
    subst row
    simp [WireTransition.bounded, atomShape] <;> omega
  | @single name known start stop child value ih =>
    intro row mem
    simp only [SavedTransitions.wire, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h
    · subst row; simp [WireTransition.bounded, singleShape] <;> omega
    · subst row; simp [WireTransition.bounded, singleShape] <;> omega
    · subst row; simp [WireTransition.bounded, singleShape] <;> omega
    · exact WireTransition.weaken (ih (depth + 1) (nodes + 1) row h)
        (by simp only [singleShape]; omega) (by simp only [singleShape]; omega)
    · subst row; simp [WireTransition.bounded, singleShape] <;> omega
  | @pair n₁ n₂ k₁ k₂ start mid stop one two left right ih₁ ih₂ =>
    intro row mem
    have d₁ := Nat.le_max_left one.peak two.peak
    have d₂ := Nat.le_max_right one.peak two.peak
    simp only [SavedTransitions.wire, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h | h | h | h | h
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · exact WireTransition.weaken (ih₁ (depth + 1) (nodes + 1) row h)
        (by simp only [pairShape]; omega) (by simp only [pairShape]; omega)
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega
    · exact WireTransition.weaken (ih₂ (depth + 1) (nodes + 1 + one.nodes) row h)
        (by simp only [pairShape]; omega) (by simp only [pairShape]; omega)
    · subst row; simp [WireTransition.bounded, pairShape] <;> omega

private theorem coreTransitionBounds {shape : WalkShape} (trace : SavedTransitions shape)
    (depth : Nat) : ∀ row ∈ trace.core depth, row.bounded (depth + shape.peak) := by
  induction trace generalizing depth with
  | atom tok _ =>
    intro row mem
    change row ∈ [_] at mem
    have eq := List.mem_singleton.mp mem
    subst row
    simp [CoreTransition.bounded, atomShape] <;> omega
  | @single name known start stop child value ih =>
    intro row mem
    simp only [SavedTransitions.core, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h
    · subst row; simp [CoreTransition.bounded, singleShape] <;> omega
    · subst row; simp [CoreTransition.bounded, singleShape] <;> omega
    · subst row; simp [CoreTransition.bounded, singleShape] <;> omega
    · exact CoreTransition.weaken (ih (depth + 1) row h) (by simp only [singleShape]; omega)
    · subst row; simp [CoreTransition.bounded, singleShape] <;> omega
  | @pair n₁ n₂ k₁ k₂ start mid stop one two left right ih₁ ih₂ =>
    intro row mem
    have d₁ := Nat.le_max_left one.peak two.peak
    have d₂ := Nat.le_max_right one.peak two.peak
    simp only [SavedTransitions.core, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h | h | h | h | h
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · exact CoreTransition.weaken (ih₁ (depth + 1) row h) (by simp only [pairShape]; omega)
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega
    · exact CoreTransition.weaken (ih₂ (depth + 1) row h) (by simp only [pairShape]; omega)
    · subst row; simp [CoreTransition.bounded, pairShape] <;> omega

private theorem transitionStringInterior {shape : WalkShape} (trace : SavedTransitions shape) :
    ∀ tok ∈ trace.tokens, tok.kind = .str → SavedStringToken tok := by
  induction trace with
  | atom tok string =>
    intro row mem
    change row ∈ [tok] at mem
    have eq := List.mem_singleton.mp mem
    subst row
    exact string
  | single name known start stop value ih =>
    intro tok mem str
    simp only [SavedTransitions.tokens, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h
    · subst tok; cases str
    · subst tok; exact savedKeyInterior name known
    · subst tok; cases str
    · exact ih _ h str
    · subst tok; cases str
  | pair n₁ n₂ k₁ k₂ start mid stop left right ih₁ ih₂ =>
    intro tok mem str
    simp only [SavedTransitions.tokens, List.mem_append, List.mem_cons, List.not_mem_nil,
      or_false, or_assoc] at mem
    rcases mem with h | h | h | h | h | h | h | h | h
    · subst tok; cases str
    · subst tok; exact savedKeyInterior n₁ k₁
    · subst tok; cases str
    · exact ih₁ _ h str
    · subst tok; cases str
    · subst tok; exact savedKeyInterior n₂ k₂
    · subst tok; cases str
    · exact ih₂ _ h str
    · subst tok; cases str

private structure WalkSpan (raw : Bytes) (value : J) (shape : WalkShape) : Prop where
  positive : 0 < shape.nodes
  fuelBound : shape.need ≤ raw.length
  partition : ∀ (a : Nat) (z : Bytes), PageNumberEnd z →
    ∃ trace : SavedTransitions shape,
      TokenChain ⟨a, raw ++ z⟩ ⟨a + raw.length, z⟩ trace.tokens
  runs : ∀ (fuel depth nodes a : Nat) (z : Bytes),
    shape.need ≤ fuel → depth + shape.peak ≤ 32 → nodes + shape.nodes ≤ 200000 →
    PageNumberEnd z →
    ∃ first, next ⟨a, raw ++ z⟩ = .success first ∧
      wireValue fuel depth nodes first =
        .success (⟨nodes + shape.nodes, depth + shape.peak, shape.events depth⟩,
          ⟨a + raw.length, z⟩) ∧
      ∀ following, next ⟨a + raw.length, z⟩ = .success following →
        coreValue fuel depth first =
          .success (value, ⟨depth, depth + shape.peak, shape.events depth⟩, following)

private theorem savedStringWalk {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u)
    (x : Bytes) (used : x ∈ usedStrings r) : WalkSpan (quoted t x) (.str x) atomShape := by
  refine ⟨by decide, ?_, ?_, ?_⟩
  · simp only [atomShape, quoted, List.length_append, List.length_cons, List.length_nil]
    omega
  · intro a z _
    have width : 0 < (quoted t x).length := by
      simp only [quoted, List.length_append, List.length_cons, List.length_nil]
      omega
    let tok : Tok := ⟨.str, quoted t x, a⟩
    have string : SavedStringToken tok :=
      ⟨_, _, rfl, quoteBodyInterior t x.length x⟩
    exact ⟨.atom tok (fun _ => string),
      .step a _ z .str _ [] width (nextSavedQuote t saved sound x used z a).1 (.done _)⟩
  · intro fuel depth nodes a z enough _ budget _
    cases fuel with
    | zero => simp [atomShape] at enough
    | succ k =>
      obtain ⟨read, wire, core⟩ := nextSavedQuote t saved sound x used z a
      have room : nodes ≠ 200000 := by
        change nodes + 1 ≤ 200000 at budget
        omega
      refine ⟨_, read, ?_, ?_⟩
      · rw [wireValue]
        change (if nodes = 200000 then Step.refuse .nodes a
          else if wireString (quoted t x) then
            Step.success (W.mk (nodes + 1) depth [], C.mk (a + (quoted t x).length) z)
          else Step.refuse .token a) = _
        rw [ite_eq_right room, ite_eq_left wire] <;> rfl
      · intro following advance
        exact (stringPasses k depth nodes a _ x z following room wire core advance).2

private theorem savedIntegerWalk (n : Int) (lo : 1 ≤ n) (hi : n ≤ 1000) :
    WalkSpan (decimal n.toNat) (.integer n) atomShape := by
  refine ⟨by decide, (pageNumberAtEnd n lo hi 0).2.1, ?_, ?_⟩
  · intro a z ending
    have width := (pageNumberAtEnd n lo hi 0).2.1
    let tok : Tok := ⟨.integer, decimal n.toNat, a⟩
    let trace : SavedTransitions atomShape := .atom tok (by intro h; cases h)
    refine ⟨trace, ?_⟩
    change TokenChain ⟨a, decimal n.toNat ++ z⟩ ⟨a + (decimal n.toNat).length, z⟩ [tok]
    exact .step a _ z .integer _ [] width (nextPageDecimal n lo hi a z ending).1 (.done _)
  · intro fuel depth nodes a z enough _ budget ending
    cases fuel with
    | zero => simp [atomShape] at enough
    | succ k =>
      obtain ⟨read, wire, core⟩ := nextPageDecimal n lo hi a z ending
      have room : nodes ≠ 200000 := by
        change nodes + 1 ≤ 200000 at budget
        omega
      refine ⟨_, read, ?_, ?_⟩
      · rw [wireValue]
        change (if nodes = 200000 then Step.refuse .nodes a
          else if wireInteger (decimal n.toNat) then
            Step.success (W.mk (nodes + 1) depth [], C.mk (a + (decimal n.toNat).length) z)
          else Step.refuse .token a) = _
        rw [ite_eq_right room, ite_eq_left wire] <;> rfl
      · intro following advance
        exact (integerPasses k depth nodes a _ z n following room wire core advance).2

private def memberBytes (name : String) (raw : Bytes) : Bytes :=
  keyToken name ++ 58 :: raw

private def memberValueStart (a : Nat) (name : String) : Nat :=
  a + (keyToken name).length + 1

private theorem prependMemberTokens (a : Nat) (name : String) (known : name ∈ literalKeyNames)
    {raw : Bytes} {last : C} {tokens : List Tok}
    (tail : TokenChain ⟨memberValueStart a name, raw⟩ last tokens) :
    TokenChain ⟨a, memberBytes name raw⟩ last
      (⟨.str, keyToken name, a⟩ :: ⟨.colon, [58], a + (keyToken name).length⟩ :: tokens) := by
  have key := (nextLiteralKey name known a raw).1
  have colon := (nextBracesAndSeparators (a + (keyToken name).length) raw).2.2.1
  exact .step a _ _ .str last _ (keyTokenPositive name known) key
    (.step _ [58] raw .colon last _ (by decide) colon tail)

private theorem memberPrefix (a : Nat) (name : String) (known : name ∈ literalKeyNames)
    (z : Bytes) (keys : List Bytes) (room : keys.length ≠ 128) (fresh : literal name ∉ keys) :
    let colon := tokenLook ⟨.colon, [58], a + (keyToken name).length⟩ z
    let key := tokenLook ⟨.str, keyToken name, a⟩ (58 :: z)
    next ⟨a, memberBytes name z⟩ = .success key ∧
    wireKey key keys = .success (literal name) ∧
    coreRead key.token.raw = some (literal name) ∧
    next key.after = .success colon ∧
    colon.after = ⟨memberValueStart a name, z⟩ := by
  obtain ⟨read, wire, core⟩ := nextLiteralKey name known a z
  have bounds := literalKeyBounds name known
  have width : (keyToken name).length ≤ 512 := by have small := bounds.2.1; omega
  exact ⟨read, wireKeyAccepted a _ _ _ keys wire width room core bounds.2.2.2 fresh, core, (nextBracesAndSeparators _ z).2.2.1, rfl⟩

private def singletonBytes (name : String) (raw : Bytes) : Bytes :=
  123 :: (memberBytes name raw ++ [125])

private def pairBytes (name₁ name₂ : String) (raw₁ raw₂ : Bytes) : Bytes :=
  123 :: (memberBytes name₁ raw₁ ++ 44 :: (memberBytes name₂ raw₂ ++ [125]))

private theorem singleWalk (name : String) (known : name ∈ literalKeyNames)
    {raw : Bytes} {value : J} {child : WalkShape} (read : WalkSpan raw value child) :
    WalkSpan (singletonBytes name raw) (.obj [(literal name, value)]) (singleShape name child) := by
  have positive := read.positive
  have fuelBound := read.fuelBound
  refine ⟨by simp [singleShape], ?_, ?_, ?_⟩
  · simp only [singleShape, singletonBytes, memberBytes, List.length_append,
      List.length_cons, List.length_nil]
    omega
  · intro a z _
    let start := memberValueStart (a + 1) name
    let stop := start + raw.length
    obtain ⟨valueTokens, valueChain⟩ :=
      read.partition start (125 :: z) (Or.inr ⟨125, z, Or.inr rfl, rfl⟩)
    have closed : TokenChain ⟨stop, 125 :: z⟩ ⟨stop + 1, z⟩
        [⟨.closeBrace, [125], stop⟩] :=
      .step stop [125] z .closeBrace _ [] (by decide)
        (nextBracesAndSeparators stop z).2.1 (.done _)
    have members := prependMemberTokens (a + 1) name known (appendTokenChains valueChain closed)
    have opened : TokenChain ⟨a, 123 :: memberBytes name (raw ++ 125 :: z)⟩
        ⟨stop + 1, z⟩ (SavedTransitions.single name known a stop valueTokens).tokens :=
      .step a [123] _ .openBrace _ _ (by decide) (nextBracesAndSeparators a _).1 members
    have endAt : a + (singletonBytes name raw).length = stop + 1 := by
      simp only [singletonBytes, memberBytes, stop, start, memberValueStart,
        List.length_append, List.length_cons, List.length_nil]
      omega
    refine ⟨.single name known a stop valueTokens, ?_⟩
    rw [endAt]
    simpa only [singletonBytes, memberBytes, List.cons_append, List.append_assoc,
      List.nil_append] using opened
  · intro fuel depth nodes a z enough depths budget _
    change child.need + 2 ≤ fuel at enough
    change depth + (child.peak + 1) ≤ 32 at depths
    change nodes + (child.nodes + 1) ≤ 200000 at budget
    cases fuel with
    | zero => omega
    | succ fuel =>
      cases fuel with
      | zero => omega
      | succ k =>
        let endBytes : Bytes := 125 :: z
        let rest := raw ++ endBytes
        let start := memberValueStart (a + 1) name
        let stop := start + raw.length
        let close := tokenLook ⟨.closeBrace, [125], stop⟩ z
        let first := tokenLook ⟨.openBrace, [123], a⟩ (memberBytes name rest)
        obtain ⟨readKey, keyWire, keyCore, readColon, colonAfter⟩ :=
          memberPrefix (a + 1) name known rest [] (by decide) (by simp)
        obtain ⟨valueLook, readValue, wireValueRun, coreValueRun⟩ :=
          read.runs k (depth + 1) (nodes + 1) start endBytes
            (by omega) (by omega) (by omega) (Or.inr ⟨125, z, Or.inr rfl, rfl⟩)
        have readClose : next ⟨stop, endBytes⟩ = .success close :=
          (nextBracesAndSeparators stop z).2.1
        have readFirst : next ⟨a, singletonBytes name raw ++ z⟩ = .success first := by
          simpa only [singletonBytes, memberBytes, List.cons_append, List.append_assoc,
            List.nil_append, first, rest, endBytes] using
              (nextBracesAndSeparators a (memberBytes name rest)).1
        have endAt : a + (singletonBytes name raw).length = stop + 1 := by
          simp only [singletonBytes, memberBytes, stop, start, memberValueStart,
            List.length_append, List.length_cons, List.length_nil]
          omega
        refine ⟨first, readFirst, ?_, ?_⟩
        · have body := wireLastMember k (depth + 1) (nodes + 1) [] _ _ valueLook close _
            _ _ keyWire readColon rfl (by rw [colonAfter]; exact readValue) wireValueRun readClose rfl
          have result := wireNonemptyObject (k + 1) depth nodes a (memberBytes name rest)
            _ _ _ (by omega) (by omega) readKey (show K.str ≠ K.closeBrace by decide) body
          rw [endAt]
          change wireValue (k + 2) depth nodes first =
            .success (⟨nodes + (child.nodes + 1), depth + (child.peak + 1),
              namedEvent (depth + 1) name 1 :: child.events (depth + 1)⟩, close.after)
          rw [show nodes + (child.nodes + 1) = nodes + 1 + child.nodes by omega,
            show depth + (child.peak + 1) = depth + 1 + child.peak by omega]
          exact result
        · intro following advance
          have afterClose : next close.after = .success following := by
            rw [endAt] at advance
            exact advance
          have body := coreLastMember k (depth + 1) [] false _ _ valueLook close _ _ _
            rfl keyCore readColon rfl (by rw [colonAfter]; exact readValue) (coreValueRun close readClose)
            rfl (by simp)
          have result := coreObject (k + 1) depth a (memberBytes name rest) _ close following
            _ _ _ (by omega) readKey body rfl afterClose
          change coreValue (k + 2) depth first =
            .success (.obj [(literal name, value)], ⟨depth, depth + (child.peak + 1),
              namedEvent (depth + 1) name 1 :: child.events (depth + 1)⟩, following)
          rw [show depth + (child.peak + 1) = depth + 1 + child.peak by omega]
          exact result

private theorem pairWalk (name₁ name₂ : String)
    (known₁ : name₁ ∈ literalKeyNames) (known₂ : name₂ ∈ literalKeyNames)
    (distinct : literal name₂ ≠ literal name₁)
    {raw₁ raw₂ : Bytes} {j₁ j₂ : J} {one two : WalkShape}
    (left : WalkSpan raw₁ j₁ one) (right : WalkSpan raw₂ j₂ two) :
    WalkSpan (pairBytes name₁ name₂ raw₁ raw₂)
      (.obj [(literal name₁, j₁), (literal name₂, j₂)]) (pairShape name₁ name₂ one two) := by
  have leftPositive := left.positive
  have rightPositive := right.positive
  have leftFuel := left.fuelBound
  have rightFuel := right.fuelBound
  refine ⟨by simp only [pairShape]; omega, ?_, ?_, ?_⟩
  · change max (one.need + 2) (two.need + 3) ≤ _
    simp only [pairBytes, memberBytes, List.length_append, List.length_cons, List.length_nil,
      Nat.max_def]
    split <;> omega
  · intro a z _
    let tail := memberBytes name₂ (raw₂ ++ 125 :: z)
    let head := memberBytes name₁ (raw₁ ++ 44 :: tail)
    let start₁ := memberValueStart (a + 1) name₁
    let stop₁ := start₁ + raw₁.length
    let start₂ := memberValueStart (stop₁ + 1) name₂
    let stop₂ := start₂ + raw₂.length
    obtain ⟨leftTrace, value₁⟩ := left.partition start₁ (44 :: tail) (Or.inr ⟨44, tail, Or.inl rfl, rfl⟩)
    obtain ⟨rightTrace, value₂⟩ := right.partition start₂ (125 :: z) (Or.inr ⟨125, z, Or.inr rfl, rfl⟩)
    have closed : TokenChain ⟨stop₂, 125 :: z⟩ ⟨stop₂ + 1, z⟩
        [⟨.closeBrace, [125], stop₂⟩] :=
      .step stop₂ [125] z .closeBrace _ [] (by decide)
        (nextBracesAndSeparators stop₂ z).2.1 (.done _)
    have lastMember :=
      prependMemberTokens (stop₁ + 1) name₂ known₂ (appendTokenChains value₂ closed)
    have comma : TokenChain ⟨stop₁, 44 :: tail⟩ ⟨stop₂ + 1, z⟩
        (⟨.comma, [44], stop₁⟩ :: _) :=
      .step stop₁ [44] tail .comma _ _ (by decide)
        (nextBracesAndSeparators stop₁ tail).2.2.2 lastMember
    have members := prependMemberTokens (a + 1) name₁ known₁ (appendTokenChains value₁ comma)
    have opened : TokenChain ⟨a, 123 :: head⟩ ⟨stop₂ + 1, z⟩
        (SavedTransitions.pair name₁ name₂ known₁ known₂ a stop₁ stop₂ leftTrace rightTrace).tokens := by
      have source := TokenChain.step a [123] head .openBrace _ _ (by decide)
        (nextBracesAndSeparators a head).1 members
      simpa only [SavedTransitions.tokens, opening, closing, commaAt, memberKey, memberColon,
        Tok.stop, List.length_cons, List.length_nil, List.cons_append, List.nil_append,
        List.append_assoc] using source
    have endAt : a + (pairBytes name₁ name₂ raw₁ raw₂).length = stop₂ + 1 := by
      simp only [pairBytes, memberBytes, stop₂, stop₁, start₂, start₁, memberValueStart,
        List.length_append, List.length_cons, List.length_nil]
      omega
    refine ⟨.pair name₁ name₂ known₁ known₂ a stop₁ stop₂ leftTrace rightTrace, ?_⟩
    rw [endAt]
    simpa only [head, tail, pairBytes, memberBytes, List.cons_append,
      List.append_assoc, List.nil_append] using opened
  · intro fuel depth nodes a z enough depths budget _
    change max (one.need + 2) (two.need + 3) ≤ fuel at enough
    change depth + (max one.peak two.peak + 1) ≤ 32 at depths
    change nodes + (1 + one.nodes + two.nodes) ≤ 200000 at budget
    have f₁ : one.need + 2 ≤ fuel := Nat.le_trans (Nat.le_max_left _ _) enough
    have f₂ : two.need + 3 ≤ fuel := Nat.le_trans (Nat.le_max_right _ _) enough
    have d₁ : one.peak ≤ max one.peak two.peak := Nat.le_max_left _ _
    have d₂ : two.peak ≤ max one.peak two.peak := Nat.le_max_right _ _
    cases fuel with
    | zero => omega
    | succ fuel =>
      cases fuel with
      | zero => omega
      | succ fuel =>
        cases fuel with
        | zero => omega
        | succ k =>
          let endBytes : Bytes := 125 :: z
          let rest₂ := raw₂ ++ endBytes
          let tail := memberBytes name₂ rest₂
          let midBytes : Bytes := 44 :: tail
          let rest₁ := raw₁ ++ midBytes
          let head := memberBytes name₁ rest₁
          let start₁ := memberValueStart (a + 1) name₁
          let stop₁ := start₁ + raw₁.length
          let start₂ := memberValueStart (stop₁ + 1) name₂
          let stop₂ := start₂ + raw₂.length
          let comma := tokenLook ⟨.comma, [44], stop₁⟩ tail
          let close := tokenLook ⟨.closeBrace, [125], stop₂⟩ z
          let first := tokenLook ⟨.openBrace, [123], a⟩ head
          obtain ⟨headKey, headWire, headCore, headColon, headAfter⟩ :=
            memberPrefix (a + 1) name₁ known₁ rest₁ [] (by decide) (by simp)
          obtain ⟨tailKey, tailWire, tailCore, tailColon, tailAfter⟩ :=
            memberPrefix (stop₁ + 1) name₂ known₂ rest₂ [literal name₁]
              (by change (1 : Nat) ≠ 128; decide) (by simpa using distinct)
          obtain ⟨firstValue, readFirstValue, leftWire, leftCore⟩ :=
            left.runs (k + 1) (depth + 1) (nodes + 1) start₁ midBytes
              (by omega) (by omega) (by omega) (Or.inr ⟨44, tail, Or.inl rfl, rfl⟩)
          obtain ⟨secondValue, readSecondValue, rightWire, rightCore⟩ :=
            right.runs k (depth + 1) (nodes + 1 + one.nodes) start₂ endBytes
              (by omega) (by omega) (by omega) (Or.inr ⟨125, z, Or.inr rfl, rfl⟩)
          have readComma : next ⟨stop₁, midBytes⟩ = .success comma :=
            (nextBracesAndSeparators stop₁ tail).2.2.2
          have readClose : next ⟨stop₂, endBytes⟩ = .success close :=
            (nextBracesAndSeparators stop₂ z).2.1
          have readFirst : next ⟨a, pairBytes name₁ name₂ raw₁ raw₂ ++ z⟩ = .success first := by
            simpa only [pairBytes, memberBytes, List.cons_append, List.append_assoc,
              List.nil_append, first, head, rest₁, midBytes, tail, rest₂, endBytes] using
                (nextBracesAndSeparators a head).1
          have endAt : a + (pairBytes name₁ name₂ raw₁ raw₂).length = stop₂ + 1 := by
            simp only [pairBytes, memberBytes, stop₂, stop₁, start₂, start₁, memberValueStart,
              List.length_append, List.length_cons, List.length_nil]
            omega
          have peakEq : max (depth + 1 + one.peak) (depth + 1 + two.peak) =
              depth + (max one.peak two.peak + 1) := by
            by_cases order : one.peak ≤ two.peak
            · rw [Nat.max_eq_right (show depth + 1 + one.peak ≤ depth + 1 + two.peak by omega),
                Nat.max_eq_right order]
              omega
            · rw [Nat.max_eq_left (show depth + 1 + two.peak ≤ depth + 1 + one.peak by omega),
                Nat.max_eq_left (show two.peak ≤ one.peak by omega)]
              omega
          refine ⟨first, readFirst, ?_, ?_⟩
          · have last := wireLastMember k (depth + 1) (nodes + 1 + one.nodes)
              [literal name₁] _ _ secondValue close _ _ _ tailWire tailColon rfl
              (by rw [tailAfter]; exact readSecondValue) rightWire readClose rfl
            have body := wireMoreMembers (k + 1) (depth + 1) (nodes + 1) [] _ _
              firstValue comma _ _ _ _ _ _ headWire headColon rfl
              (by rw [headAfter]; exact readFirstValue) leftWire readComma rfl tailKey last
            have result := wireNonemptyObject (k + 2) depth nodes a head _ _ _
              (by omega) (by omega) headKey (show K.str ≠ K.closeBrace by decide) body
            rw [endAt]
            change wireValue (k + 3) depth nodes first =
              .success (⟨nodes + (1 + one.nodes + two.nodes),
                depth + (max one.peak two.peak + 1), (pairShape name₁ name₂ one two).events depth⟩,
                close.after)
            rw [← peakEq,
              show nodes + (1 + one.nodes + two.nodes) = nodes + 1 + one.nodes + two.nodes by omega]
            exact result
          · intro following advance
            have afterClose : next close.after = .success following := by
              rw [endAt] at advance
              exact advance
            have fresh : literal name₂ ∉ ([(literal name₁, j₁)] : List (Bytes × J)).map Prod.fst :=
              by simpa using distinct
            have last := coreLastMember k (depth + 1) [(literal name₁, j₁)] true
              _ _ secondValue close _ _ _ rfl tailCore tailColon rfl
              (by rw [tailAfter]; exact readSecondValue) (rightCore close readClose) rfl fresh
            have body := coreMoreMembers (k + 1) (depth + 1) [] _ false false _ _
              firstValue comma _ close _ _ _ _ _ rfl headCore headColon rfl
              (by rw [headAfter]; exact readFirstValue) (leftCore comma readComma) rfl
              (by simp) tailKey last
            have result := coreObject (k + 2) depth a head _ close following _ _ _
              (by omega) headKey body rfl afterClose
            change coreValue (k + 3) depth first =
              .success (.obj [(literal name₁, j₁), (literal name₂, j₂)],
                ⟨depth, depth + (max one.peak two.peak + 1),
                  (pairShape name₁ name₂ one two).events depth⟩, following)
            rw [← peakEq]
            exact result

private def savedTotals (op : ReadOp) (r : R) : Nat × Nat :=
  if listing op then
    if op = .tasksList then
      if 0 < r.size then
        if r.cursor = [] then (5, 2) else (6, 2)
      else if r.cursor = [] then (3, 2) else (5, 2)
    else (3, 2)
  else if op = .attachmentsDownload then (3, 1) else (2, 1)

private structure SavedLayout (t : Ranges) (op : ReadOp) (r : Request R)
    (entries : List (Bytes × J)) (shape : WalkShape) : Prop where
  span : WalkSpan (frameBytes t (savedFrame op r.tail)) (.obj entries) shape
  tree : J.obj entries = expected op r.tail
  totals : (shape.nodes, shape.peak) = savedTotals op r.tail
  headroom : shape.nodes ≤ 6 ∧ shape.peak ≤ 2
  measure : measureTree 3 0 (.obj entries) =
    some (⟨shape.nodes, shape.peak, shape.events 0⟩, usedStrings r)
  keys : (shape.events 0).map EntryEvent.key = (savedKeyOrder op r.tail).map literal

private theorem savedLayouts {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges) (op : ReadOp)
    (saved : D (upstream u) v s r) (sound : SoundText u) (facts : Facts op r.tail) :
    ∃ entries shape, SavedLayout t op r entries shape := by
  have idUsed : r.tail.id ∈ usedStrings r := by simp [usedStrings]
  have id := savedStringWalk t saved sound r.tail.id idUsed
  have getWalk := singleWalk "id" (by decide) id
  by_cases listOp : listing op = true
  · obtain ⟨name, scope, scopeExpected⟩ := expectedScopeReachable op r.tail facts listOp
    have nameKnown : name ∈ literalKeyNames := by
      apply savedKeyAllowed op r.tail facts
      simp [savedKeyOrder, listOp, scope]
    have scopeWalk := singleWalk name nameKnown id
    have noDest := noDestination facts (show op ≠ .attachmentsDownload by
      intro h
      subst op
      cases listOp)
    have plain := singleWalk "scope" (by decide) scopeWalk
    by_cases task : op = .tasksList
    · subst op
      have range : 0 ≤ r.tail.size ∧ r.tail.size ≤ 1000 := by
        simpa [paging] using facts.page
      by_cases size : 0 < r.tail.size
      · have sizeWalk := savedIntegerWalk r.tail.size (by omega) range.2
        by_cases cursor : r.tail.cursor = []
        · have page := singleWalk "pageSize" (by decide) sizeWalk
          have full := pairWalk "scope" "page" (by decide) (by decide) (by decide) scopeWalk page
          refine ⟨[(literal "scope", .obj [(literal name, .str r.tail.id)]),
            (literal "page", .obj [(literal "pageSize", .integer r.tail.size)])],
            pairShape "scope" "page" (singleShape name atomShape) (singleShape "pageSize" atomShape),
            ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
          · simpa [savedFrame, listing, scope, pageFrame, size, cursor, frameBytes,
              FramePiece.bytes, ValueEnd.byte, pairBytes, singletonBytes, memberBytes,
              List.append_assoc] using full
          · simp [expected, scopeExpected, size, cursor]
          · change (5, 2) = savedTotals .tasksList r.tail
            simp [savedTotals, listing, size, cursor]
          · change (5 : Nat) ≤ 6 ∧ (2 : Nat) ≤ 2
            decide
          · rw [usedStrings, ite_eq_left cursor, ite_eq_left noDest] <;> rfl
          · simp [savedKeyOrder, listing, scope, size, cursor] <;> rfl
        · have cursorUsed : r.tail.cursor ∈ usedStrings r := by simp [usedStrings, cursor]
          have cursorWalk := savedStringWalk t saved sound r.tail.cursor cursorUsed
          have page := pairWalk "pageSize" "nextPageToken" (by decide) (by decide) (by decide)
            sizeWalk cursorWalk
          have full := pairWalk "scope" "page" (by decide) (by decide) (by decide) scopeWalk page
          refine ⟨[(literal "scope", .obj [(literal name, .str r.tail.id)]),
            (literal "page", .obj [(literal "pageSize", .integer r.tail.size),
              (literal "nextPageToken", .str r.tail.cursor)])],
            pairShape "scope" "page" (singleShape name atomShape)
              (pairShape "pageSize" "nextPageToken" atomShape atomShape), ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
          · simpa [savedFrame, listing, scope, pageFrame, size, cursor, frameBytes,
              FramePiece.bytes, ValueEnd.byte, pairBytes, singletonBytes, memberBytes,
              List.append_assoc] using full
          · simp [expected, scopeExpected, size, cursor]
          · change (6, 2) = savedTotals .tasksList r.tail
            simp [savedTotals, listing, size, cursor]
          · change (6 : Nat) ≤ 6 ∧ (2 : Nat) ≤ 2
            decide
          · rw [usedStrings, ite_eq_right cursor, ite_eq_left noDest] <;> rfl
          · simp [savedKeyOrder, listing, scope, size, cursor] <;> rfl
      · by_cases cursor : r.tail.cursor = []
        · refine ⟨[(literal "scope", .obj [(literal name, .str r.tail.id)])],
            singleShape "scope" (singleShape name atomShape), ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
          · simpa [savedFrame, listing, scope, pageFrame, size, cursor, frameBytes,
              FramePiece.bytes, ValueEnd.byte, singletonBytes, memberBytes,
              List.append_assoc] using plain
          · simp [expected, scopeExpected, size, cursor]
          · change (3, 2) = savedTotals .tasksList r.tail
            simp [savedTotals, listing, size, cursor]
          · change (3 : Nat) ≤ 6 ∧ (2 : Nat) ≤ 2
            decide
          · rw [usedStrings, ite_eq_left cursor, ite_eq_left noDest] <;> rfl
          · simp [savedKeyOrder, listing, scope, size, cursor] <;> rfl
        · have cursorUsed : r.tail.cursor ∈ usedStrings r := by simp [usedStrings, cursor]
          have cursorWalk := savedStringWalk t saved sound r.tail.cursor cursorUsed
          have page := singleWalk "nextPageToken" (by decide) cursorWalk
          have full := pairWalk "scope" "page" (by decide) (by decide) (by decide) scopeWalk page
          refine ⟨[(literal "scope", .obj [(literal name, .str r.tail.id)]),
            (literal "page", .obj [(literal "nextPageToken", .str r.tail.cursor)])],
            pairShape "scope" "page" (singleShape name atomShape)
              (singleShape "nextPageToken" atomShape), ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
          · simpa [savedFrame, listing, scope, pageFrame, size, cursor, frameBytes,
              FramePiece.bytes, ValueEnd.byte, pairBytes, singletonBytes, memberBytes,
              List.append_assoc] using full
          · simp [expected, scopeExpected, size, cursor]
          · change (5, 2) = savedTotals .tasksList r.tail
            simp [savedTotals, listing, size, cursor]
          · change (5 : Nat) ≤ 6 ∧ (2 : Nat) ≤ 2
            decide
          · rw [usedStrings, ite_eq_right cursor, ite_eq_left noDest] <;> rfl
          · simp [savedKeyOrder, listing, scope, size, cursor] <;> rfl
    · have cursor := (noPage facts task).2
      cases op <;> simp [listing] at listOp
      all_goals try exact False.elim (task rfl)
      all_goals
        refine ⟨[(literal "scope", .obj [(literal name, .str r.tail.id)])],
          singleShape "scope" (singleShape name atomShape), ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
        · simpa [savedFrame, listing, scope, frameBytes, FramePiece.bytes, ValueEnd.byte,
            singletonBytes, memberBytes, List.append_assoc] using plain
        · simp [expected, scopeExpected]
        · rfl
        · change (3 : Nat) ≤ 6 ∧ (2 : Nat) ≤ 2
          decide
        · rw [usedStrings, ite_eq_left cursor, ite_eq_left noDest] <;> rfl
        · simp [savedKeyOrder, listing, scope] <;> rfl
  · by_cases download : op = .attachmentsDownload
    · subst op
      have present := facts.destinationPresent.mpr rfl
      have cursor := (noPage facts (by decide)).2
      have used : r.tail.destination ∈ usedStrings r := by simp [usedStrings, present]
      have destination := savedStringWalk t saved sound r.tail.destination used
      have full := pairWalk "id" "destination" (by decide) (by decide) (by decide) id destination
      refine ⟨[(literal "id", .str r.tail.id), (literal "destination", .str r.tail.destination)],
        pairShape "id" "destination" atomShape atomShape, ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
      · simpa [savedFrame, listing, frameBytes, FramePiece.bytes, ValueEnd.byte, pairBytes,
          memberBytes, List.append_assoc] using full
      · rfl
      · rfl
      · change (3 : Nat) ≤ 6 ∧ (1 : Nat) ≤ 2
        decide
      · rw [usedStrings, ite_eq_left cursor, ite_eq_right present] <;> rfl
      · rfl
    · have noDest := noDestination facts download
      have cursor := (noPage facts (by intro eq; subst op; exact listOp rfl)).2
      cases op <;> simp [listing] at listOp
      all_goals try exact False.elim (download rfl)
      all_goals
        refine ⟨[(literal "id", .str r.tail.id)], singleShape "id" atomShape,
          ⟨?_, ?_, ?_, ?_, ?_, ?_⟩⟩
        · simpa [savedFrame, listing, frameBytes, FramePiece.bytes, ValueEnd.byte,
            singletonBytes, memberBytes, List.append_assoc] using getWalk
        · rfl
        · rfl
        · change (2 : Nat) ≤ 6 ∧ (1 : Nat) ≤ 2
          decide
        · rw [usedStrings, ite_eq_left cursor, ite_eq_left noDest] <;> rfl
        · rfl

private theorem finishSavedSpan (b : Bytes) (entries : List (Bytes × J)) (shape : WalkShape)
    (run : WalkSpan b (.obj entries) shape) (nodes : shape.nodes ≤ 6) (peak : shape.peak ≤ 2)
    (starts : b.head? = some 123) (canonical : CanonicalUtf8 b) (bound : b.length ≤ 65536) :
    let finish : Tok := ⟨.eof, [], b.length⟩
    preflight 65536 b = .success (⟨shape.nodes, shape.peak, shape.events 0⟩, finish) ∧
    parseCore b = .success (.obj entries, ⟨0, shape.peak, shape.events 0⟩, finish) ∧
    wireObject 65536 b = .success (.obj entries) := by
  have fuel := run.fuelBound
  obtain ⟨first, begin, wire, core⟩ := run.runs (b.length + 1) 0 0 0 []
    (by omega) (by omega) (by omega) (Or.inl rfl)
  have parsed := core (tokenLook ⟨.eof, [], b.length⟩ [] (some .eof))
    (by simpa using (nextEnd b.length []).1)
  exact parseFinishFromWalks b 65536 first _ _ entries starts canonical bound
    (by simpa using begin) (by simpa using wire) (by simpa using parsed)

-- Lookup is characterized at every object, including omitted names.
private theorem lookupEntryPresent (entries : List (Bytes × J))
    (unique : (entries.map Prod.fst).Nodup) (key : Bytes) (value : J) :
    lookupEntry key entries = some value ↔ (key, value) ∈ entries := by
  induction entries with
  | nil => simp [lookupEntry]
  | cons pair tail ih =>
    rcases pair with ⟨name, child⟩
    have localKeys : name ∉ tail.map Prod.fst ∧ (tail.map Prod.fst).Nodup :=
      List.nodup_cons.mp unique
    by_cases same : key = name
    · subst key
      have absent : (name, value) ∉ tail := by
        intro mem
        exact localKeys.1 (List.mem_map.mpr ⟨(name, value), mem, rfl⟩)
      simp [lookupEntry, absent, eq_comm]
    · simp [lookupEntry, same, ih localKeys.2]

private theorem lookupEntryMissing (entries : List (Bytes × J))
    (key : Bytes) : lookupEntry key entries = none ↔ key ∉ entries.map Prod.fst := by
  refine ⟨?_, lookupEntryAbsent key entries⟩
  induction entries with
  | nil => simp
  | cons pair tail ih =>
    rcases pair with ⟨name, child⟩
    by_cases same : key = name
    · simp [lookupEntry, same]
    · simp only [lookupEntry, ite_eq_right same, List.map_cons, List.mem_cons, not_or]
      intro read
      exact ⟨same, ih read⟩

inductive ExactTree : J → Prop where
  | text (x : Bytes) : ExactTree (.str x)
  | number (n : Int) (lo : (-9223372036854775808 : Int) ≤ n) (hi : n < 9223372036854775808) :
      ExactTree (.integer n)
  | object (entries : List (Bytes × J))
      (limit : entries.length ≤ 2) (unique : (entries.map Prod.fst).Nodup)
      (present : ∀ key value, lookupEntry key entries = some value ↔ (key, value) ∈ entries)
      (absent : ∀ key, lookupEntry key entries = none ↔ key ∉ entries.map Prod.fst)
      (children : ∀ entry ∈ entries, ExactTree entry.2) : ExactTree (.obj entries)

private theorem exactLocalObject (entries : List (Bytes × J)) (limit : entries.length ≤ 2)
    (unique : (entries.map Prod.fst).Nodup) (children : ∀ entry ∈ entries, ExactTree entry.2) :
    ExactTree (.obj entries) :=
  .object entries limit unique (lookupEntryPresent entries unique) (lookupEntryMissing entries)
    children

private theorem exactSingle (key : Bytes) (j : J) (child : ExactTree j) :
    ExactTree (.obj [(key, j)]) := by
  apply exactLocalObject
  · change (1 : Nat) ≤ 2
    decide
  · simp
  · intro entry mem
    have eq : entry = (key, j) := by simpa using mem
    subst entry
    exact child

private theorem exactPair (key₁ key₂ : Bytes) (j₁ j₂ : J) (distinct : key₁ ≠ key₂)
    (one : ExactTree j₁) (two : ExactTree j₂) : ExactTree (.obj [(key₁, j₁), (key₂, j₂)]) := by
  apply exactLocalObject
  · change (2 : Nat) ≤ 2
    decide
  · simp [distinct]
  · intro entry mem
    have casesMem : entry = (key₁, j₁) ∨ entry = (key₂, j₂) := by simpa using mem
    rcases casesMem with first | second
    · subst entry
      exact one
    · subst entry
      exact two

-- The reference tree fixes the cardinality of each local object separately.
-- ExactTree gives lookup equivalences for arbitrary names at each such object.
def ExactObject (op : ReadOp) (r : R) (j : J) : Prop :=
  ∃ entries, j = .obj entries ∧ J.obj entries = expected op r ∧ ExactTree (.obj entries)

def lookupPath : List Bytes → J → Option J
  | [], j => some j
  | key :: path, .obj entries => (lookupEntry key entries).bind (lookupPath path)
  | _ :: _, _ => none

private theorem exactTreeAt (path : List Bytes) {j found : J}
    (tree : ExactTree j) (read : lookupPath path j = some found) : ExactTree found := by
  induction path generalizing j with
  | nil =>
    have eq : j = found := Option.some.inj read
    exact eq ▸ tree
  | cons key path ih =>
    cases tree with
    | text => cases read
    | number => cases read
    | object entries limit unique present absent children =>
      cases entry : lookupEntry key entries with
      | none => simp [lookupPath, entry] at read
      | some child =>
        have member := (present key child).mp entry
        exact ih (children (key, child) member) (by simpa [lookupPath, entry] using read)

theorem exactObjectAt {op : ReadOp} {r : R} {j : J}
    (agreement : ExactObject op r j) (path : List Bytes) (entries : List (Bytes × J))
    (read : lookupPath path j = some (.obj entries)) :
    (∃ reference, lookupPath path (expected op r) = some (.obj reference) ∧
      entries.length = reference.length) ∧
    entries.length ≤ 2 ∧ (entries.map Prod.fst).Nodup ∧
    (∀ key value, lookupEntry key entries = some value ↔ (key, value) ∈ entries) ∧
    (∀ key, lookupEntry key entries = none ↔ key ∉ entries.map Prod.fst) := by
  obtain ⟨root, actual, reference, tree⟩ := agreement
  have model : j = expected op r := actual.trans reference
  have expectedRead : lookupPath path (expected op r) = some (.obj entries) := by
    rw [← model]
    exact read
  rw [actual] at read
  have nested := exactTreeAt path tree read
  cases nested
  rename_i limit unique present absent children
  exact ⟨⟨entries, expectedRead, rfl⟩, limit, unique, present, absent⟩

private theorem expectedExact (op : ReadOp) (r : R) (facts : Facts op r) :
    ExactObject op r (expected op r) := by
  by_cases listOp : listing op = true
  · obtain ⟨name, _, key⟩ := expectedScopeReachable op r facts listOp
    let j := J.obj [(literal name, .str r.id)]
    have scope : ExactTree j := exactSingle _ _ (.text _)
    by_cases task : op = .tasksList
    · subst op
      have range : 0 ≤ r.size ∧ r.size ≤ 1000 := by simpa [paging] using facts.page
      by_cases size : 0 < r.size
      · have integer : ExactTree (.integer r.size) := .number _ (by omega) (by omega)
        by_cases cursor : r.cursor = []
        · have page := exactSingle (literal "pageSize") _ integer
          refine ⟨_, ?_, ?_, exactPair (literal "scope") (literal "page") _ _ (by decide)
            scope page⟩ <;> simp [expected, key, size, cursor, j]
        · have page := exactPair (literal "pageSize") (literal "nextPageToken") _ _
            (by decide) integer (.text r.cursor)
          refine ⟨_, ?_, ?_, exactPair (literal "scope") (literal "page") _ _ (by decide)
            scope page⟩ <;> simp [expected, key, size, cursor, j]
      · by_cases cursor : r.cursor = []
        · refine ⟨_, ?_, ?_, exactSingle (literal "scope") _ scope⟩ <;>
            simp [expected, key, size, cursor, j]
        · have page := exactSingle (literal "nextPageToken") _ (.text r.cursor)
          refine ⟨_, ?_, ?_, exactPair (literal "scope") (literal "page") _ _ (by decide)
            scope page⟩ <;> simp [expected, key, size, cursor, j]
    · cases op <;> simp [listing] at listOp
      all_goals try exact False.elim (task rfl)
      all_goals
        refine ⟨_, ?_, ?_, exactSingle (literal "scope") _ scope⟩ <;> simp [expected, key, j]
  · cases op <;> simp [listing] at listOp
    case attachmentsDownload =>
      exact ⟨_, rfl, rfl, exactPair (literal "id") (literal "destination") _ _
        (by decide) (.text r.id) (.text r.destination)⟩
    all_goals exact ⟨_, rfl, rfl, exactSingle (literal "id") _ (.text r.id)⟩

structure TokenizerPosition where
  offset : Nat
  line : Nat
  lineOffset : Nat
  column : Nat

-- get_token_or_comment and scan_string derive line updates from input LF
-- bytes. This also covers scan_string's data[i-1] check after scan_escape.
def scanLines : Bytes → Nat → Nat → Nat → Nat × Nat
  | [], _, line, base => (line, base)
  | c :: rest, offset, line, base =>
    if c = 10 then scanLines rest (offset + 1) (line + 1) (offset + 1)
    else scanLines rest (offset + 1) line base

private theorem scanLinesWithoutLF (raw : Bytes) (noLF : (10 : UInt8) ∉ raw)
    (offset line base : Nat) : scanLines raw offset line base = (line, base) := by
  induction raw generalizing offset line base with
  | nil => rfl
  | cons c rest ih =>
    have head : c ≠ 10 := by
      intro eq
      exact noLF (List.mem_cons.mpr (Or.inl eq.symm))
    have tail : (10 : UInt8) ∉ rest := fun mem =>
      noLF (List.mem_cons.mpr (Or.inr mem))
    rw [scanLines, ite_eq_right head]
    exact ih tail _ _ _

private def moveTokenizer (pos : TokenizerPosition) (offset : Nat) : TokenizerPosition :=
  ⟨offset, pos.line, pos.lineOffset, offset - pos.lineOffset + 1⟩

private def tokenPosition (tok : Tok) (line base : Nat) : TokenizerPosition :=
  ⟨tok.start, line, base, tok.start - base + 1⟩

def tokenPositionAfter (tok : Tok) (line base : Nat) : TokenizerPosition :=
  let (line', base') := scanLines tok.raw tok.start line base
  moveTokenizer ⟨tok.start, line', base', tok.start - base + 1⟩ tok.stop

private theorem savedTokenizerStep (tok : Tok) (noLF : (10 : UInt8) ∉ tok.raw)
    (room : tok.stop ≤ 65536) :
    tokenPosition tok 1 0 = ⟨tok.start, 1, 0, tok.start + 1⟩ ∧
    tokenPositionAfter tok 1 0 = ⟨tok.stop, 1, 0, tok.stop + 1⟩ ∧
    ∀ i, tok.start ≤ i → i ≤ tok.stop →
      (moveTokenizer (tokenPosition tok 1 0) i).column = i + 1 ∧
      i + 1 ≤ 65537 ∧ i + 8 ≤ 65544 := by
  refine ⟨rfl, ?_, ?_⟩
  · simp [tokenPositionAfter, scanLinesWithoutLF tok.raw noLF, moveTokenizer]
  · intro i _ le
    exact ⟨rfl, by omega, by omega⟩

private theorem tokenChainNoLF {first last : C} {tokens : List Tok}
    (chain : TokenChain first last tokens) (noLF : (10 : UInt8) ∉ first.rest) :
    ∀ tok ∈ tokens, (10 : UInt8) ∉ tok.raw := by
  induction chain with
  | done => simp
  | step a raw z kind last tokens width lexed tail ih =>
    intro tok mem
    change (10 : UInt8) ∉ raw ++ z at noLF
    rcases List.mem_cons.mp mem with head | later
    · subst tok
      exact fun lf => noLF (List.mem_append.mpr (Or.inl lf))
    · exact ih (fun lf => noLF (List.mem_append.mpr (Or.inr lf))) tok later

-- unquote_size walks one byte for ASCII, a whole UTF-8 span for success,
-- and one byte plus two replacement bytes on a failed decode.
private inductive UnquoteSizeScan : Bytes → Nat → Prop where
  | done : UnquoteSizeScan [] 0
  | rune {c rest value k malformed} (head : decodeHead c rest = some (value, k))
      (tail : UnquoteSizeScan (rest.drop k) malformed) :
      UnquoteSizeScan (c :: rest) malformed
  | malformed {c rest count} (head : decodeHead c rest = none)
      (tail : UnquoteSizeScan rest count) : UnquoteSizeScan (c :: rest) (count + 1)

private theorem unquoteSizeCount {body : Bytes} {count : Nat}
    (scan : UnquoteSizeScan body count) : count ≤ body.length := by
  induction scan with
  | done => decide
  | @rune c rest value k malformed head tail ih =>
    simp only [List.length_drop] at ih
    simp only [List.length_cons]
    omega
  | malformed _ _ ih => simpa using Nat.succ_le_succ ih

private theorem canonicalUnquoteSize {body : Bytes} (valid : CanonicalUtf8 body) :
    UnquoteSizeScan body 0 := by
  induction valid with
  | empty => exact .done
  | next head _ ih => exact .rune ((headExact _ _).trans head) ih

def escapedAllocation (bodyLength malformed : Nat) : Nat :=
  bodyLength + 2 * 4 + 2 * malformed

private theorem escapedAllocationBound {body suffix : Bytes} {malformed : Nat}
    (scan : UnquoteSizeScan suffix malformed) (remaining : suffix.length ≤ body.length)
    (length : body.length ≤ 65536) :
    body.length ≤ escapedAllocation body.length malformed ∧
    escapedAllocation body.length malformed ≤ 196616 := by
  have count := unquoteSizeCount scan
  unfold escapedAllocation
  omega

-- Copy either writes one short escape, copies a raw span, or encodes a
-- unit/pair. Capacity is measured before the native copy or store.
private inductive BoundedUnquoteCopy (capacity : Nat) :
    Nat → Nat → Bytes → Bytes → Prop where
  | done (read written : Nat) (room : written ≤ capacity) :
      BoundedUnquoteCopy capacity read written [] []
  | step {read written : Nat} {body part suffix out : Bytes}
      (step : coreCopyStep body = some (part, suffix))
      (progress : suffix.length < body.length)
      (room : written + part.length ≤ capacity)
      (copyWhole : min (capacity - written) part.length = part.length)
      (endPreserved : read + (body.length - suffix.length) + suffix.length =
        read + body.length)
      (tail : BoundedUnquoteCopy capacity (read + (body.length - suffix.length))
        (written + part.length) suffix out) :
      BoundedUnquoteCopy capacity read written body (part ++ out)

private theorem boundedUnquoteStep {capacity read written : Nat} {body part suffix out : Bytes}
    (step : coreCopyStep body = some (part, suffix))
    (progress : suffix.length < body.length)
    (fits : written + (part ++ out).length ≤ capacity)
    (tail : BoundedUnquoteCopy capacity (read + (body.length - suffix.length))
      (written + part.length) suffix out) :
    BoundedUnquoteCopy capacity read written body (part ++ out) := by
  simp only [List.length_append] at fits
  exact .step step progress (by omega) (Nat.min_eq_right (by omega)) (by omega) tail

private theorem boundedUnquoteInterior {body out : Bytes} (form : QuotedInterior body out)
    (capacity read written : Nat) (room : written + out.length ≤ capacity) :
    BoundedUnquoteCopy capacity read written body out := by
  induction form generalizing read written with
  | empty => exact .done read written (by simpa using room)
  | @raw a span body out v head safe tail ih =>
    apply boundedUnquoteStep
      (coreRawStep head (safe a (List.mem_cons.mpr (Or.inl rfl))) body)
      (by simp only [List.length_cons, List.length_append]; omega) room
    apply ih
    simpa only [List.length_append, Nat.add_assoc] using room
  | @short e b body out code ascii notUnit notCR notSingle tail ih =>
    apply boundedUnquoteStep (coreShortStep code notUnit notSingle body)
      (by simp only [List.length_cons]; omega) room
    apply ih
    change written + 1 + out.length ≤ capacity
    simp only [List.length_cons] at room
    omega
  | @unit v body out fits scalar tail ih =>
    apply boundedUnquoteStep (coreHexStep v body fits scalar)
      (by simp only [List.length_append, hexUnitLength]; omega) room
    apply ih
    simpa only [List.length_append, Nat.add_assoc] using room
  | @pair hi lo body out upper lower tail ih =>
    apply boundedUnquoteStep (corePairStep hi lo body upper lower)
      (by simp only [List.length_append, hexUnitLength]; omega) room
    apply ih
    simpa only [List.length_append, Nat.add_assoc] using room

private theorem copyContiguousUnquoteRun (capacity written : Nat) (first second : Bytes)
    (room : written + (first ++ second).length ≤ capacity) :
    (first ++ second).take (capacity - written) = first ++ second ∧
    min (capacity - written) (first ++ second).length =
      min (capacity - written) first.length +
        min (capacity - (written + first.length)) second.length := by
  have all : (first ++ second).length ≤ capacity - written := by omega
  have widths : first.length + second.length ≤ capacity - written := by
    simpa only [List.length_append] using all
  refine ⟨copyWhole _ _ all, ?_⟩
  rw [Nat.min_eq_right all, Nat.min_eq_right (show first.length ≤ capacity - written by omega),
    Nat.min_eq_right (show second.length ≤ capacity - (written + first.length) by omega),
    List.length_append]

private def SavedUnquote (tok : Tok) : Prop :=
  ∃ body out copiedPrefix suffix copied,
    tok.raw = 34 :: (body ++ [34]) ∧
    clonePrefix body.length body = (copiedPrefix, suffix) ∧
    body = copiedPrefix ++ suffix ∧ out = copiedPrefix ++ copied ∧ coreRead tok.raw = some out ∧
    (if body.isEmpty then
      out = []
    else if suffix.isEmpty then
      body.length + 1 ≤ 65537 ∧ min (body.length + 1) body.length = body.length
    else
      UnquoteSizeScan suffix 0 ∧
      let capacity := escapedAllocation body.length 0
      capacity ≤ 196616 ∧ min capacity copiedPrefix.length = copiedPrefix.length ∧
      BoundedUnquoteCopy capacity copiedPrefix.length copiedPrefix.length suffix copied ∧
      out.length ≤ capacity ∧
      ∀ first second : Bytes, copiedPrefix = first ++ second →
        (first ++ second).take capacity = copiedPrefix)

private theorem savedUnquoteBounds (tok : Tok) (string : SavedStringToken tok)
    (width : tok.raw.length ≤ 65536) : SavedUnquote tok := by
  obtain ⟨body, out, raw, interior⟩ := string
  obtain ⟨p, z, w, clone, parts, suffix, output⟩ :=
    cloneInterior interior body.length (Nat.le_refl _)
  have bodyLength : body.length ≤ 65536 := by
    rw [raw] at width
    simp only [List.length_cons, List.length_append, List.length_nil] at width
    omega
  have decoded : coreRead tok.raw = some out := by rw [raw]; exact coreReadInterior interior
  refine ⟨body, out, p, z, w, raw, clone, parts, output, decoded, ?_⟩
  have outputFits := interiorWrittenBound interior
  by_cases empty : body.isEmpty = true
  · rw [ite_eq_left empty]
    have bodyEmpty : body = [] := by cases body <;> simp_all
    cases out with
    | nil => rfl
    | cons c rest =>
      rw [bodyEmpty] at outputFits
      simp at outputFits
  · rw [ite_eq_right empty]
    cases z with
    | nil =>
      change body.length + 1 ≤ 65537 ∧ min (body.length + 1) body.length = body.length
      exact ⟨by omega, Nat.min_eq_right (by omega)⟩
    | cons c z =>
      change UnquoteSizeScan (c :: z) 0 ∧
        escapedAllocation body.length 0 ≤ 196616 ∧
        min (escapedAllocation body.length 0) p.length = p.length ∧
        BoundedUnquoteCopy (escapedAllocation body.length 0) p.length p.length (c :: z) w ∧
        out.length ≤ escapedAllocation body.length 0 ∧
        ∀ first second : Bytes, p = first ++ second →
          (first ++ second).take (escapedAllocation body.length 0) = p
      have scan := canonicalUnquoteSize (quotedInteriorCanonical suffix)
      have sizes := congrArg List.length parts
      simp only [List.length_append] at sizes
      have cap := escapedAllocationBound scan (by omega : (c :: z).length ≤ body.length) bodyLength
      have capacityFloor := cap.1
      have written := congrArg List.length output
      simp only [List.length_append] at written
      refine ⟨scan, cap.2, Nat.min_eq_right (by omega),
        boundedUnquoteInterior suffix _ _ _ (by omega), by omega, ?_⟩
      intro first second split
      have prefixRoom : 0 + (first ++ second).length ≤ escapedAllocation body.length 0 := by
        rw [← split]
        omega
      simpa only [Nat.sub_zero, ← split] using
        (copyContiguousUnquoteRun _ 0 first second prefixRoom).1

private def SavedTransitionBounds (b : Bytes) (shape : WalkShape)
    (tokens : List Tok) : Prop :=
  ∃ trace : SavedTransitions shape, trace.tokens = tokens ∧
    let finish : Tok := ⟨.eof, [], b.length⟩
    let wire := trace.wire 0 0 ++ [⟨finish, shape.nodes, shape.nodes, 0, 0, 0, 0⟩]
    let core := trace.core 0 ++ [⟨finish, 0, 0, 0, 0⟩]
    wire.map WireTransition.token = tokens ++ [finish] ∧
    core.map CoreTransition.token = tokens ++ [finish] ∧
    (∀ row ∈ wire, row.bounded 6 2) ∧
    (∀ row ∈ core, row.bounded 2 ∧
      (row.entriesBefore < row.entriesAfter → row.entriesBefore + 1 = row.entriesAfter) ∧
      (∀ base stride capacity slot allocation : Nat,
        slot < capacity → base + capacity * stride ≤ allocation →
        allocation < 9223372036854775808 →
        base + slot * stride + stride ≤ allocation ∧
        base + slot * stride + stride < 9223372036854775808) ∧
      (row.entriesBefore < row.entriesAfter → SavedMapEntry row.entriesBefore)) ∧
    (∀ tok ∈ tokens ++ [finish],
      tokenPosition tok 1 0 = ⟨tok.start, 1, 0, tok.start + 1⟩ ∧
      tokenPositionAfter tok 1 0 = ⟨tok.stop, 1, 0, tok.stop + 1⟩ ∧
      ∀ i, tok.start ≤ i → i ≤ tok.stop →
        (moveTokenizer (tokenPosition tok 1 0) i).column = i + 1 ∧
        i + 1 ≤ 65537 ∧ i + 8 ≤ 65544) ∧
    (∀ tok ∈ tokens, tok.kind = .str → SavedUnquote tok)

private theorem savedTransitionBounds (b : Bytes) (shape : WalkShape)
    (trace : SavedTransitions shape) (noLF : (10 : UInt8) ∉ b) (limit : b.length ≤ 65536)
    (nodes : shape.nodes ≤ 6) (peak : shape.peak ≤ 2)
    (chain : TokenChain ⟨0, b⟩ ⟨b.length, []⟩ trace.tokens) :
    SavedTransitionBounds b shape trace.tokens := by
  obtain ⟨_, _, slices⟩ := tokenChainSource chain b [] rfl rfl
  refine ⟨trace, rfl, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · simp [wireTransitionTokens]
  · simp [coreTransitionTokens]
  · intro row mem
    rcases List.mem_append.mp mem with inside | finish
    · exact WireTransition.weaken (wireTransitionBounds trace 0 0 row inside) (by simpa using nodes)
        (by simpa using peak)
    · have eq := List.mem_singleton.mp finish
      subst row
      simp [WireTransition.bounded, nodes] <;> omega
  · intro row mem
    have count : row.bounded 2 := by
      rcases List.mem_append.mp mem with inside | finish
      · exact CoreTransition.weaken (coreTransitionBounds trace 0 row inside) (by simpa using peak)
      · have eq := List.mem_singleton.mp finish
        subst row
        change 0 ≤ (2 : Nat) ∧ 0 ≤ (2 : Nat) ∧
          0 ≤ (0 : Nat) ∧ 0 ≤ (0 : Nat) + 1 ∧ 0 ≤ (2 : Nat)
        decide
    refine ⟨count, ?_, ?_, ?_⟩
    · intro inserted
      have increment := count.2.2.2.1
      omega
    · intro base stride capacity slot allocation indexed storage machine
      exact (mapSlotExtent base stride capacity slot allocation indexed storage machine).2
    · intro inserted
      have bound := count.2.2.2.2
      exact savedMapEntry row.entriesBefore (by omega)
  · intro tok mem
    rcases List.mem_append.mp mem with inside | finish
    · obtain ⟨_, _, _, _, _, stop⟩ := slices tok inside
      exact savedTokenizerStep tok (tokenChainNoLF chain noLF tok inside) (by omega)
    · have eq := List.mem_singleton.mp finish
      subst tok
      exact savedTokenizerStep _ (by simp) (by simpa [Tok.stop] using limit)
  · intro tok mem str
    obtain ⟨_, _, _, _, _, stop⟩ := slices tok mem
    apply savedUnquoteBounds tok (transitionStringInterior trace tok mem str)
    unfold Tok.stop at stop
    omega

theorem savedObjectWalks {u : Inputs V} {v : View V}
    {s : Selection Options} {r : Request R} (t : Ranges)
    (saved : D (upstream u) v s r) (sound : SoundText u) :
    ∃ op i b shape, r.readerOp = some op ∧ ByteWitness (upstream u) r s.fields op i ∧
      buildVars u (scalar t) r = some b ∧ varImage (scalar t) r = some b ∧
      buildVars u (specifiedScalar t) r = some b ∧ varImage (specifiedScalar t) r = some b ∧
      0 < b.length ∧ b.length ≤ 65536 ∧
      let pieces := locateFrame t [] (savedFrame op r.tail)
      ((pieces.filterMap LocatedPiece.stringPlacement).map StringPlacement.original =
        usedStrings r) ∧
      pieces.filterMap (fun p => p.piece.name) = savedKeyOrder op r.tail ∧
      FrameOffsets t 0 pieces ∧ (∀ p ∈ pieces, LocatedRead t b p) ∧
      SavedPageNumber t op r.tail b ∧ CanonicalUtf8 b ∧ b.head? = some 123 ∧
      (10 : UInt8) ∉ b ∧
      (∃ tokens, TokenChain ⟨0, b⟩ ⟨b.length, []⟩ tokens ∧
        (tokens.map Tok.raw).flatten = b ∧ (∀ tok ∈ tokens, TokenSlice b tok ∧
          tok.start + 1 ≤ 65537 ∧ tok.stop + 1 ≤ 65537 ∧
          tok.start + 8 ≤ 65544 ∧ tok.stop + 8 ≤ 65544 ∧
          (∀ malformed : Nat, malformed ≤ tok.raw.length - 2 →
            (tok.raw.length - 2) + 8 + 2 * malformed ≤ 196616)) ∧
        SavedTransitionBounds b shape tokens) ∧
      let j := expected op r.tail
      WalkSpan b j shape ∧
      let finish : Tok := ⟨.eof, [], b.length⟩
      preflight 65536 b = .success (⟨shape.nodes, shape.peak, shape.events 0⟩, finish) ∧
      parseCore b = .success (j, ⟨0, shape.peak, shape.events 0⟩, finish) ∧
      wireObject 65536 b = .success j ∧
      (shape.nodes, shape.peak) = savedTotals op r.tail ∧
      measureTree 3 0 j = some (⟨shape.nodes, shape.peak, shape.events 0⟩, usedStrings r) ∧
      (shape.events 0).map EntryEvent.key = (savedKeyOrder op r.tail).map literal ∧
      ExactObject op r.tail j := by
  obtain ⟨op, i, b, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, names, offsets, reads, number, bytes, canonical, starts, _⟩ :=
    savedObjectPrefix t saved sound
  obtain ⟨_, _, _, valid, sink⟩ := savedGuard saved
  have facts := savedFacts operation valid sink
  obtain ⟨entries, shape, layout⟩ := savedLayouts t op saved sound facts
  have noLF : (10 : UInt8) ∉ b := by
    rw [bytes]
    exact savedFrameNoLF t op r.tail facts
  have run : WalkSpan b (.obj entries) shape := by
    rw [bytes]
    exact layout.span
  obtain ⟨trace, chain⟩ := run.partition 0 [] (Or.inl rfl)
  have gapless : TokenChain ⟨0, b⟩ ⟨b.length, []⟩ trace.tokens := by simpa using chain
  obtain ⟨joined, slices⟩ := wholeTokenPartition b bound trace.tokens gapless
  obtain ⟨wire, core, result⟩ := finishSavedSpan b entries shape run
    layout.headroom.1 layout.headroom.2 starts canonical bound
  refine ⟨op, i, b, shape, operation, doc, built, scalarImage, builtSpec, image, positive, bound,
    strings, names, offsets, reads, number, canonical, starts, noLF,
    ⟨trace.tokens, gapless, joined, slices,
      savedTransitionBounds b shape trace noLF bound layout.headroom.1 layout.headroom.2 gapless⟩,
    ?_, wire, ?_, ?_, layout.totals, ?_, layout.keys, expectedExact op r.tail facts⟩
  · rw [← layout.tree]
    exact run
  · rw [← layout.tree]
    exact core
  · rw [← layout.tree]
    exact result
  · rw [← layout.tree]
    exact layout.measure

def repeatedTransitionTrace :
    SavedTransitions (pairShape "scope" "page" (singleShape "projectId" atomShape)
      (pairShape "pageSize" "nextPageToken" atomShape atomShape)) :=
  let p (offset : Nat) : SavedTransitions atomShape :=
    .atom ⟨.str, [34, 80, 34], offset⟩ (fun _ =>
      ⟨[80], [80], rfl, .raw (span := []) (v := 80) rfl (by
        intro c mem
        rw [List.mem_singleton.mp mem]
        unfold RawStringByte
        decide) .empty⟩)
  let n : SavedTransitions atomShape :=
    .atom ⟨.integer, [49, 48, 48, 48], 46⟩ (by intro h; cases h)
  .pair "scope" "page" (by decide) (by decide) 0 26 71
    (.single "projectId" (by decide) 9 25 (p 22))
    (.pair "pageSize" "nextPageToken" (by decide) (by decide) 34 50 70 n (p 67))

private theorem repeatedWireTransitionControl :
    ((repeatedTransitionTrace.wire 0 0).filterMap fun row =>
      if row.nodesBefore < row.nodesAfter then
        some (row.token.start, row.nodesBefore, row.nodesAfter)
      else none) = [(0, 0, 1), (9, 1, 2), (22, 2, 3), (34, 3, 4), (46, 4, 5), (67, 5, 6)] ∧
    ((repeatedTransitionTrace.wire 0 0).filterMap fun row =>
      if row.keysBefore < row.keysAfter then
        some (row.token.start, row.depthAfter, row.keysAfter)
      else none) = [(1, 1, 1), (10, 2, 1), (27, 1, 2), (35, 2, 1), (51, 2, 2)] :=
  ⟨rfl, rfl⟩

private theorem repeatedCoreTransitionControl :
    ((repeatedTransitionTrace.core 0).filterMap fun row =>
      if row.entriesBefore < row.entriesAfter then
        some (row.token.start, row.entriesBefore, row.entriesAfter)
      else none) = [(25, 0, 1), (26, 0, 1), (50, 0, 1), (70, 1, 2), (71, 1, 2)] ∧
    ((repeatedTransitionTrace.core 0).filterMap fun row =>
      if row.depthAfter < row.depthBefore then
        some (row.token.start, row.depthBefore, row.depthAfter)
      else none) = [(25, 2, 1), (70, 2, 1), (71, 1, 0)] :=
  ⟨rfl, rfl⟩

private theorem tokenizerColumnControl :
    tokenPositionAfter ⟨.integer, [49, 48, 48, 48], 46⟩ 1 0 = ⟨50, 1, 0, 51⟩ :=
  rfl

private theorem escapedAllocationControl :
    escapedAllocation 6 0 = 14 ∧ escapedAllocation 6 1 = 16 :=
  ⟨rfl, rfl⟩

private theorem repeatedMapEntryControl :
    ((repeatedTransitionTrace.core 0).filterMap fun row =>
      if row.entriesBefore < row.entriesAfter then
        some (row.token.start, mapEntryGrows row.entriesBefore, mapEntryCapacity row.entriesBefore)
      else none) = [(25, true, 8), (26, true, 8), (50, true, 8), (70, false, 8), (71, false, 8)] :=
  rfl

#print axioms wireTransitionTokens
#print axioms coreTransitionTokens
#print axioms savedTokenizerStep
#print axioms boundedUnquoteInterior
#print axioms copyContiguousUnquoteRun
#print axioms savedUnquoteBounds
#print axioms repeatedMapEntryControl
#print axioms savedTransitionBounds
#print axioms savedObjectWalks

/-!
Coordinator negative-copy plan. Use the named equalities and their literal
right sides above. In a conjunctive witness, emit each selected equality on
its own and keep the original before its changed counterpart. Copy and
rename the modified definition and only the dependents on the path to
the observer. The two parser passes must never be mutated together.

* wireDuplicateControl and coreDuplicateControl: compare raw spellings in
  the tested pass, while still observing decoded bytes in its event and
  object output. Use nonAsciiDuplicateControl as a second collision.
  Keep distinctEscapedKeyControl and localKeyControl as clean comparisons.
* trailingCommaControl: allow the wire loop to close immediately after
  fetching the post-comma key. Independently omit coreClose's afterComma
  rejection. For missingColonControl, accept a comma in place of colon;
  for missingCommaControl, treat a string at that site as the next key
  in each loop. For missingCloseControl, accept EOF as the missing close
  without advancing into a new value.
* wireSourceGuardControls: independently change the byte-limit strictness
  at 10, skip the cap at 9, skip BOM refusal and skip the UTF-8 refusal.
  Judge the guard site even where the changed walk goes outside. Retain
  coreInitialBOMControl separately. jsonNulEndControl changes wire's
  offset test or core's zero-suffix test on the mixed NUL case.
  jsonSecondValueControl changes the end check in each wrapper separately.
  Keep jsonWhitespaceEndControl and objectAssertionControl clean, and
  isolate bypass of the object assertion on its scalar witness.
* wireSeededBudgetControls: move the node and depth thresholds by one,
  in both directions, independently. coreSeededBudgetControls moves the
  depth threshold by one in both directions. wireKeyWidthControls and
  wireKeyCountControls do the same for key width and local cardinality.
  Keep the insufficient-fuel observations and change the zero fuel arm
  to a false success in an additional isolated copy for each pass.
* repeatedTypedResult and fixtureTypedResult/tasksSize: change child node
  threading, charge a key as a node, leak the local key count, omit core's
  depth restoration, reverse insertion order, drop the second P or replace
  the integer tag with a string in separate copies. Use the appropriate
  pass's equality, with the same right side. repeatedTokenStops and
  sizeOnlyTokenStops expose an isolated delimiter swallow. Use six-to-five
  nodes as an independent wrong oracle on the clean repeated walk.
  Keep fixtureTypedResult/download and reversedDistinctKeyControl as
  independent typed and order comparisons.

In repeatedWireTransitionControl isolate charging a key as a node and
leaking the first child's key count into the second child. In
repeatedCoreTransitionControl independently move insertion to the key
row and suppress the close's depth restoration. In tokenizerColumnControl
omit the final column increment, and in escapedAllocationControl vary
both the fixed slack and the malformed-byte multiplier independently.

Use mapEntryPathControl to isolate the zero arm in mapEntryCapacityBefore
(0 → 2 ^ mapFirstLog2), the minimum growth exponent 3 → 4, and the grow
comparison ≤ → < at length zero.
Mutate mapLoadPercent 75 → 50 in the second equality independently.
Use mapCellABIControl to isolate key width 16 → 8, value width 48 → 64,
value stride using width in the one-per-cell branch, and hash width 8 → 4.
Use mapLayoutControl to isolate scratch key and scratch value counts 2 → 1
in each mapLayout step, rounding the actual scratch value base, skipping the
allocation round between scratch regions, mapRoundInput's mask 63 → 62,
mapLine 64 → 32 in the alignment equality, and removal of the + mapLine
guard term in mapWideCells. Keep repeatedMapEntryControl as the nested
comparison for fresh first reserves and second-entry reuse. Change each
expression on its own and retain the literal right sides.

Retain and recompose all 33 earlier controls, including consumed 3 for
1000. Include scanFraction and scanExponent in the renamed closure for a
digitsEnd mutation reaching either. Require successful clean equalities,
then only the intended failing equalities with mapped diagnostics, the
expected nonzero exit and a complete log. No control verdict is implied
by these source declarations.
-/

end WrikeVariables
