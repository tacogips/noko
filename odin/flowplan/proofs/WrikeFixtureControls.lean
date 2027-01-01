import WrikeReaders

namespace WrikeVariables

open WrikeDocument

def repeatedBytes : Bytes :=
  literal "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}"

def repeatedObject : J :=
  .obj [(literal "scope", .obj [(literal "projectId", .str (literal "P"))]),
    (literal "page", .obj [(literal "pageSize", .integer 1000),
      (literal "nextPageToken", .str (literal "P"))])]

-- The next boundary is the preceding suffix with its first raw chunk removed.
private theorem wrJDropAppend (raw tail : Bytes) :
    (raw ++ tail).drop raw.length = tail := by
  induction raw with
  | nil => rfl
  | cons _ _ ih => exact ih

private theorem wrJDropChunk (b raw tail : Bytes) (start stop : Nat)
    (previous : b.drop start = raw ++ tail) (offset : start + raw.length = stop) :
    b.drop stop = tail := by
  have dropped : (b.drop start).drop raw.length = tail := by
    rw [previous] <;> exact wrJDropAppend raw tail
  rw [List.drop_drop] at dropped
  first
  | simpa only [offset] using dropped
  | simpa only [Nat.add_comm raw.length start, offset] using dropped

private theorem wrJReadAt (a : Nat) (source suffix : Bytes) (look : Look)
    (cursor : source = suffix) (step : next ⟨a, suffix⟩ = .success look) :
    next ⟨a, source⟩ = .success look :=
  (congrArg (fun rest => next ⟨a, rest⟩) cursor).trans step

private theorem wrJStopTail (a : Nat) (source : Bytes) (tok : Tok) (suffix tail : Bytes)
    (step : next ⟨a, source⟩ = .success (tokenLook tok suffix))
    (same : suffix = tail) :
    next ⟨a, source⟩ = .success (tokenLook tok tail) :=
  step.trans (congrArg (fun rest => Step.success (tokenLook tok rest)) same)

private theorem wrJNextQuote (a : Nat) (raw tail : Bytes)
    (scan : scanQ ((34 :: raw) ++ tail) = some (34 :: raw, tail)) :
    next ⟨a, (34 :: raw) ++ tail⟩ = .success (tokenLook ⟨.str, 34 :: raw, a⟩ tail) := by
  change (match scanQ ((34 :: raw) ++ tail) with
    | some (token, rest) => Step.success (tokenLook ⟨.str, token, a⟩ rest)
    | none => Step.outside) = _
  rw [scan]

private theorem wrJLiteralWireKey (name : String) (mem : name ∈ literalKeyNames)
    (a : Nat) (tail : Bytes) (keys : List Bytes)
    (room : keys.length ≠ 128) (fresh : literal name ∉ keys) :
    wireKey (tokenLook ⟨.str, keyToken name, a⟩ (58 :: tail)) keys =
      .success (literal name) := by
  have bounds := literalKeyBounds name mem
  have reads := nextLiteralKey name mem a tail
  exact wireKeyAccepted a (keyToken name) (literal name) (58 :: tail) keys reads.2.1
    (Nat.le_trans bounds.2.1 (by decide)) room reads.2.2 bounds.2.2.2 fresh

private theorem wrJPageCommaEnd (tail : Bytes) : PageNumberEnd (44 :: tail) :=
  Or.inr ⟨44, tail, Or.inl rfl, rfl⟩

private theorem wrJNameScope :
    "scope" ∈ literalKeyNames := by decide

private theorem wrJNameProjectId :
    "projectId" ∈ literalKeyNames := by decide

private theorem wrJNamePage :
    "page" ∈ literalKeyNames := by decide

private theorem wrJNamePageSize :
    "pageSize" ∈ literalKeyNames := by decide

private theorem wrJNameNextPageToken :
    "nextPageToken" ∈ literalKeyNames := by decide

private theorem wrJNameId :
    "id" ∈ literalKeyNames := by decide

private theorem wrJNameDestination :
    "destination" ∈ literalKeyNames := by decide

private theorem wrJRepeatedRight0 :
    repeatedBytes.drop 0 =
      [123] ++ (literal "\"scope\"" ++ ([58] ++
      ([123] ++ (literal "\"projectId\"" ++ ([58] ++
      (literal "\"P\"" ++ ([125] ++ ([44] ++
      (literal "\"page\"" ++ ([58] ++ ([123] ++
      (literal "\"pageSize\"" ++ ([58] ++ ([49, 48, 48, 48] ++
      ([44] ++ (literal "\"nextPageToken\"" ++ ([58] ++
      (literal "\"P\"" ++ ([125] ++ ([125] ++ [])))))))))))))))))))) := by
  let flatScope (tail : Bytes) : Bytes :=
    [123, 34, 115, 99, 111, 112, 101, 34, 58, 123, 34, 112, 114, 111,
      106, 101, 99, 116, 73, 100, 34, 58, 34, 80, 34, 125, 44] ++ tail
  let flatPage (tail : Bytes) : Bytes :=
    [34, 112, 97, 103, 101, 34, 58, 123, 34, 112, 97, 103, 101, 83,
      105, 122, 101, 34, 58, 49, 48, 48, 48, 44] ++ tail
  let flatCursor (tail : Bytes) : Bytes :=
    [34, 110, 101, 120, 116, 80, 97, 103, 101, 84, 111, 107, 101,
      110, 34, 58, 34, 80, 34, 125, 125] ++ tail
  let scope (tail : Bytes) : Bytes :=
    [123] ++ (literal "\"scope\"" ++ ([58] ++ ([123] ++ (literal "\"projectId\"" ++
      ([58] ++ (literal "\"P\"" ++ ([125] ++ ([44] ++ tail))))))))
  let page (tail : Bytes) : Bytes :=
    literal "\"page\"" ++ ([58] ++ ([123] ++ (literal "\"pageSize\"" ++
      ([58] ++ ([49, 48, 48, 48] ++ ([44] ++ tail))))))
  let cursor (tail : Bytes) : Bytes :=
    literal "\"nextPageToken\"" ++ ([58] ++ (literal "\"P\"" ++ ([125] ++ ([125] ++ tail))))
  have source : repeatedBytes.drop 0 = flatScope (flatPage (flatCursor [])) := rfl
  have scopeBytes (tail : Bytes) : flatScope tail = scope tail := rfl
  have pageBytes (tail : Bytes) : flatPage tail = page tail := rfl
  have cursorBytes (tail : Bytes) : flatCursor tail = cursor tail := rfl
  have expanded : flatScope (flatPage (flatCursor [])) = scope (page (cursor [])) :=
    (scopeBytes (flatPage (flatCursor []))).trans
      (congrArg scope ((pageBytes (flatCursor [])).trans (congrArg page (cursorBytes []))))
  exact source.trans expanded

private theorem wrJRepeatedSuffix0 :
    repeatedBytes.drop 0 =
      [123] ++ (literal "\"scope\"") ++ [58] ++
        [123] ++ (literal "\"projectId\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [44] ++
        (literal "\"page\"") ++ [58] ++ [123] ++
        (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight0

private theorem wrJRepeatedRight1 :
    repeatedBytes.drop 1 =
      literal "\"scope\"" ++ ([58] ++ ([123] ++
      (literal "\"projectId\"" ++ ([58] ++ (literal "\"P\"" ++
      ([125] ++ ([44] ++ (literal "\"page\"" ++
      ([58] ++ ([123] ++ (literal "\"pageSize\"" ++
      ([58] ++ ([49, 48, 48, 48] ++ ([44] ++
      (literal "\"nextPageToken\"" ++ ([58] ++ (literal "\"P\"" ++
      ([125] ++ ([125] ++ []))))))))))))))))))) :=
  wrJDropChunk repeatedBytes [123] _ 0 1
    wrJRepeatedRight0 rfl

private theorem wrJRepeatedSuffix1 :
    repeatedBytes.drop 1 =
      (literal "\"scope\"") ++ [58] ++ [123] ++
        (literal "\"projectId\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [44] ++ (literal "\"page\"") ++
        [58] ++ [123] ++ (literal "\"pageSize\"") ++
        [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight1

private theorem wrJRepeatedRight8 :
    repeatedBytes.drop 8 =
      [58] ++ ([123] ++ (literal "\"projectId\"" ++
      ([58] ++ (literal "\"P\"" ++ ([125] ++
      ([44] ++ (literal "\"page\"" ++ ([58] ++
      ([123] ++ (literal "\"pageSize\"" ++ ([58] ++
      ([49, 48, 48, 48] ++ ([44] ++ (literal "\"nextPageToken\"" ++
      ([58] ++ (literal "\"P\"" ++ ([125] ++
      ([125] ++ [])))))))))))))))))) :=
  wrJDropChunk repeatedBytes (literal "\"scope\"") _ 1 8
    wrJRepeatedRight1 rfl

private theorem wrJRepeatedSuffix8 :
    repeatedBytes.drop 8 =
      [58] ++ [123] ++ (literal "\"projectId\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [44] ++ (literal "\"page\"") ++ [58] ++
        [123] ++ (literal "\"pageSize\"") ++ [58] ++
        [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight8

private theorem wrJRepeatedRight9 :
    repeatedBytes.drop 9 =
      [123] ++ (literal "\"projectId\"" ++ ([58] ++
      (literal "\"P\"" ++ ([125] ++ ([44] ++
      (literal "\"page\"" ++ ([58] ++ ([123] ++
      (literal "\"pageSize\"" ++ ([58] ++ ([49, 48, 48, 48] ++
      ([44] ++ (literal "\"nextPageToken\"" ++ ([58] ++
      (literal "\"P\"" ++ ([125] ++ ([125] ++ []))))))))))))))))) :=
  wrJDropChunk repeatedBytes [58] _ 8 9
    wrJRepeatedRight8 rfl

private theorem wrJRepeatedSuffix9 :
    repeatedBytes.drop 9 =
      [123] ++ (literal "\"projectId\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [44] ++
        (literal "\"page\"") ++ [58] ++ [123] ++
        (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight9

private theorem wrJRepeatedRight10 :
    repeatedBytes.drop 10 =
      literal "\"projectId\"" ++ ([58] ++ (literal "\"P\"" ++
      ([125] ++ ([44] ++ (literal "\"page\"" ++
      ([58] ++ ([123] ++ (literal "\"pageSize\"" ++
      ([58] ++ ([49, 48, 48, 48] ++ ([44] ++
      (literal "\"nextPageToken\"" ++ ([58] ++ (literal "\"P\"" ++
      ([125] ++ ([125] ++ [])))))))))))))))) :=
  wrJDropChunk repeatedBytes [123] _ 9 10
    wrJRepeatedRight9 rfl

private theorem wrJRepeatedSuffix10 :
    repeatedBytes.drop 10 =
      (literal "\"projectId\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [44] ++ (literal "\"page\"") ++
        [58] ++ [123] ++ (literal "\"pageSize\"") ++
        [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight10

private theorem wrJRepeatedRight21 :
    repeatedBytes.drop 21 =
      [58] ++ (literal "\"P\"" ++ ([125] ++
      ([44] ++ (literal "\"page\"" ++ ([58] ++
      ([123] ++ (literal "\"pageSize\"" ++ ([58] ++
      ([49, 48, 48, 48] ++ ([44] ++ (literal "\"nextPageToken\"" ++
      ([58] ++ (literal "\"P\"" ++ ([125] ++
      ([125] ++ []))))))))))))))) :=
  wrJDropChunk repeatedBytes (literal "\"projectId\"") _ 10 21
    wrJRepeatedRight10 rfl

private theorem wrJRepeatedSuffix21 :
    repeatedBytes.drop 21 =
      [58] ++ (literal "\"P\"") ++ [125] ++
        [44] ++ (literal "\"page\"") ++ [58] ++
        [123] ++ (literal "\"pageSize\"") ++ [58] ++
        [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight21

private theorem wrJRepeatedRight22 :
    repeatedBytes.drop 22 =
      literal "\"P\"" ++ ([125] ++ ([44] ++
      (literal "\"page\"" ++ ([58] ++ ([123] ++
      (literal "\"pageSize\"" ++ ([58] ++ ([49, 48, 48, 48] ++
      ([44] ++ (literal "\"nextPageToken\"" ++ ([58] ++
      (literal "\"P\"" ++ ([125] ++ ([125] ++ [])))))))))))))) :=
  wrJDropChunk repeatedBytes [58] _ 21 22
    wrJRepeatedRight21 rfl

private theorem wrJRepeatedSuffix22 :
    repeatedBytes.drop 22 =
      (literal "\"P\"") ++ [125] ++ [44] ++
        (literal "\"page\"") ++ [58] ++ [123] ++
        (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight22

private theorem wrJRepeatedRight25 :
    repeatedBytes.drop 25 =
      [125] ++ ([44] ++ (literal "\"page\"" ++
      ([58] ++ ([123] ++ (literal "\"pageSize\"" ++
      ([58] ++ ([49, 48, 48, 48] ++ ([44] ++
      (literal "\"nextPageToken\"" ++ ([58] ++ (literal "\"P\"" ++
      ([125] ++ ([125] ++ []))))))))))))) :=
  wrJDropChunk repeatedBytes (literal "\"P\"") _ 22 25
    wrJRepeatedRight22 rfl

private theorem wrJRepeatedSuffix25 :
    repeatedBytes.drop 25 =
      [125] ++ [44] ++ (literal "\"page\"") ++
        [58] ++ [123] ++ (literal "\"pageSize\"") ++
        [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight25

private theorem wrJRepeatedRight26 :
    repeatedBytes.drop 26 =
      [44] ++ (literal "\"page\"" ++ ([58] ++
      ([123] ++ (literal "\"pageSize\"" ++ ([58] ++
      ([49, 48, 48, 48] ++ ([44] ++ (literal "\"nextPageToken\"" ++
      ([58] ++ (literal "\"P\"" ++ ([125] ++
      ([125] ++ [])))))))))))) :=
  wrJDropChunk repeatedBytes [125] _ 25 26
    wrJRepeatedRight25 rfl

private theorem wrJRepeatedSuffix26 :
    repeatedBytes.drop 26 =
      [44] ++ (literal "\"page\"") ++ [58] ++
        [123] ++ (literal "\"pageSize\"") ++ [58] ++
        [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight26

private theorem wrJRepeatedRight27 :
    repeatedBytes.drop 27 =
      literal "\"page\"" ++ ([58] ++ ([123] ++
      (literal "\"pageSize\"" ++ ([58] ++ ([49, 48, 48, 48] ++
      ([44] ++ (literal "\"nextPageToken\"" ++ ([58] ++
      (literal "\"P\"" ++ ([125] ++ ([125] ++ []))))))))))) :=
  wrJDropChunk repeatedBytes [44] _ 26 27
    wrJRepeatedRight26 rfl

private theorem wrJRepeatedSuffix27 :
    repeatedBytes.drop 27 =
      (literal "\"page\"") ++ [58] ++ [123] ++
        (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight27

private theorem wrJRepeatedRight33 :
    repeatedBytes.drop 33 =
      [58] ++ ([123] ++ (literal "\"pageSize\"" ++
      ([58] ++ ([49, 48, 48, 48] ++ ([44] ++
      (literal "\"nextPageToken\"" ++ ([58] ++ (literal "\"P\"" ++
      ([125] ++ ([125] ++ [])))))))))) :=
  wrJDropChunk repeatedBytes (literal "\"page\"") _ 27 33
    wrJRepeatedRight27 rfl

private theorem wrJRepeatedSuffix33 :
    repeatedBytes.drop 33 =
      [58] ++ [123] ++ (literal "\"pageSize\"") ++
        [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight33

private theorem wrJRepeatedRight34 :
    repeatedBytes.drop 34 =
      [123] ++ (literal "\"pageSize\"" ++ ([58] ++
      ([49, 48, 48, 48] ++ ([44] ++ (literal "\"nextPageToken\"" ++
      ([58] ++ (literal "\"P\"" ++ ([125] ++
      ([125] ++ []))))))))) :=
  wrJDropChunk repeatedBytes [58] _ 33 34
    wrJRepeatedRight33 rfl

private theorem wrJRepeatedSuffix34 :
    repeatedBytes.drop 34 =
      [123] ++ (literal "\"pageSize\"") ++ [58] ++
        [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight34

private theorem wrJRepeatedRight35 :
    repeatedBytes.drop 35 =
      literal "\"pageSize\"" ++ ([58] ++ ([49, 48, 48, 48] ++
      ([44] ++ (literal "\"nextPageToken\"" ++ ([58] ++
      (literal "\"P\"" ++ ([125] ++ ([125] ++ [])))))))) :=
  wrJDropChunk repeatedBytes [123] _ 34 35
    wrJRepeatedRight34 rfl

private theorem wrJRepeatedSuffix35 :
    repeatedBytes.drop 35 =
      (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight35

private theorem wrJRepeatedRight45 :
    repeatedBytes.drop 45 =
      [58] ++ ([49, 48, 48, 48] ++ ([44] ++
      (literal "\"nextPageToken\"" ++ ([58] ++ (literal "\"P\"" ++
      ([125] ++ ([125] ++ []))))))) :=
  wrJDropChunk repeatedBytes (literal "\"pageSize\"") _ 35 45
    wrJRepeatedRight35 rfl

private theorem wrJRepeatedSuffix45 :
    repeatedBytes.drop 45 =
      [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight45

private theorem wrJRepeatedRight46 :
    repeatedBytes.drop 46 =
      [49, 48, 48, 48] ++ ([44] ++ (literal "\"nextPageToken\"" ++
      ([58] ++ (literal "\"P\"" ++ ([125] ++
      ([125] ++ [])))))) :=
  wrJDropChunk repeatedBytes [58] _ 45 46
    wrJRepeatedRight45 rfl

private theorem wrJRepeatedSuffix46 :
    repeatedBytes.drop 46 =
      [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight46

private theorem wrJRepeatedRight50 :
    repeatedBytes.drop 50 =
      [44] ++ (literal "\"nextPageToken\"" ++ ([58] ++
      (literal "\"P\"" ++ ([125] ++ ([125] ++ []))))) :=
  wrJDropChunk repeatedBytes [49, 48, 48, 48] _ 46 50
    wrJRepeatedRight46 rfl

private theorem wrJRepeatedSuffix50 :
    repeatedBytes.drop 50 =
      [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight50

private theorem wrJRepeatedRight51 :
    repeatedBytes.drop 51 =
      literal "\"nextPageToken\"" ++ ([58] ++ (literal "\"P\"" ++
      ([125] ++ ([125] ++ [])))) :=
  wrJDropChunk repeatedBytes [44] _ 50 51
    wrJRepeatedRight50 rfl

private theorem wrJRepeatedSuffix51 :
    repeatedBytes.drop 51 =
      (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight51

private theorem wrJRepeatedRight66 :
    repeatedBytes.drop 66 =
      [58] ++ (literal "\"P\"" ++ ([125] ++
      ([125] ++ []))) :=
  wrJDropChunk repeatedBytes (literal "\"nextPageToken\"") _ 51 66
    wrJRepeatedRight51 rfl

private theorem wrJRepeatedSuffix66 :
    repeatedBytes.drop 66 =
      [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight66

private theorem wrJRepeatedRight67 :
    repeatedBytes.drop 67 =
      literal "\"P\"" ++ ([125] ++ ([125] ++ [])) :=
  wrJDropChunk repeatedBytes [58] _ 66 67
    wrJRepeatedRight66 rfl

private theorem wrJRepeatedSuffix67 :
    repeatedBytes.drop 67 =
      (literal "\"P\"") ++ [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight67

private theorem wrJRepeatedRight70 :
    repeatedBytes.drop 70 =
      [125] ++ ([125] ++ []) :=
  wrJDropChunk repeatedBytes (literal "\"P\"") _ 67 70
    wrJRepeatedRight67 rfl

private theorem wrJRepeatedSuffix70 :
    repeatedBytes.drop 70 =
      [125] ++ [125] ++
        [] := by
  simpa only [List.append_assoc] using wrJRepeatedRight70

private theorem wrJRepeatedRight71 :
    repeatedBytes.drop 71 =
      [125] ++ [] :=
  wrJDropChunk repeatedBytes [125] _ 70 71
    wrJRepeatedRight70 rfl

private theorem wrJRepeatedSuffix71 :
    repeatedBytes.drop 71 =
      [125] ++
        [] :=
  wrJRepeatedRight71

private theorem wrJRepeatedRight72 :
    repeatedBytes.drop 72 =
      [] :=
  wrJDropChunk repeatedBytes [125] _ 71 72
    wrJRepeatedRight71 rfl

private theorem wrJRepeatedSuffix72 :
    repeatedBytes.drop 72 =
      [] :=
  wrJRepeatedRight72

private theorem wrJRepeatedDropJoin {b raw tail : Bytes} {a s : Nat}
    (before : b.drop a = raw ++ tail) (following : b.drop s = tail) :
    b.drop a = raw ++ b.drop s :=
  before.trans (congrArg (fun suffix : Bytes => raw ++ suffix) following.symm)

private theorem wrJRepeatedKeyStep {b raw : Bytes} {a colon first : Nat}
    (name : String) (mem : name ∈ literalKeyNames)
    (rawMatches : raw = keyToken name)
    (before : b.drop a = raw ++ b.drop colon)
    (colonTail : b.drop colon = 58 :: b.drop first) :
    next ⟨a, b.drop a⟩ = .success (tokenLook ⟨.str, raw, a⟩ (b.drop colon)) := by
  cases rawMatches
  have cursor : b.drop a = keyToken name ++ (58 :: b.drop first) :=
    before.trans (congrArg (fun suffix : Bytes => keyToken name ++ suffix) colonTail)
  have read := (nextLiteralKey name mem a (b.drop first)).1
  exact wrJReadAt a _ _ _ cursor
    (read.trans (congrArg
      (fun suffix : Bytes => Step.success (tokenLook ⟨.str, keyToken name, a⟩ suffix))
      colonTail.symm))

private theorem wrJRepeatedWireKey {raw suffix tail : Bytes} {a : Nat}
    (name : String) (mem : name ∈ literalKeyNames) (keys : List Bytes)
    (rawMatches : raw = keyToken name) (colonTail : suffix = 58 :: tail)
    (room : keys.length ≠ 128) (fresh : literal name ∉ keys) :
    wireKey (tokenLook ⟨.str, raw, a⟩ suffix) keys = .success (literal name) := by
  cases rawMatches
  cases colonTail
  exact wrJLiteralWireKey name mem a tail keys room fresh

private theorem wrJRepeatedReadAfter {tok : Tok} {z : Bytes} {err : Option TokenError}
    {s : Nat} {look : Look} (stopAt : tok.stop = s)
    (stepped : next (C.mk s z) = .success look) :
    next (tokenLook tok z err).after = .success look := by
  change next (C.mk tok.stop z) = .success look
  exact (congrArg (fun a : Nat => next (C.mk a z)) stopAt).trans stepped

private theorem wrJRepeatedKeyRaw1 :
    literal "\"scope\"" = keyToken "scope" := rfl

private theorem wrJRepeatedColonTail8 :
    repeatedBytes.drop 8 = 58 :: repeatedBytes.drop 9 :=
  wrJRepeatedDropJoin (raw := [58]) wrJRepeatedRight8 wrJRepeatedRight9

private theorem wrJRepeatedKeyRaw10 :
    literal "\"projectId\"" = keyToken "projectId" := rfl

private theorem wrJRepeatedColonTail21 :
    repeatedBytes.drop 21 = 58 :: repeatedBytes.drop 22 :=
  wrJRepeatedDropJoin (raw := [58]) wrJRepeatedRight21 wrJRepeatedRight22

private theorem wrJRepeatedKeyRaw27 :
    literal "\"page\"" = keyToken "page" := rfl

private theorem wrJRepeatedColonTail33 :
    repeatedBytes.drop 33 = 58 :: repeatedBytes.drop 34 :=
  wrJRepeatedDropJoin (raw := [58]) wrJRepeatedRight33 wrJRepeatedRight34

private theorem wrJRepeatedKeyRaw35 :
    literal "\"pageSize\"" = keyToken "pageSize" := rfl

private theorem wrJRepeatedColonTail45 :
    repeatedBytes.drop 45 = 58 :: repeatedBytes.drop 46 :=
  wrJRepeatedDropJoin (raw := [58]) wrJRepeatedRight45 wrJRepeatedRight46

private theorem wrJRepeatedKeyRaw51 :
    literal "\"nextPageToken\"" = keyToken "nextPageToken" := rfl

private theorem wrJRepeatedColonTail66 :
    repeatedBytes.drop 66 = 58 :: repeatedBytes.drop 67 :=
  wrJRepeatedDropJoin (raw := [58]) wrJRepeatedRight66 wrJRepeatedRight67

private theorem wrJRepeatedStep0 :
    next ⟨0, repeatedBytes.drop 0⟩ =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1)) := by
  have cursor : repeatedBytes.drop 0 = [123] ++ (repeatedBytes.drop 1) :=
    wrJRepeatedDropJoin (raw := [123]) wrJRepeatedRight0 wrJRepeatedRight1
  exact wrJReadAt 0 _ _ _ cursor
    ((nextBracesAndSeparators 0 (repeatedBytes.drop 1)).1)

private theorem wrJRepeatedStep1 :
    next ⟨1, repeatedBytes.drop 1⟩ =
      .success (tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (repeatedBytes.drop 8)) :=
  wrJRepeatedKeyStep "scope" wrJNameScope wrJRepeatedKeyRaw1
    (wrJRepeatedDropJoin (raw := (literal "\"scope\"")) wrJRepeatedRight1 wrJRepeatedRight8)
    wrJRepeatedColonTail8

private theorem wrJRepeatedStep8 :
    next ⟨8, repeatedBytes.drop 8⟩ =
      .success (tokenLook ⟨.colon, [58], 8⟩ (repeatedBytes.drop 9)) := by
  have cursor : repeatedBytes.drop 8 = [58] ++ (repeatedBytes.drop 9) :=
    wrJRepeatedColonTail8
  exact wrJReadAt 8 _ _ _ cursor
    ((nextBracesAndSeparators 8 (repeatedBytes.drop 9)).2.2.1)

private theorem wrJRepeatedStep9 :
    next ⟨9, repeatedBytes.drop 9⟩ =
      .success (tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)) := by
  have cursor : repeatedBytes.drop 9 = [123] ++ (repeatedBytes.drop 10) :=
    wrJRepeatedDropJoin (raw := [123]) wrJRepeatedRight9 wrJRepeatedRight10
  exact wrJReadAt 9 _ _ _ cursor
    ((nextBracesAndSeparators 9 (repeatedBytes.drop 10)).1)

private theorem wrJRepeatedStep10 :
    next ⟨10, repeatedBytes.drop 10⟩ =
      .success (tokenLook ⟨.str, (literal "\"projectId\""), 10⟩ (repeatedBytes.drop 21)) :=
  wrJRepeatedKeyStep "projectId" wrJNameProjectId wrJRepeatedKeyRaw10
    (wrJRepeatedDropJoin (raw := (literal "\"projectId\"")) wrJRepeatedRight10 wrJRepeatedRight21)
    wrJRepeatedColonTail21

private theorem wrJRepeatedStep21 :
    next ⟨21, repeatedBytes.drop 21⟩ =
      .success (tokenLook ⟨.colon, [58], 21⟩ (repeatedBytes.drop 22)) := by
  have cursor : repeatedBytes.drop 21 = [58] ++ (repeatedBytes.drop 22) :=
    wrJRepeatedColonTail21
  exact wrJReadAt 21 _ _ _ cursor
    ((nextBracesAndSeparators 21 (repeatedBytes.drop 22)).2.2.1)

private theorem wrJRepeatedScan22 :
    scanQ ((literal "\"P\"") ++ repeatedBytes.drop 25) =
      some ((literal "\"P\""), repeatedBytes.drop 25) := rfl

private theorem wrJRepeatedWell22 :
    wireString (literal "\"P\"") = true := rfl

private theorem wrJRepeatedRead22 :
    coreRead (literal "\"P\"") = some (literal "P") := rfl

private theorem wrJRepeatedStep22 :
    next ⟨22, repeatedBytes.drop 22⟩ =
      .success (tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)) := by
  have cursor : repeatedBytes.drop 22 = (literal "\"P\"") ++ (repeatedBytes.drop 25) :=
    wrJRepeatedDropJoin (raw := (literal "\"P\"")) wrJRepeatedRight22 wrJRepeatedRight25
  exact wrJReadAt 22 _ _ _ cursor
    (wrJNextQuote 22 ((literal "\"P\"").drop 1) (repeatedBytes.drop 25) wrJRepeatedScan22)

private theorem wrJRepeatedStep25 :
    next ⟨25, repeatedBytes.drop 25⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)) := by
  have cursor : repeatedBytes.drop 25 = [125] ++ (repeatedBytes.drop 26) :=
    wrJRepeatedDropJoin (raw := [125]) wrJRepeatedRight25 wrJRepeatedRight26
  exact wrJReadAt 25 _ _ _ cursor
    ((nextBracesAndSeparators 25 (repeatedBytes.drop 26)).2.1)

private theorem wrJRepeatedStep26 :
    next ⟨26, repeatedBytes.drop 26⟩ =
      .success (tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)) := by
  have cursor : repeatedBytes.drop 26 = [44] ++ (repeatedBytes.drop 27) :=
    wrJRepeatedDropJoin (raw := [44]) wrJRepeatedRight26 wrJRepeatedRight27
  exact wrJReadAt 26 _ _ _ cursor
    ((nextBracesAndSeparators 26 (repeatedBytes.drop 27)).2.2.2)

private theorem wrJRepeatedStep27 :
    next ⟨27, repeatedBytes.drop 27⟩ =
      .success (tokenLook ⟨.str, (literal "\"page\""), 27⟩ (repeatedBytes.drop 33)) :=
  wrJRepeatedKeyStep "page" wrJNamePage wrJRepeatedKeyRaw27
    (wrJRepeatedDropJoin (raw := (literal "\"page\"")) wrJRepeatedRight27 wrJRepeatedRight33)
    wrJRepeatedColonTail33

private theorem wrJRepeatedStep33 :
    next ⟨33, repeatedBytes.drop 33⟩ =
      .success (tokenLook ⟨.colon, [58], 33⟩ (repeatedBytes.drop 34)) := by
  have cursor : repeatedBytes.drop 33 = [58] ++ (repeatedBytes.drop 34) :=
    wrJRepeatedColonTail33
  exact wrJReadAt 33 _ _ _ cursor
    ((nextBracesAndSeparators 33 (repeatedBytes.drop 34)).2.2.1)

private theorem wrJRepeatedStep34 :
    next ⟨34, repeatedBytes.drop 34⟩ =
      .success (tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)) := by
  have cursor : repeatedBytes.drop 34 = [123] ++ (repeatedBytes.drop 35) :=
    wrJRepeatedDropJoin (raw := [123]) wrJRepeatedRight34 wrJRepeatedRight35
  exact wrJReadAt 34 _ _ _ cursor
    ((nextBracesAndSeparators 34 (repeatedBytes.drop 35)).1)

private theorem wrJRepeatedStep35 :
    next ⟨35, repeatedBytes.drop 35⟩ =
      .success (tokenLook ⟨.str, (literal "\"pageSize\""), 35⟩ (repeatedBytes.drop 45)) :=
  wrJRepeatedKeyStep "pageSize" wrJNamePageSize wrJRepeatedKeyRaw35
    (wrJRepeatedDropJoin (raw := (literal "\"pageSize\"")) wrJRepeatedRight35 wrJRepeatedRight45)
    wrJRepeatedColonTail45

private theorem wrJRepeatedStep45 :
    next ⟨45, repeatedBytes.drop 45⟩ =
      .success (tokenLook ⟨.colon, [58], 45⟩ (repeatedBytes.drop 46)) := by
  have cursor : repeatedBytes.drop 45 = [58] ++ (repeatedBytes.drop 46) :=
    wrJRepeatedColonTail45
  exact wrJReadAt 45 _ _ _ cursor
    ((nextBracesAndSeparators 45 (repeatedBytes.drop 46)).2.2.1)

private theorem wrJRepeatedNumberEnd46 :
    PageNumberEnd (repeatedBytes.drop 50) :=
  (congrArg PageNumberEnd (wrJRepeatedDropJoin (raw := [44]) wrJRepeatedRight50 wrJRepeatedRight51)).mpr
    (wrJPageCommaEnd (repeatedBytes.drop 51))

private theorem wrJRepeatedStep46 :
    next ⟨46, repeatedBytes.drop 46⟩ =
      .success (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)) := by
  have cursor : repeatedBytes.drop 46 = [49, 48, 48, 48] ++ (repeatedBytes.drop 50) :=
    wrJRepeatedDropJoin (raw := [49, 48, 48, 48]) wrJRepeatedRight46 wrJRepeatedRight50
  exact wrJReadAt 46 _ _ _ cursor
    ((nextPageDecimal 1000 (by decide) (by decide) 46
      (repeatedBytes.drop 50) wrJRepeatedNumberEnd46).1)

private theorem wrJRepeatedStep50 :
    next ⟨50, repeatedBytes.drop 50⟩ =
      .success (tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)) := by
  have cursor : repeatedBytes.drop 50 = [44] ++ (repeatedBytes.drop 51) :=
    wrJRepeatedDropJoin (raw := [44]) wrJRepeatedRight50 wrJRepeatedRight51
  exact wrJReadAt 50 _ _ _ cursor
    ((nextBracesAndSeparators 50 (repeatedBytes.drop 51)).2.2.2)

private theorem wrJRepeatedStep51 :
    next ⟨51, repeatedBytes.drop 51⟩ =
      .success (tokenLook ⟨.str, (literal "\"nextPageToken\""), 51⟩ (repeatedBytes.drop 66)) :=
  wrJRepeatedKeyStep "nextPageToken" wrJNameNextPageToken wrJRepeatedKeyRaw51
    (wrJRepeatedDropJoin (raw := (literal "\"nextPageToken\"")) wrJRepeatedRight51 wrJRepeatedRight66)
    wrJRepeatedColonTail66

private theorem wrJRepeatedStep66 :
    next ⟨66, repeatedBytes.drop 66⟩ =
      .success (tokenLook ⟨.colon, [58], 66⟩ (repeatedBytes.drop 67)) := by
  have cursor : repeatedBytes.drop 66 = [58] ++ (repeatedBytes.drop 67) :=
    wrJRepeatedColonTail66
  exact wrJReadAt 66 _ _ _ cursor
    ((nextBracesAndSeparators 66 (repeatedBytes.drop 67)).2.2.1)

private theorem wrJRepeatedScan67 :
    scanQ ((literal "\"P\"") ++ repeatedBytes.drop 70) =
      some ((literal "\"P\""), repeatedBytes.drop 70) := rfl

private theorem wrJRepeatedStep67 :
    next ⟨67, repeatedBytes.drop 67⟩ =
      .success (tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)) := by
  have cursor : repeatedBytes.drop 67 = (literal "\"P\"") ++ (repeatedBytes.drop 70) :=
    wrJRepeatedDropJoin (raw := (literal "\"P\"")) wrJRepeatedRight67 wrJRepeatedRight70
  exact wrJReadAt 67 _ _ _ cursor
    (wrJNextQuote 67 ((literal "\"P\"").drop 1) (repeatedBytes.drop 70) wrJRepeatedScan67)

private theorem wrJRepeatedStep70 :
    next ⟨70, repeatedBytes.drop 70⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)) := by
  have cursor : repeatedBytes.drop 70 = [125] ++ (repeatedBytes.drop 71) :=
    wrJRepeatedDropJoin (raw := [125]) wrJRepeatedRight70 wrJRepeatedRight71
  exact wrJReadAt 70 _ _ _ cursor
    ((nextBracesAndSeparators 70 (repeatedBytes.drop 71)).2.1)

private theorem wrJRepeatedStep71 :
    next ⟨71, repeatedBytes.drop 71⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 71⟩ []) :=
  wrJReadAt 71 _ _ _ wrJRepeatedRight71 (nextBracesAndSeparators 71 []).2.1

private theorem wrJRepeatedStep72 :
    next ⟨72, repeatedBytes.drop 72⟩ =
      .success (tokenLook ⟨.eof, [], 72⟩ [] (some .eof)) := by
  exact wrJReadAt 72 _ _ _ wrJRepeatedSuffix72
    ((nextEnd 72 []).1)

private theorem wrJRepeatedAtom22At (q : Nat) :
    wireValue (q + 1) 2 2 (tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)) =
      .success (⟨3, 2, []⟩, ⟨25, (repeatedBytes.drop 25)⟩) ∧
    coreValue (q + 1) 2 (tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)) =
      .success (J.str (literal "P"), ⟨2, 2, []⟩, tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)) := by
  exact stringPasses q 2 2 22 (literal "\"P\"")
    (literal "P") (repeatedBytes.drop 25) (tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26))
    (by decide) wrJRepeatedWell22 wrJRepeatedRead22 wrJRepeatedStep25

private theorem wrJRepeatedAtom22 :
    wireValue 69 2 2 (tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)) =
      .success (⟨3, 2, []⟩, ⟨25, (repeatedBytes.drop 25)⟩) ∧
    coreValue 69 2 (tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)) =
      .success (J.str (literal "P"), ⟨2, 2, []⟩, tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)) :=
  wrJRepeatedAtom22At 68

private theorem wrJRepeatedWire9At (q : Nat) :
    wireValue (q + 3) 1 1 (tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)) =
      .success (⟨3, 2, [namedEvent 2 "projectId" 1]⟩, ⟨26, (repeatedBytes.drop 26)⟩) := by
  let at10 : Look := tokenLook ⟨.str, (literal "\"projectId\""), 10⟩ (repeatedBytes.drop 21)
  let at21 : Look := tokenLook ⟨.colon, [58], 21⟩ (repeatedBytes.drop 22)
  let at22 : Look := tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)
  let at25 : Look := tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)
  have after10 : next at10.after = .success at21 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"projectId\""), 10⟩)
      (err := none) (s := 21) rfl wrJRepeatedStep21
  have after21 : next at21.after = .success at22 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 21⟩)
      (err := none) (s := 22) rfl wrJRepeatedStep22
  have key10 : wireKey at10 [] = .success (literal "projectId") :=
    wrJRepeatedWireKey "projectId" wrJNameProjectId []
      wrJRepeatedKeyRaw10 wrJRepeatedColonTail21 (by decide) (by decide)
  have members10 := wireLastMember (q + 1) 2 2 []
    at10 at21 at22 at25 (literal "projectId") ⟨3, 2, []⟩ ⟨25, (repeatedBytes.drop 25)⟩
    key10 after10 rfl after21 (wrJRepeatedAtom22At q).1 wrJRepeatedStep25 rfl
  exact wireNonemptyObject (q + 2) 1 1 9 (repeatedBytes.drop 10) at10
    ⟨3, 2, [namedEvent 2 "projectId" 1]⟩ ⟨26, (repeatedBytes.drop 26)⟩ (by decide) (by decide) wrJRepeatedStep10
    (show K.str ≠ K.closeBrace by decide) members10

private theorem wrJRepeatedWire9 :
    wireValue 71 1 1 (tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)) =
      .success (⟨3, 2, [namedEvent 2 "projectId" 1]⟩, ⟨26, (repeatedBytes.drop 26)⟩) :=
  wrJRepeatedWire9At 68

private theorem wrJRepeatedCore9At (q : Nat) :
    coreValue (q + 3) 1 (tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)) =
      .success (J.obj [(literal "projectId", J.str (literal "P"))], ⟨1, 2, [namedEvent 2 "projectId" 1]⟩,
        tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)) := by
  let at10 : Look := tokenLook ⟨.str, (literal "\"projectId\""), 10⟩ (repeatedBytes.drop 21)
  let at21 : Look := tokenLook ⟨.colon, [58], 21⟩ (repeatedBytes.drop 22)
  let at22 : Look := tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)
  let at25 : Look := tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)
  let at26 : Look := tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)
  have after10 : next at10.after = .success at21 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"projectId\""), 10⟩)
      (err := none) (s := 21) rfl wrJRepeatedStep21
  have after21 : next at21.after = .success at22 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 21⟩)
      (err := none) (s := 22) rfl wrJRepeatedStep22
  have after25 : next at25.after = .success at26 :=
    wrJRepeatedReadAfter (tok := ⟨.closeBrace, [125], 25⟩)
      (err := none) (s := 26) rfl wrJRepeatedStep26
  have key10 : coreRead at10.token.raw = some (literal "projectId") :=
    (congrArg coreRead wrJRepeatedKeyRaw10).trans
      (nextLiteralKey "projectId" wrJNameProjectId 10 (repeatedBytes.drop 22)).2.2
  have members10 := coreLastMember (q + 1) 2 [] false
    at10 at21 at22 at25 (literal "projectId") (J.str (literal "P")) ⟨2, 2, []⟩
    rfl key10 after10 rfl after21 (wrJRepeatedAtom22At q).2 rfl (by decide)
  exact coreObject (q + 2) 1 9 (repeatedBytes.drop 10) at10 at25 at26
    [(literal "projectId", J.str (literal "P"))] 2 [namedEvent 2 "projectId" 1]
    (by decide) wrJRepeatedStep10 members10 rfl after25

private theorem wrJRepeatedCore9 :
    coreValue 71 1 (tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)) =
      .success (J.obj [(literal "projectId", J.str (literal "P"))], ⟨1, 2, [namedEvent 2 "projectId" 1]⟩,
        tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)) :=
  wrJRepeatedCore9At 68

private theorem wrJRepeatedAtom46At (q : Nat) :
    wireValue (q + 1) 2 4 (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)) =
      .success (⟨5, 2, []⟩, ⟨50, (repeatedBytes.drop 50)⟩) ∧
    coreValue (q + 1) 2 (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)) =
      .success (J.integer 1000, ⟨2, 2, []⟩, tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)) := by
  have reads := nextPageDecimal 1000 (by decide) (by decide) 46 (repeatedBytes.drop 50)
    wrJRepeatedNumberEnd46
  exact integerPasses q 2 4 46 [49, 48, 48, 48] (repeatedBytes.drop 50) 1000 (tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51))
    (by decide) reads.2.1 reads.2.2 wrJRepeatedStep50

private theorem wrJRepeatedAtom46 :
    wireValue 68 2 4 (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)) =
      .success (⟨5, 2, []⟩, ⟨50, (repeatedBytes.drop 50)⟩) ∧
    coreValue 68 2 (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)) =
      .success (J.integer 1000, ⟨2, 2, []⟩, tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)) :=
  wrJRepeatedAtom46At 67

private theorem wrJRepeatedAtom67At (q : Nat) :
    wireValue (q + 1) 2 5 (tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)) =
      .success (⟨6, 2, []⟩, ⟨70, (repeatedBytes.drop 70)⟩) ∧
    coreValue (q + 1) 2 (tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)) =
      .success (J.str (literal "P"), ⟨2, 2, []⟩, tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)) := by
  exact stringPasses q 2 5 67 (literal "\"P\"")
    (literal "P") (repeatedBytes.drop 70) (tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71))
    (by decide) wrJRepeatedWell22 wrJRepeatedRead22 wrJRepeatedStep70

private theorem wrJRepeatedAtom67 :
    wireValue 67 2 5 (tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)) =
      .success (⟨6, 2, []⟩, ⟨70, (repeatedBytes.drop 70)⟩) ∧
    coreValue 67 2 (tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)) =
      .success (J.str (literal "P"), ⟨2, 2, []⟩, tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)) :=
  wrJRepeatedAtom67At 66

private theorem wrJRepeatedWire34At (q : Nat) :
    wireValue (q + 4) 1 3 (tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)) =
      .success (⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨71, (repeatedBytes.drop 71)⟩) := by
  let at35 : Look := tokenLook ⟨.str, (literal "\"pageSize\""), 35⟩ (repeatedBytes.drop 45)
  let at45 : Look := tokenLook ⟨.colon, [58], 45⟩ (repeatedBytes.drop 46)
  let at46 : Look := tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)
  let at50 : Look := tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)
  let at51 : Look := tokenLook ⟨.str, (literal "\"nextPageToken\""), 51⟩ (repeatedBytes.drop 66)
  let at66 : Look := tokenLook ⟨.colon, [58], 66⟩ (repeatedBytes.drop 67)
  let at67 : Look := tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)
  let at70 : Look := tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)
  have after35 : next at35.after = .success at45 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"pageSize\""), 35⟩)
      (err := none) (s := 45) rfl wrJRepeatedStep45
  have after45 : next at45.after = .success at46 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 45⟩)
      (err := none) (s := 46) rfl wrJRepeatedStep46
  have after50 : next at50.after = .success at51 :=
    wrJRepeatedReadAfter (tok := ⟨.comma, [44], 50⟩)
      (err := none) (s := 51) rfl wrJRepeatedStep51
  have after51 : next at51.after = .success at66 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"nextPageToken\""), 51⟩)
      (err := none) (s := 66) rfl wrJRepeatedStep66
  have after66 : next at66.after = .success at67 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 66⟩)
      (err := none) (s := 67) rfl wrJRepeatedStep67
  have key51 : wireKey at51 [literal "pageSize"] = .success (literal "nextPageToken") :=
    wrJRepeatedWireKey "nextPageToken" wrJNameNextPageToken [literal "pageSize"]
      wrJRepeatedKeyRaw51 wrJRepeatedColonTail66 (by decide) (by decide)
  have members51 := wireLastMember (q + 1) 2 5 [literal "pageSize"]
    at51 at66 at67 at70 (literal "nextPageToken") ⟨6, 2, []⟩ ⟨70, (repeatedBytes.drop 70)⟩
    key51 after51 rfl after66 (wrJRepeatedAtom67At q).1 wrJRepeatedStep70 rfl
  have key35 : wireKey at35 [] = .success (literal "pageSize") :=
    wrJRepeatedWireKey "pageSize" wrJNamePageSize []
      wrJRepeatedKeyRaw35 wrJRepeatedColonTail45 (by decide) (by decide)
  have members35 := wireMoreMembers (q + 2) 2 4 []
    at35 at45 at46 at50 at51 (literal "pageSize") ⟨5, 2, []⟩
    ⟨6, 2, [namedEvent 2 "nextPageToken" 2]⟩ ⟨50, (repeatedBytes.drop 50)⟩ ⟨71, (repeatedBytes.drop 71)⟩
    key35 after35 rfl after45 (wrJRepeatedAtom46At (q + 1)).1
    wrJRepeatedStep50 rfl after50 members51
  exact wireNonemptyObject (q + 3) 1 3 34 (repeatedBytes.drop 35) at35
    ⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨71, (repeatedBytes.drop 71)⟩ (by decide) (by decide) wrJRepeatedStep35
    (show K.str ≠ K.closeBrace by decide) members35

private theorem wrJRepeatedWire34 :
    wireValue 70 1 3 (tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)) =
      .success (⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨71, (repeatedBytes.drop 71)⟩) :=
  wrJRepeatedWire34At 66

private theorem wrJRepeatedCore34At (q : Nat) :
    coreValue (q + 4) 1 (tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)) =
      .success (J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))], ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩,
        tokenLook ⟨.closeBrace, [125], 71⟩ []) := by
  let at35 : Look := tokenLook ⟨.str, (literal "\"pageSize\""), 35⟩ (repeatedBytes.drop 45)
  let at45 : Look := tokenLook ⟨.colon, [58], 45⟩ (repeatedBytes.drop 46)
  let at46 : Look := tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)
  let at50 : Look := tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)
  let at51 : Look := tokenLook ⟨.str, (literal "\"nextPageToken\""), 51⟩ (repeatedBytes.drop 66)
  let at66 : Look := tokenLook ⟨.colon, [58], 66⟩ (repeatedBytes.drop 67)
  let at67 : Look := tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)
  let at70 : Look := tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)
  let at71 : Look := tokenLook ⟨.closeBrace, [125], 71⟩ []
  have after35 : next at35.after = .success at45 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"pageSize\""), 35⟩)
      (err := none) (s := 45) rfl wrJRepeatedStep45
  have after45 : next at45.after = .success at46 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 45⟩)
      (err := none) (s := 46) rfl wrJRepeatedStep46
  have after50 : next at50.after = .success at51 :=
    wrJRepeatedReadAfter (tok := ⟨.comma, [44], 50⟩)
      (err := none) (s := 51) rfl wrJRepeatedStep51
  have after51 : next at51.after = .success at66 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"nextPageToken\""), 51⟩)
      (err := none) (s := 66) rfl wrJRepeatedStep66
  have after66 : next at66.after = .success at67 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 66⟩)
      (err := none) (s := 67) rfl wrJRepeatedStep67
  have after70 : next at70.after = .success at71 :=
    wrJRepeatedReadAfter (tok := ⟨.closeBrace, [125], 70⟩)
      (err := none) (s := 71) rfl wrJRepeatedStep71
  have key51 : coreRead at51.token.raw = some (literal "nextPageToken") :=
    (congrArg coreRead wrJRepeatedKeyRaw51).trans
      (nextLiteralKey "nextPageToken" wrJNameNextPageToken 51 (repeatedBytes.drop 67)).2.2
  have key35 : coreRead at35.token.raw = some (literal "pageSize") :=
    (congrArg coreRead wrJRepeatedKeyRaw35).trans
      (nextLiteralKey "pageSize" wrJNamePageSize 35 (repeatedBytes.drop 46)).2.2
  have members51 := coreLastMember (q + 1) 2 [(literal "pageSize", J.integer 1000)] true
    at51 at66 at67 at70 (literal "nextPageToken") (J.str (literal "P")) ⟨2, 2, []⟩
    rfl key51 after51 rfl after66 (wrJRepeatedAtom67At q).2 rfl (by decide)
  have members35 := coreMoreMembers (q + 2) 2 [] [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))] false false
    at35 at45 at46 at50 at51 at70 (literal "pageSize") (J.integer 1000)
    ⟨2, 2, []⟩ 2 [namedEvent 2 "nextPageToken" 2]
    rfl key35 after35 rfl after45 (wrJRepeatedAtom46At (q + 1)).2
    rfl (by decide) after50 members51
  exact coreObject (q + 3) 1 34 (repeatedBytes.drop 35) at35 at70 at71
    [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))] 2 [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    (by decide) wrJRepeatedStep35 members35 rfl after70

private theorem wrJRepeatedCore34 :
    coreValue 70 1 (tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)) =
      .success (J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))], ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩,
        tokenLook ⟨.closeBrace, [125], 71⟩ []) :=
  wrJRepeatedCore34At 66

private theorem wrJRepeatedWire0At (q : Nat) :
    wireValue (q + 7) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1)) =
      .success (⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨72, []⟩) := by
  let at1 : Look := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (repeatedBytes.drop 8)
  let at8 : Look := tokenLook ⟨.colon, [58], 8⟩ (repeatedBytes.drop 9)
  let at9 : Look := tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)
  let at26 : Look := tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)
  let at27 : Look := tokenLook ⟨.str, (literal "\"page\""), 27⟩ (repeatedBytes.drop 33)
  let at33 : Look := tokenLook ⟨.colon, [58], 33⟩ (repeatedBytes.drop 34)
  let at34 : Look := tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)
  let at71 : Look := tokenLook ⟨.closeBrace, [125], 71⟩ []
  have after1 : next at1.after = .success at8 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"scope\""), 1⟩)
      (err := none) (s := 8) rfl wrJRepeatedStep8
  have after8 : next at8.after = .success at9 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 8⟩)
      (err := none) (s := 9) rfl wrJRepeatedStep9
  have after26 : next at26.after = .success at27 :=
    wrJRepeatedReadAfter (tok := ⟨.comma, [44], 26⟩)
      (err := none) (s := 27) rfl wrJRepeatedStep27
  have after27 : next at27.after = .success at33 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"page\""), 27⟩)
      (err := none) (s := 33) rfl wrJRepeatedStep33
  have after33 : next at33.after = .success at34 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 33⟩)
      (err := none) (s := 34) rfl wrJRepeatedStep34
  have key27 : wireKey at27 [literal "scope"] = .success (literal "page") :=
    wrJRepeatedWireKey "page" wrJNamePage [literal "scope"]
      wrJRepeatedKeyRaw27 wrJRepeatedColonTail33 (by decide) (by decide)
  have members27 := wireLastMember (q + 4) 1 3 [literal "scope"]
    at27 at33 at34 at71 (literal "page") ⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨71, (repeatedBytes.drop 71)⟩
    key27 after27 rfl after33 (wrJRepeatedWire34At q) wrJRepeatedStep71 rfl
  have key1 : wireKey at1 [] = .success (literal "scope") :=
    wrJRepeatedWireKey "scope" wrJNameScope []
      wrJRepeatedKeyRaw1 wrJRepeatedColonTail8 (by decide) (by decide)
  have members1 := wireMoreMembers (q + 5) 1 1 []
    at1 at8 at9 at26 at27 (literal "scope") ⟨3, 2, [namedEvent 2 "projectId" 1]⟩
    ⟨6, 2, [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨26, (repeatedBytes.drop 26)⟩ ⟨72, []⟩
    key1 after1 rfl after8 (wrJRepeatedWire9At (q + 2))
    wrJRepeatedStep26 rfl after26 members27
  exact wireNonemptyObject (q + 6) 0 0 0 (repeatedBytes.drop 1) at1
    ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨72, []⟩ (by decide) (by decide) wrJRepeatedStep1
    (show K.str ≠ K.closeBrace by decide) members1

private theorem wrJRepeatedWire0 :
    wireValue 73 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1)) =
      .success (⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨72, []⟩) :=
  wrJRepeatedWire0At 66

private theorem wrJRepeatedCore0At (q : Nat) :
    coreValue (q + 7) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1)) =
      .success (J.obj [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩,
        tokenLook ⟨.eof, [], 72⟩ [] (some .eof)) := by
  let at1 : Look := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (repeatedBytes.drop 8)
  let at8 : Look := tokenLook ⟨.colon, [58], 8⟩ (repeatedBytes.drop 9)
  let at9 : Look := tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)
  let at26 : Look := tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)
  let at27 : Look := tokenLook ⟨.str, (literal "\"page\""), 27⟩ (repeatedBytes.drop 33)
  let at33 : Look := tokenLook ⟨.colon, [58], 33⟩ (repeatedBytes.drop 34)
  let at34 : Look := tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)
  let at71 : Look := tokenLook ⟨.closeBrace, [125], 71⟩ []
  let at72 : Look := tokenLook ⟨.eof, [], 72⟩ [] (some .eof)
  have after1 : next at1.after = .success at8 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"scope\""), 1⟩)
      (err := none) (s := 8) rfl wrJRepeatedStep8
  have after8 : next at8.after = .success at9 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 8⟩)
      (err := none) (s := 9) rfl wrJRepeatedStep9
  have after26 : next at26.after = .success at27 :=
    wrJRepeatedReadAfter (tok := ⟨.comma, [44], 26⟩)
      (err := none) (s := 27) rfl wrJRepeatedStep27
  have after27 : next at27.after = .success at33 :=
    wrJRepeatedReadAfter (tok := ⟨.str, (literal "\"page\""), 27⟩)
      (err := none) (s := 33) rfl wrJRepeatedStep33
  have after33 : next at33.after = .success at34 :=
    wrJRepeatedReadAfter (tok := ⟨.colon, [58], 33⟩)
      (err := none) (s := 34) rfl wrJRepeatedStep34
  have after71 : next at71.after = .success at72 := by
    have stepped : next (C.mk 72 ([] : Bytes)) = .success at72 :=
      (congrArg (fun suffix : Bytes => next (C.mk 72 suffix))
        wrJRepeatedSuffix72).symm.trans wrJRepeatedStep72
    exact wrJRepeatedReadAfter (tok := ⟨.closeBrace, [125], 71⟩)
      (err := none) (s := 72) rfl stepped
  have key27 : coreRead at27.token.raw = some (literal "page") :=
    (congrArg coreRead wrJRepeatedKeyRaw27).trans
      (nextLiteralKey "page" wrJNamePage 27 (repeatedBytes.drop 34)).2.2
  have key1 : coreRead at1.token.raw = some (literal "scope") :=
    (congrArg coreRead wrJRepeatedKeyRaw1).trans
      (nextLiteralKey "scope" wrJNameScope 1 (repeatedBytes.drop 9)).2.2
  have members27 := coreLastMember (q + 4) 1 [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))])] true
    at27 at33 at34 at71 (literal "page") (J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))]) ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    rfl key27 after27 rfl after33 (wrJRepeatedCore34At q) rfl (by decide)
  have members1 := coreMoreMembers (q + 5) 1 [] [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])] false false
    at1 at8 at9 at26 at27 at71 (literal "scope") (J.obj [(literal "projectId", J.str (literal "P"))])
    ⟨1, 2, [namedEvent 2 "projectId" 1]⟩ 2 [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    rfl key1 after1 rfl after8 (wrJRepeatedCore9At (q + 2))
    rfl (by decide) after26 members27
  exact coreObject (q + 6) 0 0 (repeatedBytes.drop 1) at1 at71 at72
    [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])] 2 [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    (by decide) wrJRepeatedStep1 members1 rfl after71

private theorem wrJRepeatedCore0 :
    coreValue 73 0 (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1)) =
      .success (J.obj [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩,
        tokenLook ⟨.eof, [], 72⟩ [] (some .eof)) :=
  wrJRepeatedCore0At 66

private theorem wrJRepeatedHead :
    repeatedBytes.head? = some 123 := rfl

private theorem wrJRepeatedLength :
    repeatedBytes.length = 72 := rfl

private theorem wrJRepeatedCanonical :
    CanonicalUtf8 repeatedBytes := asciiCanonical repeatedBytes rfl

private theorem wrJRepeatedBound :
    repeatedBytes.length ≤ 65536 := by
  rw [wrJRepeatedLength] <;> decide

private theorem wrJRepeatedFinishAtLength (b : Bytes) (m limit : Nat) (l : Look)
    (w : W) (p : P) (es : List (Bytes × J)) :
    b.length = m → b.head? = some 123 → CanonicalUtf8 b → b.length ≤ limit →
    next ⟨0, b⟩ = .success l →
    wireValue (m + 1) 0 0 l = .success (w, ⟨m, []⟩) →
    coreValue (m + 1) 0 l =
      .success (.obj es, p, tokenLook ⟨.eof, [], m⟩ [] (some .eof)) →
    preflight limit b = .success (w, ⟨.eof, [], m⟩) ∧
    parseCore b = .success (.obj es, p, ⟨.eof, [], m⟩) ∧
    wireObject limit b = .success (.obj es) := by
  intro length
  subst m
  exact parseFinishFromWalks b limit l w p es

private theorem repeatedPasses :
    let b := repeatedBytes
    let walk := ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    let finish : Tok := ⟨.eof, [], 72⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (repeatedObject, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (repeatedObject) := by
  have passes := wrJRepeatedFinishAtLength repeatedBytes 72 65536 (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1))
    ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])]
    wrJRepeatedLength wrJRepeatedHead wrJRepeatedCanonical wrJRepeatedBound wrJRepeatedStep0
    wrJRepeatedWire0 wrJRepeatedCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

private theorem wrJRepeatedExpected :
    expected .tasksList repeatedRequest.tail = repeatedObject := rfl

private theorem wrJRepeatedMeasured :
    measureTree 3 0 repeatedObject =
      some (⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩,
        [[80], [80]]) := rfl

private theorem repeatedTypedResult (t : Ranges) :
    D (upstream repeatedInputs) (fixtureView .tasksBoth) repeatedSelection repeatedRequest ∧
    SoundText repeatedInputs ∧
    varImage (specifiedScalar t) repeatedRequest = some repeatedBytes ∧
    expected .tasksList repeatedRequest.tail = repeatedObject ∧
    let events := [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    let finish : Tok := ⟨.eof, [], 72⟩
    preflight 65536 repeatedBytes = .success (⟨6, 2, events⟩, finish) ∧
    parseCore repeatedBytes = .success (repeatedObject, ⟨0, 2, events⟩, finish) ∧
    wireObject 65536 repeatedBytes = .success repeatedObject ∧
    measureTree 3 0 repeatedObject = some (⟨6, 2, events⟩, [[80], [80]]) := by
  exact ⟨repeatedSaved, fixtureSoundText, (repeatedStringPlacement t).1, wrJRepeatedExpected,
    repeatedPasses.1, repeatedPasses.2.1, repeatedPasses.2.2, wrJRepeatedMeasured⟩

private theorem wrJRepeatedStopTail25 :
    repeatedBytes.drop 25 = (literal "},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}") :=
  wrJRepeatedRight25.trans rfl

private theorem wrJRepeatedStopTail50 :
    repeatedBytes.drop 50 = (literal ",\"nextPageToken\":\"P\"}}") :=
  wrJRepeatedRight50.trans rfl

private theorem wrJRepeatedStopTail51 :
    repeatedBytes.drop 51 = (literal "\"nextPageToken\":\"P\"}}") :=
  wrJRepeatedRight51.trans rfl

private theorem wrJRepeatedStopTail70 :
    repeatedBytes.drop 70 = [125, 125] :=
  wrJRepeatedRight70.trans rfl

private theorem wrJRepeatedStopTail71 :
    repeatedBytes.drop 71 = [125] :=
  wrJRepeatedRight71.trans rfl

private theorem repeatedTokenStops :
    next ⟨22, repeatedBytes.drop 22⟩ =
      .success (tokenLook ⟨.str, [34, 80, 34], 22⟩
        (literal "},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}")) ∧
    next ⟨46, repeatedBytes.drop 46⟩ =
      .success (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩
        (literal ",\"nextPageToken\":\"P\"}}")) ∧
    next ⟨50, repeatedBytes.drop 50⟩ =
      .success (tokenLook ⟨.comma, [44], 50⟩ (literal "\"nextPageToken\":\"P\"}}")) ∧
    next ⟨67, repeatedBytes.drop 67⟩ = .success (tokenLook ⟨.str, [34, 80, 34], 67⟩ [125, 125]) ∧
    next ⟨70, repeatedBytes.drop 70⟩ = .success (tokenLook ⟨.closeBrace, [125], 70⟩ [125]) ∧
    next ⟨71, repeatedBytes.drop 71⟩ = .success (tokenLook ⟨.closeBrace, [125], 71⟩ []) ∧
    next ⟨72, repeatedBytes.drop 72⟩ = .success (tokenLook ⟨.eof, [], 72⟩ [] (some .eof)) := by
  exact ⟨wrJStopTail 22 _ _ _ _ wrJRepeatedStep22 wrJRepeatedStopTail25,
    wrJStopTail 46 _ _ _ _ wrJRepeatedStep46 wrJRepeatedStopTail50,
    wrJStopTail 50 _ _ _ _ wrJRepeatedStep50 wrJRepeatedStopTail51,
    wrJStopTail 67 _ _ _ _ wrJRepeatedStep67 wrJRepeatedStopTail70,
    wrJStopTail 70 _ _ _ _ wrJRepeatedStep70 wrJRepeatedStopTail71,
    wrJRepeatedStep71, wrJRepeatedStep72⟩
def escapedDuplicateBytes : Bytes := literal "{\"id\":\"A\",\"\\u0069d\":\"B\"}"

private theorem wrJBindSuccess {α β : Type} (value : α) (f : α → Step β) :
    (Step.success value >>= f) = f value := rfl

private theorem wrJBindRefuse {α β : Type} (site : Site) (offset : Nat) (f : α → Step β) :
    (Step.refuse site offset >>= f) = Step.refuse site offset := rfl

private theorem wrJWireRefusal (b : Bytes) (l : Look) (s : Site) (a limit : Nat)
    (nonempty : b.isEmpty = false) (bound : b.length ≤ limit)
    (utf8 : frozenUtf8Valid b = true) (noBom : bom b = false)
    (start : next (tokenizerStart b) = .success l)
    (walk : wireValue (b.length + 1) 0 0 l = .refuse s a) :
    preflight limit b = .refuse s a := by
  simp [preflight, nonempty, Nat.not_lt.mpr bound, utf8, noBom, start, walk,
    wrJBindSuccess, wrJBindRefuse]

private theorem wrJCoreRefusal (b : Bytes) (l : Look) (s : Site) (a : Nat)
    (start : next (tokenizerStart b) = .success l)
    (walk : coreValue (b.length + 1) 0 l = .refuse s a) :
    parseCore b = .refuse s a := by
  simp [parseCore, start, walk, wrJBindSuccess, wrJBindRefuse]

private theorem wrJWireFinish (b : Bytes) (limit : Nat) (first last : Look) (w : W) (rest : C)
    (nonempty : b.isEmpty = false) (bound : b.length ≤ limit)
    (utf8 : frozenUtf8Valid b = true) (noBom : bom b = false)
    (start : next (tokenizerStart b) = .success first)
    (walk : wireValue (b.length + 1) 0 0 first = .success (w, rest))
    (finish : next rest = .success last) :
    preflight limit b =
      (if last.error = some .eof ∧ last.token.start = b.length then
        .success (w, last.token) else .refuse .finish last.token.start) := by
  simp [preflight, nonempty, Nat.not_lt.mpr bound, utf8, noBom, start, walk, finish, wrJBindSuccess]

private theorem wrJCoreFinish (b : Bytes) (first last : Look) (j : J) (p : P)
    (start : next (tokenizerStart b) = .success first)
    (walk : coreValue (b.length + 1) 0 first = .success (j, p, last)) :
    parseCore b =
      (if coreAtEnd b last then .success (j, p, last.token) else .refuse .finish last.token.start) := by
  simp [parseCore, start, walk, wrJBindSuccess]

private theorem wrJObjectRefusal (b : Bytes) (limit : Nat) (w : W) (p : P)
    (value : Bytes) (last : Tok)
    (wire : preflight limit b = .success (w, last))
    (core : parseCore b = .success (.str value, p, last)) :
    wireObject limit b = .refuse .object last.start := by
  simp [wireObject, wire, core, wrJBindSuccess]

private theorem wrJStartObject (b : Bytes) (tail : Bytes) (source : b = 123 :: tail) :
    next (tokenizerStart b) = .success (tokenLook ⟨.openBrace, [123], 0⟩ tail) := by
  rw [source] <;> exact (nextBracesAndSeparators 0 tail).1

private theorem wrJEscapedDuplicateStart :
    next (tokenizerStart escapedDuplicateBytes) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ (escapedDuplicateBytes.drop 1)) := wrJStartObject escapedDuplicateBytes (escapedDuplicateBytes.drop 1) rfl

-- Keep the residual fuel abstract through the fixed duplicate path.
private theorem wrControlEscapedDuplicateFuel :
    escapedDuplicateBytes.length + 1 = 21 + 4 := rfl

private theorem wrJDuplicateSuffix1 :
    escapedDuplicateBytes.drop 1 = [34, 105, 100, 34] ++ (escapedDuplicateBytes.drop 5) := rfl

private theorem wrJDuplicateScan1 :
    scanQ ([34, 105, 100, 34] ++ (escapedDuplicateBytes.drop 5)) =
      some ([34, 105, 100, 34], (escapedDuplicateBytes.drop 5)) := rfl

private theorem wrJDuplicateStep1 :
    next ⟨1, escapedDuplicateBytes.drop 1⟩ =
      .success (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (escapedDuplicateBytes.drop 5)) :=
  wrJReadAt 1 _ _ _ wrJDuplicateSuffix1
    (wrJNextQuote 1 [105, 100, 34] (escapedDuplicateBytes.drop 5) wrJDuplicateScan1)

private theorem wrJDuplicateSuffix5 :
    escapedDuplicateBytes.drop 5 = [58] ++ (escapedDuplicateBytes.drop 6) := rfl

private theorem wrJDuplicateStep5 :
    next ⟨5, escapedDuplicateBytes.drop 5⟩ =
      .success (tokenLook ⟨.colon, [58], 5⟩ (escapedDuplicateBytes.drop 6)) :=
  wrJReadAt 5 _ _ _ wrJDuplicateSuffix5
    (nextBracesAndSeparators 5 (escapedDuplicateBytes.drop 6)).2.2.1

private theorem wrJDuplicateSuffix6 :
    escapedDuplicateBytes.drop 6 = [34, 65, 34] ++ (escapedDuplicateBytes.drop 9) := rfl

private theorem wrJDuplicateScan6 :
    scanQ ([34, 65, 34] ++ (escapedDuplicateBytes.drop 9)) =
      some ([34, 65, 34], (escapedDuplicateBytes.drop 9)) := rfl

private theorem wrJDuplicateStep6 :
    next ⟨6, escapedDuplicateBytes.drop 6⟩ =
      .success (tokenLook ⟨.str, [34, 65, 34], 6⟩ (escapedDuplicateBytes.drop 9)) :=
  wrJReadAt 6 _ _ _ wrJDuplicateSuffix6
    (wrJNextQuote 6 [65, 34] (escapedDuplicateBytes.drop 9) wrJDuplicateScan6)

private theorem wrJDuplicateSuffix9 :
    escapedDuplicateBytes.drop 9 = [44] ++ (escapedDuplicateBytes.drop 10) := rfl

private theorem wrJDuplicateStep9 :
    next ⟨9, escapedDuplicateBytes.drop 9⟩ =
      .success (tokenLook ⟨.comma, [44], 9⟩ (escapedDuplicateBytes.drop 10)) :=
  wrJReadAt 9 _ _ _ wrJDuplicateSuffix9
    (nextBracesAndSeparators 9 (escapedDuplicateBytes.drop 10)).2.2.2

private theorem wrJDuplicateSuffix10 :
    escapedDuplicateBytes.drop 10 = [34, 92, 117, 48, 48, 54, 57, 100, 34] ++ (escapedDuplicateBytes.drop 19) := rfl

private theorem wrJDuplicateScan10 :
    scanQ ([34, 92, 117, 48, 48, 54, 57, 100, 34] ++ (escapedDuplicateBytes.drop 19)) =
      some ([34, 92, 117, 48, 48, 54, 57, 100, 34], (escapedDuplicateBytes.drop 19)) := rfl

private theorem wrJDuplicateStep10 :
    next ⟨10, escapedDuplicateBytes.drop 10⟩ =
      .success (tokenLook ⟨.str, [34, 92, 117, 48, 48, 54, 57, 100, 34], 10⟩ (escapedDuplicateBytes.drop 19)) :=
  wrJReadAt 10 _ _ _ wrJDuplicateSuffix10
    (wrJNextQuote 10 [92, 117, 48, 48, 54, 57, 100, 34] (escapedDuplicateBytes.drop 19) wrJDuplicateScan10)

private theorem wrJDuplicateWell1 :
    wireString [34, 105, 100, 34] = true := rfl

private theorem wrJDuplicateRead1 :
    coreRead [34, 105, 100, 34] = some [105, 100] := rfl

private theorem wrJDuplicateWell6 :
    wireString [34, 65, 34] = true := rfl

private theorem wrJDuplicateRead6 :
    coreRead [34, 65, 34] = some [65] := rfl

private theorem wrJDuplicateWell10 :
    wireString [34, 92, 117, 48, 48, 54, 57, 100, 34] = true := rfl

private theorem wrJDuplicateRead10 :
    coreRead [34, 92, 117, 48, 48, 54, 57, 100, 34] = some [105, 100] := rfl

private theorem wrJDuplicateWireKey1 :
    wireKey (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (escapedDuplicateBytes.drop 5)) [] =
      .success [105, 100] :=
  wireKeyAccepted 1 [34, 105, 100, 34] [105, 100] (escapedDuplicateBytes.drop 5) []
    wrJDuplicateWell1 (by decide) (by decide) wrJDuplicateRead1
    (asciiCanonical [105, 100] rfl) (by decide)

private theorem wrJDuplicateWireKey10 :
    wireKey (tokenLook ⟨.str, [34, 92, 117, 48, 48, 54, 57, 100, 34], 10⟩
      (escapedDuplicateBytes.drop 19)) [[105, 100]] = .refuse .duplicate 10 := by
  let raw : Bytes := [34, 92, 117, 48, 48, 54, 57, 100, 34]
  let key : Bytes := [105, 100]
  let keys : List Bytes := [key]
  have well : wireString raw = true := wrJDuplicateWell10
  have tokenOK : ¬ ((none : Option TokenError) ≠ none ∨ K.str ≠ .str ∨
      wireString raw = false) := by
    rewrite [well]
    decide
  have width : ¬ 512 < raw.length :=
    show ¬ 512 < ([34, 92, 117, 48, 48, 54, 57, 100, 34] : Bytes).length from by decide
  have room : keys.length ≠ 128 :=
    show ([[105, 100]] : List Bytes).length ≠ 128 from by decide
  have read : coreRead raw = some key := wrJDuplicateRead10
  have valid : frozenUtf8Valid key = true := rfl
  have duplicate : key ∈ keys := List.mem_cons.mpr (Or.inl rfl)
  change (if (none : Option TokenError) ≠ none ∨ K.str ≠ .str ∨ wireString raw = false then
      Step.refuse .key 10
    else if 512 < raw.length then Step.refuse .keyWidth 10
    else if keys.length = 128 then Step.refuse .keyCount 10
    else match coreRead raw with
      | none => Step.outside
      | some decoded =>
        if !frozenUtf8Valid decoded then Step.refuse .keyUtf8 10
        else if decoded ∈ keys then Step.refuse .duplicate 10
        else Step.success decoded) = _
  rewrite [ite_eq_right tokenOK, ite_eq_right width, ite_eq_right room, read]
  change (if !frozenUtf8Valid key then Step.refuse .keyUtf8 10
    else if key ∈ keys then Step.refuse .duplicate 10 else Step.success key) = _
  rewrite [valid]
  rw [ite_eq_right (show ¬ ((!true) = true) from by decide), ite_eq_left duplicate]

private theorem wrJDuplicateAtomCursor6 :
    (⟨6 + ([34, 65, 34] : Bytes).length, escapedDuplicateBytes.drop 9⟩ : C) =
      ⟨9, escapedDuplicateBytes.drop 9⟩ := rfl

private theorem wrJDuplicateAtomFollowing6 :
    next ⟨6 + ([34, 65, 34] : Bytes).length, escapedDuplicateBytes.drop 9⟩ =
      .success (tokenLook ⟨.comma, [44], 9⟩ (escapedDuplicateBytes.drop 10)) :=
  (congrArg next wrJDuplicateAtomCursor6).trans wrJDuplicateStep9

private theorem wrJDuplicateWireAtom6 (q : Nat) :
    wireValue (q + 2) 1 1 (tokenLook ⟨.str, [34, 65, 34], 6⟩ (escapedDuplicateBytes.drop 9)) =
      .success (⟨2, 1, []⟩, ⟨9, escapedDuplicateBytes.drop 9⟩) :=
  ((stringPasses (q + 1) 1 1 6 [34, 65, 34] [65] (escapedDuplicateBytes.drop 9)
    (tokenLook ⟨.comma, [44], 9⟩ (escapedDuplicateBytes.drop 10))
    (by decide) wrJDuplicateWell6 wrJDuplicateRead6 wrJDuplicateAtomFollowing6).1).trans
    (congrArg (fun rest => Step.success ((⟨2, 1, []⟩ : W), rest)) wrJDuplicateAtomCursor6)

private theorem wrControlEscapedDuplicateWire (q : Nat) :
    wireValue (q + 4) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (escapedDuplicateBytes.drop 1)) =
      .refuse .duplicate 10 := by
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (escapedDuplicateBytes.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (escapedDuplicateBytes.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (escapedDuplicateBytes.drop 9)
  let at9 := tokenLook ⟨.comma, [44], 9⟩ (escapedDuplicateBytes.drop 10)
  let at10 := tokenLook ⟨.str, [34, 92, 117, 48, 48, 54, 57, 100, 34], 10⟩ (escapedDuplicateBytes.drop 19)
  let key : Bytes := [105, 100]
  let afterA : C := ⟨9, escapedDuplicateBytes.drop 9⟩
  have colon := (congrArg next (show at1.after = ⟨5, escapedDuplicateBytes.drop 5⟩ from rfl)).trans
    wrJDuplicateStep5
  have first := (congrArg next (show at5.after = ⟨6, escapedDuplicateBytes.drop 6⟩ from rfl)).trans
    wrJDuplicateStep6
  have following := (congrArg next (show at9.after = ⟨10, escapedDuplicateBytes.drop 10⟩ from rfl)).trans
    wrJDuplicateStep10
  have members10 := wireMemberKeyRefuses (q + 1) 1 2 [key] at10 .duplicate 10
    wrJDuplicateWireKey10
  have members1 := wireMoreRefuses (q + 2) 1 1 [] at1 at5 at6 at9 at10 key 2 1 [] afterA .duplicate 10
    wrJDuplicateWireKey1 colon rfl first (wrJDuplicateWireAtom6 q) wrJDuplicateStep9 rfl following members10
  exact wireObjectRefuses (q + 3) 0 0 0 (escapedDuplicateBytes.drop 1) at1 .duplicate 10
    (by decide) (by decide) wrJDuplicateStep1 (show K.str ≠ K.closeBrace by decide) members1

private theorem wrJEscapedDuplicateWireWalk :
    wireValue (escapedDuplicateBytes.length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (escapedDuplicateBytes.drop 1)) = .refuse .duplicate 10 := by
  rewrite [wrControlEscapedDuplicateFuel]
  exact wrControlEscapedDuplicateWire 21

private theorem wrJEscapedDuplicateWire :
    preflight 65536 escapedDuplicateBytes = .refuse .duplicate 10 :=
  wrJWireRefusal escapedDuplicateBytes _ .duplicate 10 65536 rfl (by decide) rfl rfl
    wrJEscapedDuplicateStart wrJEscapedDuplicateWireWalk

private theorem wrJDuplicateSuffix19 :
    escapedDuplicateBytes.drop 19 = [58] ++ (escapedDuplicateBytes.drop 20) := rfl

private theorem wrJDuplicateStep19 :
    next ⟨19, escapedDuplicateBytes.drop 19⟩ =
      .success (tokenLook ⟨.colon, [58], 19⟩ (escapedDuplicateBytes.drop 20)) :=
  wrJReadAt 19 _ _ _ wrJDuplicateSuffix19
    (nextBracesAndSeparators 19 (escapedDuplicateBytes.drop 20)).2.2.1

private theorem wrJDuplicateSuffix20 :
    escapedDuplicateBytes.drop 20 = [34, 66, 34] ++ (escapedDuplicateBytes.drop 23) := rfl

private theorem wrJDuplicateScan20 :
    scanQ ([34, 66, 34] ++ (escapedDuplicateBytes.drop 23)) =
      some ([34, 66, 34], (escapedDuplicateBytes.drop 23)) := rfl

private theorem wrJDuplicateStep20 :
    next ⟨20, escapedDuplicateBytes.drop 20⟩ =
      .success (tokenLook ⟨.str, [34, 66, 34], 20⟩ (escapedDuplicateBytes.drop 23)) :=
  wrJReadAt 20 _ _ _ wrJDuplicateSuffix20
    (wrJNextQuote 20 [66, 34] (escapedDuplicateBytes.drop 23) wrJDuplicateScan20)

private theorem wrJDuplicateSuffix23 :
    escapedDuplicateBytes.drop 23 = [125] ++ (escapedDuplicateBytes.drop 24) := rfl

private theorem wrJDuplicateSuffix24 :
    escapedDuplicateBytes.drop 24 = [] := rfl

private theorem wrJDuplicateStep23 :
    next ⟨23, escapedDuplicateBytes.drop 23⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 23⟩ []) :=
  wrJReadAt 23 _ _ _ (wrJDuplicateSuffix23.trans
      (congrArg (fun tail : Bytes => [125] ++ tail) wrJDuplicateSuffix24))
    (nextBracesAndSeparators 23 []).2.1

private theorem wrJDuplicateWell20 :
    wireString [34, 66, 34] = true := rfl

private theorem wrJDuplicateRead20 :
    coreRead [34, 66, 34] = some [66] := rfl

private theorem wrJDuplicateCoreInsert9 :
    coreInsert [105, 100] (.str [65]) [] 9 = .success [([105, 100], .str [65])] := rfl

private theorem wrJDuplicateCoreInsert23 :
    coreInsert [105, 100] (.str [66]) [([105, 100], .str [65])] 23 =
      .refuse .duplicate 23 := rfl

private theorem wrJDuplicateCoreAtom6 (q : Nat) :
    coreValue (q + 2) 1 (tokenLook ⟨.str, [34, 65, 34], 6⟩ (escapedDuplicateBytes.drop 9)) =
      .success (.str [65], ⟨1, 1, []⟩, tokenLook ⟨.comma, [44], 9⟩ (escapedDuplicateBytes.drop 10)) :=
  (stringPasses (q + 1) 1 1 6 [34, 65, 34] [65] (escapedDuplicateBytes.drop 9)
    (tokenLook ⟨.comma, [44], 9⟩ (escapedDuplicateBytes.drop 10))
    (by decide) wrJDuplicateWell6 wrJDuplicateRead6 wrJDuplicateAtomFollowing6).2

private theorem wrJDuplicateCoreAtom20 (q : Nat) :
    coreValue (q + 1) 1 (tokenLook ⟨.str, [34, 66, 34], 20⟩ (escapedDuplicateBytes.drop 23)) =
      .success (.str [66], ⟨1, 1, []⟩, tokenLook ⟨.closeBrace, [125], 23⟩ []) := by
  have cursor : (⟨20 + ([34, 66, 34] : Bytes).length, escapedDuplicateBytes.drop 23⟩ : C) =
      ⟨23, escapedDuplicateBytes.drop 23⟩ := rfl
  have following := (congrArg next cursor).trans wrJDuplicateStep23
  exact (stringPasses q 1 2 20 [34, 66, 34] [66] (escapedDuplicateBytes.drop 23)
    (tokenLook ⟨.closeBrace, [125], 23⟩ []) (by decide) wrJDuplicateWell20
    wrJDuplicateRead20 following).2

private theorem wrControlEscapedDuplicateCore (q : Nat) :
    coreValue (q + 4) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (escapedDuplicateBytes.drop 1)) =
      .refuse .duplicate 23 := by
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (escapedDuplicateBytes.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (escapedDuplicateBytes.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (escapedDuplicateBytes.drop 9)
  let at9 := tokenLook ⟨.comma, [44], 9⟩ (escapedDuplicateBytes.drop 10)
  let at10 := tokenLook ⟨.str, [34, 92, 117, 48, 48, 54, 57, 100, 34], 10⟩ (escapedDuplicateBytes.drop 19)
  let at19 := tokenLook ⟨.colon, [58], 19⟩ (escapedDuplicateBytes.drop 20)
  let at20 := tokenLook ⟨.str, [34, 66, 34], 20⟩ (escapedDuplicateBytes.drop 23)
  let at23 := tokenLook ⟨.closeBrace, [125], 23⟩ []
  let key : Bytes := [105, 100]
  let entries : List (Bytes × J) := [(key, .str [65])]
  have colon1 := (congrArg next (show at1.after = ⟨5, escapedDuplicateBytes.drop 5⟩ from rfl)).trans
    wrJDuplicateStep5
  have first1 := (congrArg next (show at5.after = ⟨6, escapedDuplicateBytes.drop 6⟩ from rfl)).trans
    wrJDuplicateStep6
  have following := (congrArg next (show at9.after = ⟨10, escapedDuplicateBytes.drop 10⟩ from rfl)).trans
    wrJDuplicateStep10
  have colon10 := (congrArg next (show at10.after = ⟨19, escapedDuplicateBytes.drop 19⟩ from rfl)).trans
    wrJDuplicateStep19
  have first10 := (congrArg next (show at19.after = ⟨20, escapedDuplicateBytes.drop 20⟩ from rfl)).trans
    wrJDuplicateStep20
  have insert9 := (congrArg (coreInsert key (.str [65]) [])
    (show at9.token.start = 9 from rfl)).trans wrJDuplicateCoreInsert9
  have insert23 := (congrArg (coreInsert key (.str [66]) entries)
    (show at23.token.start = 23 from rfl)).trans wrJDuplicateCoreInsert23
  have members10 := coreMemberInsertRefuses (q + 1) 1 entries true
    at10 at19 at20 at23 key (.str [66]) ⟨1, 1, []⟩ .duplicate 23
    rfl colon10 wrJDuplicateRead10 first10 rfl (wrJDuplicateCoreAtom20 q) insert23
  have members1 := coreMoreRefuses (q + 2) 1 [] false
    at1 at5 at6 at9 at10 key (.str [65]) 1 1 [] entries .duplicate 23
    rfl colon1 wrJDuplicateRead1 first1 rfl (wrJDuplicateCoreAtom6 q)
    insert9 rfl following members10
  exact coreObjectRefuses (q + 3) 0 0 (escapedDuplicateBytes.drop 1) at1 .duplicate 23
    (by decide) wrJDuplicateStep1 members1

private theorem wrJEscapedDuplicateCoreWalk :
    coreValue (escapedDuplicateBytes.length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (escapedDuplicateBytes.drop 1)) = .refuse .duplicate 23 := by
  rewrite [wrControlEscapedDuplicateFuel]
  exact wrControlEscapedDuplicateCore 21

private theorem wrJEscapedDuplicateCore :
    parseCore escapedDuplicateBytes = .refuse .duplicate 23 :=
  wrJCoreRefusal escapedDuplicateBytes _ .duplicate 23 wrJEscapedDuplicateStart wrJEscapedDuplicateCoreWalk

private theorem wireDuplicateControl :
    preflight 65536 escapedDuplicateBytes = .refuse .duplicate 10 := by
  exact wrJEscapedDuplicateWire

private theorem coreDuplicateControl :
    parseCore escapedDuplicateBytes = .refuse .duplicate 23 := by
  exact wrJEscapedDuplicateCore

private theorem wrJDistinctEscapedSuffix0 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 0 =
      [123] ++ (literal "\"id\"") ++ [58] ++
        (literal "\"A\"") ++ [44] ++ (literal "\"\\u0069D\"") ++
        [58] ++ (literal "\"B\"") ++ [125] ++
        [] := rfl

private theorem wrJDistinctEscapedSuffix1 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1 =
      (literal "\"id\"") ++ [58] ++ (literal "\"A\"") ++
        [44] ++ (literal "\"\\u0069D\"") ++ [58] ++
        (literal "\"B\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") [123] _ 0 1
    wrJDistinctEscapedSuffix0 rfl

private theorem wrJDistinctEscapedSuffix5 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 5 =
      [58] ++ (literal "\"A\"") ++ [44] ++
        (literal "\"\\u0069D\"") ++ [58] ++ (literal "\"B\"") ++
        [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") (literal "\"id\"") _ 1 5
    wrJDistinctEscapedSuffix1 rfl

private theorem wrJDistinctEscapedSuffix6 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6 =
      (literal "\"A\"") ++ [44] ++ (literal "\"\\u0069D\"") ++
        [58] ++ (literal "\"B\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") [58] _ 5 6
    wrJDistinctEscapedSuffix5 rfl

private theorem wrJDistinctEscapedSuffix9 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9 =
      [44] ++ (literal "\"\\u0069D\"") ++ [58] ++
        (literal "\"B\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") (literal "\"A\"") _ 6 9
    wrJDistinctEscapedSuffix6 rfl

private theorem wrJDistinctEscapedSuffix10 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10 =
      (literal "\"\\u0069D\"") ++ [58] ++ (literal "\"B\"") ++
        [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") [44] _ 9 10
    wrJDistinctEscapedSuffix9 rfl

private theorem wrJDistinctEscapedSuffix19 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19 =
      [58] ++ (literal "\"B\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") (literal "\"\\u0069D\"") _ 10 19
    wrJDistinctEscapedSuffix10 rfl

private theorem wrJDistinctEscapedSuffix20 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 20 =
      (literal "\"B\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") [58] _ 19 20
    wrJDistinctEscapedSuffix19 rfl

private theorem wrJDistinctEscapedSuffix23 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23 =
      [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") (literal "\"B\"") _ 20 23
    wrJDistinctEscapedSuffix20 rfl

private theorem wrJDistinctEscapedSuffix24 :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 24 =
      [] :=
  wrJDropChunk (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") [125] _ 23 24
    wrJDistinctEscapedSuffix23 rfl

private theorem wrJDistinctEscapedStep0 :
    next ⟨0, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 0⟩ =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1)) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 0 = [123] ++ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1) := by
    rw [wrJDistinctEscapedSuffix0, wrJDistinctEscapedSuffix1] <;> rfl
  exact wrJReadAt 0 _ _ _ cursor
    ((nextBracesAndSeparators 0 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1)).1)

private theorem wrJDistinctEscapedStep1 :
    next ⟨1, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1⟩ =
      .success (tokenLook ⟨.str, (literal "\"id\""), 1⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 5)) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1 = (literal "\"id\"") ++ (58 :: ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6)) := by
    rw [wrJDistinctEscapedSuffix1, wrJDistinctEscapedSuffix6] <;> rfl
  exact wrJReadAt 1 _ _ _ cursor
    ((nextLiteralKey "id" wrJNameId 1 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6)).1)

private theorem wrJDistinctEscapedStep5 :
    next ⟨5, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 5⟩ =
      .success (tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6)) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 5 = [58] ++ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6) := by
    rw [wrJDistinctEscapedSuffix5, wrJDistinctEscapedSuffix6] <;> rfl
  exact wrJReadAt 5 _ _ _ cursor
    ((nextBracesAndSeparators 5 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6)).2.2.1)

private theorem wrJDistinctEscapedScan6 :
    scanQ ((literal "\"A\"") ++ (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9) =
      some ((literal "\"A\""), (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9) := rfl

private theorem wrJDistinctEscapedWell6 :
    wireString (literal "\"A\"") = true := rfl

private theorem wrJDistinctEscapedRead6 :
    coreRead (literal "\"A\"") = some (literal "A") := rfl

private theorem wrJDistinctEscapedStep6 :
    next ⟨6, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6⟩ =
      .success (tokenLook ⟨.str, (literal "\"A\""), 6⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9)) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6 = (literal "\"A\"") ++ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9) := by
    rw [wrJDistinctEscapedSuffix6, wrJDistinctEscapedSuffix9] <;> rfl
  exact wrJReadAt 6 _ _ _ cursor
    (wrJNextQuote 6 ((literal "\"A\"").drop 1) ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9) wrJDistinctEscapedScan6)

private theorem wrJDistinctEscapedStep9 :
    next ⟨9, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9⟩ =
      .success (tokenLook ⟨.comma, [44], 9⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10)) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9 = [44] ++ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10) := by
    rw [wrJDistinctEscapedSuffix9, wrJDistinctEscapedSuffix10] <;> rfl
  exact wrJReadAt 9 _ _ _ cursor
    ((nextBracesAndSeparators 9 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10)).2.2.2)

private theorem wrJDistinctEscapedScan10 :
    scanQ ((literal "\"\\u0069D\"") ++ (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19) =
      some ((literal "\"\\u0069D\""), (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19) := rfl

private theorem wrJDistinctEscapedWell10 :
    wireString (literal "\"\\u0069D\"") = true := rfl

private theorem wrJDistinctEscapedRead10 :
    coreRead (literal "\"\\u0069D\"") = some (literal "iD") := rfl

private theorem wrJDistinctEscapedStep10 :
    next ⟨10, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10⟩ =
      .success (tokenLook ⟨.str, (literal "\"\\u0069D\""), 10⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19)) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10 = (literal "\"\\u0069D\"") ++ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19) := by
    rw [wrJDistinctEscapedSuffix10, wrJDistinctEscapedSuffix19] <;> rfl
  exact wrJReadAt 10 _ _ _ cursor
    (wrJNextQuote 10 ((literal "\"\\u0069D\"").drop 1) ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19) wrJDistinctEscapedScan10)

private theorem wrJDistinctEscapedStep19 :
    next ⟨19, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19⟩ =
      .success (tokenLook ⟨.colon, [58], 19⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 20)) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19 = [58] ++ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 20) := by
    rw [wrJDistinctEscapedSuffix19, wrJDistinctEscapedSuffix20] <;> rfl
  exact wrJReadAt 19 _ _ _ cursor
    ((nextBracesAndSeparators 19 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 20)).2.2.1)

private theorem wrJDistinctEscapedScan20 :
    scanQ ((literal "\"B\"") ++ (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23) =
      some ((literal "\"B\""), (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23) := rfl

private theorem wrJDistinctEscapedWell20 :
    wireString (literal "\"B\"") = true := rfl

private theorem wrJDistinctEscapedRead20 :
    coreRead (literal "\"B\"") = some (literal "B") := rfl

private theorem wrJDistinctEscapedStep20 :
    next ⟨20, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 20⟩ =
      .success (tokenLook ⟨.str, (literal "\"B\""), 20⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23)) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 20 = (literal "\"B\"") ++ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23) := by
    rw [wrJDistinctEscapedSuffix20, wrJDistinctEscapedSuffix23] <;> rfl
  exact wrJReadAt 20 _ _ _ cursor
    (wrJNextQuote 20 ((literal "\"B\"").drop 1) ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23) wrJDistinctEscapedScan20)

private theorem wrJDistinctEscapedStep23 :
    next ⟨23, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 23⟩ []) := by
  have cursor : (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23 = [125] ++ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 24) := by
    rw [wrJDistinctEscapedSuffix23, wrJDistinctEscapedSuffix24] <;> rfl
  exact wrJReadAt 23 _ _ _ cursor
    ((nextBracesAndSeparators 23 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 24)).2.1)

private theorem wrJDistinctEscapedStep24 :
    next ⟨24, (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 24⟩ =
      .success (tokenLook ⟨.eof, [], 24⟩ [] (some .eof)) := by
  exact wrJReadAt 24 _ _ _ wrJDistinctEscapedSuffix24
    ((nextEnd 24 []).1)

private theorem wrJDistinctEscapedAtom6 :
    wireValue 23 1 1 (tokenLook ⟨.str, (literal "\"A\""), 6⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9)) =
      .success (⟨2, 1, []⟩, ⟨9, ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9)⟩) ∧
    coreValue 23 1 (tokenLook ⟨.str, (literal "\"A\""), 6⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9)) =
      .success (J.str (literal "A"), ⟨1, 1, []⟩, tokenLook ⟨.comma, [44], 9⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10)) := by
  exact stringPasses 22 1 1 6 (literal "\"A\"")
    (literal "A") ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9) (tokenLook ⟨.comma, [44], 9⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10))
    (by decide) wrJDistinctEscapedWell6 wrJDistinctEscapedRead6 wrJDistinctEscapedStep9

private theorem wrJDistinctEscapedAtom20 :
    wireValue 22 1 2 (tokenLook ⟨.str, (literal "\"B\""), 20⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23)) =
      .success (⟨3, 1, []⟩, ⟨23, ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23)⟩) ∧
    coreValue 22 1 (tokenLook ⟨.str, (literal "\"B\""), 20⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23)) =
      .success (J.str (literal "B"), ⟨1, 1, []⟩, tokenLook ⟨.closeBrace, [125], 23⟩ []) := by
  exact stringPasses 21 1 2 20 (literal "\"B\"")
    (literal "B") ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23) (tokenLook ⟨.closeBrace, [125], 23⟩ [])
    (by decide) wrJDistinctEscapedWell20 wrJDistinctEscapedRead20 wrJDistinctEscapedStep23

private theorem wrJDistinctEscapedWire0 :
    wireValue 25 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1)) =
      .success (⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]⟩, ⟨24, []⟩) := by
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6)
  let at6 := tokenLook ⟨.str, (literal "\"A\""), 6⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9)
  let at9 := tokenLook ⟨.comma, [44], 9⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10)
  let at10 := tokenLook ⟨.str, (literal "\"\\u0069D\""), 10⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19)
  let at19 := tokenLook ⟨.colon, [58], 19⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 20)
  let at20 := tokenLook ⟨.str, (literal "\"B\""), 20⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23)
  let at23 := tokenLook ⟨.closeBrace, [125], 23⟩ []
  have key10 : wireKey at10 [literal "id"] = .success (literal "iD") := by
    exact wireKeyAccepted 10 (literal "\"\\u0069D\"") (literal "iD") ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19) [literal "id"]
      wrJDistinctEscapedWell10 (by decide) (by decide) wrJDistinctEscapedRead10
      (asciiCanonical (literal "iD") rfl) (by decide)
  have members10 := wireLastMember 22 1 2 [literal "id"]
    at10 at19 at20 at23 (literal "iD") ⟨3, 1, []⟩ ⟨23, ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23)⟩
    key10 wrJDistinctEscapedStep19 rfl wrJDistinctEscapedStep20 wrJDistinctEscapedAtom20.1 wrJDistinctEscapedStep23 rfl
  have key1 : wireKey at1 [] = .success (literal "id") := by
    exact wrJLiteralWireKey "id" wrJNameId 1 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6) []
      (by decide) (by decide)
  have members1 := wireMoreMembers 23 1 1 []
    at1 at5 at6 at9 at10 (literal "id") ⟨2, 1, []⟩
    ⟨3, 1, [namedEvent 1 "iD" 2]⟩ ⟨9, ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9)⟩ ⟨24, []⟩
    key1 wrJDistinctEscapedStep5 rfl wrJDistinctEscapedStep6 wrJDistinctEscapedAtom6.1
    wrJDistinctEscapedStep9 rfl wrJDistinctEscapedStep10 members10
  exact wireNonemptyObject 24 0 0 0 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1) at1
    ⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]⟩ ⟨24, []⟩ (by decide) (by decide) wrJDistinctEscapedStep1
    (show K.str ≠ K.closeBrace by decide) members1

private theorem wrJDistinctEscapedCore0 :
    coreValue 25 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1)) =
      .success (J.obj [(literal "id", J.str (literal "A")), (literal "iD", J.str (literal "B"))], ⟨0, 1, [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]⟩,
        tokenLook ⟨.eof, [], 24⟩ [] (some .eof)) := by
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6)
  let at6 := tokenLook ⟨.str, (literal "\"A\""), 6⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 9)
  let at9 := tokenLook ⟨.comma, [44], 9⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 10)
  let at10 := tokenLook ⟨.str, (literal "\"\\u0069D\""), 10⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 19)
  let at19 := tokenLook ⟨.colon, [58], 19⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 20)
  let at20 := tokenLook ⟨.str, (literal "\"B\""), 20⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 23)
  let at23 := tokenLook ⟨.closeBrace, [125], 23⟩ []
  let at24 := tokenLook ⟨.eof, [], 24⟩ [] (some .eof)
  have members10 := coreLastMember 22 1 [(literal "id", J.str (literal "A"))] true
    at10 at19 at20 at23 (literal "iD") (J.str (literal "B")) ⟨1, 1, []⟩
    rfl wrJDistinctEscapedRead10 wrJDistinctEscapedStep19 rfl wrJDistinctEscapedStep20 wrJDistinctEscapedAtom20.2 rfl (by decide)
  have members1 := coreMoreMembers 23 1 [] [(literal "id", J.str (literal "A")), (literal "iD", J.str (literal "B"))] false false
    at1 at5 at6 at9 at10 at23 (literal "id") (J.str (literal "A"))
    ⟨1, 1, []⟩ 1 [namedEvent 1 "iD" 2]
    rfl (nextLiteralKey "id" wrJNameId 1 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 6)).2.2 wrJDistinctEscapedStep5 rfl wrJDistinctEscapedStep6 wrJDistinctEscapedAtom6.2
    rfl (by decide) wrJDistinctEscapedStep10 members10
  exact coreObject 24 0 0 ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1) at1 at23 at24
    [(literal "id", J.str (literal "A")), (literal "iD", J.str (literal "B"))] 1 [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]
    (by decide) wrJDistinctEscapedStep1 members1 rfl wrJDistinctEscapedStep24

private theorem wrJDistinctEscapedHead :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").head? = some 123 := rfl

private theorem wrJDistinctEscapedLength :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").length = 24 := rfl

private theorem wrJDistinctEscapedCanonical :
    CanonicalUtf8 (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") := asciiCanonical (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") rfl

private theorem wrJDistinctEscapedBound :
    (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").length ≤ 65536 := by
  rw [wrJDistinctEscapedLength] <;> decide

private theorem wrJDistinctEscapedPasses :
    preflight 65536 (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") = .success (⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]⟩, ⟨.eof, [], 24⟩) ∧
    parseCore (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") = .success (J.obj [(literal "id", J.str (literal "A")), (literal "iD", J.str (literal "B"))], ⟨0, 1, [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]⟩, ⟨.eof, [], 24⟩) ∧
    wireObject 65536 (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") = .success (J.obj [(literal "id", J.str (literal "A")), (literal "iD", J.str (literal "B"))]) := by
  exact parseFinishFromWalks (literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}") 65536 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}").drop 1))
    ⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]⟩
    ⟨0, 1, [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]⟩
    [(literal "id", J.str (literal "A")), (literal "iD", J.str (literal "B"))]
    wrJDistinctEscapedHead wrJDistinctEscapedCanonical wrJDistinctEscapedBound wrJDistinctEscapedStep0
    wrJDistinctEscapedWire0 wrJDistinctEscapedCore0

private theorem distinctEscapedKeyControl :
    let b := literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}"
    let entries : List (Bytes × J) := [(literal "id", .str [65]), (literal "iD", .str [66])]
    let events := [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]
    preflight 65536 b = .success (⟨3, 1, events⟩, ⟨.eof, [], 24⟩) ∧
    parseCore b = .success (.obj entries, ⟨0, 1, events⟩, ⟨.eof, [], 24⟩) := by
  exact ⟨wrJDistinctEscapedPasses.1, wrJDistinctEscapedPasses.2.1⟩

private theorem wrJLocalKeySuffix0 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 0 =
      [123] ++ (literal "\"id\"") ++ [58] ++
        [123] ++ (literal "\"id\"") ++ [58] ++
        (literal "\"A\"") ++ [125] ++ [125] ++
        [] := rfl

private theorem wrJLocalKeySuffix1 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 1 =
      (literal "\"id\"") ++ [58] ++ [123] ++
        (literal "\"id\"") ++ [58] ++ (literal "\"A\"") ++
        [125] ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") [123] _ 0 1
    wrJLocalKeySuffix0 rfl

private theorem wrJLocalKeySuffix5 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 5 =
      [58] ++ [123] ++ (literal "\"id\"") ++
        [58] ++ (literal "\"A\"") ++ [125] ++
        [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") (literal "\"id\"") _ 1 5
    wrJLocalKeySuffix1 rfl

private theorem wrJLocalKeySuffix6 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 6 =
      [123] ++ (literal "\"id\"") ++ [58] ++
        (literal "\"A\"") ++ [125] ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") [58] _ 5 6
    wrJLocalKeySuffix5 rfl

private theorem wrJLocalKeySuffix7 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 7 =
      (literal "\"id\"") ++ [58] ++ (literal "\"A\"") ++
        [125] ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") [123] _ 6 7
    wrJLocalKeySuffix6 rfl

private theorem wrJLocalKeySuffix11 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 11 =
      [58] ++ (literal "\"A\"") ++ [125] ++
        [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") (literal "\"id\"") _ 7 11
    wrJLocalKeySuffix7 rfl

private theorem wrJLocalKeySuffix12 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 12 =
      (literal "\"A\"") ++ [125] ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") [58] _ 11 12
    wrJLocalKeySuffix11 rfl

private theorem wrJLocalKeySuffix15 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 15 =
      [125] ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") (literal "\"A\"") _ 12 15
    wrJLocalKeySuffix12 rfl

private theorem wrJLocalKeySuffix16 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 16 =
      [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") [125] _ 15 16
    wrJLocalKeySuffix15 rfl

private theorem wrJLocalKeySuffix17 :
    (literal "{\"id\":{\"id\":\"A\"}}").drop 17 =
      [] :=
  wrJDropChunk (literal "{\"id\":{\"id\":\"A\"}}") [125] _ 16 17
    wrJLocalKeySuffix16 rfl

private theorem wrJLocalKeyStep0 :
    next ⟨0, (literal "{\"id\":{\"id\":\"A\"}}").drop 0⟩ =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 1)) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 0 = [123] ++ ((literal "{\"id\":{\"id\":\"A\"}}").drop 1) := by
    rw [wrJLocalKeySuffix0, wrJLocalKeySuffix1] <;> rfl
  exact wrJReadAt 0 _ _ _ cursor
    ((nextBracesAndSeparators 0 ((literal "{\"id\":{\"id\":\"A\"}}").drop 1)).1)

private theorem wrJLocalKeyStep1 :
    next ⟨1, (literal "{\"id\":{\"id\":\"A\"}}").drop 1⟩ =
      .success (tokenLook ⟨.str, (literal "\"id\""), 1⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 5)) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 1 = (literal "\"id\"") ++ (58 :: ((literal "{\"id\":{\"id\":\"A\"}}").drop 6)) := by
    rw [wrJLocalKeySuffix1, wrJLocalKeySuffix6] <;> rfl
  exact wrJReadAt 1 _ _ _ cursor
    ((nextLiteralKey "id" wrJNameId 1 ((literal "{\"id\":{\"id\":\"A\"}}").drop 6)).1)

private theorem wrJLocalKeyStep5 :
    next ⟨5, (literal "{\"id\":{\"id\":\"A\"}}").drop 5⟩ =
      .success (tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 6)) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 5 = [58] ++ ((literal "{\"id\":{\"id\":\"A\"}}").drop 6) := by
    rw [wrJLocalKeySuffix5, wrJLocalKeySuffix6] <;> rfl
  exact wrJReadAt 5 _ _ _ cursor
    ((nextBracesAndSeparators 5 ((literal "{\"id\":{\"id\":\"A\"}}").drop 6)).2.2.1)

private theorem wrJLocalKeyStep6 :
    next ⟨6, (literal "{\"id\":{\"id\":\"A\"}}").drop 6⟩ =
      .success (tokenLook ⟨.openBrace, [123], 6⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 7)) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 6 = [123] ++ ((literal "{\"id\":{\"id\":\"A\"}}").drop 7) := by
    rw [wrJLocalKeySuffix6, wrJLocalKeySuffix7] <;> rfl
  exact wrJReadAt 6 _ _ _ cursor
    ((nextBracesAndSeparators 6 ((literal "{\"id\":{\"id\":\"A\"}}").drop 7)).1)

private theorem wrJLocalKeyStep7 :
    next ⟨7, (literal "{\"id\":{\"id\":\"A\"}}").drop 7⟩ =
      .success (tokenLook ⟨.str, (literal "\"id\""), 7⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 11)) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 7 = (literal "\"id\"") ++ (58 :: ((literal "{\"id\":{\"id\":\"A\"}}").drop 12)) := by
    rw [wrJLocalKeySuffix7, wrJLocalKeySuffix12] <;> rfl
  exact wrJReadAt 7 _ _ _ cursor
    ((nextLiteralKey "id" wrJNameId 7 ((literal "{\"id\":{\"id\":\"A\"}}").drop 12)).1)

private theorem wrJLocalKeyStep11 :
    next ⟨11, (literal "{\"id\":{\"id\":\"A\"}}").drop 11⟩ =
      .success (tokenLook ⟨.colon, [58], 11⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 12)) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 11 = [58] ++ ((literal "{\"id\":{\"id\":\"A\"}}").drop 12) := by
    rw [wrJLocalKeySuffix11, wrJLocalKeySuffix12] <;> rfl
  exact wrJReadAt 11 _ _ _ cursor
    ((nextBracesAndSeparators 11 ((literal "{\"id\":{\"id\":\"A\"}}").drop 12)).2.2.1)

private theorem wrJLocalKeyScan12 :
    scanQ ((literal "\"A\"") ++ (literal "{\"id\":{\"id\":\"A\"}}").drop 15) =
      some ((literal "\"A\""), (literal "{\"id\":{\"id\":\"A\"}}").drop 15) := rfl

private theorem wrJLocalKeyWell12 :
    wireString (literal "\"A\"") = true := rfl

private theorem wrJLocalKeyRead12 :
    coreRead (literal "\"A\"") = some (literal "A") := rfl

private theorem wrJLocalKeyStep12 :
    next ⟨12, (literal "{\"id\":{\"id\":\"A\"}}").drop 12⟩ =
      .success (tokenLook ⟨.str, (literal "\"A\""), 12⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 15)) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 12 = (literal "\"A\"") ++ ((literal "{\"id\":{\"id\":\"A\"}}").drop 15) := by
    rw [wrJLocalKeySuffix12, wrJLocalKeySuffix15] <;> rfl
  exact wrJReadAt 12 _ _ _ cursor
    (wrJNextQuote 12 ((literal "\"A\"").drop 1) ((literal "{\"id\":{\"id\":\"A\"}}").drop 15) wrJLocalKeyScan12)

private theorem wrJLocalKeyStep15 :
    next ⟨15, (literal "{\"id\":{\"id\":\"A\"}}").drop 15⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 15⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 16)) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 15 = [125] ++ ((literal "{\"id\":{\"id\":\"A\"}}").drop 16) := by
    rw [wrJLocalKeySuffix15, wrJLocalKeySuffix16] <;> rfl
  exact wrJReadAt 15 _ _ _ cursor
    ((nextBracesAndSeparators 15 ((literal "{\"id\":{\"id\":\"A\"}}").drop 16)).2.1)

private theorem wrJLocalKeyStep16 :
    next ⟨16, (literal "{\"id\":{\"id\":\"A\"}}").drop 16⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 16⟩ []) := by
  have cursor : (literal "{\"id\":{\"id\":\"A\"}}").drop 16 = [125] ++ ((literal "{\"id\":{\"id\":\"A\"}}").drop 17) := by
    rw [wrJLocalKeySuffix16, wrJLocalKeySuffix17] <;> rfl
  exact wrJReadAt 16 _ _ _ cursor
    ((nextBracesAndSeparators 16 ((literal "{\"id\":{\"id\":\"A\"}}").drop 17)).2.1)

private theorem wrJLocalKeyStep17 :
    next ⟨17, (literal "{\"id\":{\"id\":\"A\"}}").drop 17⟩ =
      .success (tokenLook ⟨.eof, [], 17⟩ [] (some .eof)) := by
  exact wrJReadAt 17 _ _ _ wrJLocalKeySuffix17
    ((nextEnd 17 []).1)

private theorem wrJLocalKeyAtom12 :
    wireValue 14 2 2 (tokenLook ⟨.str, (literal "\"A\""), 12⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 15)) =
      .success (⟨3, 2, []⟩, ⟨15, ((literal "{\"id\":{\"id\":\"A\"}}").drop 15)⟩) ∧
    coreValue 14 2 (tokenLook ⟨.str, (literal "\"A\""), 12⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 15)) =
      .success (J.str (literal "A"), ⟨2, 2, []⟩, tokenLook ⟨.closeBrace, [125], 15⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 16)) := by
  exact stringPasses 13 2 2 12 (literal "\"A\"")
    (literal "A") ((literal "{\"id\":{\"id\":\"A\"}}").drop 15) (tokenLook ⟨.closeBrace, [125], 15⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 16))
    (by decide) wrJLocalKeyWell12 wrJLocalKeyRead12 wrJLocalKeyStep15

private theorem wrJLocalKeyWire6 :
    wireValue 16 1 1 (tokenLook ⟨.openBrace, [123], 6⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 7)) =
      .success (⟨3, 2, [namedEvent 2 "id" 1]⟩, ⟨16, ((literal "{\"id\":{\"id\":\"A\"}}").drop 16)⟩) := by
  let at7 := tokenLook ⟨.str, (literal "\"id\""), 7⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 11)
  let at11 := tokenLook ⟨.colon, [58], 11⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 12)
  let at12 := tokenLook ⟨.str, (literal "\"A\""), 12⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 15)
  let at15 := tokenLook ⟨.closeBrace, [125], 15⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 16)
  have key7 : wireKey at7 [] = .success (literal "id") := by
    exact wrJLiteralWireKey "id" wrJNameId 7 ((literal "{\"id\":{\"id\":\"A\"}}").drop 12) []
      (by decide) (by decide)
  have members7 := wireLastMember 14 2 2 []
    at7 at11 at12 at15 (literal "id") ⟨3, 2, []⟩ ⟨15, ((literal "{\"id\":{\"id\":\"A\"}}").drop 15)⟩
    key7 wrJLocalKeyStep11 rfl wrJLocalKeyStep12 wrJLocalKeyAtom12.1 wrJLocalKeyStep15 rfl
  exact wireNonemptyObject 15 1 1 6 ((literal "{\"id\":{\"id\":\"A\"}}").drop 7) at7
    ⟨3, 2, [namedEvent 2 "id" 1]⟩ ⟨16, ((literal "{\"id\":{\"id\":\"A\"}}").drop 16)⟩ (by decide) (by decide) wrJLocalKeyStep7
    (show K.str ≠ K.closeBrace by decide) members7

private theorem wrJLocalKeyCore6 :
    coreValue 16 1 (tokenLook ⟨.openBrace, [123], 6⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 7)) =
      .success (J.obj [(literal "id", J.str (literal "A"))], ⟨1, 2, [namedEvent 2 "id" 1]⟩,
        tokenLook ⟨.closeBrace, [125], 16⟩ []) := by
  let at7 := tokenLook ⟨.str, (literal "\"id\""), 7⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 11)
  let at11 := tokenLook ⟨.colon, [58], 11⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 12)
  let at12 := tokenLook ⟨.str, (literal "\"A\""), 12⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 15)
  let at15 := tokenLook ⟨.closeBrace, [125], 15⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 16)
  let at16 := tokenLook ⟨.closeBrace, [125], 16⟩ []
  have members7 := coreLastMember 14 2 [] false
    at7 at11 at12 at15 (literal "id") (J.str (literal "A")) ⟨2, 2, []⟩
    rfl (nextLiteralKey "id" wrJNameId 7 ((literal "{\"id\":{\"id\":\"A\"}}").drop 12)).2.2 wrJLocalKeyStep11 rfl wrJLocalKeyStep12 wrJLocalKeyAtom12.2 rfl (by decide)
  exact coreObject 15 1 6 ((literal "{\"id\":{\"id\":\"A\"}}").drop 7) at7 at15 at16
    [(literal "id", J.str (literal "A"))] 2 [namedEvent 2 "id" 1]
    (by decide) wrJLocalKeyStep7 members7 rfl wrJLocalKeyStep16

private theorem wrJLocalKeyWire0 :
    wireValue 18 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 1)) =
      .success (⟨3, 2, [namedEvent 1 "id" 1, namedEvent 2 "id" 1]⟩, ⟨17, []⟩) := by
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 6)
  let at6 := tokenLook ⟨.openBrace, [123], 6⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 7)
  let at16 := tokenLook ⟨.closeBrace, [125], 16⟩ []
  have key1 : wireKey at1 [] = .success (literal "id") := by
    exact wrJLiteralWireKey "id" wrJNameId 1 ((literal "{\"id\":{\"id\":\"A\"}}").drop 6) []
      (by decide) (by decide)
  have members1 := wireLastMember 16 1 1 []
    at1 at5 at6 at16 (literal "id") ⟨3, 2, [namedEvent 2 "id" 1]⟩ ⟨16, ((literal "{\"id\":{\"id\":\"A\"}}").drop 16)⟩
    key1 wrJLocalKeyStep5 rfl wrJLocalKeyStep6 wrJLocalKeyWire6 wrJLocalKeyStep16 rfl
  exact wireNonemptyObject 17 0 0 0 ((literal "{\"id\":{\"id\":\"A\"}}").drop 1) at1
    ⟨3, 2, [namedEvent 1 "id" 1, namedEvent 2 "id" 1]⟩ ⟨17, []⟩ (by decide) (by decide) wrJLocalKeyStep1
    (show K.str ≠ K.closeBrace by decide) members1

private theorem wrJLocalKeyCore0 :
    coreValue 18 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 1)) =
      .success (J.obj [(literal "id", J.obj [(literal "id", J.str (literal "A"))])], ⟨0, 2, [namedEvent 1 "id" 1, namedEvent 2 "id" 1]⟩,
        tokenLook ⟨.eof, [], 17⟩ [] (some .eof)) := by
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 6)
  let at6 := tokenLook ⟨.openBrace, [123], 6⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 7)
  let at16 := tokenLook ⟨.closeBrace, [125], 16⟩ []
  let at17 := tokenLook ⟨.eof, [], 17⟩ [] (some .eof)
  have members1 := coreLastMember 16 1 [] false
    at1 at5 at6 at16 (literal "id") (J.obj [(literal "id", J.str (literal "A"))]) ⟨1, 2, [namedEvent 2 "id" 1]⟩
    rfl (nextLiteralKey "id" wrJNameId 1 ((literal "{\"id\":{\"id\":\"A\"}}").drop 6)).2.2 wrJLocalKeyStep5 rfl wrJLocalKeyStep6 wrJLocalKeyCore6 rfl (by decide)
  exact coreObject 17 0 0 ((literal "{\"id\":{\"id\":\"A\"}}").drop 1) at1 at16 at17
    [(literal "id", J.obj [(literal "id", J.str (literal "A"))])] 2 [namedEvent 1 "id" 1, namedEvent 2 "id" 1]
    (by decide) wrJLocalKeyStep1 members1 rfl wrJLocalKeyStep17

private theorem wrJLocalKeyHead :
    (literal "{\"id\":{\"id\":\"A\"}}").head? = some 123 := rfl

private theorem wrJLocalKeyLength :
    (literal "{\"id\":{\"id\":\"A\"}}").length = 17 := rfl

private theorem wrJLocalKeyCanonical :
    CanonicalUtf8 (literal "{\"id\":{\"id\":\"A\"}}") := asciiCanonical (literal "{\"id\":{\"id\":\"A\"}}") rfl

private theorem wrJLocalKeyBound :
    (literal "{\"id\":{\"id\":\"A\"}}").length ≤ 65536 := by
  rw [wrJLocalKeyLength] <;> decide

private theorem wrJLocalKeyPasses :
    preflight 65536 (literal "{\"id\":{\"id\":\"A\"}}") = .success (⟨3, 2, [namedEvent 1 "id" 1, namedEvent 2 "id" 1]⟩, ⟨.eof, [], 17⟩) ∧
    parseCore (literal "{\"id\":{\"id\":\"A\"}}") = .success (J.obj [(literal "id", J.obj [(literal "id", J.str (literal "A"))])], ⟨0, 2, [namedEvent 1 "id" 1, namedEvent 2 "id" 1]⟩, ⟨.eof, [], 17⟩) ∧
    wireObject 65536 (literal "{\"id\":{\"id\":\"A\"}}") = .success (J.obj [(literal "id", J.obj [(literal "id", J.str (literal "A"))])]) := by
  exact parseFinishFromWalks (literal "{\"id\":{\"id\":\"A\"}}") 65536 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":{\"id\":\"A\"}}").drop 1))
    ⟨3, 2, [namedEvent 1 "id" 1, namedEvent 2 "id" 1]⟩
    ⟨0, 2, [namedEvent 1 "id" 1, namedEvent 2 "id" 1]⟩
    [(literal "id", J.obj [(literal "id", J.str (literal "A"))])]
    wrJLocalKeyHead wrJLocalKeyCanonical wrJLocalKeyBound wrJLocalKeyStep0
    wrJLocalKeyWire0 wrJLocalKeyCore0

private theorem localKeyControl :
    let b := literal "{\"id\":{\"id\":\"A\"}}"
    let j := J.obj [(literal "id", .obj [(literal "id", .str [65])])]
    let events := [namedEvent 1 "id" 1, namedEvent 2 "id" 1]
    preflight 65536 b = .success (⟨3, 2, events⟩, ⟨.eof, [], 17⟩) ∧
    parseCore b = .success (j, ⟨0, 2, events⟩, ⟨.eof, [], 17⟩) := by
  exact ⟨wrJLocalKeyPasses.1, wrJLocalKeyPasses.2.1⟩

private theorem wrJNonAsciiDuplicateStart :
    next (tokenizerStart ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}")) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1)) := wrJStartObject ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}") (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1) rfl

private theorem wrJNonAsciiDuplicateFuel :
    ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").length + 1 = 20 + 4 := rfl

private theorem wrJNonAsciiDuplicateStep1 :
    next ⟨1, ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1⟩ =
      .success (tokenLook ⟨.str, [34, 195, 169, 34], 1⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 5)) := by
  have suffix : ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1 =
      [34, 195, 169, 34] ++ ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 5 := rfl
  exact wrJReadAt 1 _ _ _ suffix
    (wrJNextQuote 1 [195, 169, 34] (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 5) rfl)

private theorem wrJNonAsciiDuplicateStep5 :
    next ⟨5, ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 5⟩ =
      .success (tokenLook ⟨.colon, [58], 5⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 6)) := by
  have suffix : ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 5 =
      58 :: ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 6 := rfl
  exact wrJReadAt 5 _ _ _ suffix
    ((nextBracesAndSeparators 5 (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 6 : Bytes)).2.2.1)

private theorem wrJNonAsciiDuplicateStep6 :
    next ⟨6, ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 6⟩ =
      .success (tokenLook ⟨.str, [34, 65, 34], 6⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 9)) := by
  have suffix : ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 6 =
      [34, 65, 34] ++ ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 9 := rfl
  exact wrJReadAt 6 _ _ _ suffix
    (wrJNextQuote 6 [65, 34] (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 9) rfl)

private theorem wrJNonAsciiDuplicateStep9 :
    next ⟨9, ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 9⟩ =
      .success (tokenLook ⟨.comma, [44], 9⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 10)) := by
  have suffix : ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 9 =
      44 :: ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 10 := rfl
  exact wrJReadAt 9 _ _ _ suffix
    ((nextBracesAndSeparators 9 (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 10 : Bytes)).2.2.2)

private theorem wrJNonAsciiDuplicateStep10 :
    next ⟨10, ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 10⟩ =
      .success (tokenLook ⟨.str, [34, 92, 117, 48, 48, 101, 57, 34], 10⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 18)) := by
  have suffix : ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 10 =
      [34, 92, 117, 48, 48, 101, 57, 34] ++ ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 18 := rfl
  exact wrJReadAt 10 _ _ _ suffix
    (wrJNextQuote 10 [92, 117, 48, 48, 101, 57, 34] (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 18) rfl)

private theorem wrJNonAsciiDuplicateWireKey1 :
    wireKey (tokenLook ⟨.str, [34, 195, 169, 34], 1⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 5)) [] =
      .success [195, 169] := by
  have decoded : coreRead [34, 195, 169, 34] = some [195, 169] := rfl
  have canonical : CanonicalUtf8 [195, 169] := (frozenUtf8Validity [195, 169]).1 rfl
  exact wireKeyAccepted 1 [34, 195, 169, 34] [195, 169] (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 5) []
    rfl (by decide) (by decide) decoded canonical (by decide)

private theorem wrJNonAsciiDuplicateWireKey10 :
    wireKey (tokenLook ⟨.str, [34, 92, 117, 48, 48, 101, 57, 34], 10⟩
      (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 18)) [[195, 169]] = .refuse .duplicate 10 := by
  let raw : Bytes := [34, 92, 117, 48, 48, 101, 57, 34]
  let key : Bytes := [195, 169]
  let keys : List Bytes := [key]
  let look := tokenLook ⟨.str, raw, 10⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 18)
  have start : look.token.start = 10 := rfl
  have well : wireString raw = true := rfl
  have tokenOK : ¬ ((none : Option TokenError) ≠ none ∨ K.str ≠ .str ∨
      wireString raw = false) := by
    rewrite [well]
    decide
  have width : ¬ 512 < raw.length :=
    show ¬ 512 < ([34, 92, 117, 48, 48, 101, 57, 34] : Bytes).length from by decide
  have room : keys.length ≠ 128 :=
    show ([[195, 169]] : List Bytes).length ≠ 128 from by decide
  have read : coreRead raw = some key := rfl
  have valid : frozenUtf8Valid key = true := rfl
  have duplicate : key ∈ keys := List.mem_cons.mpr (Or.inl rfl)
  change (if (none : Option TokenError) ≠ none ∨ K.str ≠ .str ∨ wireString raw = false then
      Step.refuse .key look.token.start
    else if 512 < raw.length then Step.refuse .keyWidth look.token.start
    else if keys.length = 128 then Step.refuse .keyCount look.token.start
    else match coreRead raw with
      | none => Step.outside
      | some decoded =>
        if !frozenUtf8Valid decoded then Step.refuse .keyUtf8 look.token.start
        else if decoded ∈ keys then Step.refuse .duplicate look.token.start
        else Step.success decoded) = _
  rewrite [ite_eq_right tokenOK, ite_eq_right width, ite_eq_right room, read]
  change (if !frozenUtf8Valid key then Step.refuse .keyUtf8 look.token.start
    else if key ∈ keys then Step.refuse .duplicate look.token.start else Step.success key) = _
  rewrite [valid]
  rw [ite_eq_right (show ¬ ((!true) = true) from by decide), ite_eq_left duplicate, start]

private theorem wrJNonAsciiDuplicateWireSymbolic (q : Nat) :
    wireValue (q + 4) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1)) =
      .refuse .duplicate 10 := by
  let b : Bytes := ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}")
  let at1 := tokenLook ⟨.str, [34, 195, 169, 34], 1⟩ (b.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (b.drop 9)
  let at9 := tokenLook ⟨.comma, [44], 9⟩ (b.drop 10)
  let at10 := tokenLook ⟨.str, [34, 92, 117, 48, 48, 101, 57, 34], 10⟩ (b.drop 18)
  have afterKey : at1.after = ⟨5, b.drop 5⟩ := rfl
  have afterColon : at5.after = ⟨6, b.drop 6⟩ := rfl
  have afterComma : at9.after = ⟨10, b.drop 10⟩ := rfl
  have atomCursor : (⟨6 + ([34, 65, 34] : Bytes).length, b.drop 9⟩ : C) = ⟨9, b.drop 9⟩ := rfl
  have colon := (congrArg next afterKey).trans wrJNonAsciiDuplicateStep5
  have first := (congrArg next afterColon).trans wrJNonAsciiDuplicateStep6
  have comma := (congrArg next atomCursor).trans wrJNonAsciiDuplicateStep9
  have following := (congrArg next afterComma).trans wrJNonAsciiDuplicateStep10
  have child : wireValue (q + 2) 1 1 at6 = .success (⟨2, 1, []⟩, ⟨9, b.drop 9⟩) :=
    (stringPasses (q + 1) 1 1 6 [34, 65, 34] [65] (b.drop 9) at9
      (by decide) rfl rfl comma).1.trans
        (congrArg (fun rest => Step.success ((⟨2, 1, []⟩ : W), rest)) atomCursor)
  have tail := wireMemberKeyRefuses (q + 1) 1 2 [[195, 169]] at10 .duplicate 10
    wrJNonAsciiDuplicateWireKey10
  have members := wireMoreRefuses (q + 2) 1 1 [] at1 at5 at6 at9 at10 [195, 169]
    2 1 [] ⟨9, b.drop 9⟩ .duplicate 10 wrJNonAsciiDuplicateWireKey1 colon rfl first
    child wrJNonAsciiDuplicateStep9 rfl following tail
  exact wireObjectRefuses (q + 3) 0 0 0 (b.drop 1) at1 .duplicate 10
    (by decide) (by decide) wrJNonAsciiDuplicateStep1 (show K.str ≠ K.closeBrace from by decide) members

private theorem wrJNonAsciiDuplicateWireWalk :
    wireValue (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1)) = .refuse .duplicate 10 := by
  rewrite [wrJNonAsciiDuplicateFuel]
  exact wrJNonAsciiDuplicateWireSymbolic 20

private theorem wrJNonAsciiDuplicateWire :
    preflight 65536 ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}") = .refuse .duplicate 10 :=
  wrJWireRefusal ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}") _ .duplicate 10 65536 rfl (by decide) rfl rfl
    wrJNonAsciiDuplicateStart wrJNonAsciiDuplicateWireWalk

private theorem wrJNonAsciiDuplicateStep18 :
    let b : Bytes := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
    next ⟨18, b.drop 18⟩ = .success (tokenLook ⟨.colon, [58], 18⟩ (b.drop 19)) := by
  let b : Bytes := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
  have suffix : b.drop 18 = 58 :: b.drop 19 := rfl
  exact wrJReadAt 18 _ _ _ suffix ((nextBracesAndSeparators 18 (b.drop 19)).2.2.1)

private theorem wrJNonAsciiDuplicateStep19 :
    let b : Bytes := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
    next ⟨19, b.drop 19⟩ = .success (tokenLook ⟨.str, [34, 66, 34], 19⟩ (b.drop 22)) := by
  let b : Bytes := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
  have suffix : b.drop 19 = [34, 66, 34] ++ b.drop 22 := rfl
  exact wrJReadAt 19 _ _ _ suffix (wrJNextQuote 19 [66, 34] (b.drop 22) rfl)

private theorem wrJNonAsciiDuplicateStep22 :
    let b : Bytes := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
    next ⟨22, b.drop 22⟩ = .success (tokenLook ⟨.closeBrace, [125], 22⟩ (b.drop 23)) := by
  let b : Bytes := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
  have suffix : b.drop 22 = 125 :: b.drop 23 := rfl
  exact wrJReadAt 22 _ _ _ suffix ((nextBracesAndSeparators 22 (b.drop 23)).2.1)

private theorem wrJNonAsciiDuplicateCoreSymbolic (q : Nat) :
    coreValue (q + 4) 0
      (tokenLook ⟨.openBrace, [123], 0⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1)) =
      .refuse .duplicate 22 := by
  let b : Bytes := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
  let at1 := tokenLook ⟨.str, [34, 195, 169, 34], 1⟩ (b.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (b.drop 9)
  let at9 := tokenLook ⟨.comma, [44], 9⟩ (b.drop 10)
  let at10 := tokenLook ⟨.str, [34, 92, 117, 48, 48, 101, 57, 34], 10⟩ (b.drop 18)
  let at18 := tokenLook ⟨.colon, [58], 18⟩ (b.drop 19)
  let at19 := tokenLook ⟨.str, [34, 66, 34], 19⟩ (b.drop 22)
  let at22 := tokenLook ⟨.closeBrace, [125], 22⟩ (b.drop 23)
  let key : Bytes := [195, 169]
  let entries : List (Bytes × J) := [(key, .str [65])]
  have afterKey1 : at1.after = ⟨5, b.drop 5⟩ := rfl
  have afterColon5 : at5.after = ⟨6, b.drop 6⟩ := rfl
  have afterComma : at9.after = ⟨10, b.drop 10⟩ := rfl
  have afterKey10 : at10.after = ⟨18, b.drop 18⟩ := rfl
  have afterColon18 : at18.after = ⟨19, b.drop 19⟩ := rfl
  have cursorA : (⟨6 + ([34, 65, 34] : Bytes).length, b.drop 9⟩ : C) = ⟨9, b.drop 9⟩ := rfl
  have cursorB : (⟨19 + ([34, 66, 34] : Bytes).length, b.drop 22⟩ : C) = ⟨22, b.drop 22⟩ := rfl
  have colon5 := (congrArg next afterKey1).trans wrJNonAsciiDuplicateStep5
  have firstA := (congrArg next afterColon5).trans wrJNonAsciiDuplicateStep6
  have comma := (congrArg next cursorA).trans wrJNonAsciiDuplicateStep9
  have following := (congrArg next afterComma).trans wrJNonAsciiDuplicateStep10
  have colon18 := (congrArg next afterKey10).trans wrJNonAsciiDuplicateStep18
  have firstB := (congrArg next afterColon18).trans wrJNonAsciiDuplicateStep19
  have close := (congrArg next cursorB).trans wrJNonAsciiDuplicateStep22
  have decoded1 : coreRead at1.token.raw = some key := rfl
  have decoded10 : coreRead at10.token.raw = some key := rfl
  have childA : coreValue (q + 2) 1 at6 = .success (.str [65], ⟨1, 1, []⟩, at9) :=
    (stringPasses (q + 1) 1 1 6 [34, 65, 34] [65] (b.drop 9) at9
      (by decide) rfl rfl comma).2
  have childB : coreValue (q + 1) 1 at19 = .success (.str [66], ⟨1, 1, []⟩, at22) :=
    (stringPasses q 1 2 19 [34, 66, 34] [66] (b.drop 22) at22
      (by decide) rfl rfl close).2
  have commaStart : at9.token.start = 9 := rfl
  have closeStart : at22.token.start = 22 := rfl
  have fresh : key ∉ ([] : List (Bytes × J)).map Prod.fst := by decide
  have duplicate : key ∈ entries.map Prod.fst := by
    change key ∈ [key]
    exact List.mem_cons.mpr (Or.inl rfl)
  have insert : coreInsert key (.str [65]) [] at9.token.start = .success entries := by
    rw [commaStart, coreInsert, ite_eq_right fresh, List.nil_append]
  have refuse : coreInsert key (.str [66]) entries at22.token.start = .refuse .duplicate 22 := by
    rw [closeStart, coreInsert, ite_eq_left duplicate]
  have tail := coreMemberInsertRefuses (q + 1) 1 entries true
    at10 at18 at19 at22 key (.str [66]) ⟨1, 1, []⟩ .duplicate 22
    rfl colon18 decoded10 firstB rfl childB refuse
  have members := coreMoreRefuses (q + 2) 1 [] false
    at1 at5 at6 at9 at10 key (.str [65]) 1 1 [] entries .duplicate 22
    rfl colon5 decoded1 firstA rfl childA insert rfl following tail
  exact coreObjectRefuses (q + 3) 0 0 (b.drop 1) at1 .duplicate 22
    (by decide) wrJNonAsciiDuplicateStep1 members

private theorem wrJNonAsciiDuplicateCoreWalk :
    coreValue (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1)) = .refuse .duplicate 22 := by
  rewrite [wrJNonAsciiDuplicateFuel]
  exact wrJNonAsciiDuplicateCoreSymbolic 20

private theorem wrJNonAsciiDuplicateCore :
    parseCore ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}") = .refuse .duplicate 22 :=
  wrJCoreRefusal ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}") _ .duplicate 22 wrJNonAsciiDuplicateStart wrJNonAsciiDuplicateCoreWalk

private theorem nonAsciiDuplicateControl :
    let b := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
    preflight 65536 b = .refuse .duplicate 10 ∧
    parseCore b = .refuse .duplicate 22 := by
  exact ⟨wrJNonAsciiDuplicateWire, wrJNonAsciiDuplicateCore⟩

private theorem wrJTrailingCommaStart :
    next (tokenizerStart (literal "{\"id\":\"A\",}")) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",}").drop 1)) := wrJStartObject (literal "{\"id\":\"A\",}") ((literal "{\"id\":\"A\",}").drop 1) rfl

private theorem wrJTrailingCommaFuel :
    (literal "{\"id\":\"A\",}").length + 1 = 8 + 4 := rfl

private theorem wrJTrailingCommaStep1 :
    next ⟨1, (literal "{\"id\":\"A\",}").drop 1⟩ =
      .success (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\":\"A\",}").drop 5)) := by
  have suffix : (literal "{\"id\":\"A\",}").drop 1 =
      [34, 105, 100, 34] ++ (literal "{\"id\":\"A\",}").drop 5 := rfl
  exact wrJReadAt 1 _ _ _ suffix
    (wrJNextQuote 1 [105, 100, 34] ((literal "{\"id\":\"A\",}").drop 5) rfl)

private theorem wrJTrailingCommaStep5 :
    next ⟨5, (literal "{\"id\":\"A\",}").drop 5⟩ =
      .success (tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":\"A\",}").drop 6)) := by
  have suffix : (literal "{\"id\":\"A\",}").drop 5 =
      [58] ++ (literal "{\"id\":\"A\",}").drop 6 := rfl
  exact wrJReadAt 5 _ _ _ suffix
    (nextBracesAndSeparators 5 ((literal "{\"id\":\"A\",}").drop 6)).2.2.1

private theorem wrJTrailingCommaStep6 :
    next ⟨6, (literal "{\"id\":\"A\",}").drop 6⟩ =
      .success (tokenLook ⟨.str, [34, 65, 34], 6⟩ ((literal "{\"id\":\"A\",}").drop 9)) := by
  have suffix : (literal "{\"id\":\"A\",}").drop 6 =
      [34, 65, 34] ++ (literal "{\"id\":\"A\",}").drop 9 := rfl
  exact wrJReadAt 6 _ _ _ suffix
    (wrJNextQuote 6 [65, 34] ((literal "{\"id\":\"A\",}").drop 9) rfl)

private theorem wrJTrailingCommaStep9 :
    next ⟨9, (literal "{\"id\":\"A\",}").drop 9⟩ =
      .success (tokenLook ⟨.comma, [44], 9⟩ ((literal "{\"id\":\"A\",}").drop 10)) := by
  have suffix : (literal "{\"id\":\"A\",}").drop 9 =
      [44] ++ (literal "{\"id\":\"A\",}").drop 10 := rfl
  exact wrJReadAt 9 _ _ _ suffix
    (nextBracesAndSeparators 9 ((literal "{\"id\":\"A\",}").drop 10)).2.2.2

private theorem wrJTrailingCommaStep10 :
    next ⟨10, (literal "{\"id\":\"A\",}").drop 10⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 10⟩ ((literal "{\"id\":\"A\",}").drop 11)) := by
  have suffix : (literal "{\"id\":\"A\",}").drop 10 =
      [125] ++ (literal "{\"id\":\"A\",}").drop 11 := rfl
  exact wrJReadAt 10 _ _ _ suffix
    (nextBracesAndSeparators 10 ((literal "{\"id\":\"A\",}").drop 11)).2.1

private theorem wrJTrailingCommaWireKey1 :
    wireKey (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\":\"A\",}").drop 5)) [] =
      .success [105, 100] :=
  wireKeyAccepted 1 [34, 105, 100, 34] [105, 100] ((literal "{\"id\":\"A\",}").drop 5) []
    rfl (by decide) (by decide) rfl (asciiCanonical [105, 100] rfl) (by decide)

private theorem wrJTrailingCommaWireKey10 :
    wireKey (tokenLook ⟨.closeBrace, [125], 10⟩ ((literal "{\"id\":\"A\",}").drop 11)) [[105, 100]] =
      .refuse .key 10 := by
  let close := tokenLook ⟨.closeBrace, [125], 10⟩ ((literal "{\"id\":\"A\",}").drop 11)
  have bad : close.error ≠ none ∨ close.token.kind ≠ .str ∨ wireString close.token.raw = false :=
    Or.inr (Or.inl (show K.closeBrace ≠ K.str from by decide))
  change wireKey close [[105, 100]] = .refuse .key 10
  have closeStart : close.token.start = 10 := rfl
  simp only [wireKey, ite_eq_left bad, closeStart]

private theorem wrJTrailingCommaWireSymbolic (q : Nat) :
    wireValue (q + 4) 0 0
      (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",}").drop 1)) =
      .refuse .key 10 := by
  let b := literal "{\"id\":\"A\",}"
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (b.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (b.drop 9)
  let at9 := tokenLook ⟨.comma, [44], 9⟩ (b.drop 10)
  let at10 := tokenLook ⟨.closeBrace, [125], 10⟩ (b.drop 11)
  have afterKey : at1.after = ⟨5, b.drop 5⟩ := rfl
  have afterColon : at5.after = ⟨6, b.drop 6⟩ := rfl
  have afterComma : at9.after = ⟨10, b.drop 10⟩ := rfl
  have atomCursor : (⟨6 + ([34, 65, 34] : Bytes).length, b.drop 9⟩ : C) = ⟨9, b.drop 9⟩ := rfl
  have colon := (congrArg next afterKey).trans wrJTrailingCommaStep5
  have first := (congrArg next afterColon).trans wrJTrailingCommaStep6
  have comma := (congrArg next atomCursor).trans wrJTrailingCommaStep9
  have following := (congrArg next afterComma).trans wrJTrailingCommaStep10
  have child : wireValue (q + 2) 1 1 at6 = .success (⟨2, 1, []⟩, ⟨9, b.drop 9⟩) :=
    (stringPasses (q + 1) 1 1 6 [34, 65, 34] [65] (b.drop 9) at9
      (by decide) rfl rfl comma).1.trans
        (congrArg (fun rest => Step.success ((⟨2, 1, []⟩ : W), rest)) atomCursor)
  have tail := wireMemberKeyRefuses (q + 1) 1 2 [[105, 100]] at10 .key 10 wrJTrailingCommaWireKey10
  have members := wireMoreRefuses (q + 2) 1 1 [] at1 at5 at6 at9 at10 [105, 100]
    2 1 [] ⟨9, b.drop 9⟩ .key 10 wrJTrailingCommaWireKey1 colon rfl first
    child wrJTrailingCommaStep9 rfl following tail
  exact wireObjectRefuses (q + 3) 0 0 0 (b.drop 1) at1 .key 10
    (by decide) (by decide) wrJTrailingCommaStep1 (show K.str ≠ K.closeBrace from by decide) members

private theorem wrJTrailingCommaWireWalk :
    wireValue ((literal "{\"id\":\"A\",}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",}").drop 1)) = .refuse .key 10 := by
  rewrite [wrJTrailingCommaFuel]
  exact wrJTrailingCommaWireSymbolic 8

private theorem wrJTrailingCommaWire :
    preflight 65536 (literal "{\"id\":\"A\",}") = .refuse .key 10 :=
  wrJWireRefusal (literal "{\"id\":\"A\",}") _ .key 10 65536 rfl (by decide) rfl rfl
    wrJTrailingCommaStart wrJTrailingCommaWireWalk

private theorem wrJTrailingCommaCoreSymbolic (q : Nat) :
    coreValue (q + 4) 0
      (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",}").drop 1)) =
      .refuse .close 10 := by
  let b := literal "{\"id\":\"A\",}"
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (b.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (b.drop 9)
  let at9 := tokenLook ⟨.comma, [44], 9⟩ (b.drop 10)
  let at10 := tokenLook ⟨.closeBrace, [125], 10⟩ (b.drop 11)
  let key : Bytes := [105, 100]
  let entries : List (Bytes × J) := [(key, .str [65])]
  have afterKey : at1.after = ⟨5, b.drop 5⟩ := rfl
  have afterColon : at5.after = ⟨6, b.drop 6⟩ := rfl
  have afterComma : at9.after = ⟨10, b.drop 10⟩ := rfl
  have atomCursor : (⟨6 + ([34, 65, 34] : Bytes).length, b.drop 9⟩ : C) = ⟨9, b.drop 9⟩ := rfl
  have closeStart : at10.token.start = 10 := rfl
  have colon := (congrArg next afterKey).trans wrJTrailingCommaStep5
  have first := (congrArg next afterColon).trans wrJTrailingCommaStep6
  have comma := (congrArg next atomCursor).trans wrJTrailingCommaStep9
  have following := (congrArg next afterComma).trans wrJTrailingCommaStep10
  have decoded : coreRead at1.token.raw = some key := rfl
  have child : coreValue (q + 2) 1 at6 = .success (.str [65], ⟨1, 1, []⟩, at9) :=
    (stringPasses (q + 1) 1 1 6 [34, 65, 34] [65] (b.drop 9) at9
      (by decide) rfl rfl comma).2
  have fresh : key ∉ ([] : List (Bytes × J)).map Prod.fst := by decide
  have members := coreMoreMembers (q + 2) 1 [] entries false true at1 at5 at6 at9 at10 at10
    key (.str [65]) ⟨1, 1, []⟩ 1 [] rfl decoded colon rfl first child rfl fresh following rfl
  have badClose : coreClose at10 true = .refuse .close at10.token.start := by
    unfold coreClose
    exact ite_eq_left rfl
  have refused := coreObjectCloseRefuses (q + 3) 0 0 (b.drop 1) at1 at10
    entries 1 [⟨1, key, 1⟩] true (by decide) wrJTrailingCommaStep1 members badClose
  rw [closeStart] at refused
  exact refused

private theorem wrJTrailingCommaCoreWalk :
    coreValue ((literal "{\"id\":\"A\",}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",}").drop 1)) = .refuse .close 10 := by
  rewrite [wrJTrailingCommaFuel]
  exact wrJTrailingCommaCoreSymbolic 8

private theorem wrJTrailingCommaCore :
    parseCore (literal "{\"id\":\"A\",}") = .refuse .close 10 :=
  wrJCoreRefusal (literal "{\"id\":\"A\",}") _ .close 10 wrJTrailingCommaStart wrJTrailingCommaCoreWalk

private theorem trailingCommaControl :
    let b := literal "{\"id\":\"A\",}"
    preflight 65536 b = .refuse .key 10 ∧ parseCore b = .refuse .close 10 := by
  exact ⟨wrJTrailingCommaWire, wrJTrailingCommaCore⟩

private theorem wrJMissingColonStart :
    next (tokenizerStart (literal "{\"id\",\"A\"}")) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\",\"A\"}").drop 1)) := wrJStartObject (literal "{\"id\",\"A\"}") ((literal "{\"id\",\"A\"}").drop 1) rfl

private theorem wrJMissingColonFuel :
    (literal "{\"id\",\"A\"}").length + 1 = 9 + 2 := rfl

private theorem wrJMissingColonStep1 :
    next ⟨1, (literal "{\"id\",\"A\"}").drop 1⟩ =
      .success (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\",\"A\"}").drop 5)) := by
  have suffix : (literal "{\"id\",\"A\"}").drop 1 =
      [34, 105, 100, 34] ++ (literal "{\"id\",\"A\"}").drop 5 := rfl
  exact wrJReadAt 1 _ _ _ suffix
    (wrJNextQuote 1 [105, 100, 34] ((literal "{\"id\",\"A\"}").drop 5) rfl)

private theorem wrJMissingColonStep5 :
    next ⟨5, (literal "{\"id\",\"A\"}").drop 5⟩ =
      .success (tokenLook ⟨.comma, [44], 5⟩ ((literal "{\"id\",\"A\"}").drop 6)) := by
  have suffix : (literal "{\"id\",\"A\"}").drop 5 =
      [44] ++ (literal "{\"id\",\"A\"}").drop 6 := rfl
  exact wrJReadAt 5 _ _ _ suffix
    (nextBracesAndSeparators 5 ((literal "{\"id\",\"A\"}").drop 6)).2.2.2

private theorem wrJMissingColonWireKey :
    wireKey (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\",\"A\"}").drop 5)) [] =
      .success [105, 100] :=
  wireKeyAccepted 1 [34, 105, 100, 34] [105, 100] ((literal "{\"id\",\"A\"}").drop 5) []
    rfl (by decide) (by decide) rfl (asciiCanonical [105, 100] rfl) (by decide)

private theorem wrJMissingColonWireSymbolic (q : Nat) :
    wireValue (q + 2) 0 0
      (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\",\"A\"}").drop 1)) =
      .refuse .colon 5 := by
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\",\"A\"}").drop 5)
  let at5 := tokenLook ⟨.comma, [44], 5⟩ ((literal "{\"id\",\"A\"}").drop 6)
  have afterKey : at1.after = ⟨5, (literal "{\"id\",\"A\"}").drop 5⟩ := rfl
  have commaStart : at5.token.start = 5 := rfl
  have comma := (congrArg next afterKey).trans wrJMissingColonStep5
  have members := wireColonRefuses q 1 1 [] at1 at5 [105, 100]
    wrJMissingColonWireKey comma (show K.comma ≠ K.colon from by decide)
  rw [commaStart] at members
  exact wireObjectRefuses (q + 1) 0 0 0 ((literal "{\"id\",\"A\"}").drop 1) at1 .colon 5
    (by decide) (by decide) wrJMissingColonStep1 (show K.str ≠ K.closeBrace from by decide) members

private theorem wrJMissingColonWireWalk :
    wireValue ((literal "{\"id\",\"A\"}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\",\"A\"}").drop 1)) = .refuse .colon 5 := by
  rewrite [wrJMissingColonFuel]
  exact wrJMissingColonWireSymbolic 9

private theorem wrJMissingColonWire :
    preflight 65536 (literal "{\"id\",\"A\"}") = .refuse .colon 5 :=
  wrJWireRefusal (literal "{\"id\",\"A\"}") _ .colon 5 65536 rfl (by decide) rfl rfl
    wrJMissingColonStart wrJMissingColonWireWalk

private theorem wrJMissingColonStep6 :
    next ⟨6, (literal "{\"id\",\"A\"}").drop 6⟩ =
      .success (tokenLook ⟨.str, [34, 65, 34], 6⟩ ((literal "{\"id\",\"A\"}").drop 9)) := by
  have suffix : (literal "{\"id\",\"A\"}").drop 6 =
      [34, 65, 34] ++ (literal "{\"id\",\"A\"}").drop 9 := rfl
  exact wrJReadAt 6 _ _ _ suffix
    (wrJNextQuote 6 [65, 34] ((literal "{\"id\",\"A\"}").drop 9) rfl)

private theorem wrJMissingColonCoreSymbolic (q : Nat) :
    coreValue (q + 2) 0
      (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\",\"A\"}").drop 1)) =
      .refuse .colon 5 := by
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\",\"A\"}").drop 5)
  let at5 := tokenLook ⟨.comma, [44], 5⟩ ((literal "{\"id\",\"A\"}").drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ ((literal "{\"id\",\"A\"}").drop 9)
  have afterKey : at1.after = ⟨5, (literal "{\"id\",\"A\"}").drop 5⟩ := rfl
  have afterComma : at5.after = ⟨6, (literal "{\"id\",\"A\"}").drop 6⟩ := rfl
  have commaStart : at5.token.start = 5 := rfl
  have comma := (congrArg next afterKey).trans wrJMissingColonStep5
  have key : coreRead at1.token.raw = some [105, 100] := rfl
  have first := (congrArg next afterComma).trans wrJMissingColonStep6
  have members := coreColonRefuses q 1 [] false at1 at5 at6 [105, 100]
    rfl comma key first (show K.comma ≠ K.colon from by decide)
  rw [commaStart] at members
  exact coreObjectRefuses (q + 1) 0 0 ((literal "{\"id\",\"A\"}").drop 1) at1 .colon 5
    (by decide) wrJMissingColonStep1 members

private theorem wrJMissingColonCoreWalk :
    coreValue ((literal "{\"id\",\"A\"}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\",\"A\"}").drop 1)) = .refuse .colon 5 := by
  rewrite [wrJMissingColonFuel]
  exact wrJMissingColonCoreSymbolic 9

private theorem wrJMissingColonCore :
    parseCore (literal "{\"id\",\"A\"}") = .refuse .colon 5 :=
  wrJCoreRefusal (literal "{\"id\",\"A\"}") _ .colon 5 wrJMissingColonStart wrJMissingColonCoreWalk

private theorem missingColonControl :
    let b := literal "{\"id\",\"A\"}"
    preflight 65536 b = .refuse .colon 5 ∧ parseCore b = .refuse .colon 5 := by
  exact ⟨wrJMissingColonWire, wrJMissingColonCore⟩

private theorem wrJMissingCommaStart :
    next (tokenizerStart (literal "{\"id\":\"A\"\"k\":\"B\"}")) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1)) := wrJStartObject (literal "{\"id\":\"A\"\"k\":\"B\"}") ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1) rfl

private theorem wrJMissingCommaFuel :
    (literal "{\"id\":\"A\"\"k\":\"B\"}").length + 1 = 15 + 3 := rfl

private theorem wrJMissingCommaStep1 :
    next ⟨1, (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1⟩ =
      .success (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 5)) := by
  have suffix : (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1 =
      [34, 105, 100, 34] ++ (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 5 := rfl
  exact wrJReadAt 1 _ _ _ suffix
    (wrJNextQuote 1 [105, 100, 34] ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 5) rfl)

private theorem wrJMissingCommaStep5 :
    next ⟨5, (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 5⟩ =
      .success (tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 6)) := by
  have suffix : (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 5 =
      [58] ++ (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 6 := rfl
  exact wrJReadAt 5 _ _ _ suffix
    (nextBracesAndSeparators 5 ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 6)).2.2.1

private theorem wrJMissingCommaStep6 :
    next ⟨6, (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 6⟩ =
      .success (tokenLook ⟨.str, [34, 65, 34], 6⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 9)) := by
  have suffix : (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 6 =
      [34, 65, 34] ++ (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 9 := rfl
  exact wrJReadAt 6 _ _ _ suffix
    (wrJNextQuote 6 [65, 34] ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 9) rfl)

private theorem wrJMissingCommaStep9 :
    next ⟨9, (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 9⟩ =
      .success (tokenLook ⟨.str, [34, 107, 34], 9⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 12)) := by
  have suffix : (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 9 =
      [34, 107, 34] ++ (literal "{\"id\":\"A\"\"k\":\"B\"}").drop 12 := rfl
  exact wrJReadAt 9 _ _ _ suffix
    (wrJNextQuote 9 [107, 34] ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 12) rfl)

private theorem wrJMissingCommaWireKey :
    wireKey (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 5)) [] =
      .success [105, 100] :=
  wireKeyAccepted 1 [34, 105, 100, 34] [105, 100] ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 5) []
    rfl (by decide) (by decide) rfl (asciiCanonical [105, 100] rfl) (by decide)

private theorem wrJMissingCommaWireSymbolic (q : Nat) :
    wireValue (q + 3) 0 0
      (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1)) =
      .refuse .separator 9 := by
  let b := literal "{\"id\":\"A\"\"k\":\"B\"}"
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (b.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (b.drop 9)
  let at9 := tokenLook ⟨.str, [34, 107, 34], 9⟩ (b.drop 12)
  have afterKey : at1.after = ⟨5, b.drop 5⟩ := rfl
  have afterColon : at5.after = ⟨6, b.drop 6⟩ := rfl
  have atomCursor : (⟨6 + ([34, 65, 34] : Bytes).length, b.drop 9⟩ : C) = ⟨9, b.drop 9⟩ := rfl
  have separatorStart : at9.token.start = 9 := rfl
  have colon := (congrArg next afterKey).trans wrJMissingCommaStep5
  have first := (congrArg next afterColon).trans wrJMissingCommaStep6
  have following := (congrArg next atomCursor).trans wrJMissingCommaStep9
  have child : wireValue (q + 1) 1 1 at6 = .success (⟨2, 1, []⟩, ⟨9, b.drop 9⟩) :=
    (stringPasses q 1 1 6 [34, 65, 34] [65] (b.drop 9) at9
      (by decide) rfl rfl following).1.trans
        (congrArg (fun rest => Step.success ((⟨2, 1, []⟩ : W), rest)) atomCursor)
  have members := wireSeparatorRefuses (q + 1) 1 1 [] at1 at5 at6 at9 [105, 100]
    ⟨2, 1, []⟩ ⟨9, b.drop 9⟩ wrJMissingCommaWireKey colon rfl first child wrJMissingCommaStep9
    (show K.str ≠ K.closeBrace from by decide) (show K.str ≠ K.comma from by decide)
  rw [separatorStart] at members
  exact wireObjectRefuses (q + 2) 0 0 0 (b.drop 1) at1 .separator 9
    (by decide) (by decide) wrJMissingCommaStep1 (show K.str ≠ K.closeBrace from by decide) members

private theorem wrJMissingCommaWireWalk :
    wireValue ((literal "{\"id\":\"A\"\"k\":\"B\"}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1)) = .refuse .separator 9 := by
  rewrite [wrJMissingCommaFuel]
  exact wrJMissingCommaWireSymbolic 15

private theorem wrJMissingCommaWire :
    preflight 65536 (literal "{\"id\":\"A\"\"k\":\"B\"}") = .refuse .separator 9 :=
  wrJWireRefusal (literal "{\"id\":\"A\"\"k\":\"B\"}") _ .separator 9 65536 rfl (by decide) rfl rfl
    wrJMissingCommaStart wrJMissingCommaWireWalk

private theorem wrJCoreCloseWrongKind (look : Look) (wrongKind : look.token.kind ≠ .closeBrace) :
    coreClose look false = .refuse .close look.token.start := by
  unfold coreClose
  exact ite_eq_left (by simpa only [Bool.false_or] using decide_eq_true wrongKind)

private theorem wrJMissingCommaCoreSymbolic (q : Nat) :
    coreValue (q + 3) 0
      (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1)) =
      .refuse .close 9 := by
  let b := literal "{\"id\":\"A\"\"k\":\"B\"}"
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (b.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (b.drop 9)
  let at9 := tokenLook ⟨.str, [34, 107, 34], 9⟩ (b.drop 12)
  let key : Bytes := [105, 100]
  let entries : List (Bytes × J) := [(key, .str [65])]
  have afterKey : at1.after = ⟨5, b.drop 5⟩ := rfl
  have afterColon : at5.after = ⟨6, b.drop 6⟩ := rfl
  have atomCursor : (⟨6 + ([34, 65, 34] : Bytes).length, b.drop 9⟩ : C) = ⟨9, b.drop 9⟩ := rfl
  have closeStart : at9.token.start = 9 := rfl
  have colon := (congrArg next afterKey).trans wrJMissingCommaStep5
  have first := (congrArg next afterColon).trans wrJMissingCommaStep6
  have following := (congrArg next atomCursor).trans wrJMissingCommaStep9
  have decoded : coreRead at1.token.raw = some key := rfl
  have child : coreValue (q + 1) 1 at6 = .success (.str [65], ⟨1, 1, []⟩, at9) :=
    (stringPasses q 1 1 6 [34, 65, 34] [65] (b.drop 9) at9
      (by decide) rfl rfl following).2
  have fresh : key ∉ ([] : List (Bytes × J)).map Prod.fst := by decide
  have insert : coreInsert key (.str [65]) [] at9.token.start = .success entries := by
    rw [closeStart, coreInsert, ite_eq_right fresh, List.nil_append]
  have members := coreNonCommaMember (q + 1) 1 [] entries false at1 at5 at6 at9 key
    (.str [65]) ⟨1, 1, []⟩ rfl colon decoded first rfl child insert
    (show K.str ≠ K.comma from by decide)
  have badClose := wrJCoreCloseWrongKind at9 (show K.str ≠ K.closeBrace from by decide)
  have refused := coreObjectCloseRefuses (q + 2) 0 0 (b.drop 1) at1 at9
    entries 1 [⟨1, key, 1⟩] false (by decide) wrJMissingCommaStep1 members badClose
  rw [closeStart] at refused
  exact refused

private theorem wrJMissingCommaCoreWalk :
    coreValue ((literal "{\"id\":\"A\"\"k\":\"B\"}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1)) = .refuse .close 9 := by
  rewrite [wrJMissingCommaFuel]
  exact wrJMissingCommaCoreSymbolic 15

private theorem wrJMissingCommaCore :
    parseCore (literal "{\"id\":\"A\"\"k\":\"B\"}") = .refuse .close 9 :=
  wrJCoreRefusal (literal "{\"id\":\"A\"\"k\":\"B\"}") _ .close 9 wrJMissingCommaStart wrJMissingCommaCoreWalk

private theorem missingCommaControl :
    let b := literal "{\"id\":\"A\"\"k\":\"B\"}"
    preflight 65536 b = .refuse .separator 9 ∧ parseCore b = .refuse .close 9 := by
  exact ⟨wrJMissingCommaWire, wrJMissingCommaCore⟩

private theorem wrJMissingCloseStart :
    next (tokenizerStart (literal "{\"id\":\"A\"")) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"").drop 1)) := wrJStartObject (literal "{\"id\":\"A\"") ((literal "{\"id\":\"A\"").drop 1) rfl

private theorem wrJMissingCloseFuel :
    (literal "{\"id\":\"A\"").length + 1 = 7 + 3 := rfl

private theorem wrJMissingCloseStep1 :
    next ⟨1, (literal "{\"id\":\"A\"").drop 1⟩ =
      .success (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\":\"A\"").drop 5)) := by
  have suffix : (literal "{\"id\":\"A\"").drop 1 =
      [34, 105, 100, 34] ++ (literal "{\"id\":\"A\"").drop 5 := rfl
  exact wrJReadAt 1 _ _ _ suffix
    (wrJNextQuote 1 [105, 100, 34] ((literal "{\"id\":\"A\"").drop 5) rfl)

private theorem wrJMissingCloseStep5 :
    next ⟨5, (literal "{\"id\":\"A\"").drop 5⟩ =
      .success (tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":\"A\"").drop 6)) := by
  have suffix : (literal "{\"id\":\"A\"").drop 5 =
      [58] ++ (literal "{\"id\":\"A\"").drop 6 := rfl
  exact wrJReadAt 5 _ _ _ suffix
    (nextBracesAndSeparators 5 ((literal "{\"id\":\"A\"").drop 6)).2.2.1

private theorem wrJMissingCloseStep6 :
    next ⟨6, (literal "{\"id\":\"A\"").drop 6⟩ =
      .success (tokenLook ⟨.str, [34, 65, 34], 6⟩ ((literal "{\"id\":\"A\"").drop 9)) := by
  have suffix : (literal "{\"id\":\"A\"").drop 6 =
      [34, 65, 34] ++ (literal "{\"id\":\"A\"").drop 9 := rfl
  exact wrJReadAt 6 _ _ _ suffix
    (wrJNextQuote 6 [65, 34] ((literal "{\"id\":\"A\"").drop 9) rfl)

private theorem wrJMissingCloseStep9 :
    next ⟨9, (literal "{\"id\":\"A\"").drop 9⟩ =
      .success (tokenLook ⟨.eof, [], 9⟩ [] (some .eof)) := by
  have suffix : (literal "{\"id\":\"A\"").drop 9 = [] := rfl
  exact wrJReadAt 9 _ _ _ suffix (nextEnd 9 []).1

private theorem wrJMissingCloseWireKey :
    wireKey (tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ ((literal "{\"id\":\"A\"").drop 5)) [] =
      .success [105, 100] :=
  wireKeyAccepted 1 [34, 105, 100, 34] [105, 100] ((literal "{\"id\":\"A\"").drop 5) []
    rfl (by decide) (by decide) rfl (asciiCanonical [105, 100] rfl) (by decide)

private theorem wrJMissingCloseWireSymbolic (q : Nat) :
    wireValue (q + 3) 0 0
      (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"").drop 1)) =
      .refuse .separator 9 := by
  let b := literal "{\"id\":\"A\""
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (b.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (b.drop 9)
  let at9 := tokenLook ⟨.eof, [], 9⟩ [] (some .eof)
  have afterKey : at1.after = ⟨5, b.drop 5⟩ := rfl
  have afterColon : at5.after = ⟨6, b.drop 6⟩ := rfl
  have atomCursor : (⟨6 + ([34, 65, 34] : Bytes).length, b.drop 9⟩ : C) = ⟨9, b.drop 9⟩ := rfl
  have separatorStart : at9.token.start = 9 := rfl
  have colon := (congrArg next afterKey).trans wrJMissingCloseStep5
  have first := (congrArg next afterColon).trans wrJMissingCloseStep6
  have following := (congrArg next atomCursor).trans wrJMissingCloseStep9
  have child : wireValue (q + 1) 1 1 at6 = .success (⟨2, 1, []⟩, ⟨9, b.drop 9⟩) :=
    (stringPasses q 1 1 6 [34, 65, 34] [65] (b.drop 9) at9
      (by decide) rfl rfl following).1.trans
        (congrArg (fun rest => Step.success ((⟨2, 1, []⟩ : W), rest)) atomCursor)
  have members := wireSeparatorRefuses (q + 1) 1 1 [] at1 at5 at6 at9 [105, 100]
    ⟨2, 1, []⟩ ⟨9, b.drop 9⟩ wrJMissingCloseWireKey colon rfl first child wrJMissingCloseStep9
    (show K.eof ≠ K.closeBrace from by decide) (show K.eof ≠ K.comma from by decide)
  rw [separatorStart] at members
  exact wireObjectRefuses (q + 2) 0 0 0 (b.drop 1) at1 .separator 9
    (by decide) (by decide) wrJMissingCloseStep1 (show K.str ≠ K.closeBrace from by decide) members

private theorem wrJMissingCloseWireWalk :
    wireValue ((literal "{\"id\":\"A\"").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"").drop 1)) = .refuse .separator 9 := by
  rewrite [wrJMissingCloseFuel]
  exact wrJMissingCloseWireSymbolic 7

private theorem wrJMissingCloseWire :
    preflight 65536 (literal "{\"id\":\"A\"") = .refuse .separator 9 :=
  wrJWireRefusal (literal "{\"id\":\"A\"") _ .separator 9 65536 rfl (by decide) rfl rfl
    wrJMissingCloseStart wrJMissingCloseWireWalk

private theorem wrJMissingCloseCoreSymbolic (q : Nat) :
    coreValue (q + 3) 0
      (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"").drop 1)) =
      .refuse .close 9 := by
  let b := literal "{\"id\":\"A\""
  let at1 := tokenLook ⟨.str, [34, 105, 100, 34], 1⟩ (b.drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  let at6 := tokenLook ⟨.str, [34, 65, 34], 6⟩ (b.drop 9)
  let at9 := tokenLook ⟨.eof, [], 9⟩ [] (some .eof)
  let key : Bytes := [105, 100]
  let entries : List (Bytes × J) := [(key, .str [65])]
  have afterKey : at1.after = ⟨5, b.drop 5⟩ := rfl
  have afterColon : at5.after = ⟨6, b.drop 6⟩ := rfl
  have atomCursor : (⟨6 + ([34, 65, 34] : Bytes).length, b.drop 9⟩ : C) = ⟨9, b.drop 9⟩ := rfl
  have closeStart : at9.token.start = 9 := rfl
  have colon := (congrArg next afterKey).trans wrJMissingCloseStep5
  have first := (congrArg next afterColon).trans wrJMissingCloseStep6
  have following := (congrArg next atomCursor).trans wrJMissingCloseStep9
  have decoded : coreRead at1.token.raw = some key := rfl
  have child : coreValue (q + 1) 1 at6 = .success (.str [65], ⟨1, 1, []⟩, at9) :=
    (stringPasses q 1 1 6 [34, 65, 34] [65] (b.drop 9) at9
      (by decide) rfl rfl following).2
  have fresh : key ∉ ([] : List (Bytes × J)).map Prod.fst := by decide
  have insert : coreInsert key (.str [65]) [] at9.token.start = .success entries := by
    rw [closeStart, coreInsert, ite_eq_right fresh, List.nil_append]
  have members := coreNonCommaMember (q + 1) 1 [] entries false at1 at5 at6 at9 key
    (.str [65]) ⟨1, 1, []⟩ rfl colon decoded first rfl child insert
    (show K.eof ≠ K.comma from by decide)
  have badClose := wrJCoreCloseWrongKind at9 (show K.eof ≠ K.closeBrace from by decide)
  have refused := coreObjectCloseRefuses (q + 2) 0 0 (b.drop 1) at1 at9
    entries 1 [⟨1, key, 1⟩] false (by decide) wrJMissingCloseStep1 members badClose
  rw [closeStart] at refused
  exact refused

private theorem wrJMissingCloseCoreWalk :
    coreValue ((literal "{\"id\":\"A\"").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"").drop 1)) = .refuse .close 9 := by
  rewrite [wrJMissingCloseFuel]
  exact wrJMissingCloseCoreSymbolic 7

private theorem wrJMissingCloseCore :
    parseCore (literal "{\"id\":\"A\"") = .refuse .close 9 :=
  wrJCoreRefusal (literal "{\"id\":\"A\"") _ .close 9 wrJMissingCloseStart wrJMissingCloseCoreWalk

private theorem missingCloseControl :
    let b := literal "{\"id\":\"A\""
    preflight 65536 b = .refuse .separator 9 ∧ parseCore b = .refuse .close 9 := by
  exact ⟨wrJMissingCloseWire, wrJMissingCloseCore⟩

private theorem wrJExactLimitSuffix0 :
    (literal "{\"id\":\"T\"}").drop 0 =
      [123] ++ (literal "\"id\"") ++ [58] ++
        (literal "\"T\"") ++ [125] ++
        [] := rfl

private theorem wrJExactLimitSuffix1 :
    (literal "{\"id\":\"T\"}").drop 1 =
      (literal "\"id\"") ++ [58] ++ (literal "\"T\"") ++
        [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"T\"}") [123] _ 0 1
    wrJExactLimitSuffix0 rfl

private theorem wrJExactLimitSuffix5 :
    (literal "{\"id\":\"T\"}").drop 5 =
      [58] ++ (literal "\"T\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"T\"}") (literal "\"id\"") _ 1 5
    wrJExactLimitSuffix1 rfl

private theorem wrJExactLimitSuffix6 :
    (literal "{\"id\":\"T\"}").drop 6 =
      (literal "\"T\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"T\"}") [58] _ 5 6
    wrJExactLimitSuffix5 rfl

private theorem wrJExactLimitSuffix9 :
    (literal "{\"id\":\"T\"}").drop 9 =
      [125] ++
        [] :=
  wrJDropChunk (literal "{\"id\":\"T\"}") (literal "\"T\"") _ 6 9
    wrJExactLimitSuffix6 rfl

private theorem wrJExactLimitSuffix10 :
    (literal "{\"id\":\"T\"}").drop 10 =
      [] :=
  wrJDropChunk (literal "{\"id\":\"T\"}") [125] _ 9 10
    wrJExactLimitSuffix9 rfl

private theorem wrJExactLimitStep0 :
    next ⟨0, (literal "{\"id\":\"T\"}").drop 0⟩ =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"T\"}").drop 1)) := by
  have cursor : (literal "{\"id\":\"T\"}").drop 0 = [123] ++ ((literal "{\"id\":\"T\"}").drop 1) := by
    rw [wrJExactLimitSuffix0, wrJExactLimitSuffix1] <;> rfl
  exact wrJReadAt 0 _ _ _ cursor
    ((nextBracesAndSeparators 0 ((literal "{\"id\":\"T\"}").drop 1)).1)

private theorem wrJExactLimitStep1 :
    next ⟨1, (literal "{\"id\":\"T\"}").drop 1⟩ =
      .success (tokenLook ⟨.str, (literal "\"id\""), 1⟩ ((literal "{\"id\":\"T\"}").drop 5)) := by
  have cursor : (literal "{\"id\":\"T\"}").drop 1 = (literal "\"id\"") ++ (58 :: ((literal "{\"id\":\"T\"}").drop 6)) := by
    rw [wrJExactLimitSuffix1, wrJExactLimitSuffix6] <;> rfl
  exact wrJReadAt 1 _ _ _ cursor
    ((nextLiteralKey "id" wrJNameId 1 ((literal "{\"id\":\"T\"}").drop 6)).1)

private theorem wrJExactLimitStep5 :
    next ⟨5, (literal "{\"id\":\"T\"}").drop 5⟩ =
      .success (tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":\"T\"}").drop 6)) := by
  have cursor : (literal "{\"id\":\"T\"}").drop 5 = [58] ++ ((literal "{\"id\":\"T\"}").drop 6) := by
    rw [wrJExactLimitSuffix5, wrJExactLimitSuffix6] <;> rfl
  exact wrJReadAt 5 _ _ _ cursor
    ((nextBracesAndSeparators 5 ((literal "{\"id\":\"T\"}").drop 6)).2.2.1)

private theorem wrJExactLimitScan6 :
    scanQ ((literal "\"T\"") ++ (literal "{\"id\":\"T\"}").drop 9) =
      some ((literal "\"T\""), (literal "{\"id\":\"T\"}").drop 9) := rfl

private theorem wrJExactLimitWell6 :
    wireString (literal "\"T\"") = true := rfl

private theorem wrJExactLimitRead6 :
    coreRead (literal "\"T\"") = some (literal "T") := rfl

private theorem wrJExactLimitStep6 :
    next ⟨6, (literal "{\"id\":\"T\"}").drop 6⟩ =
      .success (tokenLook ⟨.str, (literal "\"T\""), 6⟩ ((literal "{\"id\":\"T\"}").drop 9)) := by
  have cursor : (literal "{\"id\":\"T\"}").drop 6 = (literal "\"T\"") ++ ((literal "{\"id\":\"T\"}").drop 9) := by
    rw [wrJExactLimitSuffix6, wrJExactLimitSuffix9] <;> rfl
  exact wrJReadAt 6 _ _ _ cursor
    (wrJNextQuote 6 ((literal "\"T\"").drop 1) ((literal "{\"id\":\"T\"}").drop 9) wrJExactLimitScan6)

private theorem wrJExactLimitStep9 :
    next ⟨9, (literal "{\"id\":\"T\"}").drop 9⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 9⟩ []) := by
  have cursor : (literal "{\"id\":\"T\"}").drop 9 = [125] ++ ((literal "{\"id\":\"T\"}").drop 10) := by
    rw [wrJExactLimitSuffix9, wrJExactLimitSuffix10] <;> rfl
  exact wrJReadAt 9 _ _ _ cursor
    ((nextBracesAndSeparators 9 ((literal "{\"id\":\"T\"}").drop 10)).2.1)

private theorem wrJExactLimitStep10 :
    next ⟨10, (literal "{\"id\":\"T\"}").drop 10⟩ =
      .success (tokenLook ⟨.eof, [], 10⟩ [] (some .eof)) := by
  exact wrJReadAt 10 _ _ _ wrJExactLimitSuffix10
    ((nextEnd 10 []).1)

private theorem wrJExactLimitAtom6 :
    wireValue 9 1 1 (tokenLook ⟨.str, (literal "\"T\""), 6⟩ ((literal "{\"id\":\"T\"}").drop 9)) =
      .success (⟨2, 1, []⟩, ⟨9, ((literal "{\"id\":\"T\"}").drop 9)⟩) ∧
    coreValue 9 1 (tokenLook ⟨.str, (literal "\"T\""), 6⟩ ((literal "{\"id\":\"T\"}").drop 9)) =
      .success (J.str (literal "T"), ⟨1, 1, []⟩, tokenLook ⟨.closeBrace, [125], 9⟩ []) := by
  exact stringPasses 8 1 1 6 (literal "\"T\"")
    (literal "T") ((literal "{\"id\":\"T\"}").drop 9) (tokenLook ⟨.closeBrace, [125], 9⟩ [])
    (by decide) wrJExactLimitWell6 wrJExactLimitRead6 wrJExactLimitStep9

private theorem wrJExactLimitWire0 :
    wireValue 11 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"T\"}").drop 1)) =
      .success (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) := by
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ ((literal "{\"id\":\"T\"}").drop 5)
  let at5 := tokenLook ⟨.colon, [58], 5⟩ ((literal "{\"id\":\"T\"}").drop 6)
  let at6 := tokenLook ⟨.str, (literal "\"T\""), 6⟩ ((literal "{\"id\":\"T\"}").drop 9)
  let at9 := tokenLook ⟨.closeBrace, [125], 9⟩ []
  have key1 : wireKey at1 [] = .success (literal "id") := by
    exact wrJLiteralWireKey "id" wrJNameId 1 ((literal "{\"id\":\"T\"}").drop 6) []
      (by decide) (by decide)
  have members1 := wireLastMember 9 1 1 []
    at1 at5 at6 at9 (literal "id") ⟨2, 1, []⟩ ⟨9, ((literal "{\"id\":\"T\"}").drop 9)⟩
    key1 wrJExactLimitStep5 rfl wrJExactLimitStep6 wrJExactLimitAtom6.1 wrJExactLimitStep9 rfl
  exact wireNonemptyObject 10 0 0 0 ((literal "{\"id\":\"T\"}").drop 1) at1
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨10, []⟩ (by decide) (by decide) wrJExactLimitStep1
    (show K.str ≠ K.closeBrace by decide) members1

private theorem wrJGuardAtLimit :
    preflight 10 (literal "{\"id\":\"T\"}") =
      .success (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨.eof, [], 10⟩) := by
  exact wrJWireFinish (literal "{\"id\":\"T\"}") 10 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"T\"}").drop 1)) (tokenLook ⟨.eof, [], 10⟩ [] (some .eof))
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨10, []⟩ rfl (by decide) rfl rfl
    wrJExactLimitStep0 wrJExactLimitWire0 wrJExactLimitStep10

private theorem wrJGuardEmpty :
    preflight 65536 [] = .refuse .empty 0 := rfl

private theorem wrJGuardOverLimit :
    preflight 9 (literal "{\"id\":\"T\"}") = .refuse .limit 0 := rfl

private theorem wrJGuardBom :
    preflight 65536 ([239, 187, 191] ++ literal "{\"id\":\"T\"}") = .refuse .bom 0 := rfl

private theorem wrJGuardUtf8 :
    preflight 65536 (literal "{\"id\":\"" ++ [255] ++ literal "\"}") = .refuse .utf8 0 := rfl

private theorem wireSourceGuardControls :
    let b := literal "{\"id\":\"T\"}"
    preflight 65536 [] = .refuse .empty 0 ∧
    preflight 10 b = .success (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨.eof, [], 10⟩) ∧
    preflight 9 b = .refuse .limit 0 ∧
    preflight 65536 ([239, 187, 191] ++ b) = .refuse .bom 0 ∧
    preflight 65536 (literal "{\"id\":\"" ++ [255] ++ literal "\"}") = .refuse .utf8 0 := by
  exact ⟨wrJGuardEmpty, wrJGuardAtLimit, wrJGuardOverLimit, wrJGuardBom, wrJGuardUtf8⟩

private theorem wrJInitialBomStart :
    next (tokenizerStart ([239, 187, 191] ++ literal "{}")) =
      .success (tokenLook ⟨.openBrace, [123], 3⟩ (125 :: [])) := (nextBracesAndSeparators 3 (125 :: [])).1

private theorem wrJInitialBomClose :
    next ⟨4, 125 :: []⟩ = .success (tokenLook ⟨.closeBrace, [125], 4⟩ []) := (nextBracesAndSeparators 4 []).2.1

private theorem wrJInitialBomFinal :
    next ⟨5, []⟩ = .success (tokenLook ⟨.eof, [], 5⟩ [] (some .eof)) := (nextEnd 5 []).1

private theorem wrJInitialBomCoreWalk :
    coreValue (([239, 187, 191] ++ literal "{}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 3⟩ (125 :: [])) =
      .success (.obj [], ⟨0, 1, []⟩, (tokenLook ⟨.eof, [], 5⟩ [] (some .eof))) := by
  exact coreObject ([239, 187, 191] ++ literal "{}").length 0 3 (125 :: []) (tokenLook ⟨.closeBrace, [125], 4⟩ []) (tokenLook ⟨.closeBrace, [125], 4⟩ []) (tokenLook ⟨.eof, [], 5⟩ [] (some .eof))
    [] 1 [] (by decide) wrJInitialBomClose rfl rfl wrJInitialBomFinal

private theorem wrJInitialBomAtEnd :
    coreAtEnd ([239, 187, 191] ++ literal "{}") (tokenLook ⟨.eof, [], 5⟩ [] (some .eof)) = true := rfl

private theorem wrJInitialBomCore :
    parseCore ([239, 187, 191] ++ literal "{}") = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [], 5⟩) := by
  rw [wrJCoreFinish ([239, 187, 191] ++ literal "{}") (tokenLook ⟨.openBrace, [123], 3⟩ (125 :: [])) (tokenLook ⟨.eof, [], 5⟩ [] (some .eof)) (.obj []) ⟨0, 1, []⟩
    wrJInitialBomStart wrJInitialBomCoreWalk, wrJInitialBomAtEnd] <;> rfl

private theorem coreInitialBOMControl :
    parseCore ([239, 187, 191] ++ literal "{}") =
      .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [], 5⟩) := by
  exact wrJInitialBomCore

private theorem wrJWhitespaceStart :
    next (tokenizerStart [123, 125, 32, 10]) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [32, 10])) := (nextBracesAndSeparators 0 (125 :: [32, 10])).1

private theorem wrJWhitespaceClose :
    next ⟨1, 125 :: [32, 10]⟩ = .success (tokenLook ⟨.closeBrace, [125], 1⟩ [32, 10]) := (nextBracesAndSeparators 1 [32, 10]).2.1

private theorem wrJWhitespaceFinal :
    next ⟨2, [32, 10]⟩ = .success (tokenLook ⟨.eof, [], 4⟩ [] (some .eof)) := (nextEnd 4 []).1

private theorem wrJWhitespaceWireWalk :
    wireValue ([123, 125, 32, 10].length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [32, 10])) =
      .success (⟨1, 1, []⟩, ⟨2, [32, 10]⟩) := by
  simp [wireValue, wireToken, tokenLook, Tok.stop, wrJBindSuccess, wrJWhitespaceClose]

private theorem wrJWhitespaceWire :
    preflight 65536 [123, 125, 32, 10] = .success (⟨1, 1, []⟩, ⟨.eof, [], 4⟩) := by
  exact wrJWireFinish [123, 125, 32, 10] 65536 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [32, 10])) (tokenLook ⟨.eof, [], 4⟩ [] (some .eof))
    ⟨1, 1, []⟩ ⟨2, [32, 10]⟩ rfl (by decide) rfl rfl
    wrJWhitespaceStart wrJWhitespaceWireWalk wrJWhitespaceFinal

private theorem wrJWhitespaceCoreWalk :
    coreValue ([123, 125, 32, 10].length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [32, 10])) =
      .success (.obj [], ⟨0, 1, []⟩, (tokenLook ⟨.eof, [], 4⟩ [] (some .eof))) := by
  exact coreObject [123, 125, 32, 10].length 0 0 (125 :: [32, 10]) (tokenLook ⟨.closeBrace, [125], 1⟩ [32, 10]) (tokenLook ⟨.closeBrace, [125], 1⟩ [32, 10]) (tokenLook ⟨.eof, [], 4⟩ [] (some .eof))
    [] 1 [] (by decide) wrJWhitespaceClose rfl rfl wrJWhitespaceFinal

private theorem wrJWhitespaceAtEnd :
    coreAtEnd [123, 125, 32, 10] (tokenLook ⟨.eof, [], 4⟩ [] (some .eof)) = true := rfl

private theorem wrJWhitespaceCore :
    parseCore [123, 125, 32, 10] = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [], 4⟩) := by
  rw [wrJCoreFinish [123, 125, 32, 10] (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [32, 10])) (tokenLook ⟨.eof, [], 4⟩ [] (some .eof)) (.obj []) ⟨0, 1, []⟩
    wrJWhitespaceStart wrJWhitespaceCoreWalk, wrJWhitespaceAtEnd] <;> rfl

private theorem jsonWhitespaceEndControl :
    preflight 65536 [123, 125, 32, 10] = .success (⟨1, 1, []⟩, ⟨.eof, [], 4⟩) ∧
    parseCore [123, 125, 32, 10] = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [], 4⟩) := by
  exact ⟨wrJWhitespaceWire, wrJWhitespaceCore⟩

private theorem wrJNulStart :
    next (tokenizerStart [123, 125, 0]) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [0])) := (nextBracesAndSeparators 0 (125 :: [0])).1

private theorem wrJNulClose :
    next ⟨1, 125 :: [0]⟩ = .success (tokenLook ⟨.closeBrace, [125], 1⟩ [0]) := (nextBracesAndSeparators 1 [0]).2.1

private theorem wrJNulFinal :
    next ⟨2, [0]⟩ = .success (tokenLook ⟨.eof, [0], 2⟩ [] (some .eof)) := (nextEnd 2 []).2

private theorem wrJNulWireWalk :
    wireValue ([123, 125, 0].length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [0])) =
      .success (⟨1, 1, []⟩, ⟨2, [0]⟩) := by
  simp [wireValue, wireToken, tokenLook, Tok.stop, wrJBindSuccess, wrJNulClose]

private theorem wrJNulWire :
    preflight 65536 [123, 125, 0] = .refuse .finish 2 := by
  exact wrJWireFinish [123, 125, 0] 65536 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [0])) (tokenLook ⟨.eof, [0], 2⟩ [] (some .eof))
    ⟨1, 1, []⟩ ⟨2, [0]⟩ rfl (by decide) rfl rfl
    wrJNulStart wrJNulWireWalk wrJNulFinal

private theorem wrJNulCoreWalk :
    coreValue ([123, 125, 0].length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [0])) =
      .success (.obj [], ⟨0, 1, []⟩, (tokenLook ⟨.eof, [0], 2⟩ [] (some .eof))) := by
  exact coreObject [123, 125, 0].length 0 0 (125 :: [0]) (tokenLook ⟨.closeBrace, [125], 1⟩ [0]) (tokenLook ⟨.closeBrace, [125], 1⟩ [0]) (tokenLook ⟨.eof, [0], 2⟩ [] (some .eof))
    [] 1 [] (by decide) wrJNulClose rfl rfl wrJNulFinal

private theorem wrJNulAtEnd :
    coreAtEnd [123, 125, 0] (tokenLook ⟨.eof, [0], 2⟩ [] (some .eof)) = true := rfl

private theorem wrJNulCore :
    parseCore [123, 125, 0] = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [0], 2⟩) := by
  rw [wrJCoreFinish [123, 125, 0] (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [0])) (tokenLook ⟨.eof, [0], 2⟩ [] (some .eof)) (.obj []) ⟨0, 1, []⟩
    wrJNulStart wrJNulCoreWalk, wrJNulAtEnd] <;> rfl

private theorem wrJNulWithSuffixStart :
    next (tokenizerStart [123, 125, 0, 123, 125]) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [0, 123, 125])) := (nextBracesAndSeparators 0 (125 :: [0, 123, 125])).1

private theorem wrJNulWithSuffixClose :
    next ⟨1, 125 :: [0, 123, 125]⟩ = .success (tokenLook ⟨.closeBrace, [125], 1⟩ [0, 123, 125]) := (nextBracesAndSeparators 1 [0, 123, 125]).2.1

private theorem wrJNulWithSuffixFinal :
    next ⟨2, [0, 123, 125]⟩ = .success (tokenLook ⟨.eof, [0], 2⟩ [123, 125] (some .eof)) := (nextEnd 2 [123, 125]).2

private theorem wrJNulWithSuffixCoreWalk :
    coreValue ([123, 125, 0, 123, 125].length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [0, 123, 125])) =
      .success (.obj [], ⟨0, 1, []⟩, (tokenLook ⟨.eof, [0], 2⟩ [123, 125] (some .eof))) := by
  exact coreObject [123, 125, 0, 123, 125].length 0 0 (125 :: [0, 123, 125]) (tokenLook ⟨.closeBrace, [125], 1⟩ [0, 123, 125]) (tokenLook ⟨.closeBrace, [125], 1⟩ [0, 123, 125]) (tokenLook ⟨.eof, [0], 2⟩ [123, 125] (some .eof))
    [] 1 [] (by decide) wrJNulWithSuffixClose rfl rfl wrJNulWithSuffixFinal

private theorem wrJNulWithSuffixAtEnd :
    coreAtEnd [123, 125, 0, 123, 125] (tokenLook ⟨.eof, [0], 2⟩ [123, 125] (some .eof)) = false := rfl

private theorem wrJNulWithSuffixCore :
    parseCore [123, 125, 0, 123, 125] = .refuse .finish 2 := by
  rw [wrJCoreFinish [123, 125, 0, 123, 125] (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [0, 123, 125])) (tokenLook ⟨.eof, [0], 2⟩ [123, 125] (some .eof)) (.obj []) ⟨0, 1, []⟩
    wrJNulWithSuffixStart wrJNulWithSuffixCoreWalk, wrJNulWithSuffixAtEnd] <;> rfl

private theorem jsonNulEndControl :
    preflight 65536 [123, 125, 0] = .refuse .finish 2 ∧
    parseCore [123, 125, 0] = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [0], 2⟩) ∧
    parseCore [123, 125, 0, 123, 125] = .refuse .finish 2 := by
  exact ⟨wrJNulWire, wrJNulCore, wrJNulWithSuffixCore⟩

private theorem wrJSecondValueStart :
    next (tokenizerStart (literal "{}{}")) =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [123, 125])) := (nextBracesAndSeparators 0 (125 :: [123, 125])).1

private theorem wrJSecondValueClose :
    next ⟨1, 125 :: [123, 125]⟩ = .success (tokenLook ⟨.closeBrace, [125], 1⟩ [123, 125]) := (nextBracesAndSeparators 1 [123, 125]).2.1

private theorem wrJSecondValueFinal :
    next ⟨2, [123, 125]⟩ = .success (tokenLook ⟨.openBrace, [123], 2⟩ [125]) := (nextBracesAndSeparators 2 [125]).1

private theorem wrJSecondValueWireWalk :
    wireValue ((literal "{}{}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [123, 125])) =
      .success (⟨1, 1, []⟩, ⟨2, [123, 125]⟩) := by
  simp [wireValue, wireToken, tokenLook, Tok.stop, wrJBindSuccess, wrJSecondValueClose]

private theorem wrJSecondValueWire :
    preflight 65536 (literal "{}{}") = .refuse .finish 2 := by
  exact wrJWireFinish (literal "{}{}") 65536 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [123, 125])) (tokenLook ⟨.openBrace, [123], 2⟩ [125])
    ⟨1, 1, []⟩ ⟨2, [123, 125]⟩ rfl (by decide) rfl rfl
    wrJSecondValueStart wrJSecondValueWireWalk wrJSecondValueFinal

private theorem wrJSecondValueCoreWalk :
    coreValue ((literal "{}{}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [123, 125])) =
      .success (.obj [], ⟨0, 1, []⟩, (tokenLook ⟨.openBrace, [123], 2⟩ [125])) := by
  exact coreObject (literal "{}{}").length 0 0 (125 :: [123, 125]) (tokenLook ⟨.closeBrace, [125], 1⟩ [123, 125]) (tokenLook ⟨.closeBrace, [125], 1⟩ [123, 125]) (tokenLook ⟨.openBrace, [123], 2⟩ [125])
    [] 1 [] (by decide) wrJSecondValueClose rfl rfl wrJSecondValueFinal

private theorem wrJSecondValueAtEnd :
    coreAtEnd (literal "{}{}") (tokenLook ⟨.openBrace, [123], 2⟩ [125]) = false := rfl

private theorem wrJSecondValueCore :
    parseCore (literal "{}{}") = .refuse .finish 2 := by
  rw [wrJCoreFinish (literal "{}{}") (tokenLook ⟨.openBrace, [123], 0⟩ (125 :: [123, 125])) (tokenLook ⟨.openBrace, [123], 2⟩ [125]) (.obj []) ⟨0, 1, []⟩
    wrJSecondValueStart wrJSecondValueCoreWalk, wrJSecondValueAtEnd] <;> rfl

private theorem jsonSecondValueControl :
    preflight 65536 (literal "{}{}") = .refuse .finish 2 ∧
    parseCore (literal "{}{}") = .refuse .finish 2 := by
  exact ⟨wrJSecondValueWire, wrJSecondValueCore⟩

private theorem wrJScalarScan :
    scanQ [34, 84, 34] = some ([34, 84, 34], []) := rfl

private theorem wrJScalarStart :
    next (tokenizerStart (literal "\"T\"")) =
      .success (tokenLook ⟨.str, [34, 84, 34], 0⟩ []) :=
  wrJNextQuote 0 [84, 34] [] wrJScalarScan

private theorem wrJScalarFinal :
    next ⟨3, []⟩ = .success (tokenLook ⟨.eof, [], 3⟩ [] (some .eof)) :=
  (nextEnd 3 []).1

private theorem wrJScalarWell : wireString [34, 84, 34] = true := rfl

private theorem wrJScalarRead : coreRead [34, 84, 34] = some [84] := rfl

private theorem wrJScalarWalks :
    wireValue 4 0 0 (tokenLook ⟨.str, [34, 84, 34], 0⟩ []) =
      .success (⟨1, 0, []⟩, ⟨3, []⟩) ∧
    coreValue 4 0 (tokenLook ⟨.str, [34, 84, 34], 0⟩ []) =
      .success (.str [84], ⟨0, 0, []⟩, tokenLook ⟨.eof, [], 3⟩ [] (some .eof)) :=
  stringPasses 3 0 0 0 [34, 84, 34] [84] [] (tokenLook ⟨.eof, [], 3⟩ [] (some .eof))
    (by decide) wrJScalarWell wrJScalarRead wrJScalarFinal

private theorem wrJScalarAtEnd :
    coreAtEnd (literal "\"T\"") (tokenLook ⟨.eof, [], 3⟩ [] (some .eof)) = true := rfl

private theorem wrJScalarWire :
    preflight 65536 (literal "\"T\"") = .success (⟨1, 0, []⟩, ⟨.eof, [], 3⟩) :=
  wrJWireFinish (literal "\"T\"") 65536 (tokenLook ⟨.str, [34, 84, 34], 0⟩ [])
    (tokenLook ⟨.eof, [], 3⟩ [] (some .eof)) ⟨1, 0, []⟩ ⟨3, []⟩
    rfl (by decide) rfl rfl wrJScalarStart wrJScalarWalks.1 wrJScalarFinal

private theorem wrJScalarCore :
    parseCore (literal "\"T\"") = .success (.str [84], ⟨0, 0, []⟩, ⟨.eof, [], 3⟩) := by
  rw [wrJCoreFinish (literal "\"T\"") (tokenLook ⟨.str, [34, 84, 34], 0⟩ [])
    (tokenLook ⟨.eof, [], 3⟩ [] (some .eof)) (.str [84]) ⟨0, 0, []⟩
    wrJScalarStart wrJScalarWalks.2, wrJScalarAtEnd] <;> rfl

private theorem wrJScalarObject :
    wireObject 65536 (literal "\"T\"") = .refuse .object 3 :=
  wrJObjectRefusal (literal "\"T\"") 65536 ⟨1, 0, []⟩ ⟨0, 0, []⟩ [84] ⟨.eof, [], 3⟩
    wrJScalarWire wrJScalarCore

private theorem objectAssertionControl :
    let b := literal "\"T\""
    preflight 65536 b = .success (⟨1, 0, []⟩, ⟨.eof, [], 3⟩) ∧
    parseCore b = .success (.str [84], ⟨0, 0, []⟩, ⟨.eof, [], 3⟩) ∧
    wireObject 65536 b = .refuse .object 3 := by
  exact ⟨wrJScalarWire, wrJScalarCore, wrJScalarObject⟩

private theorem wrJWireNodesLast :
    let str := tokenLook ⟨.str, [34, 65, 34], 0⟩ []
    wireValue 1 0 199999 str = .success (⟨200000, 0, []⟩, ⟨3, []⟩) := rfl

private theorem wrJWireNodesFull :
    let str := tokenLook ⟨.str, [34, 65, 34], 0⟩ []
    wireValue 1 0 200000 str = .refuse .nodes 0 := rfl

private theorem wrJWireDepthLast :
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    wireValue 1 31 0 obj = .success (⟨1, 32, []⟩, ⟨2, []⟩) := rfl

private theorem wrJWireDepthFull :
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    wireValue 1 32 0 obj = .refuse .depth 0 := rfl

private theorem wrJWireDepthScalar :
    let str := tokenLook ⟨.str, [34, 65, 34], 0⟩ []
    wireValue 1 32 0 str = .success (⟨1, 32, []⟩, ⟨3, []⟩) := rfl

private theorem wrJWireFuelEmpty :
    let str := tokenLook ⟨.str, [34, 65, 34], 0⟩ []
    wireValue 0 0 0 str = .outside := rfl

private theorem wireSeededBudgetControls :
    let str := tokenLook ⟨.str, [34, 65, 34], 0⟩ []
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    wireValue 1 0 199999 str = .success (⟨200000, 0, []⟩, ⟨3, []⟩) ∧
    wireValue 1 0 200000 str = .refuse .nodes 0 ∧
    wireValue 1 31 0 obj = .success (⟨1, 32, []⟩, ⟨2, []⟩) ∧
    wireValue 1 32 0 obj = .refuse .depth 0 ∧
    wireValue 1 32 0 str = .success (⟨1, 32, []⟩, ⟨3, []⟩) ∧
    wireValue 0 0 0 str = .outside := by
  exact ⟨wrJWireNodesLast, wrJWireNodesFull, wrJWireDepthLast, wrJWireDepthFull, wrJWireDepthScalar, wrJWireFuelEmpty⟩

private theorem wrJCoreDepthLast :
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    coreValue 2 127 obj = .success (.obj [], ⟨127, 128, []⟩,
      tokenLook ⟨.eof, [], 2⟩ [] (some .eof)) := rfl

private theorem wrJCoreDepthFull :
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    coreValue 2 128 obj = .refuse .depth 0 := rfl

private theorem wrJCoreFuelShort :
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    coreValue 1 127 obj = .outside := rfl

private theorem coreSeededBudgetControls :
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    coreValue 2 127 obj = .success (.obj [], ⟨127, 128, []⟩,
      tokenLook ⟨.eof, [], 2⟩ [] (some .eof)) ∧
    coreValue 2 128 obj = .refuse .depth 0 ∧
    coreValue 1 127 obj = .outside := by
  exact ⟨wrJCoreDepthLast, wrJCoreDepthFull, wrJCoreFuelShort⟩

def priorKeys (count : Nat) : List Bytes :=
  (List.range count).map (fun n => List.replicate (n + 1) 66)

private theorem freshSeedKey (count : Nat) : [65] ∉ priorKeys count := by
  intro mem
  obtain ⟨n, _, eq⟩ := List.mem_map.mp mem
  change 66 :: List.replicate n 66 = [65] at eq
  have first : some (66 : UInt8) = some 65 := congrArg List.head? eq
  exact (by decide : (66 : UInt8) ≠ 65) (Option.some.inj first)

private theorem wrJFullKeyCount (keys : List Bytes) (full : keys.length = 128) :
    wireKey (tokenLook ⟨.str, [34, 65, 34], 0⟩ [58]) keys = .refuse .keyCount 0 := by
  have well : wireString [34, 65, 34] = true := rfl
  simp [wireKey, tokenLook, well, full]

theorem wireKeyCountControls :
    let key := tokenLook ⟨.str, [34, 65, 34], 0⟩ [58]
    wireKey key (priorKeys 127) = .success [65] ∧
    wireKey key (priorKeys 128) = .refuse .keyCount 0 := by
  dsimp only
  constructor
  · have distinct := freshSeedKey 127
    have accepts : (priorKeys 127).length ≠ 128 := by simp [priorKeys]
    have well : wireString [34, 65, 34] = true := rfl
    have read : coreRead [34, 65, 34] = some [65] := rfl
    exact wireKeyAccepted 0 [34, 65, 34] [65] [58] (priorKeys 127)
      well (by decide) accepts read (asciiCanonical [65] rfl) distinct
  · have full : (priorKeys 128).length = 128 := by simp [priorKeys]
    exact wrJFullKeyCount (priorKeys 128) full

private theorem repeatedAsciiInterior (n : Nat) :
    QuotedInterior (List.replicate n 65) (List.replicate n 65) := by
  induction n with
  | zero => exact .empty
  | succ n ih =>
    have safe : ∀ c ∈ ([65] : Bytes), RawStringByte c := by
      intro c mem
      rw [List.mem_singleton.mp mem]
      change 32 ≤ (65 : UInt8).toNat ∧ (65 : UInt8) ≠ 34 ∧ (65 : UInt8) ≠ 92
      decide
    exact .raw (span := []) (v := 65) rfl safe ih

private theorem wrJOverKeyWidth (raw : Bytes) (well : wireString raw = true)
    (wide : 512 < raw.length) :
    wireKey (tokenLook ⟨.str, raw, 0⟩ [58]) [] = .refuse .keyWidth 0 := by
  simp [wireKey, tokenLook, well, wide]

theorem wireKeyWidthControls :
    let good : Bytes := 34 :: (List.replicate 510 65 ++ [34])
    let tooWide : Bytes := 34 :: (List.replicate 511 65 ++ [34])
    wireKey (tokenLook ⟨.str, good, 0⟩ [58]) [] = .success (List.replicate 510 65) ∧
    wireKey (tokenLook ⟨.str, tooWide, 0⟩ [58]) [] = .refuse .keyWidth 0 := by
  have rawLength (n : Nat) : (34 :: (List.replicate n 65 ++ [34]) : Bytes).length = n + 2 := by
    simp only [List.length_cons, List.length_append, List.length_replicate, List.length_nil]
  have well (n : Nat) : wireString (34 :: (List.replicate n 65 ++ [34])) = true := by
    unfold wireString
    rw [tokenInteriorExact]
    exact wireInterior (repeatedAsciiInterior n) _ (Nat.le_refl _)
  have fits : (34 :: (List.replicate 510 65 ++ [34]) : Bytes).length ≤ 512 :=
    Eq.mpr (congrArg (fun len => Nat.le len 512) (rawLength 510)) (Nat.le_refl 512)
  have wide : 512 < (34 :: (List.replicate 511 65 ++ [34]) : Bytes).length :=
    Eq.mpr (congrArg (fun len : Nat => 512 < len) (rawLength 511)) (Nat.lt_succ_self 512)
  exact ⟨wireKeyAccepted 0 _ _ [58] [] (well 510) fits (by decide)
    (coreReadInterior (repeatedAsciiInterior 510))
    (quotedInteriorCanonical (repeatedAsciiInterior 510)) (by simp),
    wrJOverKeyWidth _ (well 511) wide⟩

private theorem wrJReversedDistinctSuffix0 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 0 =
      [123] ++ (literal "\"destination\"") ++ [58] ++
        (literal "\"/tmp/a\\\"b\\\\c\"") ++ [44] ++ (literal "\"id\"") ++
        [58] ++ (literal "\"A\"") ++ [125] ++
        [] := rfl

private theorem wrJReversedDistinctSuffix1 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1 =
      (literal "\"destination\"") ++ [58] ++ (literal "\"/tmp/a\\\"b\\\\c\"") ++
        [44] ++ (literal "\"id\"") ++ [58] ++
        (literal "\"A\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") [123] _ 0 1
    wrJReversedDistinctSuffix0 rfl

private theorem wrJReversedDistinctSuffix14 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 14 =
      [58] ++ (literal "\"/tmp/a\\\"b\\\\c\"") ++ [44] ++
        (literal "\"id\"") ++ [58] ++ (literal "\"A\"") ++
        [125] ++
        [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") (literal "\"destination\"") _ 1 14
    wrJReversedDistinctSuffix1 rfl

private theorem wrJReversedDistinctSuffix15 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15 =
      (literal "\"/tmp/a\\\"b\\\\c\"") ++ [44] ++ (literal "\"id\"") ++
        [58] ++ (literal "\"A\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") [58] _ 14 15
    wrJReversedDistinctSuffix14 rfl

private theorem wrJReversedDistinctSuffix29 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29 =
      [44] ++ (literal "\"id\"") ++ [58] ++
        (literal "\"A\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") (literal "\"/tmp/a\\\"b\\\\c\"") _ 15 29
    wrJReversedDistinctSuffix15 rfl

private theorem wrJReversedDistinctSuffix30 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30 =
      (literal "\"id\"") ++ [58] ++ (literal "\"A\"") ++
        [125] ++
        [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") [44] _ 29 30
    wrJReversedDistinctSuffix29 rfl

private theorem wrJReversedDistinctSuffix34 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 34 =
      [58] ++ (literal "\"A\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") (literal "\"id\"") _ 30 34
    wrJReversedDistinctSuffix30 rfl

private theorem wrJReversedDistinctSuffix35 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35 =
      (literal "\"A\"") ++ [125] ++
        [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") [58] _ 34 35
    wrJReversedDistinctSuffix34 rfl

private theorem wrJReversedDistinctSuffix38 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38 =
      [125] ++
        [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") (literal "\"A\"") _ 35 38
    wrJReversedDistinctSuffix35 rfl

private theorem wrJReversedDistinctSuffix39 :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 39 =
      [] :=
  wrJDropChunk (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") [125] _ 38 39
    wrJReversedDistinctSuffix38 rfl

private theorem wrJReversedDistinctStep0 :
    next ⟨0, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 0⟩ =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1)) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 0 = [123] ++ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1) := by
    rw [wrJReversedDistinctSuffix0, wrJReversedDistinctSuffix1] <;> rfl
  exact wrJReadAt 0 _ _ _ cursor
    ((nextBracesAndSeparators 0 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1)).1)

private theorem wrJReversedDistinctStep1 :
    next ⟨1, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1⟩ =
      .success (tokenLook ⟨.str, (literal "\"destination\""), 1⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 14)) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1 = (literal "\"destination\"") ++ (58 :: ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15)) := by
    rw [wrJReversedDistinctSuffix1, wrJReversedDistinctSuffix15] <;> rfl
  exact wrJReadAt 1 _ _ _ cursor
    ((nextLiteralKey "destination" wrJNameDestination 1 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15)).1)

private theorem wrJReversedDistinctStep14 :
    next ⟨14, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 14⟩ =
      .success (tokenLook ⟨.colon, [58], 14⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15)) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 14 = [58] ++ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15) := by
    rw [wrJReversedDistinctSuffix14, wrJReversedDistinctSuffix15] <;> rfl
  exact wrJReadAt 14 _ _ _ cursor
    ((nextBracesAndSeparators 14 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15)).2.2.1)

private theorem wrJReversedDistinctScan15 :
    scanQ ((literal "\"/tmp/a\\\"b\\\\c\"") ++ (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29) =
      some ((literal "\"/tmp/a\\\"b\\\\c\""), (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29) := rfl

private theorem wrJReversedDistinctWell15 :
    wireString (literal "\"/tmp/a\\\"b\\\\c\"") = true := rfl

private theorem wrJReversedDistinctRead15 :
    coreRead (literal "\"/tmp/a\\\"b\\\\c\"") = some (literal "/tmp/a\"b\\c") := rfl

private theorem wrJReversedDistinctStep15 :
    next ⟨15, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15⟩ =
      .success (tokenLook ⟨.str, (literal "\"/tmp/a\\\"b\\\\c\""), 15⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29)) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15 = (literal "\"/tmp/a\\\"b\\\\c\"") ++ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29) := by
    rw [wrJReversedDistinctSuffix15, wrJReversedDistinctSuffix29] <;> rfl
  exact wrJReadAt 15 _ _ _ cursor
    (wrJNextQuote 15 ((literal "\"/tmp/a\\\"b\\\\c\"").drop 1) ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29) wrJReversedDistinctScan15)

private theorem wrJReversedDistinctStep29 :
    next ⟨29, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29⟩ =
      .success (tokenLook ⟨.comma, [44], 29⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30)) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29 = [44] ++ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30) := by
    rw [wrJReversedDistinctSuffix29, wrJReversedDistinctSuffix30] <;> rfl
  exact wrJReadAt 29 _ _ _ cursor
    ((nextBracesAndSeparators 29 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30)).2.2.2)

private theorem wrJReversedDistinctStep30 :
    next ⟨30, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30⟩ =
      .success (tokenLook ⟨.str, (literal "\"id\""), 30⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 34)) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30 = (literal "\"id\"") ++ (58 :: ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35)) := by
    rw [wrJReversedDistinctSuffix30, wrJReversedDistinctSuffix35] <;> rfl
  exact wrJReadAt 30 _ _ _ cursor
    ((nextLiteralKey "id" wrJNameId 30 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35)).1)

private theorem wrJReversedDistinctStep34 :
    next ⟨34, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 34⟩ =
      .success (tokenLook ⟨.colon, [58], 34⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35)) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 34 = [58] ++ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35) := by
    rw [wrJReversedDistinctSuffix34, wrJReversedDistinctSuffix35] <;> rfl
  exact wrJReadAt 34 _ _ _ cursor
    ((nextBracesAndSeparators 34 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35)).2.2.1)

private theorem wrJReversedDistinctScan35 :
    scanQ ((literal "\"A\"") ++ (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38) =
      some ((literal "\"A\""), (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38) := rfl

private theorem wrJReversedDistinctWell35 :
    wireString (literal "\"A\"") = true := rfl

private theorem wrJReversedDistinctRead35 :
    coreRead (literal "\"A\"") = some (literal "A") := rfl

private theorem wrJReversedDistinctStep35 :
    next ⟨35, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35⟩ =
      .success (tokenLook ⟨.str, (literal "\"A\""), 35⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38)) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35 = (literal "\"A\"") ++ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38) := by
    rw [wrJReversedDistinctSuffix35, wrJReversedDistinctSuffix38] <;> rfl
  exact wrJReadAt 35 _ _ _ cursor
    (wrJNextQuote 35 ((literal "\"A\"").drop 1) ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38) wrJReversedDistinctScan35)

private theorem wrJReversedDistinctStep38 :
    next ⟨38, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 38⟩ []) := by
  have cursor : (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38 = [125] ++ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 39) := by
    rw [wrJReversedDistinctSuffix38, wrJReversedDistinctSuffix39] <;> rfl
  exact wrJReadAt 38 _ _ _ cursor
    ((nextBracesAndSeparators 38 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 39)).2.1)

private theorem wrJReversedDistinctStep39 :
    next ⟨39, (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 39⟩ =
      .success (tokenLook ⟨.eof, [], 39⟩ [] (some .eof)) := by
  exact wrJReadAt 39 _ _ _ wrJReversedDistinctSuffix39
    ((nextEnd 39 []).1)

private theorem wrJReversedDistinctAtom15 :
    wireValue 38 1 1 (tokenLook ⟨.str, (literal "\"/tmp/a\\\"b\\\\c\""), 15⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29)) =
      .success (⟨2, 1, []⟩, ⟨29, ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29)⟩) ∧
    coreValue 38 1 (tokenLook ⟨.str, (literal "\"/tmp/a\\\"b\\\\c\""), 15⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29)) =
      .success (J.str (literal "/tmp/a\"b\\c"), ⟨1, 1, []⟩, tokenLook ⟨.comma, [44], 29⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30)) := by
  exact stringPasses 37 1 1 15 (literal "\"/tmp/a\\\"b\\\\c\"")
    (literal "/tmp/a\"b\\c") ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29) (tokenLook ⟨.comma, [44], 29⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30))
    (by decide) wrJReversedDistinctWell15 wrJReversedDistinctRead15 wrJReversedDistinctStep29

private theorem wrJReversedDistinctAtom35 :
    wireValue 37 1 2 (tokenLook ⟨.str, (literal "\"A\""), 35⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38)) =
      .success (⟨3, 1, []⟩, ⟨38, ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38)⟩) ∧
    coreValue 37 1 (tokenLook ⟨.str, (literal "\"A\""), 35⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38)) =
      .success (J.str (literal "A"), ⟨1, 1, []⟩, tokenLook ⟨.closeBrace, [125], 38⟩ []) := by
  exact stringPasses 36 1 2 35 (literal "\"A\"")
    (literal "A") ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38) (tokenLook ⟨.closeBrace, [125], 38⟩ [])
    (by decide) wrJReversedDistinctWell35 wrJReversedDistinctRead35 wrJReversedDistinctStep38

private theorem wrJReversedDistinctWire0 :
    wireValue 40 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1)) =
      .success (⟨3, 1, [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]⟩, ⟨39, []⟩) := by
  let at1 := tokenLook ⟨.str, (literal "\"destination\""), 1⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 14)
  let at14 := tokenLook ⟨.colon, [58], 14⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15)
  let at15 := tokenLook ⟨.str, (literal "\"/tmp/a\\\"b\\\\c\""), 15⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29)
  let at29 := tokenLook ⟨.comma, [44], 29⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30)
  let at30 := tokenLook ⟨.str, (literal "\"id\""), 30⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 34)
  let at34 := tokenLook ⟨.colon, [58], 34⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35)
  let at35 := tokenLook ⟨.str, (literal "\"A\""), 35⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38)
  let at38 := tokenLook ⟨.closeBrace, [125], 38⟩ []
  have key30 : wireKey at30 [literal "destination"] = .success (literal "id") := by
    exact wrJLiteralWireKey "id" wrJNameId 30 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35) [literal "destination"]
      (by decide) (by decide)
  have members30 := wireLastMember 37 1 2 [literal "destination"]
    at30 at34 at35 at38 (literal "id") ⟨3, 1, []⟩ ⟨38, ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38)⟩
    key30 wrJReversedDistinctStep34 rfl wrJReversedDistinctStep35 wrJReversedDistinctAtom35.1 wrJReversedDistinctStep38 rfl
  have key1 : wireKey at1 [] = .success (literal "destination") := by
    exact wrJLiteralWireKey "destination" wrJNameDestination 1 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15) []
      (by decide) (by decide)
  have members1 := wireMoreMembers 38 1 1 []
    at1 at14 at15 at29 at30 (literal "destination") ⟨2, 1, []⟩
    ⟨3, 1, [namedEvent 1 "id" 2]⟩ ⟨29, ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29)⟩ ⟨39, []⟩
    key1 wrJReversedDistinctStep14 rfl wrJReversedDistinctStep15 wrJReversedDistinctAtom15.1
    wrJReversedDistinctStep29 rfl wrJReversedDistinctStep30 members30
  exact wireNonemptyObject 39 0 0 0 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1) at1
    ⟨3, 1, [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]⟩ ⟨39, []⟩ (by decide) (by decide) wrJReversedDistinctStep1
    (show K.str ≠ K.closeBrace by decide) members1

private theorem wrJReversedDistinctCore0 :
    coreValue 40 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1)) =
      .success (J.obj [(literal "destination", J.str (literal "/tmp/a\"b\\c")), (literal "id", J.str (literal "A"))], ⟨0, 1, [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]⟩,
        tokenLook ⟨.eof, [], 39⟩ [] (some .eof)) := by
  let at1 := tokenLook ⟨.str, (literal "\"destination\""), 1⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 14)
  let at14 := tokenLook ⟨.colon, [58], 14⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15)
  let at15 := tokenLook ⟨.str, (literal "\"/tmp/a\\\"b\\\\c\""), 15⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 29)
  let at29 := tokenLook ⟨.comma, [44], 29⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 30)
  let at30 := tokenLook ⟨.str, (literal "\"id\""), 30⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 34)
  let at34 := tokenLook ⟨.colon, [58], 34⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35)
  let at35 := tokenLook ⟨.str, (literal "\"A\""), 35⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 38)
  let at38 := tokenLook ⟨.closeBrace, [125], 38⟩ []
  let at39 := tokenLook ⟨.eof, [], 39⟩ [] (some .eof)
  have members30 := coreLastMember 37 1 [(literal "destination", J.str (literal "/tmp/a\"b\\c"))] true
    at30 at34 at35 at38 (literal "id") (J.str (literal "A")) ⟨1, 1, []⟩
    rfl (nextLiteralKey "id" wrJNameId 30 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 35)).2.2 wrJReversedDistinctStep34 rfl wrJReversedDistinctStep35 wrJReversedDistinctAtom35.2 rfl (by decide)
  have members1 := coreMoreMembers 38 1 [] [(literal "destination", J.str (literal "/tmp/a\"b\\c")), (literal "id", J.str (literal "A"))] false false
    at1 at14 at15 at29 at30 at38 (literal "destination") (J.str (literal "/tmp/a\"b\\c"))
    ⟨1, 1, []⟩ 1 [namedEvent 1 "id" 2]
    rfl (nextLiteralKey "destination" wrJNameDestination 1 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 15)).2.2 wrJReversedDistinctStep14 rfl wrJReversedDistinctStep15 wrJReversedDistinctAtom15.2
    rfl (by decide) wrJReversedDistinctStep30 members30
  exact coreObject 39 0 0 ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1) at1 at38 at39
    [(literal "destination", J.str (literal "/tmp/a\"b\\c")), (literal "id", J.str (literal "A"))] 1 [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]
    (by decide) wrJReversedDistinctStep1 members1 rfl wrJReversedDistinctStep39

private theorem wrJReversedDistinctHead :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").head? = some 123 := rfl

private theorem wrJReversedDistinctLength :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").length = 39 := rfl

private theorem wrJReversedDistinctCanonical :
    CanonicalUtf8 (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") := asciiCanonical (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") rfl

private theorem wrJReversedDistinctBound :
    (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").length ≤ 65536 := by
  rw [wrJReversedDistinctLength] <;> decide

private theorem wrJReversedDistinctPasses :
    preflight 65536 (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") = .success (⟨3, 1, [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]⟩, ⟨.eof, [], 39⟩) ∧
    parseCore (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") = .success (J.obj [(literal "destination", J.str (literal "/tmp/a\"b\\c")), (literal "id", J.str (literal "A"))], ⟨0, 1, [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]⟩, ⟨.eof, [], 39⟩) ∧
    wireObject 65536 (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") = .success (J.obj [(literal "destination", J.str (literal "/tmp/a\"b\\c")), (literal "id", J.str (literal "A"))]) := by
  exact parseFinishFromWalks (literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}") 65536 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}").drop 1))
    ⟨3, 1, [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]⟩
    ⟨0, 1, [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]⟩
    [(literal "destination", J.str (literal "/tmp/a\"b\\c")), (literal "id", J.str (literal "A"))]
    wrJReversedDistinctHead wrJReversedDistinctCanonical wrJReversedDistinctBound wrJReversedDistinctStep0
    wrJReversedDistinctWire0 wrJReversedDistinctCore0

private theorem wrJReversedOrder :
    ([namedEvent 1 "destination" 1, namedEvent 1 "id" 2]).map EntryEvent.key ≠
      (savedKeyOrder .attachmentsDownload (fixtureTail .download)).map literal := by decide

private theorem reversedDistinctKeyControl :
    let b := literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}"
    let j := J.obj [(literal "destination", .str (literal "/tmp/a\"b\\c")),
      (literal "id", .str [65])]
    let events := [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]
    preflight 65536 b = .success (⟨3, 1, events⟩, ⟨.eof, [], 39⟩) ∧
    parseCore b = .success (j, ⟨0, 1, events⟩, ⟨.eof, [], 39⟩) ∧
    events.map EntryEvent.key ≠ (savedKeyOrder .attachmentsDownload (fixtureTail .download)).map literal := by
  exact ⟨wrJReversedDistinctPasses.1, wrJReversedDistinctPasses.2.1, wrJReversedOrder⟩

end WrikeVariables
