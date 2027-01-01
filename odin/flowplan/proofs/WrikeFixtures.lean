import WrikeReaders

namespace WrikeVariables

open WrikeDocument

private def fixtureObject : Fixture → J
  | .tasksAccount => .obj [(literal "scope", .obj [(literal "accountId", .str (literal "X"))])]
  | .tasksSize => .obj [(literal "scope", .obj [(literal "folderId", .str (literal "F"))]),
      (literal "page", .obj [(literal "pageSize", .integer 1)])]
  | .tasksCursor => .obj [(literal "scope", .obj [(literal "spaceId", .str (literal "S"))]),
      (literal "page", .obj [(literal "nextPageToken", .str (literal "a\"b\\c"))])]
  | .tasksBoth => .obj [(literal "scope", .obj [(literal "projectId", .str (literal "P"))]),
      (literal "page", .obj [(literal "pageSize", .integer 1000),
        (literal "nextPageToken", .str (literal "next+? x"))])]
  | .tasksGet => .obj [(literal "id", .str (literal "T"))]
  | .foldersSpace => .obj [(literal "scope", .obj [(literal "spaceId", .str (literal "S"))])]
  | .foldersGet => .obj [(literal "id", .str (literal "F"))]
  | .attachmentsTask => .obj [(literal "scope", .obj [(literal "taskId", .str (literal "T"))])]
  | .attachmentsGet => .obj [(literal "id", .str (literal "A"))]
  | .download => .obj [(literal "id", .str (literal "A")),
      (literal "destination", .str (literal "/tmp/a\"b\\c"))]

private def fixtureWalk : Fixture → W
  | .tasksAccount => ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩
  | .tasksSize => ⟨5, 2, [namedEvent 1 "scope" 1, namedEvent 2 "folderId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1]⟩
  | .tasksCursor => ⟨5, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "nextPageToken" 1]⟩
  | .tasksBoth => ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
  | .tasksGet | .foldersGet | .attachmentsGet => ⟨2, 1, [namedEvent 1 "id" 1]⟩
  | .foldersSpace => ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩
  | .attachmentsTask => ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩
  | .download => ⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩

private def fixtureEOF : Fixture → Nat
  | .tasksAccount => 27
  | .tasksSize => 48
  | .tasksCursor => 60
  | .tasksBoth => 79
  | .tasksGet | .foldersGet | .attachmentsGet => 10
  | .foldersSpace => 25
  | .attachmentsTask => 24
  | .download => 39

-- Step the cursor through the literal chunks and keep token stops separate.
private theorem wrFDropDrop (b : Bytes) (a n : Nat) :
    (b.drop a).drop n = b.drop (a + n) := by
  induction a generalizing b with
  | zero => simp
  | succ a ih =>
    cases b with
    | nil => simp
    | cons c rest =>
      rw [Nat.succ_add]
      exact ih rest

private theorem wrFDropChunk {b raw tail : Bytes} {a stop : Nat}
    (before : b.drop a = raw ++ tail) (stopAt : a + raw.length = stop) :
    b.drop stop = tail := by
  rw [← stopAt, ← wrFDropDrop, before]
  exact dropWrittenPrefix raw tail

private theorem wrFStep {a : Nat} {tok : Tok} {err : Option TokenError}
    {source suffix rest after : Bytes}
    (before : source = suffix) (following : rest = after)
    (stepped : next ⟨a, suffix⟩ = .success (tokenLook tok after err)) :
    next ⟨a, source⟩ = .success (tokenLook tok rest err) := by
  cases before
  cases following
  exact stepped

private theorem wrFQuotedStep (a : Nat) (body z : Bytes)
    (scan : scanQ (34 :: (body ++ z)) = some (34 :: body, z)) :
    next ⟨a, (34 :: body) ++ z⟩ = .success (tokenLook ⟨.str, 34 :: body, a⟩ z) := by
  change (match scanQ (34 :: (body ++ z)) with
    | some (token, tail) => Step.success (tokenLook ⟨.str, token, a⟩ tail)
    | none => Step.outside) = _
  rw [scan]

private theorem wrFKeyAccepted (name : String) (mem : name ∈ literalKeyNames)
    (a : Nat) (z : Bytes) (keys : List Bytes) (room : keys.length ≠ 128)
    (fresh : literal name ∉ keys) :
    wireKey (tokenLook ⟨.str, keyToken name, a⟩ (58 :: z)) keys = .success (literal name) := by
  have reads := nextLiteralKey name mem a z
  have bounds := literalKeyBounds name mem
  exact wireKeyAccepted a (keyToken name) (literal name) (58 :: z) keys reads.2.1
    (Nat.le_trans bounds.2.1 (by decide)) room reads.2.2 bounds.2.2.2 fresh

private theorem wrFKeyAccountId : "accountId" ∈ literalKeyNames := by decide
private theorem wrFKeyDestination : "destination" ∈ literalKeyNames := by decide
private theorem wrFKeyFolderId : "folderId" ∈ literalKeyNames := by decide
private theorem wrFKeyId : "id" ∈ literalKeyNames := by decide
private theorem wrFKeyNextPageToken : "nextPageToken" ∈ literalKeyNames := by decide
private theorem wrFKeyPage : "page" ∈ literalKeyNames := by decide
private theorem wrFKeyPageSize : "pageSize" ∈ literalKeyNames := by decide
private theorem wrFKeyProjectId : "projectId" ∈ literalKeyNames := by decide
private theorem wrFKeyScope : "scope" ∈ literalKeyNames := by decide
private theorem wrFKeySpaceId : "spaceId" ∈ literalKeyNames := by decide
private theorem wrFKeyTaskId : "taskId" ∈ literalKeyNames := by decide

private theorem wrFStringXWire :
    wireString (literal "\"X\"") = true := rfl

private theorem wrFStringXCore :
    coreRead (literal "\"X\"") = some (literal "X") := rfl

private theorem wrFStringFWire :
    wireString (literal "\"F\"") = true := rfl

private theorem wrFStringFCore :
    coreRead (literal "\"F\"") = some (literal "F") := rfl

private theorem wrFStringSWire :
    wireString (literal "\"S\"") = true := rfl

private theorem wrFStringSCore :
    coreRead (literal "\"S\"") = some (literal "S") := rfl

private theorem wrFStringCursorWire :
    wireString (literal "\"a\\\"b\\\\c\"") = true := rfl

private theorem wrFStringCursorCore :
    coreRead (literal "\"a\\\"b\\\\c\"") = some (literal "a\"b\\c") := rfl

private theorem wrFStringPWire :
    wireString (literal "\"P\"") = true := rfl

private theorem wrFStringPCore :
    coreRead (literal "\"P\"") = some (literal "P") := rfl

private theorem wrFStringNextWire :
    wireString (literal "\"next+? x\"") = true := rfl

private theorem wrFStringNextCore :
    coreRead (literal "\"next+? x\"") = some (literal "next+? x") := rfl

private theorem wrFStringTWire :
    wireString (literal "\"T\"") = true := rfl

private theorem wrFStringTCore :
    coreRead (literal "\"T\"") = some (literal "T") := rfl

private theorem wrFStringAWire :
    wireString (literal "\"A\"") = true := rfl

private theorem wrFStringACore :
    coreRead (literal "\"A\"") = some (literal "A") := rfl

private theorem wrFStringDestinationWire :
    wireString (literal "\"/tmp/a\\\"b\\\\c\"") = true := rfl

private theorem wrFStringDestinationCore :
    coreRead (literal "\"/tmp/a\\\"b\\\\c\"") = some (literal "/tmp/a\"b\\c") := rfl

section

local notation "wrFB" => (fixtureBytes Fixture.tasksAccount)
local notation "wrFS27" => ([] : Bytes)
local notation "wrFS26" => (([125] : Bytes) ++ wrFS27)
local notation "wrFS25" => (([125] : Bytes) ++ wrFS26)
local notation "wrFS22" => (literal "\"X\"" ++ wrFS25)
local notation "wrFS21" => (([58] : Bytes) ++ wrFS22)
local notation "wrFS10" => (literal "\"accountId\"" ++ wrFS21)
local notation "wrFS9" => (([123] : Bytes) ++ wrFS10)
local notation "wrFS8" => (([58] : Bytes) ++ wrFS9)
local notation "wrFS1" => (literal "\"scope\"" ++ wrFS8)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 wrFB))
local notation "wrFA8" => (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 wrFB))
local notation "wrFA10" => (tokenLook (Tok.mk K.str (literal "\"accountId\"") 10) (List.drop 21 wrFB))
local notation "wrFA21" => (tokenLook (Tok.mk K.colon [58] 21) (List.drop 22 wrFB))
local notation "wrFA22" => (tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25 wrFB))
local notation "wrFA25" => (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26 wrFB))
local notation "wrFA26" => (tokenLook (Tok.mk K.closeBrace [125] 26) [])
local notation "wrFA27" => (tokenLook (Tok.mk K.eof [] 27) [] (some TokenError.eof))

private theorem wrFAccountSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFAccountSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFAccountSuffix0 rfl

private theorem wrFAccountSuffix8 : List.drop 8 wrFB = wrFS8 :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFAccountSuffix1 rfl

private theorem wrFAccountSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 8) (raw := [58]) wrFAccountSuffix8 rfl

private theorem wrFAccountSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [123]) wrFAccountSuffix9 rfl

private theorem wrFAccountSuffix21 : List.drop 21 wrFB = wrFS21 :=
  wrFDropChunk (a := 10) (raw := (literal "\"accountId\"")) wrFAccountSuffix10 rfl

private theorem wrFAccountSuffix22 : List.drop 22 wrFB = wrFS22 :=
  wrFDropChunk (a := 21) (raw := [58]) wrFAccountSuffix21 rfl

private theorem wrFAccountSuffix25 : List.drop 25 wrFB = wrFS25 :=
  wrFDropChunk (a := 22) (raw := (literal "\"X\"")) wrFAccountSuffix22 rfl

private theorem wrFAccountSuffix26 : List.drop 26 wrFB = wrFS26 :=
  wrFDropChunk (a := 25) (raw := [125]) wrFAccountSuffix25 rfl

private theorem wrFAccountSuffix27 : List.drop 27 wrFB = wrFS27 :=
  wrFDropChunk (a := 26) (raw := [125]) wrFAccountSuffix26 rfl

private theorem wrFAccount0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFAccountSuffix0 wrFAccountSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFAccount1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS8) wrFAccountSuffix1 wrFAccountSuffix8
    (nextLiteralKey "scope" wrFKeyScope 1 wrFS9).1

private theorem wrFAccount8 : next ⟨8, List.drop 8 wrFB⟩ = .success wrFA8 :=
  wrFStep (suffix := wrFS8) (after := wrFS9) wrFAccountSuffix8 wrFAccountSuffix9
    (nextBracesAndSeparators 8 wrFS9).2.2.1

private theorem wrFAccount9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFAccountSuffix9 wrFAccountSuffix10
    (nextBracesAndSeparators 9 wrFS10).1

private theorem wrFAccount10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS21) wrFAccountSuffix10 wrFAccountSuffix21
    (nextLiteralKey "accountId" wrFKeyAccountId 10 wrFS22).1

private theorem wrFAccount21 : next ⟨21, List.drop 21 wrFB⟩ = .success wrFA21 :=
  wrFStep (suffix := wrFS21) (after := wrFS22) wrFAccountSuffix21 wrFAccountSuffix22
    (nextBracesAndSeparators 21 wrFS22).2.2.1

private theorem wrFAccountScan22 :
    scanQ wrFS22 = some ((literal "\"X\""), wrFS25) := rfl

private theorem wrFAccount22 : next ⟨22, List.drop 22 wrFB⟩ = .success wrFA22 :=
  wrFStep (suffix := wrFS22) (after := wrFS25) wrFAccountSuffix22 wrFAccountSuffix25
    (wrFQuotedStep 22 ((literal "\"X\"").drop 1) wrFS25 wrFAccountScan22)

private theorem wrFAccount25 : next ⟨25, List.drop 25 wrFB⟩ = .success wrFA25 :=
  wrFStep (suffix := wrFS25) (after := wrFS26) wrFAccountSuffix25 wrFAccountSuffix26
    (nextBracesAndSeparators 25 wrFS26).2.1

private theorem wrFAccount26 : next ⟨26, List.drop 26 wrFB⟩ = .success wrFA26 :=
  wrFStep (suffix := wrFS26) (after := wrFS27) wrFAccountSuffix26 rfl
    (nextBracesAndSeparators 26 wrFS27).2.1

private theorem wrFAccount27 : next ⟨27, List.drop 27 wrFB⟩ = .success wrFA27 :=
  wrFStep (suffix := wrFS27) (after := wrFS27) wrFAccountSuffix27 rfl
    (nextEnd _ []).1

private theorem wrFAccountAtom22 :
    wireValue 24 2 2 wrFA22 = .success
      (⟨3, 2, []⟩, ⟨25, List.drop 25 wrFB⟩) ∧
    coreValue 24 2 wrFA22 = .success
      (.str (literal "X"), ⟨2, 2, []⟩, wrFA25) :=
  stringPasses 23 2 2 22 (literal "\"X\"") (literal "X") (List.drop 25 wrFB) wrFA25
    (by decide) wrFStringXWire wrFStringXCore wrFAccount25

private theorem wrFAccountWire9 :
    wireValue 26 1 1 wrFA9 = .success
      (⟨3, 2, [namedEvent 2 "accountId" 1]⟩, ⟨26, List.drop 26 wrFB⟩) := by
  have key10 : wireKey wrFA10 [] = .success (literal "accountId") :=
    wrFKeyAccepted "accountId" wrFKeyAccountId 10 wrFS22 []
    (by decide) (by decide)
  have members10 := wireLastMember 24 2 2 []
    wrFA10 wrFA21 wrFA22 wrFA25 (literal "accountId")
    ⟨3, 2, []⟩ ⟨25, List.drop 25 wrFB⟩
    key10 wrFAccount21 rfl wrFAccount22 wrFAccountAtom22.1 wrFAccount25 rfl
  exact wireNonemptyObject 25 1 1 9 (List.drop 10 wrFB) wrFA10
    ⟨3, 2, [namedEvent 2 "accountId" 1]⟩ ⟨26, List.drop 26 wrFB⟩
    (by decide) (by decide) wrFAccount10 (by decide) members10

private theorem wrFAccountCore9 :
    coreValue 26 1 wrFA9 = .success
      (.obj [((literal "accountId"), .str (literal "X"))], ⟨1, 2, [namedEvent 2 "accountId" 1]⟩, wrFA26) := by
  have members10 := coreLastMember 24 2 [] false
    wrFA10 wrFA21 wrFA22 wrFA25 (literal "accountId") (.str (literal "X"))
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "accountId" wrFKeyAccountId 0 []).2.2 wrFAccount21 rfl wrFAccount22 wrFAccountAtom22.2
    rfl (by decide)
  exact coreObject 25 1 9 (List.drop 10 wrFB) wrFA10 wrFA25 wrFA26
    [((literal "accountId"), .str (literal "X"))] 2 [namedEvent 2 "accountId" 1]
    (by decide) wrFAccount10 members10 rfl wrFAccount26

private theorem wrFAccountWire0 :
    wireValue 28 0 0 wrFA0 = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩, ⟨27, []⟩) := by
  have key1 : wireKey wrFA1 [] = .success (literal "scope") :=
    wrFKeyAccepted "scope" wrFKeyScope 1 wrFS9 []
    (by decide) (by decide)
  have members1 := wireLastMember 26 1 1 []
    wrFA1 wrFA8 wrFA9 wrFA26 (literal "scope")
    ⟨3, 2, [namedEvent 2 "accountId" 1]⟩ ⟨26, List.drop 26 wrFB⟩
    key1 wrFAccount8 rfl wrFAccount9 wrFAccountWire9 wrFAccount26 rfl
  exact wireNonemptyObject 27 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩ ⟨27, []⟩
    (by decide) (by decide) wrFAccount1 (by decide) members1

private theorem wrFAccountCore0 :
    coreValue 28 0 wrFA0 = .success
      (.obj [((literal "scope"), .obj [((literal "accountId"), .str (literal "X"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩, wrFA27) := by
  have members1 := coreLastMember 26 1 [] false
    wrFA1 wrFA8 wrFA9 wrFA26 (literal "scope") (.obj [((literal "accountId"), .str (literal "X"))])
    ⟨1, 2, [namedEvent 2 "accountId" 1]⟩
    rfl (nextLiteralKey "scope" wrFKeyScope 0 []).2.2 wrFAccount8 rfl wrFAccount9 wrFAccountCore9
    rfl (by decide)
  exact coreObject 27 0 0 (List.drop 1 wrFB) wrFA1 wrFA26 wrFA27
    [((literal "scope"), .obj [((literal "accountId"), .str (literal "X"))])] 2 [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]
    (by decide) wrFAccount1 members1 rfl wrFAccount27

private theorem wrFAccountHead : List.head? wrFB = some 123 := rfl
private theorem wrFAccountLength : List.length wrFB = 27 := rfl
private theorem wrFAccountCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFAccountBound : List.length wrFB ≤ 65536 := by
  rw [wrFAccountLength]
  decide

private theorem fixturePassesTasksAccount :
    let b := fixtureBytes .tasksAccount
    let walk := fixtureWalk .tasksAccount
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksAccount⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksAccount, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksAccount) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .tasksAccount)
    ⟨0, (fixtureWalk .tasksAccount).peak, (fixtureWalk .tasksAccount).events⟩
    [((literal "scope"), .obj [((literal "accountId"), .str (literal "X"))])]
    wrFAccountHead wrFAccountCanonical wrFAccountBound wrFAccount0 wrFAccountWire0 wrFAccountCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.tasksSize)
local notation "wrFS48" => ([] : Bytes)
local notation "wrFS47" => (([125] : Bytes) ++ wrFS48)
local notation "wrFS46" => (([125] : Bytes) ++ wrFS47)
local notation "wrFS45" => (([49] : Bytes) ++ wrFS46)
local notation "wrFS44" => (([58] : Bytes) ++ wrFS45)
local notation "wrFS34" => (literal "\"pageSize\"" ++ wrFS44)
local notation "wrFS33" => (([123] : Bytes) ++ wrFS34)
local notation "wrFS32" => (([58] : Bytes) ++ wrFS33)
local notation "wrFS26" => (literal "\"page\"" ++ wrFS32)
local notation "wrFS25" => (([44] : Bytes) ++ wrFS26)
local notation "wrFS24" => (([125] : Bytes) ++ wrFS25)
local notation "wrFS21" => (literal "\"F\"" ++ wrFS24)
local notation "wrFS20" => (([58] : Bytes) ++ wrFS21)
local notation "wrFS10" => (literal "\"folderId\"" ++ wrFS20)
local notation "wrFS9" => (([123] : Bytes) ++ wrFS10)
local notation "wrFS8" => (([58] : Bytes) ++ wrFS9)
local notation "wrFS1" => (literal "\"scope\"" ++ wrFS8)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 wrFB))
local notation "wrFA8" => (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 wrFB))
local notation "wrFA10" => (tokenLook (Tok.mk K.str (literal "\"folderId\"") 10) (List.drop 20 wrFB))
local notation "wrFA20" => (tokenLook (Tok.mk K.colon [58] 20) (List.drop 21 wrFB))
local notation "wrFA21" => (tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24 wrFB))
local notation "wrFA24" => (tokenLook (Tok.mk K.closeBrace [125] 24) (List.drop 25 wrFB))
local notation "wrFA25" => (tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 wrFB))
local notation "wrFA26" => (tokenLook (Tok.mk K.str (literal "\"page\"") 26) (List.drop 32 wrFB))
local notation "wrFA32" => (tokenLook (Tok.mk K.colon [58] 32) (List.drop 33 wrFB))
local notation "wrFA33" => (tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34 wrFB))
local notation "wrFA34" => (tokenLook (Tok.mk K.str (literal "\"pageSize\"") 34) (List.drop 44 wrFB))
local notation "wrFA44" => (tokenLook (Tok.mk K.colon [58] 44) (List.drop 45 wrFB))
local notation "wrFA45" => (tokenLook (Tok.mk K.integer [49] 45) (List.drop 46 wrFB))
local notation "wrFA46" => (tokenLook (Tok.mk K.closeBrace [125] 46) (List.drop 47 wrFB))
local notation "wrFA47" => (tokenLook (Tok.mk K.closeBrace [125] 47) [])
local notation "wrFA48" => (tokenLook (Tok.mk K.eof [] 48) [] (some TokenError.eof))

private theorem wrFSizeSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFSizeSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFSizeSuffix0 rfl

private theorem wrFSizeSuffix8 : List.drop 8 wrFB = wrFS8 :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFSizeSuffix1 rfl

private theorem wrFSizeSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 8) (raw := [58]) wrFSizeSuffix8 rfl

private theorem wrFSizeSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [123]) wrFSizeSuffix9 rfl

private theorem wrFSizeSuffix20 : List.drop 20 wrFB = wrFS20 :=
  wrFDropChunk (a := 10) (raw := (literal "\"folderId\"")) wrFSizeSuffix10 rfl

private theorem wrFSizeSuffix21 : List.drop 21 wrFB = wrFS21 :=
  wrFDropChunk (a := 20) (raw := [58]) wrFSizeSuffix20 rfl

private theorem wrFSizeSuffix24 : List.drop 24 wrFB = wrFS24 :=
  wrFDropChunk (a := 21) (raw := (literal "\"F\"")) wrFSizeSuffix21 rfl

private theorem wrFSizeSuffix25 : List.drop 25 wrFB = wrFS25 :=
  wrFDropChunk (a := 24) (raw := [125]) wrFSizeSuffix24 rfl

private theorem wrFSizeSuffix26 : List.drop 26 wrFB = wrFS26 :=
  wrFDropChunk (a := 25) (raw := [44]) wrFSizeSuffix25 rfl

private theorem wrFSizeSuffix32 : List.drop 32 wrFB = wrFS32 :=
  wrFDropChunk (a := 26) (raw := (literal "\"page\"")) wrFSizeSuffix26 rfl

private theorem wrFSizeSuffix33 : List.drop 33 wrFB = wrFS33 :=
  wrFDropChunk (a := 32) (raw := [58]) wrFSizeSuffix32 rfl

private theorem wrFSizeSuffix34 : List.drop 34 wrFB = wrFS34 :=
  wrFDropChunk (a := 33) (raw := [123]) wrFSizeSuffix33 rfl

private theorem wrFSizeSuffix44 : List.drop 44 wrFB = wrFS44 :=
  wrFDropChunk (a := 34) (raw := (literal "\"pageSize\"")) wrFSizeSuffix34 rfl

private theorem wrFSizeSuffix45 : List.drop 45 wrFB = wrFS45 :=
  wrFDropChunk (a := 44) (raw := [58]) wrFSizeSuffix44 rfl

private theorem wrFSizeSuffix46 : List.drop 46 wrFB = wrFS46 :=
  wrFDropChunk (a := 45) (raw := [49]) wrFSizeSuffix45 rfl

private theorem wrFSizeSuffix47 : List.drop 47 wrFB = wrFS47 :=
  wrFDropChunk (a := 46) (raw := [125]) wrFSizeSuffix46 rfl

private theorem wrFSizeSuffix48 : List.drop 48 wrFB = wrFS48 :=
  wrFDropChunk (a := 47) (raw := [125]) wrFSizeSuffix47 rfl

private theorem wrFSize0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFSizeSuffix0 wrFSizeSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFSize1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS8) wrFSizeSuffix1 wrFSizeSuffix8
    (nextLiteralKey "scope" wrFKeyScope 1 wrFS9).1

private theorem wrFSize8 : next ⟨8, List.drop 8 wrFB⟩ = .success wrFA8 :=
  wrFStep (suffix := wrFS8) (after := wrFS9) wrFSizeSuffix8 wrFSizeSuffix9
    (nextBracesAndSeparators 8 wrFS9).2.2.1

private theorem wrFSize9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFSizeSuffix9 wrFSizeSuffix10
    (nextBracesAndSeparators 9 wrFS10).1

private theorem wrFSize10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS20) wrFSizeSuffix10 wrFSizeSuffix20
    (nextLiteralKey "folderId" wrFKeyFolderId 10 wrFS21).1

private theorem wrFSize20 : next ⟨20, List.drop 20 wrFB⟩ = .success wrFA20 :=
  wrFStep (suffix := wrFS20) (after := wrFS21) wrFSizeSuffix20 wrFSizeSuffix21
    (nextBracesAndSeparators 20 wrFS21).2.2.1

private theorem wrFSizeScan21 :
    scanQ wrFS21 = some ((literal "\"F\""), wrFS24) := rfl

private theorem wrFSize21 : next ⟨21, List.drop 21 wrFB⟩ = .success wrFA21 :=
  wrFStep (suffix := wrFS21) (after := wrFS24) wrFSizeSuffix21 wrFSizeSuffix24
    (wrFQuotedStep 21 ((literal "\"F\"").drop 1) wrFS24 wrFSizeScan21)

private theorem wrFSize24 : next ⟨24, List.drop 24 wrFB⟩ = .success wrFA24 :=
  wrFStep (suffix := wrFS24) (after := wrFS25) wrFSizeSuffix24 wrFSizeSuffix25
    (nextBracesAndSeparators 24 wrFS25).2.1

private theorem wrFSize25 : next ⟨25, List.drop 25 wrFB⟩ = .success wrFA25 :=
  wrFStep (suffix := wrFS25) (after := wrFS26) wrFSizeSuffix25 wrFSizeSuffix26
    (nextBracesAndSeparators 25 wrFS26).2.2.2

private theorem wrFSize26 : next ⟨26, List.drop 26 wrFB⟩ = .success wrFA26 :=
  wrFStep (suffix := wrFS26) (after := wrFS32) wrFSizeSuffix26 wrFSizeSuffix32
    (nextLiteralKey "page" wrFKeyPage 26 wrFS33).1

private theorem wrFSize32 : next ⟨32, List.drop 32 wrFB⟩ = .success wrFA32 :=
  wrFStep (suffix := wrFS32) (after := wrFS33) wrFSizeSuffix32 wrFSizeSuffix33
    (nextBracesAndSeparators 32 wrFS33).2.2.1

private theorem wrFSize33 : next ⟨33, List.drop 33 wrFB⟩ = .success wrFA33 :=
  wrFStep (suffix := wrFS33) (after := wrFS34) wrFSizeSuffix33 wrFSizeSuffix34
    (nextBracesAndSeparators 33 wrFS34).1

private theorem wrFSize34 : next ⟨34, List.drop 34 wrFB⟩ = .success wrFA34 :=
  wrFStep (suffix := wrFS34) (after := wrFS44) wrFSizeSuffix34 wrFSizeSuffix44
    (nextLiteralKey "pageSize" wrFKeyPageSize 34 wrFS45).1

private theorem wrFSize44 : next ⟨44, List.drop 44 wrFB⟩ = .success wrFA44 :=
  wrFStep (suffix := wrFS44) (after := wrFS45) wrFSizeSuffix44 wrFSizeSuffix45
    (nextBracesAndSeparators 44 wrFS45).2.2.1

private theorem wrFSizeDecimal45 :
    next ⟨45, wrFS45⟩ = .success (tokenLook ⟨.integer, [49], 45⟩ wrFS46) ∧
    wireInteger [49] = true ∧ coreInt [49] = some (.integer 1) :=
  nextPageDecimal 1 (by decide) (by decide) 45 wrFS46
    (Or.inr ⟨125, wrFS47, Or.inr rfl, rfl⟩)

private theorem wrFSize45 : next ⟨45, List.drop 45 wrFB⟩ = .success wrFA45 :=
  wrFStep (suffix := wrFS45) (after := wrFS46) wrFSizeSuffix45 wrFSizeSuffix46
    wrFSizeDecimal45.1

private theorem wrFSize46 :
    next ⟨46, (fixtureBytes .tasksSize).drop 46⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 46⟩ ((fixtureBytes .tasksSize).drop 47)) :=
  wrFStep (suffix := wrFS46) (after := wrFS47) wrFSizeSuffix46 wrFSizeSuffix47
    (nextBracesAndSeparators 46 wrFS47).2.1

private theorem wrFSize47 : next ⟨47, List.drop 47 wrFB⟩ = .success wrFA47 :=
  wrFStep (suffix := wrFS47) (after := wrFS48) wrFSizeSuffix47 rfl
    (nextBracesAndSeparators 47 wrFS48).2.1

private theorem wrFSize48 : next ⟨48, List.drop 48 wrFB⟩ = .success wrFA48 :=
  wrFStep (suffix := wrFS48) (after := wrFS48) wrFSizeSuffix48 rfl
    (nextEnd _ []).1

private theorem wrFSizeAtom21 :
    wireValue 45 2 2 wrFA21 = .success
      (⟨3, 2, []⟩, ⟨24, List.drop 24 wrFB⟩) ∧
    coreValue 45 2 wrFA21 = .success
      (.str (literal "F"), ⟨2, 2, []⟩, wrFA24) :=
  stringPasses 44 2 2 21 (literal "\"F\"") (literal "F") (List.drop 24 wrFB) wrFA24
    (by decide) wrFStringFWire wrFStringFCore wrFSize24

private theorem wrFSizeWire9 :
    wireValue 47 1 1 wrFA9 = .success
      (⟨3, 2, [namedEvent 2 "folderId" 1]⟩, ⟨25, List.drop 25 wrFB⟩) := by
  have key10 : wireKey wrFA10 [] = .success (literal "folderId") :=
    wrFKeyAccepted "folderId" wrFKeyFolderId 10 wrFS21 []
    (by decide) (by decide)
  have members10 := wireLastMember 45 2 2 []
    wrFA10 wrFA20 wrFA21 wrFA24 (literal "folderId")
    ⟨3, 2, []⟩ ⟨24, List.drop 24 wrFB⟩
    key10 wrFSize20 rfl wrFSize21 wrFSizeAtom21.1 wrFSize24 rfl
  exact wireNonemptyObject 46 1 1 9 (List.drop 10 wrFB) wrFA10
    ⟨3, 2, [namedEvent 2 "folderId" 1]⟩ ⟨25, List.drop 25 wrFB⟩
    (by decide) (by decide) wrFSize10 (by decide) members10

private theorem wrFSizeCore9 :
    coreValue 47 1 wrFA9 = .success
      (.obj [((literal "folderId"), .str (literal "F"))], ⟨1, 2, [namedEvent 2 "folderId" 1]⟩, wrFA25) := by
  have members10 := coreLastMember 45 2 [] false
    wrFA10 wrFA20 wrFA21 wrFA24 (literal "folderId") (.str (literal "F"))
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "folderId" wrFKeyFolderId 0 []).2.2 wrFSize20 rfl wrFSize21 wrFSizeAtom21.2
    rfl (by decide)
  exact coreObject 46 1 9 (List.drop 10 wrFB) wrFA10 wrFA24 wrFA25
    [((literal "folderId"), .str (literal "F"))] 2 [namedEvent 2 "folderId" 1]
    (by decide) wrFSize10 members10 rfl wrFSize25

private theorem wrFSizeAtom45 :
    wireValue 44 2 4 wrFA45 = .success
      (⟨5, 2, []⟩, ⟨46, List.drop 46 wrFB⟩) ∧
    coreValue 44 2 wrFA45 = .success
      (.integer 1, ⟨2, 2, []⟩, wrFA46) :=
  integerPasses 43 2 4 45 [49] (List.drop 46 wrFB) 1 wrFA46
    (by decide) wrFSizeDecimal45.2.1 wrFSizeDecimal45.2.2 wrFSize46

private theorem wrFSizeWire33 :
    wireValue 46 1 3 wrFA33 = .success
      (⟨5, 2, [namedEvent 2 "pageSize" 1]⟩, ⟨47, List.drop 47 wrFB⟩) := by
  have key34 : wireKey wrFA34 [] = .success (literal "pageSize") :=
    wrFKeyAccepted "pageSize" wrFKeyPageSize 34 wrFS45 []
    (by decide) (by decide)
  have members34 := wireLastMember 44 2 4 []
    wrFA34 wrFA44 wrFA45 wrFA46 (literal "pageSize")
    ⟨5, 2, []⟩ ⟨46, List.drop 46 wrFB⟩
    key34 wrFSize44 rfl wrFSize45 wrFSizeAtom45.1 wrFSize46 rfl
  exact wireNonemptyObject 45 1 3 33 (List.drop 34 wrFB) wrFA34
    ⟨5, 2, [namedEvent 2 "pageSize" 1]⟩ ⟨47, List.drop 47 wrFB⟩
    (by decide) (by decide) wrFSize34 (by decide) members34

private theorem wrFSizeCore33 :
    coreValue 46 1 wrFA33 = .success
      (.obj [((literal "pageSize"), .integer 1)], ⟨1, 2, [namedEvent 2 "pageSize" 1]⟩, wrFA47) := by
  have members34 := coreLastMember 44 2 [] false
    wrFA34 wrFA44 wrFA45 wrFA46 (literal "pageSize") (.integer 1)
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "pageSize" wrFKeyPageSize 0 []).2.2 wrFSize44 rfl wrFSize45 wrFSizeAtom45.2
    rfl (by decide)
  exact coreObject 45 1 33 (List.drop 34 wrFB) wrFA34 wrFA46 wrFA47
    [((literal "pageSize"), .integer 1)] 2 [namedEvent 2 "pageSize" 1]
    (by decide) wrFSize34 members34 rfl wrFSize47

private theorem wrFSizeWire0 :
    wireValue 49 0 0 wrFA0 = .success
      (⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]⟩, ⟨48, []⟩) := by
  have key26 : wireKey wrFA26 [(literal "scope")] = .success (literal "page") :=
    wrFKeyAccepted "page" wrFKeyPage 26 wrFS33 [(literal "scope")]
    (by decide) (by decide)
  have members26 := wireLastMember 46 1 3 [(literal "scope")]
    wrFA26 wrFA32 wrFA33 wrFA47 (literal "page")
    ⟨5, 2, [namedEvent 2 "pageSize" 1]⟩ ⟨47, List.drop 47 wrFB⟩
    key26 wrFSize32 rfl wrFSize33 wrFSizeWire33 wrFSize47 rfl
  have key1 : wireKey wrFA1 [] = .success (literal "scope") :=
    wrFKeyAccepted "scope" wrFKeyScope 1 wrFS9 []
    (by decide) (by decide)
  have members1 := wireMoreMembers 47 1 1 []
    wrFA1 wrFA8 wrFA9 wrFA25 wrFA26 (literal "scope")
    ⟨3, 2, [namedEvent 2 "folderId" 1]⟩ ⟨5, 2, [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1]⟩
    ⟨25, List.drop 25 wrFB⟩ ⟨48, []⟩
    key1 wrFSize8 rfl wrFSize9 wrFSizeWire9 wrFSize25 rfl
    wrFSize26 members26
  exact wireNonemptyObject 48 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]⟩ ⟨48, []⟩
    (by decide) (by decide) wrFSize1 (by decide) members1

private theorem wrFSizeCore0 :
    coreValue 49 0 wrFA0 = .success
      (.obj [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])], ⟨0, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]⟩, wrFA48) := by
  have members26 := coreLastMember 46 1 [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))])] true
    wrFA26 wrFA32 wrFA33 wrFA47 (literal "page") (.obj [((literal "pageSize"), .integer 1)])
    ⟨1, 2, [namedEvent 2 "pageSize" 1]⟩
    rfl (nextLiteralKey "page" wrFKeyPage 0 []).2.2 wrFSize32 rfl wrFSize33 wrFSizeCore33
    rfl (by decide)
  have members1 := coreMoreMembers 47 1 [] [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])] false false
    wrFA1 wrFA8 wrFA9 wrFA25 wrFA26 wrFA47
    (literal "scope") (.obj [((literal "folderId"), .str (literal "F"))]) ⟨1, 2, [namedEvent 2 "folderId" 1]⟩ 2 [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1]
    rfl (nextLiteralKey "scope" wrFKeyScope 0 []).2.2 wrFSize8 rfl wrFSize9 wrFSizeCore9
    rfl (by decide) wrFSize26 members26
  exact coreObject 48 0 0 (List.drop 1 wrFB) wrFA1 wrFA47 wrFA48
    [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])] 2 [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]
    (by decide) wrFSize1 members1 rfl wrFSize48

private theorem wrFSizeHead : List.head? wrFB = some 123 := rfl
private theorem wrFSizeLength : List.length wrFB = 48 := rfl
private theorem wrFSizeCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFSizeBound : List.length wrFB ≤ 65536 := by
  rw [wrFSizeLength]
  decide

private theorem fixturePassesTasksSize :
    let b := fixtureBytes .tasksSize
    let walk := fixtureWalk .tasksSize
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksSize⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksSize, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksSize) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .tasksSize)
    ⟨0, (fixtureWalk .tasksSize).peak, (fixtureWalk .tasksSize).events⟩
    [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])]
    wrFSizeHead wrFSizeCanonical wrFSizeBound wrFSize0 wrFSizeWire0 wrFSizeCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.tasksCursor)
local notation "wrFS60" => ([] : Bytes)
local notation "wrFS59" => (([125] : Bytes) ++ wrFS60)
local notation "wrFS58" => (([125] : Bytes) ++ wrFS59)
local notation "wrFS49" => (literal "\"a\\\"b\\\\c\"" ++ wrFS58)
local notation "wrFS48" => (([58] : Bytes) ++ wrFS49)
local notation "wrFS33" => (literal "\"nextPageToken\"" ++ wrFS48)
local notation "wrFS32" => (([123] : Bytes) ++ wrFS33)
local notation "wrFS31" => (([58] : Bytes) ++ wrFS32)
local notation "wrFS25" => (literal "\"page\"" ++ wrFS31)
local notation "wrFS24" => (([44] : Bytes) ++ wrFS25)
local notation "wrFS23" => (([125] : Bytes) ++ wrFS24)
local notation "wrFS20" => (literal "\"S\"" ++ wrFS23)
local notation "wrFS19" => (([58] : Bytes) ++ wrFS20)
local notation "wrFS10" => (literal "\"spaceId\"" ++ wrFS19)
local notation "wrFS9" => (([123] : Bytes) ++ wrFS10)
local notation "wrFS8" => (([58] : Bytes) ++ wrFS9)
local notation "wrFS1" => (literal "\"scope\"" ++ wrFS8)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 wrFB))
local notation "wrFA8" => (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 wrFB))
local notation "wrFA10" => (tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10) (List.drop 19 wrFB))
local notation "wrFA19" => (tokenLook (Tok.mk K.colon [58] 19) (List.drop 20 wrFB))
local notation "wrFA20" => (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23 wrFB))
local notation "wrFA23" => (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24 wrFB))
local notation "wrFA24" => (tokenLook (Tok.mk K.comma [44] 24) (List.drop 25 wrFB))
local notation "wrFA25" => (tokenLook (Tok.mk K.str (literal "\"page\"") 25) (List.drop 31 wrFB))
local notation "wrFA31" => (tokenLook (Tok.mk K.colon [58] 31) (List.drop 32 wrFB))
local notation "wrFA32" => (tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33 wrFB))
local notation "wrFA33" => (tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 33) (List.drop 48 wrFB))
local notation "wrFA48" => (tokenLook (Tok.mk K.colon [58] 48) (List.drop 49 wrFB))
local notation "wrFA49" => (tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58 wrFB))
local notation "wrFA58" => (tokenLook (Tok.mk K.closeBrace [125] 58) (List.drop 59 wrFB))
local notation "wrFA59" => (tokenLook (Tok.mk K.closeBrace [125] 59) [])
local notation "wrFA60" => (tokenLook (Tok.mk K.eof [] 60) [] (some TokenError.eof))

private theorem wrFCursorSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFCursorSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFCursorSuffix0 rfl

private theorem wrFCursorSuffix8 : List.drop 8 wrFB = wrFS8 :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFCursorSuffix1 rfl

private theorem wrFCursorSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 8) (raw := [58]) wrFCursorSuffix8 rfl

private theorem wrFCursorSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [123]) wrFCursorSuffix9 rfl

private theorem wrFCursorSuffix19 : List.drop 19 wrFB = wrFS19 :=
  wrFDropChunk (a := 10) (raw := (literal "\"spaceId\"")) wrFCursorSuffix10 rfl

private theorem wrFCursorSuffix20 : List.drop 20 wrFB = wrFS20 :=
  wrFDropChunk (a := 19) (raw := [58]) wrFCursorSuffix19 rfl

private theorem wrFCursorSuffix23 : List.drop 23 wrFB = wrFS23 :=
  wrFDropChunk (a := 20) (raw := (literal "\"S\"")) wrFCursorSuffix20 rfl

private theorem wrFCursorSuffix24 : List.drop 24 wrFB = wrFS24 :=
  wrFDropChunk (a := 23) (raw := [125]) wrFCursorSuffix23 rfl

private theorem wrFCursorSuffix25 : List.drop 25 wrFB = wrFS25 :=
  wrFDropChunk (a := 24) (raw := [44]) wrFCursorSuffix24 rfl

private theorem wrFCursorSuffix31 : List.drop 31 wrFB = wrFS31 :=
  wrFDropChunk (a := 25) (raw := (literal "\"page\"")) wrFCursorSuffix25 rfl

private theorem wrFCursorSuffix32 : List.drop 32 wrFB = wrFS32 :=
  wrFDropChunk (a := 31) (raw := [58]) wrFCursorSuffix31 rfl

private theorem wrFCursorSuffix33 : List.drop 33 wrFB = wrFS33 :=
  wrFDropChunk (a := 32) (raw := [123]) wrFCursorSuffix32 rfl

private theorem wrFCursorSuffix48 : List.drop 48 wrFB = wrFS48 :=
  wrFDropChunk (a := 33) (raw := (literal "\"nextPageToken\"")) wrFCursorSuffix33 rfl

private theorem wrFCursorSuffix49 : List.drop 49 wrFB = wrFS49 :=
  wrFDropChunk (a := 48) (raw := [58]) wrFCursorSuffix48 rfl

private theorem wrFCursorSuffix58 : List.drop 58 wrFB = wrFS58 :=
  wrFDropChunk (a := 49) (raw := (literal "\"a\\\"b\\\\c\"")) wrFCursorSuffix49 rfl

private theorem wrFCursorSuffix59 : List.drop 59 wrFB = wrFS59 :=
  wrFDropChunk (a := 58) (raw := [125]) wrFCursorSuffix58 rfl

private theorem wrFCursorSuffix60 : List.drop 60 wrFB = wrFS60 :=
  wrFDropChunk (a := 59) (raw := [125]) wrFCursorSuffix59 rfl

private theorem wrFCursor0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFCursorSuffix0 wrFCursorSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFCursor1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS8) wrFCursorSuffix1 wrFCursorSuffix8
    (nextLiteralKey "scope" wrFKeyScope 1 wrFS9).1

private theorem wrFCursor8 : next ⟨8, List.drop 8 wrFB⟩ = .success wrFA8 :=
  wrFStep (suffix := wrFS8) (after := wrFS9) wrFCursorSuffix8 wrFCursorSuffix9
    (nextBracesAndSeparators 8 wrFS9).2.2.1

private theorem wrFCursor9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFCursorSuffix9 wrFCursorSuffix10
    (nextBracesAndSeparators 9 wrFS10).1

private theorem wrFCursor10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS19) wrFCursorSuffix10 wrFCursorSuffix19
    (nextLiteralKey "spaceId" wrFKeySpaceId 10 wrFS20).1

private theorem wrFCursor19 : next ⟨19, List.drop 19 wrFB⟩ = .success wrFA19 :=
  wrFStep (suffix := wrFS19) (after := wrFS20) wrFCursorSuffix19 wrFCursorSuffix20
    (nextBracesAndSeparators 19 wrFS20).2.2.1

private theorem wrFCursorScan20 :
    scanQ wrFS20 = some ((literal "\"S\""), wrFS23) := rfl

private theorem wrFCursor20 : next ⟨20, List.drop 20 wrFB⟩ = .success wrFA20 :=
  wrFStep (suffix := wrFS20) (after := wrFS23) wrFCursorSuffix20 wrFCursorSuffix23
    (wrFQuotedStep 20 ((literal "\"S\"").drop 1) wrFS23 wrFCursorScan20)

private theorem wrFCursor23 : next ⟨23, List.drop 23 wrFB⟩ = .success wrFA23 :=
  wrFStep (suffix := wrFS23) (after := wrFS24) wrFCursorSuffix23 wrFCursorSuffix24
    (nextBracesAndSeparators 23 wrFS24).2.1

private theorem wrFCursor24 : next ⟨24, List.drop 24 wrFB⟩ = .success wrFA24 :=
  wrFStep (suffix := wrFS24) (after := wrFS25) wrFCursorSuffix24 wrFCursorSuffix25
    (nextBracesAndSeparators 24 wrFS25).2.2.2

private theorem wrFCursor25 : next ⟨25, List.drop 25 wrFB⟩ = .success wrFA25 :=
  wrFStep (suffix := wrFS25) (after := wrFS31) wrFCursorSuffix25 wrFCursorSuffix31
    (nextLiteralKey "page" wrFKeyPage 25 wrFS32).1

private theorem wrFCursor31 : next ⟨31, List.drop 31 wrFB⟩ = .success wrFA31 :=
  wrFStep (suffix := wrFS31) (after := wrFS32) wrFCursorSuffix31 wrFCursorSuffix32
    (nextBracesAndSeparators 31 wrFS32).2.2.1

private theorem wrFCursor32 : next ⟨32, List.drop 32 wrFB⟩ = .success wrFA32 :=
  wrFStep (suffix := wrFS32) (after := wrFS33) wrFCursorSuffix32 wrFCursorSuffix33
    (nextBracesAndSeparators 32 wrFS33).1

private theorem wrFCursor33 : next ⟨33, List.drop 33 wrFB⟩ = .success wrFA33 :=
  wrFStep (suffix := wrFS33) (after := wrFS48) wrFCursorSuffix33 wrFCursorSuffix48
    (nextLiteralKey "nextPageToken" wrFKeyNextPageToken 33 wrFS49).1

private theorem wrFCursor48 : next ⟨48, List.drop 48 wrFB⟩ = .success wrFA48 :=
  wrFStep (suffix := wrFS48) (after := wrFS49) wrFCursorSuffix48 wrFCursorSuffix49
    (nextBracesAndSeparators 48 wrFS49).2.2.1

private theorem wrFCursorScan49 :
    scanQ wrFS49 = some ((literal "\"a\\\"b\\\\c\""), wrFS58) := rfl

private theorem wrFCursor49 : next ⟨49, List.drop 49 wrFB⟩ = .success wrFA49 :=
  wrFStep (suffix := wrFS49) (after := wrFS58) wrFCursorSuffix49 wrFCursorSuffix58
    (wrFQuotedStep 49 ((literal "\"a\\\"b\\\\c\"").drop 1) wrFS58 wrFCursorScan49)

private theorem wrFCursor58 : next ⟨58, List.drop 58 wrFB⟩ = .success wrFA58 :=
  wrFStep (suffix := wrFS58) (after := wrFS59) wrFCursorSuffix58 wrFCursorSuffix59
    (nextBracesAndSeparators 58 wrFS59).2.1

private theorem wrFCursor59 : next ⟨59, List.drop 59 wrFB⟩ = .success wrFA59 :=
  wrFStep (suffix := wrFS59) (after := wrFS60) wrFCursorSuffix59 rfl
    (nextBracesAndSeparators 59 wrFS60).2.1

private theorem wrFCursor60 : next ⟨60, List.drop 60 wrFB⟩ = .success wrFA60 :=
  wrFStep (suffix := wrFS60) (after := wrFS60) wrFCursorSuffix60 rfl
    (nextEnd _ []).1

private theorem wrFCursorAtom20 :
    wireValue 57 2 2 wrFA20 = .success
      (⟨3, 2, []⟩, ⟨23, List.drop 23 wrFB⟩) ∧
    coreValue 57 2 wrFA20 = .success
      (.str (literal "S"), ⟨2, 2, []⟩, wrFA23) :=
  stringPasses 56 2 2 20 (literal "\"S\"") (literal "S") (List.drop 23 wrFB) wrFA23
    (by decide) wrFStringSWire wrFStringSCore wrFCursor23

private theorem wrFCursorWire9 :
    wireValue 59 1 1 wrFA9 = .success
      (⟨3, 2, [namedEvent 2 "spaceId" 1]⟩, ⟨24, List.drop 24 wrFB⟩) := by
  have key10 : wireKey wrFA10 [] = .success (literal "spaceId") :=
    wrFKeyAccepted "spaceId" wrFKeySpaceId 10 wrFS20 []
    (by decide) (by decide)
  have members10 := wireLastMember 57 2 2 []
    wrFA10 wrFA19 wrFA20 wrFA23 (literal "spaceId")
    ⟨3, 2, []⟩ ⟨23, List.drop 23 wrFB⟩
    key10 wrFCursor19 rfl wrFCursor20 wrFCursorAtom20.1 wrFCursor23 rfl
  exact wireNonemptyObject 58 1 1 9 (List.drop 10 wrFB) wrFA10
    ⟨3, 2, [namedEvent 2 "spaceId" 1]⟩ ⟨24, List.drop 24 wrFB⟩
    (by decide) (by decide) wrFCursor10 (by decide) members10

private theorem wrFCursorCore9 :
    coreValue 59 1 wrFA9 = .success
      (.obj [((literal "spaceId"), .str (literal "S"))], ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩, wrFA24) := by
  have members10 := coreLastMember 57 2 [] false
    wrFA10 wrFA19 wrFA20 wrFA23 (literal "spaceId") (.str (literal "S"))
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "spaceId" wrFKeySpaceId 0 []).2.2 wrFCursor19 rfl wrFCursor20 wrFCursorAtom20.2
    rfl (by decide)
  exact coreObject 58 1 9 (List.drop 10 wrFB) wrFA10 wrFA23 wrFA24
    [((literal "spaceId"), .str (literal "S"))] 2 [namedEvent 2 "spaceId" 1]
    (by decide) wrFCursor10 members10 rfl wrFCursor24

private theorem wrFCursorAtom49 :
    wireValue 56 2 4 wrFA49 = .success
      (⟨5, 2, []⟩, ⟨58, List.drop 58 wrFB⟩) ∧
    coreValue 56 2 wrFA49 = .success
      (.str (literal "a\"b\\c"), ⟨2, 2, []⟩, wrFA58) :=
  stringPasses 55 2 4 49 (literal "\"a\\\"b\\\\c\"") (literal "a\"b\\c") (List.drop 58 wrFB) wrFA58
    (by decide) wrFStringCursorWire wrFStringCursorCore wrFCursor58

private theorem wrFCursorWire32 :
    wireValue 58 1 3 wrFA32 = .success
      (⟨5, 2, [namedEvent 2 "nextPageToken" 1]⟩, ⟨59, List.drop 59 wrFB⟩) := by
  have key33 : wireKey wrFA33 [] = .success (literal "nextPageToken") :=
    wrFKeyAccepted "nextPageToken" wrFKeyNextPageToken 33 wrFS49 []
    (by decide) (by decide)
  have members33 := wireLastMember 56 2 4 []
    wrFA33 wrFA48 wrFA49 wrFA58 (literal "nextPageToken")
    ⟨5, 2, []⟩ ⟨58, List.drop 58 wrFB⟩
    key33 wrFCursor48 rfl wrFCursor49 wrFCursorAtom49.1 wrFCursor58 rfl
  exact wireNonemptyObject 57 1 3 32 (List.drop 33 wrFB) wrFA33
    ⟨5, 2, [namedEvent 2 "nextPageToken" 1]⟩ ⟨59, List.drop 59 wrFB⟩
    (by decide) (by decide) wrFCursor33 (by decide) members33

private theorem wrFCursorCore32 :
    coreValue 58 1 wrFA32 = .success
      (.obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))], ⟨1, 2, [namedEvent 2 "nextPageToken" 1]⟩, wrFA59) := by
  have members33 := coreLastMember 56 2 [] false
    wrFA33 wrFA48 wrFA49 wrFA58 (literal "nextPageToken") (.str (literal "a\"b\\c"))
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "nextPageToken" wrFKeyNextPageToken 0 []).2.2 wrFCursor48 rfl wrFCursor49 wrFCursorAtom49.2
    rfl (by decide)
  exact coreObject 57 1 32 (List.drop 33 wrFB) wrFA33 wrFA58 wrFA59
    [((literal "nextPageToken"), .str (literal "a\"b\\c"))] 2 [namedEvent 2 "nextPageToken" 1]
    (by decide) wrFCursor33 members33 rfl wrFCursor59

private theorem wrFCursorWire0 :
    wireValue 61 0 0 wrFA0 = .success
      (⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]⟩, ⟨60, []⟩) := by
  have key25 : wireKey wrFA25 [(literal "scope")] = .success (literal "page") :=
    wrFKeyAccepted "page" wrFKeyPage 25 wrFS32 [(literal "scope")]
    (by decide) (by decide)
  have members25 := wireLastMember 58 1 3 [(literal "scope")]
    wrFA25 wrFA31 wrFA32 wrFA59 (literal "page")
    ⟨5, 2, [namedEvent 2 "nextPageToken" 1]⟩ ⟨59, List.drop 59 wrFB⟩
    key25 wrFCursor31 rfl wrFCursor32 wrFCursorWire32 wrFCursor59 rfl
  have key1 : wireKey wrFA1 [] = .success (literal "scope") :=
    wrFKeyAccepted "scope" wrFKeyScope 1 wrFS9 []
    (by decide) (by decide)
  have members1 := wireMoreMembers 59 1 1 []
    wrFA1 wrFA8 wrFA9 wrFA24 wrFA25 (literal "scope")
    ⟨3, 2, [namedEvent 2 "spaceId" 1]⟩ ⟨5, 2, [namedEvent 1 "page" 2, namedEvent 2 "nextPageToken" 1]⟩
    ⟨24, List.drop 24 wrFB⟩ ⟨60, []⟩
    key1 wrFCursor8 rfl wrFCursor9 wrFCursorWire9 wrFCursor24 rfl
    wrFCursor25 members25
  exact wireNonemptyObject 60 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]⟩ ⟨60, []⟩
    (by decide) (by decide) wrFCursor1 (by decide) members1

private theorem wrFCursorCore0 :
    coreValue 61 0 wrFA0 = .success
      (.obj [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])], ⟨0, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]⟩, wrFA60) := by
  have members25 := coreLastMember 58 1 [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))])] true
    wrFA25 wrFA31 wrFA32 wrFA59 (literal "page") (.obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])
    ⟨1, 2, [namedEvent 2 "nextPageToken" 1]⟩
    rfl (nextLiteralKey "page" wrFKeyPage 0 []).2.2 wrFCursor31 rfl wrFCursor32 wrFCursorCore32
    rfl (by decide)
  have members1 := coreMoreMembers 59 1 [] [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])] false false
    wrFA1 wrFA8 wrFA9 wrFA24 wrFA25 wrFA59
    (literal "scope") (.obj [((literal "spaceId"), .str (literal "S"))]) ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩ 2 [namedEvent 1 "page" 2, namedEvent 2 "nextPageToken" 1]
    rfl (nextLiteralKey "scope" wrFKeyScope 0 []).2.2 wrFCursor8 rfl wrFCursor9 wrFCursorCore9
    rfl (by decide) wrFCursor25 members25
  exact coreObject 60 0 0 (List.drop 1 wrFB) wrFA1 wrFA59 wrFA60
    [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])] 2 [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]
    (by decide) wrFCursor1 members1 rfl wrFCursor60

private theorem wrFCursorHead : List.head? wrFB = some 123 := rfl
private theorem wrFCursorLength : List.length wrFB = 60 := rfl
private theorem wrFCursorCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFCursorBound : List.length wrFB ≤ 65536 := by
  rw [wrFCursorLength]
  decide

private theorem fixturePassesTasksCursor :
    let b := fixtureBytes .tasksCursor
    let walk := fixtureWalk .tasksCursor
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksCursor⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksCursor, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksCursor) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .tasksCursor)
    ⟨0, (fixtureWalk .tasksCursor).peak, (fixtureWalk .tasksCursor).events⟩
    [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])]
    wrFCursorHead wrFCursorCanonical wrFCursorBound wrFCursor0 wrFCursorWire0 wrFCursorCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.tasksBoth)
local notation "wrFS79" => ([] : Bytes)
local notation "wrFS78" => (([125] : Bytes) ++ wrFS79)
local notation "wrFS77" => (([125] : Bytes) ++ wrFS78)
local notation "wrFS67" => (literal "\"next+? x\"" ++ wrFS77)
local notation "wrFS66" => (([58] : Bytes) ++ wrFS67)
local notation "wrFS51" => (literal "\"nextPageToken\"" ++ wrFS66)
local notation "wrFS50" => (([44] : Bytes) ++ wrFS51)
local notation "wrFS46" => (([49, 48, 48, 48] : Bytes) ++ wrFS50)
local notation "wrFS45" => (([58] : Bytes) ++ wrFS46)
local notation "wrFS35" => (literal "\"pageSize\"" ++ wrFS45)
local notation "wrFS34" => (([123] : Bytes) ++ wrFS35)
local notation "wrFS33" => (([58] : Bytes) ++ wrFS34)
local notation "wrFS27" => (literal "\"page\"" ++ wrFS33)
local notation "wrFS26" => (([44] : Bytes) ++ wrFS27)
local notation "wrFS25" => (([125] : Bytes) ++ wrFS26)
local notation "wrFS22" => (literal "\"P\"" ++ wrFS25)
local notation "wrFS21" => (([58] : Bytes) ++ wrFS22)
local notation "wrFS10" => (literal "\"projectId\"" ++ wrFS21)
local notation "wrFS9" => (([123] : Bytes) ++ wrFS10)
local notation "wrFS8" => (([58] : Bytes) ++ wrFS9)
local notation "wrFS1" => (literal "\"scope\"" ++ wrFS8)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 wrFB))
local notation "wrFA8" => (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 wrFB))
local notation "wrFA10" => (tokenLook (Tok.mk K.str (literal "\"projectId\"") 10) (List.drop 21 wrFB))
local notation "wrFA21" => (tokenLook (Tok.mk K.colon [58] 21) (List.drop 22 wrFB))
local notation "wrFA22" => (tokenLook (Tok.mk K.str (literal "\"P\"") 22) (List.drop 25 wrFB))
local notation "wrFA25" => (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26 wrFB))
local notation "wrFA26" => (tokenLook (Tok.mk K.comma [44] 26) (List.drop 27 wrFB))
local notation "wrFA27" => (tokenLook (Tok.mk K.str (literal "\"page\"") 27) (List.drop 33 wrFB))
local notation "wrFA33" => (tokenLook (Tok.mk K.colon [58] 33) (List.drop 34 wrFB))
local notation "wrFA34" => (tokenLook (Tok.mk K.openBrace [123] 34) (List.drop 35 wrFB))
local notation "wrFA35" => (tokenLook (Tok.mk K.str (literal "\"pageSize\"") 35) (List.drop 45 wrFB))
local notation "wrFA45" => (tokenLook (Tok.mk K.colon [58] 45) (List.drop 46 wrFB))
local notation "wrFA46" => (tokenLook (Tok.mk K.integer [49, 48, 48, 48] 46) (List.drop 50 wrFB))
local notation "wrFA50" => (tokenLook (Tok.mk K.comma [44] 50) (List.drop 51 wrFB))
local notation "wrFA51" => (tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 51) (List.drop 66 wrFB))
local notation "wrFA66" => (tokenLook (Tok.mk K.colon [58] 66) (List.drop 67 wrFB))
local notation "wrFA67" => (tokenLook (Tok.mk K.str (literal "\"next+? x\"") 67) (List.drop 77 wrFB))
local notation "wrFA77" => (tokenLook (Tok.mk K.closeBrace [125] 77) (List.drop 78 wrFB))
local notation "wrFA78" => (tokenLook (Tok.mk K.closeBrace [125] 78) [])
local notation "wrFA79" => (tokenLook (Tok.mk K.eof [] 79) [] (some TokenError.eof))

private theorem wrFBothSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFBothSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFBothSuffix0 rfl

private theorem wrFBothSuffix8 : List.drop 8 wrFB = wrFS8 :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFBothSuffix1 rfl

private theorem wrFBothSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 8) (raw := [58]) wrFBothSuffix8 rfl

private theorem wrFBothSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [123]) wrFBothSuffix9 rfl

private theorem wrFBothSuffix21 : List.drop 21 wrFB = wrFS21 :=
  wrFDropChunk (a := 10) (raw := (literal "\"projectId\"")) wrFBothSuffix10 rfl

private theorem wrFBothSuffix22 : List.drop 22 wrFB = wrFS22 :=
  wrFDropChunk (a := 21) (raw := [58]) wrFBothSuffix21 rfl

private theorem wrFBothSuffix25 : List.drop 25 wrFB = wrFS25 :=
  wrFDropChunk (a := 22) (raw := (literal "\"P\"")) wrFBothSuffix22 rfl

private theorem wrFBothSuffix26 : List.drop 26 wrFB = wrFS26 :=
  wrFDropChunk (a := 25) (raw := [125]) wrFBothSuffix25 rfl

private theorem wrFBothSuffix27 : List.drop 27 wrFB = wrFS27 :=
  wrFDropChunk (a := 26) (raw := [44]) wrFBothSuffix26 rfl

private theorem wrFBothSuffix33 : List.drop 33 wrFB = wrFS33 :=
  wrFDropChunk (a := 27) (raw := (literal "\"page\"")) wrFBothSuffix27 rfl

private theorem wrFBothSuffix34 : List.drop 34 wrFB = wrFS34 :=
  wrFDropChunk (a := 33) (raw := [58]) wrFBothSuffix33 rfl

private theorem wrFBothSuffix35 : List.drop 35 wrFB = wrFS35 :=
  wrFDropChunk (a := 34) (raw := [123]) wrFBothSuffix34 rfl

private theorem wrFBothSuffix45 : List.drop 45 wrFB = wrFS45 :=
  wrFDropChunk (a := 35) (raw := (literal "\"pageSize\"")) wrFBothSuffix35 rfl

private theorem wrFBothSuffix46 : List.drop 46 wrFB = wrFS46 :=
  wrFDropChunk (a := 45) (raw := [58]) wrFBothSuffix45 rfl

private theorem wrFBothSuffix50 : List.drop 50 wrFB = wrFS50 :=
  wrFDropChunk (a := 46) (raw := [49, 48, 48, 48]) wrFBothSuffix46 rfl

private theorem wrFBothSuffix51 : List.drop 51 wrFB = wrFS51 :=
  wrFDropChunk (a := 50) (raw := [44]) wrFBothSuffix50 rfl

private theorem wrFBothSuffix66 : List.drop 66 wrFB = wrFS66 :=
  wrFDropChunk (a := 51) (raw := (literal "\"nextPageToken\"")) wrFBothSuffix51 rfl

private theorem wrFBothSuffix67 : List.drop 67 wrFB = wrFS67 :=
  wrFDropChunk (a := 66) (raw := [58]) wrFBothSuffix66 rfl

private theorem wrFBothSuffix77 : List.drop 77 wrFB = wrFS77 :=
  wrFDropChunk (a := 67) (raw := (literal "\"next+? x\"")) wrFBothSuffix67 rfl

private theorem wrFBothSuffix78 : List.drop 78 wrFB = wrFS78 :=
  wrFDropChunk (a := 77) (raw := [125]) wrFBothSuffix77 rfl

private theorem wrFBothSuffix79 : List.drop 79 wrFB = wrFS79 :=
  wrFDropChunk (a := 78) (raw := [125]) wrFBothSuffix78 rfl

private theorem wrFBoth0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFBothSuffix0 wrFBothSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFBoth1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS8) wrFBothSuffix1 wrFBothSuffix8
    (nextLiteralKey "scope" wrFKeyScope 1 wrFS9).1

private theorem wrFBoth8 : next ⟨8, List.drop 8 wrFB⟩ = .success wrFA8 :=
  wrFStep (suffix := wrFS8) (after := wrFS9) wrFBothSuffix8 wrFBothSuffix9
    (nextBracesAndSeparators 8 wrFS9).2.2.1

private theorem wrFBoth9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFBothSuffix9 wrFBothSuffix10
    (nextBracesAndSeparators 9 wrFS10).1

private theorem wrFBoth10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS21) wrFBothSuffix10 wrFBothSuffix21
    (nextLiteralKey "projectId" wrFKeyProjectId 10 wrFS22).1

private theorem wrFBoth21 : next ⟨21, List.drop 21 wrFB⟩ = .success wrFA21 :=
  wrFStep (suffix := wrFS21) (after := wrFS22) wrFBothSuffix21 wrFBothSuffix22
    (nextBracesAndSeparators 21 wrFS22).2.2.1

private theorem wrFBothScan22 :
    scanQ wrFS22 = some ((literal "\"P\""), wrFS25) := rfl

private theorem wrFBoth22 : next ⟨22, List.drop 22 wrFB⟩ = .success wrFA22 :=
  wrFStep (suffix := wrFS22) (after := wrFS25) wrFBothSuffix22 wrFBothSuffix25
    (wrFQuotedStep 22 ((literal "\"P\"").drop 1) wrFS25 wrFBothScan22)

private theorem wrFBoth25 : next ⟨25, List.drop 25 wrFB⟩ = .success wrFA25 :=
  wrFStep (suffix := wrFS25) (after := wrFS26) wrFBothSuffix25 wrFBothSuffix26
    (nextBracesAndSeparators 25 wrFS26).2.1

private theorem wrFBoth26 : next ⟨26, List.drop 26 wrFB⟩ = .success wrFA26 :=
  wrFStep (suffix := wrFS26) (after := wrFS27) wrFBothSuffix26 wrFBothSuffix27
    (nextBracesAndSeparators 26 wrFS27).2.2.2

private theorem wrFBoth27 : next ⟨27, List.drop 27 wrFB⟩ = .success wrFA27 :=
  wrFStep (suffix := wrFS27) (after := wrFS33) wrFBothSuffix27 wrFBothSuffix33
    (nextLiteralKey "page" wrFKeyPage 27 wrFS34).1

private theorem wrFBoth33 : next ⟨33, List.drop 33 wrFB⟩ = .success wrFA33 :=
  wrFStep (suffix := wrFS33) (after := wrFS34) wrFBothSuffix33 wrFBothSuffix34
    (nextBracesAndSeparators 33 wrFS34).2.2.1

private theorem wrFBoth34 : next ⟨34, List.drop 34 wrFB⟩ = .success wrFA34 :=
  wrFStep (suffix := wrFS34) (after := wrFS35) wrFBothSuffix34 wrFBothSuffix35
    (nextBracesAndSeparators 34 wrFS35).1

private theorem wrFBoth35 : next ⟨35, List.drop 35 wrFB⟩ = .success wrFA35 :=
  wrFStep (suffix := wrFS35) (after := wrFS45) wrFBothSuffix35 wrFBothSuffix45
    (nextLiteralKey "pageSize" wrFKeyPageSize 35 wrFS46).1

private theorem wrFBoth45 : next ⟨45, List.drop 45 wrFB⟩ = .success wrFA45 :=
  wrFStep (suffix := wrFS45) (after := wrFS46) wrFBothSuffix45 wrFBothSuffix46
    (nextBracesAndSeparators 45 wrFS46).2.2.1

private theorem wrFBothDecimal46 :
    next ⟨46, wrFS46⟩ = .success (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ wrFS50) ∧
    wireInteger [49, 48, 48, 48] = true ∧ coreInt [49, 48, 48, 48] = some (.integer 1000) :=
  nextPageDecimal 1000 (by decide) (by decide) 46 wrFS50
    (Or.inr ⟨44, wrFS51, Or.inl rfl, rfl⟩)

private theorem wrFBoth46 : next ⟨46, List.drop 46 wrFB⟩ = .success wrFA46 :=
  wrFStep (suffix := wrFS46) (after := wrFS50) wrFBothSuffix46 wrFBothSuffix50
    wrFBothDecimal46.1

private theorem wrFBoth50 : next ⟨50, List.drop 50 wrFB⟩ = .success wrFA50 :=
  wrFStep (suffix := wrFS50) (after := wrFS51) wrFBothSuffix50 wrFBothSuffix51
    (nextBracesAndSeparators 50 wrFS51).2.2.2

private theorem wrFBoth51 : next ⟨51, List.drop 51 wrFB⟩ = .success wrFA51 :=
  wrFStep (suffix := wrFS51) (after := wrFS66) wrFBothSuffix51 wrFBothSuffix66
    (nextLiteralKey "nextPageToken" wrFKeyNextPageToken 51 wrFS67).1

private theorem wrFBoth66 : next ⟨66, List.drop 66 wrFB⟩ = .success wrFA66 :=
  wrFStep (suffix := wrFS66) (after := wrFS67) wrFBothSuffix66 wrFBothSuffix67
    (nextBracesAndSeparators 66 wrFS67).2.2.1

private theorem wrFBothScan67 :
    scanQ wrFS67 = some ((literal "\"next+? x\""), wrFS77) := rfl

private theorem wrFBoth67 : next ⟨67, List.drop 67 wrFB⟩ = .success wrFA67 :=
  wrFStep (suffix := wrFS67) (after := wrFS77) wrFBothSuffix67 wrFBothSuffix77
    (wrFQuotedStep 67 ((literal "\"next+? x\"").drop 1) wrFS77 wrFBothScan67)

private theorem wrFBoth77 : next ⟨77, List.drop 77 wrFB⟩ = .success wrFA77 :=
  wrFStep (suffix := wrFS77) (after := wrFS78) wrFBothSuffix77 wrFBothSuffix78
    (nextBracesAndSeparators 77 wrFS78).2.1

private theorem wrFBoth78 : next ⟨78, List.drop 78 wrFB⟩ = .success wrFA78 :=
  wrFStep (suffix := wrFS78) (after := wrFS79) wrFBothSuffix78 rfl
    (nextBracesAndSeparators 78 wrFS79).2.1

private theorem wrFBoth79 : next ⟨79, List.drop 79 wrFB⟩ = .success wrFA79 :=
  wrFStep (suffix := wrFS79) (after := wrFS79) wrFBothSuffix79 rfl
    (nextEnd _ []).1

private theorem wrFBothAtom22 :
    wireValue 76 2 2 wrFA22 = .success
      (⟨3, 2, []⟩, ⟨25, List.drop 25 wrFB⟩) ∧
    coreValue 76 2 wrFA22 = .success
      (.str (literal "P"), ⟨2, 2, []⟩, wrFA25) :=
  stringPasses 75 2 2 22 (literal "\"P\"") (literal "P") (List.drop 25 wrFB) wrFA25
    (by decide) wrFStringPWire wrFStringPCore wrFBoth25

private theorem wrFBothWire9 :
    wireValue 78 1 1 wrFA9 = .success
      (⟨3, 2, [namedEvent 2 "projectId" 1]⟩, ⟨26, List.drop 26 wrFB⟩) := by
  have key10 : wireKey wrFA10 [] = .success (literal "projectId") :=
    wrFKeyAccepted "projectId" wrFKeyProjectId 10 wrFS22 []
    (by decide) (by decide)
  have members10 := wireLastMember 76 2 2 []
    wrFA10 wrFA21 wrFA22 wrFA25 (literal "projectId")
    ⟨3, 2, []⟩ ⟨25, List.drop 25 wrFB⟩
    key10 wrFBoth21 rfl wrFBoth22 wrFBothAtom22.1 wrFBoth25 rfl
  exact wireNonemptyObject 77 1 1 9 (List.drop 10 wrFB) wrFA10
    ⟨3, 2, [namedEvent 2 "projectId" 1]⟩ ⟨26, List.drop 26 wrFB⟩
    (by decide) (by decide) wrFBoth10 (by decide) members10

private theorem wrFBothCore9 :
    coreValue 78 1 wrFA9 = .success
      (.obj [((literal "projectId"), .str (literal "P"))], ⟨1, 2, [namedEvent 2 "projectId" 1]⟩, wrFA26) := by
  have members10 := coreLastMember 76 2 [] false
    wrFA10 wrFA21 wrFA22 wrFA25 (literal "projectId") (.str (literal "P"))
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "projectId" wrFKeyProjectId 0 []).2.2 wrFBoth21 rfl wrFBoth22 wrFBothAtom22.2
    rfl (by decide)
  exact coreObject 77 1 9 (List.drop 10 wrFB) wrFA10 wrFA25 wrFA26
    [((literal "projectId"), .str (literal "P"))] 2 [namedEvent 2 "projectId" 1]
    (by decide) wrFBoth10 members10 rfl wrFBoth26

private theorem wrFBothAtom46 :
    wireValue 75 2 4 wrFA46 = .success
      (⟨5, 2, []⟩, ⟨50, List.drop 50 wrFB⟩) ∧
    coreValue 75 2 wrFA46 = .success
      (.integer 1000, ⟨2, 2, []⟩, wrFA50) :=
  integerPasses 74 2 4 46 [49, 48, 48, 48] (List.drop 50 wrFB) 1000 wrFA50
    (by decide) wrFBothDecimal46.2.1 wrFBothDecimal46.2.2 wrFBoth50

private theorem wrFBothAtom67 :
    wireValue 74 2 5 wrFA67 = .success
      (⟨6, 2, []⟩, ⟨77, List.drop 77 wrFB⟩) ∧
    coreValue 74 2 wrFA67 = .success
      (.str (literal "next+? x"), ⟨2, 2, []⟩, wrFA77) :=
  stringPasses 73 2 5 67 (literal "\"next+? x\"") (literal "next+? x") (List.drop 77 wrFB) wrFA77
    (by decide) wrFStringNextWire wrFStringNextCore wrFBoth77

private theorem wrFBothWire34 :
    wireValue 77 1 3 wrFA34 = .success
      (⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨78, List.drop 78 wrFB⟩) := by
  have key51 : wireKey wrFA51 [(literal "pageSize")] = .success (literal "nextPageToken") :=
    wrFKeyAccepted "nextPageToken" wrFKeyNextPageToken 51 wrFS67 [(literal "pageSize")]
    (by decide) (by decide)
  have members51 := wireLastMember 74 2 5 [(literal "pageSize")]
    wrFA51 wrFA66 wrFA67 wrFA77 (literal "nextPageToken")
    ⟨6, 2, []⟩ ⟨77, List.drop 77 wrFB⟩
    key51 wrFBoth66 rfl wrFBoth67 wrFBothAtom67.1 wrFBoth77 rfl
  have key35 : wireKey wrFA35 [] = .success (literal "pageSize") :=
    wrFKeyAccepted "pageSize" wrFKeyPageSize 35 wrFS46 []
    (by decide) (by decide)
  have members35 := wireMoreMembers 75 2 4 []
    wrFA35 wrFA45 wrFA46 wrFA50 wrFA51 (literal "pageSize")
    ⟨5, 2, []⟩ ⟨6, 2, [namedEvent 2 "nextPageToken" 2]⟩
    ⟨50, List.drop 50 wrFB⟩ ⟨78, List.drop 78 wrFB⟩
    key35 wrFBoth45 rfl wrFBoth46 wrFBothAtom46.1 wrFBoth50 rfl
    wrFBoth51 members51
  exact wireNonemptyObject 76 1 3 34 (List.drop 35 wrFB) wrFA35
    ⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨78, List.drop 78 wrFB⟩
    (by decide) (by decide) wrFBoth35 (by decide) members35

private theorem wrFBothCore34 :
    coreValue 77 1 wrFA34 = .success
      (.obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))], ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, wrFA78) := by
  have members51 := coreLastMember 74 2 [((literal "pageSize"), .integer 1000)] true
    wrFA51 wrFA66 wrFA67 wrFA77 (literal "nextPageToken") (.str (literal "next+? x"))
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "nextPageToken" wrFKeyNextPageToken 0 []).2.2 wrFBoth66 rfl wrFBoth67 wrFBothAtom67.2
    rfl (by decide)
  have members35 := coreMoreMembers 75 2 [] [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))] false false
    wrFA35 wrFA45 wrFA46 wrFA50 wrFA51 wrFA77
    (literal "pageSize") (.integer 1000) ⟨2, 2, []⟩ 2 [namedEvent 2 "nextPageToken" 2]
    rfl (nextLiteralKey "pageSize" wrFKeyPageSize 0 []).2.2 wrFBoth45 rfl wrFBoth46 wrFBothAtom46.2
    rfl (by decide) wrFBoth51 members51
  exact coreObject 76 1 34 (List.drop 35 wrFB) wrFA35 wrFA77 wrFA78
    [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))] 2 [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    (by decide) wrFBoth35 members35 rfl wrFBoth78

private theorem wrFBothWire0 :
    wireValue 80 0 0 wrFA0 = .success
      (⟨6, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]⟩, ⟨79, []⟩) := by
  have key27 : wireKey wrFA27 [(literal "scope")] = .success (literal "page") :=
    wrFKeyAccepted "page" wrFKeyPage 27 wrFS34 [(literal "scope")]
    (by decide) (by decide)
  have members27 := wireLastMember 77 1 3 [(literal "scope")]
    wrFA27 wrFA33 wrFA34 wrFA78 (literal "page")
    ⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨78, List.drop 78 wrFB⟩
    key27 wrFBoth33 rfl wrFBoth34 wrFBothWire34 wrFBoth78 rfl
  have key1 : wireKey wrFA1 [] = .success (literal "scope") :=
    wrFKeyAccepted "scope" wrFKeyScope 1 wrFS9 []
    (by decide) (by decide)
  have members1 := wireMoreMembers 78 1 1 []
    wrFA1 wrFA8 wrFA9 wrFA26 wrFA27 (literal "scope")
    ⟨3, 2, [namedEvent 2 "projectId" 1]⟩ ⟨6, 2, [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    ⟨26, List.drop 26 wrFB⟩ ⟨79, []⟩
    key1 wrFBoth8 rfl wrFBoth9 wrFBothWire9 wrFBoth26 rfl
    wrFBoth27 members27
  exact wireNonemptyObject 79 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨6, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]⟩ ⟨79, []⟩
    (by decide) (by decide) wrFBoth1 (by decide) members1

private theorem wrFBothCore0 :
    coreValue 80 0 wrFA0 = .success
      (.obj [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])], ⟨0, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]⟩, wrFA79) := by
  have members27 := coreLastMember 77 1 [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))])] true
    wrFA27 wrFA33 wrFA34 wrFA78 (literal "page") (.obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])
    ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    rfl (nextLiteralKey "page" wrFKeyPage 0 []).2.2 wrFBoth33 rfl wrFBoth34 wrFBothCore34
    rfl (by decide)
  have members1 := coreMoreMembers 78 1 [] [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])] false false
    wrFA1 wrFA8 wrFA9 wrFA26 wrFA27 wrFA78
    (literal "scope") (.obj [((literal "projectId"), .str (literal "P"))]) ⟨1, 2, [namedEvent 2 "projectId" 1]⟩ 2 [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    rfl (nextLiteralKey "scope" wrFKeyScope 0 []).2.2 wrFBoth8 rfl wrFBoth9 wrFBothCore9
    rfl (by decide) wrFBoth27 members27
  exact coreObject 79 0 0 (List.drop 1 wrFB) wrFA1 wrFA78 wrFA79
    [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])] 2 [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]
    (by decide) wrFBoth1 members1 rfl wrFBoth79

private theorem wrFBothHead : List.head? wrFB = some 123 := rfl
private theorem wrFBothLength : List.length wrFB = 79 := rfl
private theorem wrFBothCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFBothBound : List.length wrFB ≤ 65536 := by
  rw [wrFBothLength]
  decide

private theorem fixturePassesTasksBoth :
    let b := fixtureBytes .tasksBoth
    let walk := fixtureWalk .tasksBoth
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksBoth⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksBoth, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksBoth) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .tasksBoth)
    ⟨0, (fixtureWalk .tasksBoth).peak, (fixtureWalk .tasksBoth).events⟩
    [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])]
    wrFBothHead wrFBothCanonical wrFBothBound wrFBoth0 wrFBothWire0 wrFBothCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.tasksGet)
local notation "wrFS10" => ([] : Bytes)
local notation "wrFS9" => (([125] : Bytes) ++ wrFS10)
local notation "wrFS6" => (literal "\"T\"" ++ wrFS9)
local notation "wrFS5" => (([58] : Bytes) ++ wrFS6)
local notation "wrFS1" => (literal "\"id\"" ++ wrFS5)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"id\"") 1) (List.drop 5 wrFB))
local notation "wrFA5" => (tokenLook (Tok.mk K.colon [58] 5) (List.drop 6 wrFB))
local notation "wrFA6" => (tokenLook (Tok.mk K.str (literal "\"T\"") 6) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.closeBrace [125] 9) [])
local notation "wrFA10" => (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))

private theorem wrFTasksGetSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFTasksGetSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFTasksGetSuffix0 rfl

private theorem wrFTasksGetSuffix5 : List.drop 5 wrFB = wrFS5 :=
  wrFDropChunk (a := 1) (raw := (literal "\"id\"")) wrFTasksGetSuffix1 rfl

private theorem wrFTasksGetSuffix6 : List.drop 6 wrFB = wrFS6 :=
  wrFDropChunk (a := 5) (raw := [58]) wrFTasksGetSuffix5 rfl

private theorem wrFTasksGetSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 6) (raw := (literal "\"T\"")) wrFTasksGetSuffix6 rfl

private theorem wrFTasksGetSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [125]) wrFTasksGetSuffix9 rfl

private theorem wrFTasksGet0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFTasksGetSuffix0 wrFTasksGetSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFTasksGet1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS5) wrFTasksGetSuffix1 wrFTasksGetSuffix5
    (nextLiteralKey "id" wrFKeyId 1 wrFS6).1

private theorem wrFTasksGet5 : next ⟨5, List.drop 5 wrFB⟩ = .success wrFA5 :=
  wrFStep (suffix := wrFS5) (after := wrFS6) wrFTasksGetSuffix5 wrFTasksGetSuffix6
    (nextBracesAndSeparators 5 wrFS6).2.2.1

private theorem wrFTasksGetScan6 :
    scanQ wrFS6 = some ((literal "\"T\""), wrFS9) := rfl

private theorem wrFTasksGet6 : next ⟨6, List.drop 6 wrFB⟩ = .success wrFA6 :=
  wrFStep (suffix := wrFS6) (after := wrFS9) wrFTasksGetSuffix6 wrFTasksGetSuffix9
    (wrFQuotedStep 6 ((literal "\"T\"").drop 1) wrFS9 wrFTasksGetScan6)

private theorem wrFTasksGet9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFTasksGetSuffix9 rfl
    (nextBracesAndSeparators 9 wrFS10).2.1

private theorem wrFTasksGet10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS10) wrFTasksGetSuffix10 rfl
    (nextEnd _ []).1

private theorem wrFTasksGetAtom6 :
    wireValue 9 1 1 wrFA6 = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 wrFB⟩) ∧
    coreValue 9 1 wrFA6 = .success
      (.str (literal "T"), ⟨1, 1, []⟩, wrFA9) :=
  stringPasses 8 1 1 6 (literal "\"T\"") (literal "T") (List.drop 9 wrFB) wrFA9
    (by decide) wrFStringTWire wrFStringTCore wrFTasksGet9

private theorem wrFTasksGetWire0 :
    wireValue 11 0 0 wrFA0 = .success
      (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) := by
  have key1 : wireKey wrFA1 [] = .success (literal "id") :=
    wrFKeyAccepted "id" wrFKeyId 1 wrFS6 []
    (by decide) (by decide)
  have members1 := wireLastMember 9 1 1 []
    wrFA1 wrFA5 wrFA6 wrFA9 (literal "id")
    ⟨2, 1, []⟩ ⟨9, List.drop 9 wrFB⟩
    key1 wrFTasksGet5 rfl wrFTasksGet6 wrFTasksGetAtom6.1 wrFTasksGet9 rfl
  exact wireNonemptyObject 10 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨10, []⟩
    (by decide) (by decide) wrFTasksGet1 (by decide) members1

private theorem wrFTasksGetCore0 :
    coreValue 11 0 wrFA0 = .success
      (.obj [((literal "id"), .str (literal "T"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩, wrFA10) := by
  have members1 := coreLastMember 9 1 [] false
    wrFA1 wrFA5 wrFA6 wrFA9 (literal "id") (.str (literal "T"))
    ⟨1, 1, []⟩
    rfl (nextLiteralKey "id" wrFKeyId 0 []).2.2 wrFTasksGet5 rfl wrFTasksGet6 wrFTasksGetAtom6.2
    rfl (by decide)
  exact coreObject 10 0 0 (List.drop 1 wrFB) wrFA1 wrFA9 wrFA10
    [((literal "id"), .str (literal "T"))] 1 [namedEvent 1 "id" 1]
    (by decide) wrFTasksGet1 members1 rfl wrFTasksGet10

private theorem wrFTasksGetHead : List.head? wrFB = some 123 := rfl
private theorem wrFTasksGetLength : List.length wrFB = 10 := rfl
private theorem wrFTasksGetCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFTasksGetBound : List.length wrFB ≤ 65536 := by
  rw [wrFTasksGetLength]
  decide

private theorem fixturePassesTasksGet :
    let b := fixtureBytes .tasksGet
    let walk := fixtureWalk .tasksGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksGet) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .tasksGet)
    ⟨0, (fixtureWalk .tasksGet).peak, (fixtureWalk .tasksGet).events⟩
    [((literal "id"), .str (literal "T"))]
    wrFTasksGetHead wrFTasksGetCanonical wrFTasksGetBound wrFTasksGet0 wrFTasksGetWire0 wrFTasksGetCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.foldersSpace)
local notation "wrFS25" => ([] : Bytes)
local notation "wrFS24" => (([125] : Bytes) ++ wrFS25)
local notation "wrFS23" => (([125] : Bytes) ++ wrFS24)
local notation "wrFS20" => (literal "\"S\"" ++ wrFS23)
local notation "wrFS19" => (([58] : Bytes) ++ wrFS20)
local notation "wrFS10" => (literal "\"spaceId\"" ++ wrFS19)
local notation "wrFS9" => (([123] : Bytes) ++ wrFS10)
local notation "wrFS8" => (([58] : Bytes) ++ wrFS9)
local notation "wrFS1" => (literal "\"scope\"" ++ wrFS8)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 wrFB))
local notation "wrFA8" => (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 wrFB))
local notation "wrFA10" => (tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10) (List.drop 19 wrFB))
local notation "wrFA19" => (tokenLook (Tok.mk K.colon [58] 19) (List.drop 20 wrFB))
local notation "wrFA20" => (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23 wrFB))
local notation "wrFA23" => (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24 wrFB))
local notation "wrFA24" => (tokenLook (Tok.mk K.closeBrace [125] 24) [])
local notation "wrFA25" => (tokenLook (Tok.mk K.eof [] 25) [] (some TokenError.eof))

private theorem wrFFoldersSpaceSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFFoldersSpaceSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFFoldersSpaceSuffix0 rfl

private theorem wrFFoldersSpaceSuffix8 : List.drop 8 wrFB = wrFS8 :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFFoldersSpaceSuffix1 rfl

private theorem wrFFoldersSpaceSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 8) (raw := [58]) wrFFoldersSpaceSuffix8 rfl

private theorem wrFFoldersSpaceSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [123]) wrFFoldersSpaceSuffix9 rfl

private theorem wrFFoldersSpaceSuffix19 : List.drop 19 wrFB = wrFS19 :=
  wrFDropChunk (a := 10) (raw := (literal "\"spaceId\"")) wrFFoldersSpaceSuffix10 rfl

private theorem wrFFoldersSpaceSuffix20 : List.drop 20 wrFB = wrFS20 :=
  wrFDropChunk (a := 19) (raw := [58]) wrFFoldersSpaceSuffix19 rfl

private theorem wrFFoldersSpaceSuffix23 : List.drop 23 wrFB = wrFS23 :=
  wrFDropChunk (a := 20) (raw := (literal "\"S\"")) wrFFoldersSpaceSuffix20 rfl

private theorem wrFFoldersSpaceSuffix24 : List.drop 24 wrFB = wrFS24 :=
  wrFDropChunk (a := 23) (raw := [125]) wrFFoldersSpaceSuffix23 rfl

private theorem wrFFoldersSpaceSuffix25 : List.drop 25 wrFB = wrFS25 :=
  wrFDropChunk (a := 24) (raw := [125]) wrFFoldersSpaceSuffix24 rfl

private theorem wrFFoldersSpace0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFFoldersSpaceSuffix0 wrFFoldersSpaceSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFFoldersSpace1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS8) wrFFoldersSpaceSuffix1 wrFFoldersSpaceSuffix8
    (nextLiteralKey "scope" wrFKeyScope 1 wrFS9).1

private theorem wrFFoldersSpace8 : next ⟨8, List.drop 8 wrFB⟩ = .success wrFA8 :=
  wrFStep (suffix := wrFS8) (after := wrFS9) wrFFoldersSpaceSuffix8 wrFFoldersSpaceSuffix9
    (nextBracesAndSeparators 8 wrFS9).2.2.1

private theorem wrFFoldersSpace9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFFoldersSpaceSuffix9 wrFFoldersSpaceSuffix10
    (nextBracesAndSeparators 9 wrFS10).1

private theorem wrFFoldersSpace10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS19) wrFFoldersSpaceSuffix10 wrFFoldersSpaceSuffix19
    (nextLiteralKey "spaceId" wrFKeySpaceId 10 wrFS20).1

private theorem wrFFoldersSpace19 : next ⟨19, List.drop 19 wrFB⟩ = .success wrFA19 :=
  wrFStep (suffix := wrFS19) (after := wrFS20) wrFFoldersSpaceSuffix19 wrFFoldersSpaceSuffix20
    (nextBracesAndSeparators 19 wrFS20).2.2.1

private theorem wrFFoldersSpaceScan20 :
    scanQ wrFS20 = some ((literal "\"S\""), wrFS23) := rfl

private theorem wrFFoldersSpace20 : next ⟨20, List.drop 20 wrFB⟩ = .success wrFA20 :=
  wrFStep (suffix := wrFS20) (after := wrFS23) wrFFoldersSpaceSuffix20 wrFFoldersSpaceSuffix23
    (wrFQuotedStep 20 ((literal "\"S\"").drop 1) wrFS23 wrFFoldersSpaceScan20)

private theorem wrFFoldersSpace23 : next ⟨23, List.drop 23 wrFB⟩ = .success wrFA23 :=
  wrFStep (suffix := wrFS23) (after := wrFS24) wrFFoldersSpaceSuffix23 wrFFoldersSpaceSuffix24
    (nextBracesAndSeparators 23 wrFS24).2.1

private theorem wrFFoldersSpace24 : next ⟨24, List.drop 24 wrFB⟩ = .success wrFA24 :=
  wrFStep (suffix := wrFS24) (after := wrFS25) wrFFoldersSpaceSuffix24 rfl
    (nextBracesAndSeparators 24 wrFS25).2.1

private theorem wrFFoldersSpace25 : next ⟨25, List.drop 25 wrFB⟩ = .success wrFA25 :=
  wrFStep (suffix := wrFS25) (after := wrFS25) wrFFoldersSpaceSuffix25 rfl
    (nextEnd _ []).1

private theorem wrFFoldersSpaceAtom20 :
    wireValue 22 2 2 wrFA20 = .success
      (⟨3, 2, []⟩, ⟨23, List.drop 23 wrFB⟩) ∧
    coreValue 22 2 wrFA20 = .success
      (.str (literal "S"), ⟨2, 2, []⟩, wrFA23) :=
  stringPasses 21 2 2 20 (literal "\"S\"") (literal "S") (List.drop 23 wrFB) wrFA23
    (by decide) wrFStringSWire wrFStringSCore wrFFoldersSpace23

private theorem wrFFoldersSpaceWire9 :
    wireValue 24 1 1 wrFA9 = .success
      (⟨3, 2, [namedEvent 2 "spaceId" 1]⟩, ⟨24, List.drop 24 wrFB⟩) := by
  have key10 : wireKey wrFA10 [] = .success (literal "spaceId") :=
    wrFKeyAccepted "spaceId" wrFKeySpaceId 10 wrFS20 []
    (by decide) (by decide)
  have members10 := wireLastMember 22 2 2 []
    wrFA10 wrFA19 wrFA20 wrFA23 (literal "spaceId")
    ⟨3, 2, []⟩ ⟨23, List.drop 23 wrFB⟩
    key10 wrFFoldersSpace19 rfl wrFFoldersSpace20 wrFFoldersSpaceAtom20.1 wrFFoldersSpace23 rfl
  exact wireNonemptyObject 23 1 1 9 (List.drop 10 wrFB) wrFA10
    ⟨3, 2, [namedEvent 2 "spaceId" 1]⟩ ⟨24, List.drop 24 wrFB⟩
    (by decide) (by decide) wrFFoldersSpace10 (by decide) members10

private theorem wrFFoldersSpaceCore9 :
    coreValue 24 1 wrFA9 = .success
      (.obj [((literal "spaceId"), .str (literal "S"))], ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩, wrFA24) := by
  have members10 := coreLastMember 22 2 [] false
    wrFA10 wrFA19 wrFA20 wrFA23 (literal "spaceId") (.str (literal "S"))
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "spaceId" wrFKeySpaceId 0 []).2.2 wrFFoldersSpace19 rfl wrFFoldersSpace20 wrFFoldersSpaceAtom20.2
    rfl (by decide)
  exact coreObject 23 1 9 (List.drop 10 wrFB) wrFA10 wrFA23 wrFA24
    [((literal "spaceId"), .str (literal "S"))] 2 [namedEvent 2 "spaceId" 1]
    (by decide) wrFFoldersSpace10 members10 rfl wrFFoldersSpace24

private theorem wrFFoldersSpaceWire0 :
    wireValue 26 0 0 wrFA0 = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩, ⟨25, []⟩) := by
  have key1 : wireKey wrFA1 [] = .success (literal "scope") :=
    wrFKeyAccepted "scope" wrFKeyScope 1 wrFS9 []
    (by decide) (by decide)
  have members1 := wireLastMember 24 1 1 []
    wrFA1 wrFA8 wrFA9 wrFA24 (literal "scope")
    ⟨3, 2, [namedEvent 2 "spaceId" 1]⟩ ⟨24, List.drop 24 wrFB⟩
    key1 wrFFoldersSpace8 rfl wrFFoldersSpace9 wrFFoldersSpaceWire9 wrFFoldersSpace24 rfl
  exact wireNonemptyObject 25 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩ ⟨25, []⟩
    (by decide) (by decide) wrFFoldersSpace1 (by decide) members1

private theorem wrFFoldersSpaceCore0 :
    coreValue 26 0 wrFA0 = .success
      (.obj [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩, wrFA25) := by
  have members1 := coreLastMember 24 1 [] false
    wrFA1 wrFA8 wrFA9 wrFA24 (literal "scope") (.obj [((literal "spaceId"), .str (literal "S"))])
    ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩
    rfl (nextLiteralKey "scope" wrFKeyScope 0 []).2.2 wrFFoldersSpace8 rfl wrFFoldersSpace9 wrFFoldersSpaceCore9
    rfl (by decide)
  exact coreObject 25 0 0 (List.drop 1 wrFB) wrFA1 wrFA24 wrFA25
    [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))])] 2 [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]
    (by decide) wrFFoldersSpace1 members1 rfl wrFFoldersSpace25

private theorem wrFFoldersSpaceHead : List.head? wrFB = some 123 := rfl
private theorem wrFFoldersSpaceLength : List.length wrFB = 25 := rfl
private theorem wrFFoldersSpaceCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFFoldersSpaceBound : List.length wrFB ≤ 65536 := by
  rw [wrFFoldersSpaceLength]
  decide

private theorem fixturePassesFoldersSpace :
    let b := fixtureBytes .foldersSpace
    let walk := fixtureWalk .foldersSpace
    let finish : Tok := ⟨.eof, [], fixtureEOF .foldersSpace⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .foldersSpace, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .foldersSpace) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .foldersSpace)
    ⟨0, (fixtureWalk .foldersSpace).peak, (fixtureWalk .foldersSpace).events⟩
    [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))])]
    wrFFoldersSpaceHead wrFFoldersSpaceCanonical wrFFoldersSpaceBound wrFFoldersSpace0 wrFFoldersSpaceWire0 wrFFoldersSpaceCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.foldersGet)
local notation "wrFS10" => ([] : Bytes)
local notation "wrFS9" => (([125] : Bytes) ++ wrFS10)
local notation "wrFS6" => (literal "\"F\"" ++ wrFS9)
local notation "wrFS5" => (([58] : Bytes) ++ wrFS6)
local notation "wrFS1" => (literal "\"id\"" ++ wrFS5)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"id\"") 1) (List.drop 5 wrFB))
local notation "wrFA5" => (tokenLook (Tok.mk K.colon [58] 5) (List.drop 6 wrFB))
local notation "wrFA6" => (tokenLook (Tok.mk K.str (literal "\"F\"") 6) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.closeBrace [125] 9) [])
local notation "wrFA10" => (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))

private theorem wrFFoldersGetSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFFoldersGetSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFFoldersGetSuffix0 rfl

private theorem wrFFoldersGetSuffix5 : List.drop 5 wrFB = wrFS5 :=
  wrFDropChunk (a := 1) (raw := (literal "\"id\"")) wrFFoldersGetSuffix1 rfl

private theorem wrFFoldersGetSuffix6 : List.drop 6 wrFB = wrFS6 :=
  wrFDropChunk (a := 5) (raw := [58]) wrFFoldersGetSuffix5 rfl

private theorem wrFFoldersGetSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 6) (raw := (literal "\"F\"")) wrFFoldersGetSuffix6 rfl

private theorem wrFFoldersGetSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [125]) wrFFoldersGetSuffix9 rfl

private theorem wrFFoldersGet0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFFoldersGetSuffix0 wrFFoldersGetSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFFoldersGet1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS5) wrFFoldersGetSuffix1 wrFFoldersGetSuffix5
    (nextLiteralKey "id" wrFKeyId 1 wrFS6).1

private theorem wrFFoldersGet5 : next ⟨5, List.drop 5 wrFB⟩ = .success wrFA5 :=
  wrFStep (suffix := wrFS5) (after := wrFS6) wrFFoldersGetSuffix5 wrFFoldersGetSuffix6
    (nextBracesAndSeparators 5 wrFS6).2.2.1

private theorem wrFFoldersGetScan6 :
    scanQ wrFS6 = some ((literal "\"F\""), wrFS9) := rfl

private theorem wrFFoldersGet6 : next ⟨6, List.drop 6 wrFB⟩ = .success wrFA6 :=
  wrFStep (suffix := wrFS6) (after := wrFS9) wrFFoldersGetSuffix6 wrFFoldersGetSuffix9
    (wrFQuotedStep 6 ((literal "\"F\"").drop 1) wrFS9 wrFFoldersGetScan6)

private theorem wrFFoldersGet9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFFoldersGetSuffix9 rfl
    (nextBracesAndSeparators 9 wrFS10).2.1

private theorem wrFFoldersGet10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS10) wrFFoldersGetSuffix10 rfl
    (nextEnd _ []).1

private theorem wrFFoldersGetAtom6 :
    wireValue 9 1 1 wrFA6 = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 wrFB⟩) ∧
    coreValue 9 1 wrFA6 = .success
      (.str (literal "F"), ⟨1, 1, []⟩, wrFA9) :=
  stringPasses 8 1 1 6 (literal "\"F\"") (literal "F") (List.drop 9 wrFB) wrFA9
    (by decide) wrFStringFWire wrFStringFCore wrFFoldersGet9

private theorem wrFFoldersGetWire0 :
    wireValue 11 0 0 wrFA0 = .success
      (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) := by
  have key1 : wireKey wrFA1 [] = .success (literal "id") :=
    wrFKeyAccepted "id" wrFKeyId 1 wrFS6 []
    (by decide) (by decide)
  have members1 := wireLastMember 9 1 1 []
    wrFA1 wrFA5 wrFA6 wrFA9 (literal "id")
    ⟨2, 1, []⟩ ⟨9, List.drop 9 wrFB⟩
    key1 wrFFoldersGet5 rfl wrFFoldersGet6 wrFFoldersGetAtom6.1 wrFFoldersGet9 rfl
  exact wireNonemptyObject 10 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨10, []⟩
    (by decide) (by decide) wrFFoldersGet1 (by decide) members1

private theorem wrFFoldersGetCore0 :
    coreValue 11 0 wrFA0 = .success
      (.obj [((literal "id"), .str (literal "F"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩, wrFA10) := by
  have members1 := coreLastMember 9 1 [] false
    wrFA1 wrFA5 wrFA6 wrFA9 (literal "id") (.str (literal "F"))
    ⟨1, 1, []⟩
    rfl (nextLiteralKey "id" wrFKeyId 0 []).2.2 wrFFoldersGet5 rfl wrFFoldersGet6 wrFFoldersGetAtom6.2
    rfl (by decide)
  exact coreObject 10 0 0 (List.drop 1 wrFB) wrFA1 wrFA9 wrFA10
    [((literal "id"), .str (literal "F"))] 1 [namedEvent 1 "id" 1]
    (by decide) wrFFoldersGet1 members1 rfl wrFFoldersGet10

private theorem wrFFoldersGetHead : List.head? wrFB = some 123 := rfl
private theorem wrFFoldersGetLength : List.length wrFB = 10 := rfl
private theorem wrFFoldersGetCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFFoldersGetBound : List.length wrFB ≤ 65536 := by
  rw [wrFFoldersGetLength]
  decide

private theorem fixturePassesFoldersGet :
    let b := fixtureBytes .foldersGet
    let walk := fixtureWalk .foldersGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .foldersGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .foldersGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .foldersGet) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .foldersGet)
    ⟨0, (fixtureWalk .foldersGet).peak, (fixtureWalk .foldersGet).events⟩
    [((literal "id"), .str (literal "F"))]
    wrFFoldersGetHead wrFFoldersGetCanonical wrFFoldersGetBound wrFFoldersGet0 wrFFoldersGetWire0 wrFFoldersGetCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.attachmentsTask)
local notation "wrFS24" => ([] : Bytes)
local notation "wrFS23" => (([125] : Bytes) ++ wrFS24)
local notation "wrFS22" => (([125] : Bytes) ++ wrFS23)
local notation "wrFS19" => (literal "\"T\"" ++ wrFS22)
local notation "wrFS18" => (([58] : Bytes) ++ wrFS19)
local notation "wrFS10" => (literal "\"taskId\"" ++ wrFS18)
local notation "wrFS9" => (([123] : Bytes) ++ wrFS10)
local notation "wrFS8" => (([58] : Bytes) ++ wrFS9)
local notation "wrFS1" => (literal "\"scope\"" ++ wrFS8)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 wrFB))
local notation "wrFA8" => (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 wrFB))
local notation "wrFA10" => (tokenLook (Tok.mk K.str (literal "\"taskId\"") 10) (List.drop 18 wrFB))
local notation "wrFA18" => (tokenLook (Tok.mk K.colon [58] 18) (List.drop 19 wrFB))
local notation "wrFA19" => (tokenLook (Tok.mk K.str (literal "\"T\"") 19) (List.drop 22 wrFB))
local notation "wrFA22" => (tokenLook (Tok.mk K.closeBrace [125] 22) (List.drop 23 wrFB))
local notation "wrFA23" => (tokenLook (Tok.mk K.closeBrace [125] 23) [])
local notation "wrFA24" => (tokenLook (Tok.mk K.eof [] 24) [] (some TokenError.eof))

private theorem wrFAttachmentsTaskSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFAttachmentsTaskSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFAttachmentsTaskSuffix0 rfl

private theorem wrFAttachmentsTaskSuffix8 : List.drop 8 wrFB = wrFS8 :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFAttachmentsTaskSuffix1 rfl

private theorem wrFAttachmentsTaskSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 8) (raw := [58]) wrFAttachmentsTaskSuffix8 rfl

private theorem wrFAttachmentsTaskSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [123]) wrFAttachmentsTaskSuffix9 rfl

private theorem wrFAttachmentsTaskSuffix18 : List.drop 18 wrFB = wrFS18 :=
  wrFDropChunk (a := 10) (raw := (literal "\"taskId\"")) wrFAttachmentsTaskSuffix10 rfl

private theorem wrFAttachmentsTaskSuffix19 : List.drop 19 wrFB = wrFS19 :=
  wrFDropChunk (a := 18) (raw := [58]) wrFAttachmentsTaskSuffix18 rfl

private theorem wrFAttachmentsTaskSuffix22 : List.drop 22 wrFB = wrFS22 :=
  wrFDropChunk (a := 19) (raw := (literal "\"T\"")) wrFAttachmentsTaskSuffix19 rfl

private theorem wrFAttachmentsTaskSuffix23 : List.drop 23 wrFB = wrFS23 :=
  wrFDropChunk (a := 22) (raw := [125]) wrFAttachmentsTaskSuffix22 rfl

private theorem wrFAttachmentsTaskSuffix24 : List.drop 24 wrFB = wrFS24 :=
  wrFDropChunk (a := 23) (raw := [125]) wrFAttachmentsTaskSuffix23 rfl

private theorem wrFAttachmentsTask0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFAttachmentsTaskSuffix0 wrFAttachmentsTaskSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFAttachmentsTask1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS8) wrFAttachmentsTaskSuffix1 wrFAttachmentsTaskSuffix8
    (nextLiteralKey "scope" wrFKeyScope 1 wrFS9).1

private theorem wrFAttachmentsTask8 : next ⟨8, List.drop 8 wrFB⟩ = .success wrFA8 :=
  wrFStep (suffix := wrFS8) (after := wrFS9) wrFAttachmentsTaskSuffix8 wrFAttachmentsTaskSuffix9
    (nextBracesAndSeparators 8 wrFS9).2.2.1

private theorem wrFAttachmentsTask9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFAttachmentsTaskSuffix9 wrFAttachmentsTaskSuffix10
    (nextBracesAndSeparators 9 wrFS10).1

private theorem wrFAttachmentsTask10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS18) wrFAttachmentsTaskSuffix10 wrFAttachmentsTaskSuffix18
    (nextLiteralKey "taskId" wrFKeyTaskId 10 wrFS19).1

private theorem wrFAttachmentsTask18 : next ⟨18, List.drop 18 wrFB⟩ = .success wrFA18 :=
  wrFStep (suffix := wrFS18) (after := wrFS19) wrFAttachmentsTaskSuffix18 wrFAttachmentsTaskSuffix19
    (nextBracesAndSeparators 18 wrFS19).2.2.1

private theorem wrFAttachmentsTaskScan19 :
    scanQ wrFS19 = some ((literal "\"T\""), wrFS22) := rfl

private theorem wrFAttachmentsTask19 : next ⟨19, List.drop 19 wrFB⟩ = .success wrFA19 :=
  wrFStep (suffix := wrFS19) (after := wrFS22) wrFAttachmentsTaskSuffix19 wrFAttachmentsTaskSuffix22
    (wrFQuotedStep 19 ((literal "\"T\"").drop 1) wrFS22 wrFAttachmentsTaskScan19)

private theorem wrFAttachmentsTask22 : next ⟨22, List.drop 22 wrFB⟩ = .success wrFA22 :=
  wrFStep (suffix := wrFS22) (after := wrFS23) wrFAttachmentsTaskSuffix22 wrFAttachmentsTaskSuffix23
    (nextBracesAndSeparators 22 wrFS23).2.1

private theorem wrFAttachmentsTask23 : next ⟨23, List.drop 23 wrFB⟩ = .success wrFA23 :=
  wrFStep (suffix := wrFS23) (after := wrFS24) wrFAttachmentsTaskSuffix23 rfl
    (nextBracesAndSeparators 23 wrFS24).2.1

private theorem wrFAttachmentsTask24 : next ⟨24, List.drop 24 wrFB⟩ = .success wrFA24 :=
  wrFStep (suffix := wrFS24) (after := wrFS24) wrFAttachmentsTaskSuffix24 rfl
    (nextEnd _ []).1

private theorem wrFAttachmentsTaskAtom19 :
    wireValue 21 2 2 wrFA19 = .success
      (⟨3, 2, []⟩, ⟨22, List.drop 22 wrFB⟩) ∧
    coreValue 21 2 wrFA19 = .success
      (.str (literal "T"), ⟨2, 2, []⟩, wrFA22) :=
  stringPasses 20 2 2 19 (literal "\"T\"") (literal "T") (List.drop 22 wrFB) wrFA22
    (by decide) wrFStringTWire wrFStringTCore wrFAttachmentsTask22

private theorem wrFAttachmentsTaskWire9 :
    wireValue 23 1 1 wrFA9 = .success
      (⟨3, 2, [namedEvent 2 "taskId" 1]⟩, ⟨23, List.drop 23 wrFB⟩) := by
  have key10 : wireKey wrFA10 [] = .success (literal "taskId") :=
    wrFKeyAccepted "taskId" wrFKeyTaskId 10 wrFS19 []
    (by decide) (by decide)
  have members10 := wireLastMember 21 2 2 []
    wrFA10 wrFA18 wrFA19 wrFA22 (literal "taskId")
    ⟨3, 2, []⟩ ⟨22, List.drop 22 wrFB⟩
    key10 wrFAttachmentsTask18 rfl wrFAttachmentsTask19 wrFAttachmentsTaskAtom19.1 wrFAttachmentsTask22 rfl
  exact wireNonemptyObject 22 1 1 9 (List.drop 10 wrFB) wrFA10
    ⟨3, 2, [namedEvent 2 "taskId" 1]⟩ ⟨23, List.drop 23 wrFB⟩
    (by decide) (by decide) wrFAttachmentsTask10 (by decide) members10

private theorem wrFAttachmentsTaskCore9 :
    coreValue 23 1 wrFA9 = .success
      (.obj [((literal "taskId"), .str (literal "T"))], ⟨1, 2, [namedEvent 2 "taskId" 1]⟩, wrFA23) := by
  have members10 := coreLastMember 21 2 [] false
    wrFA10 wrFA18 wrFA19 wrFA22 (literal "taskId") (.str (literal "T"))
    ⟨2, 2, []⟩
    rfl (nextLiteralKey "taskId" wrFKeyTaskId 0 []).2.2 wrFAttachmentsTask18 rfl wrFAttachmentsTask19 wrFAttachmentsTaskAtom19.2
    rfl (by decide)
  exact coreObject 22 1 9 (List.drop 10 wrFB) wrFA10 wrFA22 wrFA23
    [((literal "taskId"), .str (literal "T"))] 2 [namedEvent 2 "taskId" 1]
    (by decide) wrFAttachmentsTask10 members10 rfl wrFAttachmentsTask23

private theorem wrFAttachmentsTaskWire0 :
    wireValue 25 0 0 wrFA0 = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩, ⟨24, []⟩) := by
  have key1 : wireKey wrFA1 [] = .success (literal "scope") :=
    wrFKeyAccepted "scope" wrFKeyScope 1 wrFS9 []
    (by decide) (by decide)
  have members1 := wireLastMember 23 1 1 []
    wrFA1 wrFA8 wrFA9 wrFA23 (literal "scope")
    ⟨3, 2, [namedEvent 2 "taskId" 1]⟩ ⟨23, List.drop 23 wrFB⟩
    key1 wrFAttachmentsTask8 rfl wrFAttachmentsTask9 wrFAttachmentsTaskWire9 wrFAttachmentsTask23 rfl
  exact wireNonemptyObject 24 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩ ⟨24, []⟩
    (by decide) (by decide) wrFAttachmentsTask1 (by decide) members1

private theorem wrFAttachmentsTaskCore0 :
    coreValue 25 0 wrFA0 = .success
      (.obj [((literal "scope"), .obj [((literal "taskId"), .str (literal "T"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩, wrFA24) := by
  have members1 := coreLastMember 23 1 [] false
    wrFA1 wrFA8 wrFA9 wrFA23 (literal "scope") (.obj [((literal "taskId"), .str (literal "T"))])
    ⟨1, 2, [namedEvent 2 "taskId" 1]⟩
    rfl (nextLiteralKey "scope" wrFKeyScope 0 []).2.2 wrFAttachmentsTask8 rfl wrFAttachmentsTask9 wrFAttachmentsTaskCore9
    rfl (by decide)
  exact coreObject 24 0 0 (List.drop 1 wrFB) wrFA1 wrFA23 wrFA24
    [((literal "scope"), .obj [((literal "taskId"), .str (literal "T"))])] 2 [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]
    (by decide) wrFAttachmentsTask1 members1 rfl wrFAttachmentsTask24

private theorem wrFAttachmentsTaskHead : List.head? wrFB = some 123 := rfl
private theorem wrFAttachmentsTaskLength : List.length wrFB = 24 := rfl
private theorem wrFAttachmentsTaskCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFAttachmentsTaskBound : List.length wrFB ≤ 65536 := by
  rw [wrFAttachmentsTaskLength]
  decide

private theorem fixturePassesAttachmentsTask :
    let b := fixtureBytes .attachmentsTask
    let walk := fixtureWalk .attachmentsTask
    let finish : Tok := ⟨.eof, [], fixtureEOF .attachmentsTask⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .attachmentsTask, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .attachmentsTask) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .attachmentsTask)
    ⟨0, (fixtureWalk .attachmentsTask).peak, (fixtureWalk .attachmentsTask).events⟩
    [((literal "scope"), .obj [((literal "taskId"), .str (literal "T"))])]
    wrFAttachmentsTaskHead wrFAttachmentsTaskCanonical wrFAttachmentsTaskBound wrFAttachmentsTask0 wrFAttachmentsTaskWire0 wrFAttachmentsTaskCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.attachmentsGet)
local notation "wrFS10" => ([] : Bytes)
local notation "wrFS9" => (([125] : Bytes) ++ wrFS10)
local notation "wrFS6" => (literal "\"A\"" ++ wrFS9)
local notation "wrFS5" => (([58] : Bytes) ++ wrFS6)
local notation "wrFS1" => (literal "\"id\"" ++ wrFS5)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"id\"") 1) (List.drop 5 wrFB))
local notation "wrFA5" => (tokenLook (Tok.mk K.colon [58] 5) (List.drop 6 wrFB))
local notation "wrFA6" => (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.closeBrace [125] 9) [])
local notation "wrFA10" => (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))

private theorem wrFAttachmentsGetSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFAttachmentsGetSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFAttachmentsGetSuffix0 rfl

private theorem wrFAttachmentsGetSuffix5 : List.drop 5 wrFB = wrFS5 :=
  wrFDropChunk (a := 1) (raw := (literal "\"id\"")) wrFAttachmentsGetSuffix1 rfl

private theorem wrFAttachmentsGetSuffix6 : List.drop 6 wrFB = wrFS6 :=
  wrFDropChunk (a := 5) (raw := [58]) wrFAttachmentsGetSuffix5 rfl

private theorem wrFAttachmentsGetSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 6) (raw := (literal "\"A\"")) wrFAttachmentsGetSuffix6 rfl

private theorem wrFAttachmentsGetSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [125]) wrFAttachmentsGetSuffix9 rfl

private theorem wrFAttachmentsGet0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFAttachmentsGetSuffix0 wrFAttachmentsGetSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFAttachmentsGet1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS5) wrFAttachmentsGetSuffix1 wrFAttachmentsGetSuffix5
    (nextLiteralKey "id" wrFKeyId 1 wrFS6).1

private theorem wrFAttachmentsGet5 : next ⟨5, List.drop 5 wrFB⟩ = .success wrFA5 :=
  wrFStep (suffix := wrFS5) (after := wrFS6) wrFAttachmentsGetSuffix5 wrFAttachmentsGetSuffix6
    (nextBracesAndSeparators 5 wrFS6).2.2.1

private theorem wrFAttachmentsGetScan6 :
    scanQ wrFS6 = some ((literal "\"A\""), wrFS9) := rfl

private theorem wrFAttachmentsGet6 : next ⟨6, List.drop 6 wrFB⟩ = .success wrFA6 :=
  wrFStep (suffix := wrFS6) (after := wrFS9) wrFAttachmentsGetSuffix6 wrFAttachmentsGetSuffix9
    (wrFQuotedStep 6 ((literal "\"A\"").drop 1) wrFS9 wrFAttachmentsGetScan6)

private theorem wrFAttachmentsGet9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFAttachmentsGetSuffix9 rfl
    (nextBracesAndSeparators 9 wrFS10).2.1

private theorem wrFAttachmentsGet10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS10) wrFAttachmentsGetSuffix10 rfl
    (nextEnd _ []).1

private theorem wrFAttachmentsGetAtom6 :
    wireValue 9 1 1 wrFA6 = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 wrFB⟩) ∧
    coreValue 9 1 wrFA6 = .success
      (.str (literal "A"), ⟨1, 1, []⟩, wrFA9) :=
  stringPasses 8 1 1 6 (literal "\"A\"") (literal "A") (List.drop 9 wrFB) wrFA9
    (by decide) wrFStringAWire wrFStringACore wrFAttachmentsGet9

private theorem wrFAttachmentsGetWire0 :
    wireValue 11 0 0 wrFA0 = .success
      (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) := by
  have key1 : wireKey wrFA1 [] = .success (literal "id") :=
    wrFKeyAccepted "id" wrFKeyId 1 wrFS6 []
    (by decide) (by decide)
  have members1 := wireLastMember 9 1 1 []
    wrFA1 wrFA5 wrFA6 wrFA9 (literal "id")
    ⟨2, 1, []⟩ ⟨9, List.drop 9 wrFB⟩
    key1 wrFAttachmentsGet5 rfl wrFAttachmentsGet6 wrFAttachmentsGetAtom6.1 wrFAttachmentsGet9 rfl
  exact wireNonemptyObject 10 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨10, []⟩
    (by decide) (by decide) wrFAttachmentsGet1 (by decide) members1

private theorem wrFAttachmentsGetCore0 :
    coreValue 11 0 wrFA0 = .success
      (.obj [((literal "id"), .str (literal "A"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩, wrFA10) := by
  have members1 := coreLastMember 9 1 [] false
    wrFA1 wrFA5 wrFA6 wrFA9 (literal "id") (.str (literal "A"))
    ⟨1, 1, []⟩
    rfl (nextLiteralKey "id" wrFKeyId 0 []).2.2 wrFAttachmentsGet5 rfl wrFAttachmentsGet6 wrFAttachmentsGetAtom6.2
    rfl (by decide)
  exact coreObject 10 0 0 (List.drop 1 wrFB) wrFA1 wrFA9 wrFA10
    [((literal "id"), .str (literal "A"))] 1 [namedEvent 1 "id" 1]
    (by decide) wrFAttachmentsGet1 members1 rfl wrFAttachmentsGet10

private theorem wrFAttachmentsGetHead : List.head? wrFB = some 123 := rfl
private theorem wrFAttachmentsGetLength : List.length wrFB = 10 := rfl
private theorem wrFAttachmentsGetCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFAttachmentsGetBound : List.length wrFB ≤ 65536 := by
  rw [wrFAttachmentsGetLength]
  decide

private theorem fixturePassesAttachmentsGet :
    let b := fixtureBytes .attachmentsGet
    let walk := fixtureWalk .attachmentsGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .attachmentsGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .attachmentsGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .attachmentsGet) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .attachmentsGet)
    ⟨0, (fixtureWalk .attachmentsGet).peak, (fixtureWalk .attachmentsGet).events⟩
    [((literal "id"), .str (literal "A"))]
    wrFAttachmentsGetHead wrFAttachmentsGetCanonical wrFAttachmentsGetBound wrFAttachmentsGet0 wrFAttachmentsGetWire0 wrFAttachmentsGetCore0

end

section

local notation "wrFB" => (fixtureBytes Fixture.download)
local notation "wrFS39" => ([] : Bytes)
local notation "wrFS38" => (([125] : Bytes) ++ wrFS39)
local notation "wrFS24" => (literal "\"/tmp/a\\\"b\\\\c\"" ++ wrFS38)
local notation "wrFS23" => (([58] : Bytes) ++ wrFS24)
local notation "wrFS10" => (literal "\"destination\"" ++ wrFS23)
local notation "wrFS9" => (([44] : Bytes) ++ wrFS10)
local notation "wrFS6" => (literal "\"A\"" ++ wrFS9)
local notation "wrFS5" => (([58] : Bytes) ++ wrFS6)
local notation "wrFS1" => (literal "\"id\"" ++ wrFS5)
local notation "wrFS0" => (([123] : Bytes) ++ wrFS1)

local notation "wrFA0" => (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 wrFB))
local notation "wrFA1" => (tokenLook (Tok.mk K.str (literal "\"id\"") 1) (List.drop 5 wrFB))
local notation "wrFA5" => (tokenLook (Tok.mk K.colon [58] 5) (List.drop 6 wrFB))
local notation "wrFA6" => (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 wrFB))
local notation "wrFA9" => (tokenLook (Tok.mk K.comma [44] 9) (List.drop 10 wrFB))
local notation "wrFA10" => (tokenLook (Tok.mk K.str (literal "\"destination\"") 10) (List.drop 23 wrFB))
local notation "wrFA23" => (tokenLook (Tok.mk K.colon [58] 23) (List.drop 24 wrFB))
local notation "wrFA24" => (tokenLook (Tok.mk K.str (literal "\"/tmp/a\\\"b\\\\c\"") 24) (List.drop 38 wrFB))
local notation "wrFA38" => (tokenLook (Tok.mk K.closeBrace [125] 38) [])
local notation "wrFA39" => (tokenLook (Tok.mk K.eof [] 39) [] (some TokenError.eof))

private theorem wrFDownloadSuffix0 : List.drop 0 wrFB = wrFS0 := rfl

private theorem wrFDownloadSuffix1 : List.drop 1 wrFB = wrFS1 :=
  wrFDropChunk (a := 0) (raw := [123]) wrFDownloadSuffix0 rfl

private theorem wrFDownloadSuffix5 : List.drop 5 wrFB = wrFS5 :=
  wrFDropChunk (a := 1) (raw := (literal "\"id\"")) wrFDownloadSuffix1 rfl

private theorem wrFDownloadSuffix6 : List.drop 6 wrFB = wrFS6 :=
  wrFDropChunk (a := 5) (raw := [58]) wrFDownloadSuffix5 rfl

private theorem wrFDownloadSuffix9 : List.drop 9 wrFB = wrFS9 :=
  wrFDropChunk (a := 6) (raw := (literal "\"A\"")) wrFDownloadSuffix6 rfl

private theorem wrFDownloadSuffix10 : List.drop 10 wrFB = wrFS10 :=
  wrFDropChunk (a := 9) (raw := [44]) wrFDownloadSuffix9 rfl

private theorem wrFDownloadSuffix23 : List.drop 23 wrFB = wrFS23 :=
  wrFDropChunk (a := 10) (raw := (literal "\"destination\"")) wrFDownloadSuffix10 rfl

private theorem wrFDownloadSuffix24 : List.drop 24 wrFB = wrFS24 :=
  wrFDropChunk (a := 23) (raw := [58]) wrFDownloadSuffix23 rfl

private theorem wrFDownloadSuffix38 : List.drop 38 wrFB = wrFS38 :=
  wrFDropChunk (a := 24) (raw := (literal "\"/tmp/a\\\"b\\\\c\"")) wrFDownloadSuffix24 rfl

private theorem wrFDownloadSuffix39 : List.drop 39 wrFB = wrFS39 :=
  wrFDropChunk (a := 38) (raw := [125]) wrFDownloadSuffix38 rfl

private theorem wrFDownload0 : next ⟨0, List.drop 0 wrFB⟩ = .success wrFA0 :=
  wrFStep (suffix := wrFS0) (after := wrFS1) wrFDownloadSuffix0 wrFDownloadSuffix1
    (nextBracesAndSeparators 0 wrFS1).1

private theorem wrFDownload1 : next ⟨1, List.drop 1 wrFB⟩ = .success wrFA1 :=
  wrFStep (suffix := wrFS1) (after := wrFS5) wrFDownloadSuffix1 wrFDownloadSuffix5
    (nextLiteralKey "id" wrFKeyId 1 wrFS6).1

private theorem wrFDownload5 : next ⟨5, List.drop 5 wrFB⟩ = .success wrFA5 :=
  wrFStep (suffix := wrFS5) (after := wrFS6) wrFDownloadSuffix5 wrFDownloadSuffix6
    (nextBracesAndSeparators 5 wrFS6).2.2.1

private theorem wrFDownloadScan6 :
    scanQ wrFS6 = some ((literal "\"A\""), wrFS9) := rfl

private theorem wrFDownload6 : next ⟨6, List.drop 6 wrFB⟩ = .success wrFA6 :=
  wrFStep (suffix := wrFS6) (after := wrFS9) wrFDownloadSuffix6 wrFDownloadSuffix9
    (wrFQuotedStep 6 ((literal "\"A\"").drop 1) wrFS9 wrFDownloadScan6)

private theorem wrFDownload9 : next ⟨9, List.drop 9 wrFB⟩ = .success wrFA9 :=
  wrFStep (suffix := wrFS9) (after := wrFS10) wrFDownloadSuffix9 wrFDownloadSuffix10
    (nextBracesAndSeparators 9 wrFS10).2.2.2

private theorem wrFDownload10 : next ⟨10, List.drop 10 wrFB⟩ = .success wrFA10 :=
  wrFStep (suffix := wrFS10) (after := wrFS23) wrFDownloadSuffix10 wrFDownloadSuffix23
    (nextLiteralKey "destination" wrFKeyDestination 10 wrFS24).1

private theorem wrFDownload23 : next ⟨23, List.drop 23 wrFB⟩ = .success wrFA23 :=
  wrFStep (suffix := wrFS23) (after := wrFS24) wrFDownloadSuffix23 wrFDownloadSuffix24
    (nextBracesAndSeparators 23 wrFS24).2.2.1

private theorem wrFDownloadScan24 :
    scanQ wrFS24 = some ((literal "\"/tmp/a\\\"b\\\\c\""), wrFS38) := rfl

private theorem wrFDownload24 : next ⟨24, List.drop 24 wrFB⟩ = .success wrFA24 :=
  wrFStep (suffix := wrFS24) (after := wrFS38) wrFDownloadSuffix24 wrFDownloadSuffix38
    (wrFQuotedStep 24 ((literal "\"/tmp/a\\\"b\\\\c\"").drop 1) wrFS38 wrFDownloadScan24)

private theorem wrFDownload38 : next ⟨38, List.drop 38 wrFB⟩ = .success wrFA38 :=
  wrFStep (suffix := wrFS38) (after := wrFS39) wrFDownloadSuffix38 rfl
    (nextBracesAndSeparators 38 wrFS39).2.1

private theorem wrFDownload39 : next ⟨39, List.drop 39 wrFB⟩ = .success wrFA39 :=
  wrFStep (suffix := wrFS39) (after := wrFS39) wrFDownloadSuffix39 rfl
    (nextEnd _ []).1

private theorem wrFDownloadAtom6 :
    wireValue 38 1 1 wrFA6 = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 wrFB⟩) ∧
    coreValue 38 1 wrFA6 = .success
      (.str (literal "A"), ⟨1, 1, []⟩, wrFA9) :=
  stringPasses 37 1 1 6 (literal "\"A\"") (literal "A") (List.drop 9 wrFB) wrFA9
    (by decide) wrFStringAWire wrFStringACore wrFDownload9

private theorem wrFDownloadAtom24 :
    wireValue 37 1 2 wrFA24 = .success
      (⟨3, 1, []⟩, ⟨38, List.drop 38 wrFB⟩) ∧
    coreValue 37 1 wrFA24 = .success
      (.str (literal "/tmp/a\"b\\c"), ⟨1, 1, []⟩, wrFA38) :=
  stringPasses 36 1 2 24 (literal "\"/tmp/a\\\"b\\\\c\"") (literal "/tmp/a\"b\\c") (List.drop 38 wrFB) wrFA38
    (by decide) wrFStringDestinationWire wrFStringDestinationCore wrFDownload38

private theorem wrFDownloadWire0 :
    wireValue 40 0 0 wrFA0 = .success
      (⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩, ⟨39, []⟩) := by
  have key10 : wireKey wrFA10 [(literal "id")] = .success (literal "destination") :=
    wrFKeyAccepted "destination" wrFKeyDestination 10 wrFS24 [(literal "id")]
    (by decide) (by decide)
  have members10 := wireLastMember 37 1 2 [(literal "id")]
    wrFA10 wrFA23 wrFA24 wrFA38 (literal "destination")
    ⟨3, 1, []⟩ ⟨38, List.drop 38 wrFB⟩
    key10 wrFDownload23 rfl wrFDownload24 wrFDownloadAtom24.1 wrFDownload38 rfl
  have key1 : wireKey wrFA1 [] = .success (literal "id") :=
    wrFKeyAccepted "id" wrFKeyId 1 wrFS6 []
    (by decide) (by decide)
  have members1 := wireMoreMembers 38 1 1 []
    wrFA1 wrFA5 wrFA6 wrFA9 wrFA10 (literal "id")
    ⟨2, 1, []⟩ ⟨3, 1, [namedEvent 1 "destination" 2]⟩
    ⟨9, List.drop 9 wrFB⟩ ⟨39, []⟩
    key1 wrFDownload5 rfl wrFDownload6 wrFDownloadAtom6.1 wrFDownload9 rfl
    wrFDownload10 members10
  exact wireNonemptyObject 39 0 0 0 (List.drop 1 wrFB) wrFA1
    ⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩ ⟨39, []⟩
    (by decide) (by decide) wrFDownload1 (by decide) members1

private theorem wrFDownloadCore0 :
    coreValue 40 0 wrFA0 = .success
      (.obj [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))], ⟨0, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩, wrFA39) := by
  have members10 := coreLastMember 37 1 [((literal "id"), .str (literal "A"))] true
    wrFA10 wrFA23 wrFA24 wrFA38 (literal "destination") (.str (literal "/tmp/a\"b\\c"))
    ⟨1, 1, []⟩
    rfl (nextLiteralKey "destination" wrFKeyDestination 0 []).2.2 wrFDownload23 rfl wrFDownload24 wrFDownloadAtom24.2
    rfl (by decide)
  have members1 := coreMoreMembers 38 1 [] [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))] false false
    wrFA1 wrFA5 wrFA6 wrFA9 wrFA10 wrFA38
    (literal "id") (.str (literal "A")) ⟨1, 1, []⟩ 1 [namedEvent 1 "destination" 2]
    rfl (nextLiteralKey "id" wrFKeyId 0 []).2.2 wrFDownload5 rfl wrFDownload6 wrFDownloadAtom6.2
    rfl (by decide) wrFDownload10 members10
  exact coreObject 39 0 0 (List.drop 1 wrFB) wrFA1 wrFA38 wrFA39
    [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))] 1 [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]
    (by decide) wrFDownload1 members1 rfl wrFDownload39

private theorem wrFDownloadHead : List.head? wrFB = some 123 := rfl
private theorem wrFDownloadLength : List.length wrFB = 39 := rfl
private theorem wrFDownloadCanonical : CanonicalUtf8 wrFB := asciiCanonical wrFB rfl
private theorem wrFDownloadBound : List.length wrFB ≤ 65536 := by
  rw [wrFDownloadLength]
  decide

private theorem fixturePassesDownload :
    let b := fixtureBytes .download
    let walk := fixtureWalk .download
    let finish : Tok := ⟨.eof, [], fixtureEOF .download⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .download, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .download) := by
  exact parseFinishFromWalks wrFB 65536 wrFA0 (fixtureWalk .download)
    ⟨0, (fixtureWalk .download).peak, (fixtureWalk .download).events⟩
    [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))]
    wrFDownloadHead wrFDownloadCanonical wrFDownloadBound wrFDownload0 wrFDownloadWire0 wrFDownloadCore0

end

private theorem wrFAccountMeasurement :
    measureTree 3 0 (fixtureObject .tasksAccount) =
      some (fixtureWalk .tasksAccount, usedStrings (fixtureRequest .tasksAccount)) := rfl

private theorem wrFSizeMeasurement :
    measureTree 3 0 (fixtureObject .tasksSize) =
      some (fixtureWalk .tasksSize, usedStrings (fixtureRequest .tasksSize)) := rfl

private theorem wrFCursorMeasurement :
    measureTree 3 0 (fixtureObject .tasksCursor) =
      some (fixtureWalk .tasksCursor, usedStrings (fixtureRequest .tasksCursor)) := rfl

private theorem wrFBothMeasurement :
    measureTree 3 0 (fixtureObject .tasksBoth) =
      some (fixtureWalk .tasksBoth, usedStrings (fixtureRequest .tasksBoth)) := rfl

private theorem wrFTasksGetMeasurement :
    measureTree 3 0 (fixtureObject .tasksGet) =
      some (fixtureWalk .tasksGet, usedStrings (fixtureRequest .tasksGet)) := rfl

private theorem wrFFoldersSpaceMeasurement :
    measureTree 3 0 (fixtureObject .foldersSpace) =
      some (fixtureWalk .foldersSpace, usedStrings (fixtureRequest .foldersSpace)) := rfl

private theorem wrFFoldersGetMeasurement :
    measureTree 3 0 (fixtureObject .foldersGet) =
      some (fixtureWalk .foldersGet, usedStrings (fixtureRequest .foldersGet)) := rfl

private theorem wrFAttachmentsTaskMeasurement :
    measureTree 3 0 (fixtureObject .attachmentsTask) =
      some (fixtureWalk .attachmentsTask, usedStrings (fixtureRequest .attachmentsTask)) := rfl

private theorem wrFAttachmentsGetMeasurement :
    measureTree 3 0 (fixtureObject .attachmentsGet) =
      some (fixtureWalk .attachmentsGet, usedStrings (fixtureRequest .attachmentsGet)) := rfl

private theorem wrFDownloadMeasurement :
    measureTree 3 0 (fixtureObject .download) =
      some (fixtureWalk .download, usedStrings (fixtureRequest .download)) := rfl

private theorem fixtureMeasurements (f : Fixture) :
    measureTree 3 0 (fixtureObject f) =
      some (fixtureWalk f, usedStrings (fixtureRequest f)) := by
  cases f with
  | tasksAccount => exact wrFAccountMeasurement
  | tasksSize => exact wrFSizeMeasurement
  | tasksCursor => exact wrFCursorMeasurement
  | tasksBoth => exact wrFBothMeasurement
  | tasksGet => exact wrFTasksGetMeasurement
  | foldersSpace => exact wrFFoldersSpaceMeasurement
  | foldersGet => exact wrFFoldersGetMeasurement
  | attachmentsTask => exact wrFAttachmentsTaskMeasurement
  | attachmentsGet => exact wrFAttachmentsGetMeasurement
  | download => exact wrFDownloadMeasurement

private theorem wrJExpectedTasksAccount :
    expected (fixtureOp .tasksAccount) (fixtureRequest .tasksAccount).tail = fixtureObject .tasksAccount := rfl

private theorem wrJExpectedTasksSize :
    expected (fixtureOp .tasksSize) (fixtureRequest .tasksSize).tail = fixtureObject .tasksSize := rfl

private theorem wrJExpectedTasksCursor :
    expected (fixtureOp .tasksCursor) (fixtureRequest .tasksCursor).tail = fixtureObject .tasksCursor := rfl

private theorem wrJExpectedTasksBoth :
    expected (fixtureOp .tasksBoth) (fixtureRequest .tasksBoth).tail = fixtureObject .tasksBoth := rfl

private theorem wrJExpectedTasksGet :
    expected (fixtureOp .tasksGet) (fixtureRequest .tasksGet).tail = fixtureObject .tasksGet := rfl

private theorem wrJExpectedFoldersSpace :
    expected (fixtureOp .foldersSpace) (fixtureRequest .foldersSpace).tail = fixtureObject .foldersSpace := rfl

private theorem wrJExpectedFoldersGet :
    expected (fixtureOp .foldersGet) (fixtureRequest .foldersGet).tail = fixtureObject .foldersGet := rfl

private theorem wrJExpectedAttachmentsTask :
    expected (fixtureOp .attachmentsTask) (fixtureRequest .attachmentsTask).tail = fixtureObject .attachmentsTask := rfl

private theorem wrJExpectedAttachmentsGet :
    expected (fixtureOp .attachmentsGet) (fixtureRequest .attachmentsGet).tail = fixtureObject .attachmentsGet := rfl

private theorem wrJExpectedDownload :
    expected (fixtureOp .download) (fixtureRequest .download).tail = fixtureObject .download := rfl

private theorem wrJFixtureExpected (f : Fixture) :
    expected (fixtureOp f) (fixtureRequest f).tail = fixtureObject f := by
  cases f with
  | tasksAccount => exact wrJExpectedTasksAccount
  | tasksSize => exact wrJExpectedTasksSize
  | tasksCursor => exact wrJExpectedTasksCursor
  | tasksBoth => exact wrJExpectedTasksBoth
  | tasksGet => exact wrJExpectedTasksGet
  | foldersSpace => exact wrJExpectedFoldersSpace
  | foldersGet => exact wrJExpectedFoldersGet
  | attachmentsTask => exact wrJExpectedAttachmentsTask
  | attachmentsGet => exact wrJExpectedAttachmentsGet
  | download => exact wrJExpectedDownload

private theorem wrJFixturePasses (f : Fixture) :
    let b := fixtureBytes f
    let walk := fixtureWalk f
    let finish : Tok := ⟨.eof, [], fixtureEOF f⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject f, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject f) := by
  cases f with
  | tasksAccount => exact fixturePassesTasksAccount
  | tasksSize => exact fixturePassesTasksSize
  | tasksCursor => exact fixturePassesTasksCursor
  | tasksBoth => exact fixturePassesTasksBoth
  | tasksGet => exact fixturePassesTasksGet
  | foldersSpace => exact fixturePassesFoldersSpace
  | foldersGet => exact fixturePassesFoldersGet
  | attachmentsTask => exact fixturePassesAttachmentsTask
  | attachmentsGet => exact fixturePassesAttachmentsGet
  | download => exact fixturePassesDownload

private theorem fixtureTypedResult (t : Ranges) (f : Fixture) :
    D (upstream fixtureInputs) (fixtureView f) (fixtureSelection f) (fixtureRequest f) ∧
    SoundText fixtureInputs ∧
    buildVars fixtureInputs (scalar t) (fixtureRequest f) = some (fixtureBytes f) ∧
    expected (fixtureOp f) (fixtureRequest f).tail = fixtureObject f ∧
    let b := fixtureBytes f
    let walk := fixtureWalk f
    let finish : Tok := ⟨.eof, [], fixtureEOF f⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject f, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject f) ∧
    measureTree 3 0 (fixtureObject f) = some (walk, usedStrings (fixtureRequest f)) := by
  have passes := wrJFixturePasses f
  exact ⟨concreteSaved f, fixtureSoundText, (scalarLiteralFixtures t f).2.1,
    wrJFixtureExpected f, passes.1, passes.2.1, passes.2.2, fixtureMeasurements f⟩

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

private theorem wrJPageCloseEnd (tail : Bytes) : PageNumberEnd (125 :: tail) :=
  Or.inr ⟨125, tail, Or.inr rfl, rfl⟩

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

private theorem wrJRepeatedSuffix0 :
    repeatedBytes.drop 0 =
      [123] ++ (literal "\"scope\"") ++ [58] ++
        [123] ++ (literal "\"projectId\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [44] ++
        (literal "\"page\"") ++ [58] ++ [123] ++
        (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] := rfl

private theorem wrJRepeatedSuffix1 :
    repeatedBytes.drop 1 =
      (literal "\"scope\"") ++ [58] ++ [123] ++
        (literal "\"projectId\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [44] ++ (literal "\"page\"") ++
        [58] ++ [123] ++ (literal "\"pageSize\"") ++
        [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [123] _ 0 1
    wrJRepeatedSuffix0 rfl

private theorem wrJRepeatedSuffix8 :
    repeatedBytes.drop 8 =
      [58] ++ [123] ++ (literal "\"projectId\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [44] ++ (literal "\"page\"") ++ [58] ++
        [123] ++ (literal "\"pageSize\"") ++ [58] ++
        [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] :=
  wrJDropChunk repeatedBytes (literal "\"scope\"") _ 1 8
    wrJRepeatedSuffix1 rfl

private theorem wrJRepeatedSuffix9 :
    repeatedBytes.drop 9 =
      [123] ++ (literal "\"projectId\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [44] ++
        (literal "\"page\"") ++ [58] ++ [123] ++
        (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [58] _ 8 9
    wrJRepeatedSuffix8 rfl

private theorem wrJRepeatedSuffix10 :
    repeatedBytes.drop 10 =
      (literal "\"projectId\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [44] ++ (literal "\"page\"") ++
        [58] ++ [123] ++ (literal "\"pageSize\"") ++
        [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [123] _ 9 10
    wrJRepeatedSuffix9 rfl

private theorem wrJRepeatedSuffix21 :
    repeatedBytes.drop 21 =
      [58] ++ (literal "\"P\"") ++ [125] ++
        [44] ++ (literal "\"page\"") ++ [58] ++
        [123] ++ (literal "\"pageSize\"") ++ [58] ++
        [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] :=
  wrJDropChunk repeatedBytes (literal "\"projectId\"") _ 10 21
    wrJRepeatedSuffix10 rfl

private theorem wrJRepeatedSuffix22 :
    repeatedBytes.drop 22 =
      (literal "\"P\"") ++ [125] ++ [44] ++
        (literal "\"page\"") ++ [58] ++ [123] ++
        (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [58] _ 21 22
    wrJRepeatedSuffix21 rfl

private theorem wrJRepeatedSuffix25 :
    repeatedBytes.drop 25 =
      [125] ++ [44] ++ (literal "\"page\"") ++
        [58] ++ [123] ++ (literal "\"pageSize\"") ++
        [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes (literal "\"P\"") _ 22 25
    wrJRepeatedSuffix22 rfl

private theorem wrJRepeatedSuffix26 :
    repeatedBytes.drop 26 =
      [44] ++ (literal "\"page\"") ++ [58] ++
        [123] ++ (literal "\"pageSize\"") ++ [58] ++
        [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] :=
  wrJDropChunk repeatedBytes [125] _ 25 26
    wrJRepeatedSuffix25 rfl

private theorem wrJRepeatedSuffix27 :
    repeatedBytes.drop 27 =
      (literal "\"page\"") ++ [58] ++ [123] ++
        (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [44] _ 26 27
    wrJRepeatedSuffix26 rfl

private theorem wrJRepeatedSuffix33 :
    repeatedBytes.drop 33 =
      [58] ++ [123] ++ (literal "\"pageSize\"") ++
        [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes (literal "\"page\"") _ 27 33
    wrJRepeatedSuffix27 rfl

private theorem wrJRepeatedSuffix34 :
    repeatedBytes.drop 34 =
      [123] ++ (literal "\"pageSize\"") ++ [58] ++
        [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] :=
  wrJDropChunk repeatedBytes [58] _ 33 34
    wrJRepeatedSuffix33 rfl

private theorem wrJRepeatedSuffix35 :
    repeatedBytes.drop 35 =
      (literal "\"pageSize\"") ++ [58] ++ [49, 48, 48, 48] ++
        [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [123] _ 34 35
    wrJRepeatedSuffix34 rfl

private theorem wrJRepeatedSuffix45 :
    repeatedBytes.drop 45 =
      [58] ++ [49, 48, 48, 48] ++ [44] ++
        (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes (literal "\"pageSize\"") _ 35 45
    wrJRepeatedSuffix35 rfl

private theorem wrJRepeatedSuffix46 :
    repeatedBytes.drop 46 =
      [49, 48, 48, 48] ++ [44] ++ (literal "\"nextPageToken\"") ++
        [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] :=
  wrJDropChunk repeatedBytes [58] _ 45 46
    wrJRepeatedSuffix45 rfl

private theorem wrJRepeatedSuffix50 :
    repeatedBytes.drop 50 =
      [44] ++ (literal "\"nextPageToken\"") ++ [58] ++
        (literal "\"P\"") ++ [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [49, 48, 48, 48] _ 46 50
    wrJRepeatedSuffix46 rfl

private theorem wrJRepeatedSuffix51 :
    repeatedBytes.drop 51 =
      (literal "\"nextPageToken\"") ++ [58] ++ (literal "\"P\"") ++
        [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [44] _ 50 51
    wrJRepeatedSuffix50 rfl

private theorem wrJRepeatedSuffix66 :
    repeatedBytes.drop 66 =
      [58] ++ (literal "\"P\"") ++ [125] ++
        [125] ++
        [] :=
  wrJDropChunk repeatedBytes (literal "\"nextPageToken\"") _ 51 66
    wrJRepeatedSuffix51 rfl

private theorem wrJRepeatedSuffix67 :
    repeatedBytes.drop 67 =
      (literal "\"P\"") ++ [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes [58] _ 66 67
    wrJRepeatedSuffix66 rfl

private theorem wrJRepeatedSuffix70 :
    repeatedBytes.drop 70 =
      [125] ++ [125] ++
        [] :=
  wrJDropChunk repeatedBytes (literal "\"P\"") _ 67 70
    wrJRepeatedSuffix67 rfl

private theorem wrJRepeatedSuffix71 :
    repeatedBytes.drop 71 =
      [125] ++
        [] :=
  wrJDropChunk repeatedBytes [125] _ 70 71
    wrJRepeatedSuffix70 rfl

private theorem wrJRepeatedSuffix72 :
    repeatedBytes.drop 72 =
      [] :=
  wrJDropChunk repeatedBytes [125] _ 71 72
    wrJRepeatedSuffix71 rfl

private theorem wrJRepeatedStep0 :
    next ⟨0, repeatedBytes.drop 0⟩ =
      .success (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1)) := by
  have cursor : repeatedBytes.drop 0 = [123] ++ (repeatedBytes.drop 1) := by
    rw [wrJRepeatedSuffix0, wrJRepeatedSuffix1] <;> rfl
  exact wrJReadAt 0 _ _ _ cursor
    ((nextBracesAndSeparators 0 (repeatedBytes.drop 1)).1)

private theorem wrJRepeatedStep1 :
    next ⟨1, repeatedBytes.drop 1⟩ =
      .success (tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (repeatedBytes.drop 8)) := by
  have cursor : repeatedBytes.drop 1 = (literal "\"scope\"") ++ (58 :: (repeatedBytes.drop 9)) := by
    rw [wrJRepeatedSuffix1, wrJRepeatedSuffix9] <;> rfl
  exact wrJReadAt 1 _ _ _ cursor
    ((nextLiteralKey "scope" wrJNameScope 1 (repeatedBytes.drop 9)).1)

private theorem wrJRepeatedStep8 :
    next ⟨8, repeatedBytes.drop 8⟩ =
      .success (tokenLook ⟨.colon, [58], 8⟩ (repeatedBytes.drop 9)) := by
  have cursor : repeatedBytes.drop 8 = [58] ++ (repeatedBytes.drop 9) := by
    rw [wrJRepeatedSuffix8, wrJRepeatedSuffix9] <;> rfl
  exact wrJReadAt 8 _ _ _ cursor
    ((nextBracesAndSeparators 8 (repeatedBytes.drop 9)).2.2.1)

private theorem wrJRepeatedStep9 :
    next ⟨9, repeatedBytes.drop 9⟩ =
      .success (tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)) := by
  have cursor : repeatedBytes.drop 9 = [123] ++ (repeatedBytes.drop 10) := by
    rw [wrJRepeatedSuffix9, wrJRepeatedSuffix10] <;> rfl
  exact wrJReadAt 9 _ _ _ cursor
    ((nextBracesAndSeparators 9 (repeatedBytes.drop 10)).1)

private theorem wrJRepeatedStep10 :
    next ⟨10, repeatedBytes.drop 10⟩ =
      .success (tokenLook ⟨.str, (literal "\"projectId\""), 10⟩ (repeatedBytes.drop 21)) := by
  have cursor : repeatedBytes.drop 10 = (literal "\"projectId\"") ++ (58 :: (repeatedBytes.drop 22)) := by
    rw [wrJRepeatedSuffix10, wrJRepeatedSuffix22] <;> rfl
  exact wrJReadAt 10 _ _ _ cursor
    ((nextLiteralKey "projectId" wrJNameProjectId 10 (repeatedBytes.drop 22)).1)

private theorem wrJRepeatedStep21 :
    next ⟨21, repeatedBytes.drop 21⟩ =
      .success (tokenLook ⟨.colon, [58], 21⟩ (repeatedBytes.drop 22)) := by
  have cursor : repeatedBytes.drop 21 = [58] ++ (repeatedBytes.drop 22) := by
    rw [wrJRepeatedSuffix21, wrJRepeatedSuffix22] <;> rfl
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
  have cursor : repeatedBytes.drop 22 = (literal "\"P\"") ++ (repeatedBytes.drop 25) := by
    rw [wrJRepeatedSuffix22, wrJRepeatedSuffix25] <;> rfl
  exact wrJReadAt 22 _ _ _ cursor
    (wrJNextQuote 22 ((literal "\"P\"").drop 1) (repeatedBytes.drop 25) wrJRepeatedScan22)

private theorem wrJRepeatedStep25 :
    next ⟨25, repeatedBytes.drop 25⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)) := by
  have cursor : repeatedBytes.drop 25 = [125] ++ (repeatedBytes.drop 26) := by
    rw [wrJRepeatedSuffix25, wrJRepeatedSuffix26] <;> rfl
  exact wrJReadAt 25 _ _ _ cursor
    ((nextBracesAndSeparators 25 (repeatedBytes.drop 26)).2.1)

private theorem wrJRepeatedStep26 :
    next ⟨26, repeatedBytes.drop 26⟩ =
      .success (tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)) := by
  have cursor : repeatedBytes.drop 26 = [44] ++ (repeatedBytes.drop 27) := by
    rw [wrJRepeatedSuffix26, wrJRepeatedSuffix27] <;> rfl
  exact wrJReadAt 26 _ _ _ cursor
    ((nextBracesAndSeparators 26 (repeatedBytes.drop 27)).2.2.2)

private theorem wrJRepeatedStep27 :
    next ⟨27, repeatedBytes.drop 27⟩ =
      .success (tokenLook ⟨.str, (literal "\"page\""), 27⟩ (repeatedBytes.drop 33)) := by
  have cursor : repeatedBytes.drop 27 = (literal "\"page\"") ++ (58 :: (repeatedBytes.drop 34)) := by
    rw [wrJRepeatedSuffix27, wrJRepeatedSuffix34] <;> rfl
  exact wrJReadAt 27 _ _ _ cursor
    ((nextLiteralKey "page" wrJNamePage 27 (repeatedBytes.drop 34)).1)

private theorem wrJRepeatedStep33 :
    next ⟨33, repeatedBytes.drop 33⟩ =
      .success (tokenLook ⟨.colon, [58], 33⟩ (repeatedBytes.drop 34)) := by
  have cursor : repeatedBytes.drop 33 = [58] ++ (repeatedBytes.drop 34) := by
    rw [wrJRepeatedSuffix33, wrJRepeatedSuffix34] <;> rfl
  exact wrJReadAt 33 _ _ _ cursor
    ((nextBracesAndSeparators 33 (repeatedBytes.drop 34)).2.2.1)

private theorem wrJRepeatedStep34 :
    next ⟨34, repeatedBytes.drop 34⟩ =
      .success (tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)) := by
  have cursor : repeatedBytes.drop 34 = [123] ++ (repeatedBytes.drop 35) := by
    rw [wrJRepeatedSuffix34, wrJRepeatedSuffix35] <;> rfl
  exact wrJReadAt 34 _ _ _ cursor
    ((nextBracesAndSeparators 34 (repeatedBytes.drop 35)).1)

private theorem wrJRepeatedStep35 :
    next ⟨35, repeatedBytes.drop 35⟩ =
      .success (tokenLook ⟨.str, (literal "\"pageSize\""), 35⟩ (repeatedBytes.drop 45)) := by
  have cursor : repeatedBytes.drop 35 = (literal "\"pageSize\"") ++ (58 :: (repeatedBytes.drop 46)) := by
    rw [wrJRepeatedSuffix35, wrJRepeatedSuffix46] <;> rfl
  exact wrJReadAt 35 _ _ _ cursor
    ((nextLiteralKey "pageSize" wrJNamePageSize 35 (repeatedBytes.drop 46)).1)

private theorem wrJRepeatedStep45 :
    next ⟨45, repeatedBytes.drop 45⟩ =
      .success (tokenLook ⟨.colon, [58], 45⟩ (repeatedBytes.drop 46)) := by
  have cursor : repeatedBytes.drop 45 = [58] ++ (repeatedBytes.drop 46) := by
    rw [wrJRepeatedSuffix45, wrJRepeatedSuffix46] <;> rfl
  exact wrJReadAt 45 _ _ _ cursor
    ((nextBracesAndSeparators 45 (repeatedBytes.drop 46)).2.2.1)

private theorem wrJRepeatedNumberEnd46 :
    PageNumberEnd (repeatedBytes.drop 50) := by
  rw [wrJRepeatedSuffix50] <;> exact wrJPageCommaEnd _

private theorem wrJRepeatedStep46 :
    next ⟨46, repeatedBytes.drop 46⟩ =
      .success (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)) := by
  have cursor : repeatedBytes.drop 46 = [49, 48, 48, 48] ++ (repeatedBytes.drop 50) := by
    rw [wrJRepeatedSuffix46, wrJRepeatedSuffix50] <;> rfl
  exact wrJReadAt 46 _ _ _ cursor
    ((nextPageDecimal 1000 (by decide) (by decide) 46
      (repeatedBytes.drop 50) wrJRepeatedNumberEnd46).1)

private theorem wrJRepeatedStep50 :
    next ⟨50, repeatedBytes.drop 50⟩ =
      .success (tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)) := by
  have cursor : repeatedBytes.drop 50 = [44] ++ (repeatedBytes.drop 51) := by
    rw [wrJRepeatedSuffix50, wrJRepeatedSuffix51] <;> rfl
  exact wrJReadAt 50 _ _ _ cursor
    ((nextBracesAndSeparators 50 (repeatedBytes.drop 51)).2.2.2)

private theorem wrJRepeatedStep51 :
    next ⟨51, repeatedBytes.drop 51⟩ =
      .success (tokenLook ⟨.str, (literal "\"nextPageToken\""), 51⟩ (repeatedBytes.drop 66)) := by
  have cursor : repeatedBytes.drop 51 = (literal "\"nextPageToken\"") ++ (58 :: (repeatedBytes.drop 67)) := by
    rw [wrJRepeatedSuffix51, wrJRepeatedSuffix67] <;> rfl
  exact wrJReadAt 51 _ _ _ cursor
    ((nextLiteralKey "nextPageToken" wrJNameNextPageToken 51 (repeatedBytes.drop 67)).1)

private theorem wrJRepeatedStep66 :
    next ⟨66, repeatedBytes.drop 66⟩ =
      .success (tokenLook ⟨.colon, [58], 66⟩ (repeatedBytes.drop 67)) := by
  have cursor : repeatedBytes.drop 66 = [58] ++ (repeatedBytes.drop 67) := by
    rw [wrJRepeatedSuffix66, wrJRepeatedSuffix67] <;> rfl
  exact wrJReadAt 66 _ _ _ cursor
    ((nextBracesAndSeparators 66 (repeatedBytes.drop 67)).2.2.1)

private theorem wrJRepeatedScan67 :
    scanQ ((literal "\"P\"") ++ repeatedBytes.drop 70) =
      some ((literal "\"P\""), repeatedBytes.drop 70) := rfl

private theorem wrJRepeatedStep67 :
    next ⟨67, repeatedBytes.drop 67⟩ =
      .success (tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)) := by
  have cursor : repeatedBytes.drop 67 = (literal "\"P\"") ++ (repeatedBytes.drop 70) := by
    rw [wrJRepeatedSuffix67, wrJRepeatedSuffix70] <;> rfl
  exact wrJReadAt 67 _ _ _ cursor
    (wrJNextQuote 67 ((literal "\"P\"").drop 1) (repeatedBytes.drop 70) wrJRepeatedScan67)

private theorem wrJRepeatedStep70 :
    next ⟨70, repeatedBytes.drop 70⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)) := by
  have cursor : repeatedBytes.drop 70 = [125] ++ (repeatedBytes.drop 71) := by
    rw [wrJRepeatedSuffix70, wrJRepeatedSuffix71] <;> rfl
  exact wrJReadAt 70 _ _ _ cursor
    ((nextBracesAndSeparators 70 (repeatedBytes.drop 71)).2.1)

private theorem wrJRepeatedStep71 :
    next ⟨71, repeatedBytes.drop 71⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 71⟩ []) := by
  have cursor : repeatedBytes.drop 71 = [125] ++ (repeatedBytes.drop 72) := by
    rw [wrJRepeatedSuffix71, wrJRepeatedSuffix72] <;> rfl
  exact wrJReadAt 71 _ _ _ cursor
    ((nextBracesAndSeparators 71 (repeatedBytes.drop 72)).2.1)

private theorem wrJRepeatedStep72 :
    next ⟨72, repeatedBytes.drop 72⟩ =
      .success (tokenLook ⟨.eof, [], 72⟩ [] (some .eof)) := by
  exact wrJReadAt 72 _ _ _ wrJRepeatedSuffix72
    ((nextEnd 72 []).1)

private theorem wrJRepeatedAtom22 :
    wireValue 69 2 2 (tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)) =
      .success (⟨3, 2, []⟩, ⟨25, (repeatedBytes.drop 25)⟩) ∧
    coreValue 69 2 (tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)) =
      .success (J.str (literal "P"), ⟨2, 2, []⟩, tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)) := by
  exact stringPasses 68 2 2 22 (literal "\"P\"")
    (literal "P") (repeatedBytes.drop 25) (tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26))
    (by decide) wrJRepeatedWell22 wrJRepeatedRead22 wrJRepeatedStep25

private theorem wrJRepeatedWire9 :
    wireValue 71 1 1 (tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)) =
      .success (⟨3, 2, [namedEvent 2 "projectId" 1]⟩, ⟨26, (repeatedBytes.drop 26)⟩) := by
  let at10 := tokenLook ⟨.str, (literal "\"projectId\""), 10⟩ (repeatedBytes.drop 21)
  let at21 := tokenLook ⟨.colon, [58], 21⟩ (repeatedBytes.drop 22)
  let at22 := tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)
  let at25 := tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)
  have key10 : wireKey at10 [] = .success (literal "projectId") := by
    exact wrJLiteralWireKey "projectId" wrJNameProjectId 10 (repeatedBytes.drop 22) []
      (by decide) (by decide)
  have members10 := wireLastMember 69 2 2 []
    at10 at21 at22 at25 (literal "projectId") ⟨3, 2, []⟩ ⟨25, (repeatedBytes.drop 25)⟩
    key10 wrJRepeatedStep21 rfl wrJRepeatedStep22 wrJRepeatedAtom22.1 wrJRepeatedStep25 rfl
  exact wireNonemptyObject 70 1 1 9 (repeatedBytes.drop 10) at10
    ⟨3, 2, [namedEvent 2 "projectId" 1]⟩ ⟨26, (repeatedBytes.drop 26)⟩ (by decide) (by decide) wrJRepeatedStep10
    (show K.str ≠ K.closeBrace by decide) members10

private theorem wrJRepeatedCore9 :
    coreValue 71 1 (tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)) =
      .success (J.obj [(literal "projectId", J.str (literal "P"))], ⟨1, 2, [namedEvent 2 "projectId" 1]⟩,
        tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)) := by
  let at10 := tokenLook ⟨.str, (literal "\"projectId\""), 10⟩ (repeatedBytes.drop 21)
  let at21 := tokenLook ⟨.colon, [58], 21⟩ (repeatedBytes.drop 22)
  let at22 := tokenLook ⟨.str, (literal "\"P\""), 22⟩ (repeatedBytes.drop 25)
  let at25 := tokenLook ⟨.closeBrace, [125], 25⟩ (repeatedBytes.drop 26)
  let at26 := tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)
  have members10 := coreLastMember 69 2 [] false
    at10 at21 at22 at25 (literal "projectId") (J.str (literal "P")) ⟨2, 2, []⟩
    rfl (nextLiteralKey "projectId" wrJNameProjectId 10 (repeatedBytes.drop 22)).2.2 wrJRepeatedStep21 rfl wrJRepeatedStep22 wrJRepeatedAtom22.2 rfl (by decide)
  exact coreObject 70 1 9 (repeatedBytes.drop 10) at10 at25 at26
    [(literal "projectId", J.str (literal "P"))] 2 [namedEvent 2 "projectId" 1]
    (by decide) wrJRepeatedStep10 members10 rfl wrJRepeatedStep26

private theorem wrJRepeatedAtom46 :
    wireValue 68 2 4 (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)) =
      .success (⟨5, 2, []⟩, ⟨50, (repeatedBytes.drop 50)⟩) ∧
    coreValue 68 2 (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)) =
      .success (J.integer 1000, ⟨2, 2, []⟩, tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)) := by
  have reads := nextPageDecimal 1000 (by decide) (by decide) 46 (repeatedBytes.drop 50)
    wrJRepeatedNumberEnd46
  exact integerPasses 67 2 4 46 [49, 48, 48, 48] (repeatedBytes.drop 50) 1000 (tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51))
    (by decide) reads.2.1 reads.2.2 wrJRepeatedStep50

private theorem wrJRepeatedAtom67 :
    wireValue 67 2 5 (tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)) =
      .success (⟨6, 2, []⟩, ⟨70, (repeatedBytes.drop 70)⟩) ∧
    coreValue 67 2 (tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)) =
      .success (J.str (literal "P"), ⟨2, 2, []⟩, tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)) := by
  exact stringPasses 66 2 5 67 (literal "\"P\"")
    (literal "P") (repeatedBytes.drop 70) (tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71))
    (by decide) wrJRepeatedWell22 wrJRepeatedRead22 wrJRepeatedStep70

private theorem wrJRepeatedWire34 :
    wireValue 70 1 3 (tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)) =
      .success (⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨71, (repeatedBytes.drop 71)⟩) := by
  let at35 := tokenLook ⟨.str, (literal "\"pageSize\""), 35⟩ (repeatedBytes.drop 45)
  let at45 := tokenLook ⟨.colon, [58], 45⟩ (repeatedBytes.drop 46)
  let at46 := tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)
  let at50 := tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)
  let at51 := tokenLook ⟨.str, (literal "\"nextPageToken\""), 51⟩ (repeatedBytes.drop 66)
  let at66 := tokenLook ⟨.colon, [58], 66⟩ (repeatedBytes.drop 67)
  let at67 := tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)
  let at70 := tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)
  have key51 : wireKey at51 [literal "pageSize"] = .success (literal "nextPageToken") := by
    exact wrJLiteralWireKey "nextPageToken" wrJNameNextPageToken 51 (repeatedBytes.drop 67) [literal "pageSize"]
      (by decide) (by decide)
  have members51 := wireLastMember 67 2 5 [literal "pageSize"]
    at51 at66 at67 at70 (literal "nextPageToken") ⟨6, 2, []⟩ ⟨70, (repeatedBytes.drop 70)⟩
    key51 wrJRepeatedStep66 rfl wrJRepeatedStep67 wrJRepeatedAtom67.1 wrJRepeatedStep70 rfl
  have key35 : wireKey at35 [] = .success (literal "pageSize") := by
    exact wrJLiteralWireKey "pageSize" wrJNamePageSize 35 (repeatedBytes.drop 46) []
      (by decide) (by decide)
  have members35 := wireMoreMembers 68 2 4 []
    at35 at45 at46 at50 at51 (literal "pageSize") ⟨5, 2, []⟩
    ⟨6, 2, [namedEvent 2 "nextPageToken" 2]⟩ ⟨50, (repeatedBytes.drop 50)⟩ ⟨71, (repeatedBytes.drop 71)⟩
    key35 wrJRepeatedStep45 rfl wrJRepeatedStep46 wrJRepeatedAtom46.1
    wrJRepeatedStep50 rfl wrJRepeatedStep51 members51
  exact wireNonemptyObject 69 1 3 34 (repeatedBytes.drop 35) at35
    ⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨71, (repeatedBytes.drop 71)⟩ (by decide) (by decide) wrJRepeatedStep35
    (show K.str ≠ K.closeBrace by decide) members35

private theorem wrJRepeatedCore34 :
    coreValue 70 1 (tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)) =
      .success (J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))], ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩,
        tokenLook ⟨.closeBrace, [125], 71⟩ []) := by
  let at35 := tokenLook ⟨.str, (literal "\"pageSize\""), 35⟩ (repeatedBytes.drop 45)
  let at45 := tokenLook ⟨.colon, [58], 45⟩ (repeatedBytes.drop 46)
  let at46 := tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (repeatedBytes.drop 50)
  let at50 := tokenLook ⟨.comma, [44], 50⟩ (repeatedBytes.drop 51)
  let at51 := tokenLook ⟨.str, (literal "\"nextPageToken\""), 51⟩ (repeatedBytes.drop 66)
  let at66 := tokenLook ⟨.colon, [58], 66⟩ (repeatedBytes.drop 67)
  let at67 := tokenLook ⟨.str, (literal "\"P\""), 67⟩ (repeatedBytes.drop 70)
  let at70 := tokenLook ⟨.closeBrace, [125], 70⟩ (repeatedBytes.drop 71)
  let at71 := tokenLook ⟨.closeBrace, [125], 71⟩ []
  have members51 := coreLastMember 67 2 [(literal "pageSize", J.integer 1000)] true
    at51 at66 at67 at70 (literal "nextPageToken") (J.str (literal "P")) ⟨2, 2, []⟩
    rfl (nextLiteralKey "nextPageToken" wrJNameNextPageToken 51 (repeatedBytes.drop 67)).2.2 wrJRepeatedStep66 rfl wrJRepeatedStep67 wrJRepeatedAtom67.2 rfl (by decide)
  have members35 := coreMoreMembers 68 2 [] [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))] false false
    at35 at45 at46 at50 at51 at70 (literal "pageSize") (J.integer 1000)
    ⟨2, 2, []⟩ 2 [namedEvent 2 "nextPageToken" 2]
    rfl (nextLiteralKey "pageSize" wrJNamePageSize 35 (repeatedBytes.drop 46)).2.2 wrJRepeatedStep45 rfl wrJRepeatedStep46 wrJRepeatedAtom46.2
    rfl (by decide) wrJRepeatedStep51 members51
  exact coreObject 69 1 34 (repeatedBytes.drop 35) at35 at70 at71
    [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))] 2 [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    (by decide) wrJRepeatedStep35 members35 rfl wrJRepeatedStep71

private theorem wrJRepeatedWire0 :
    wireValue 73 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1)) =
      .success (⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨72, []⟩) := by
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (repeatedBytes.drop 8)
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (repeatedBytes.drop 9)
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)
  let at26 := tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)
  let at27 := tokenLook ⟨.str, (literal "\"page\""), 27⟩ (repeatedBytes.drop 33)
  let at33 := tokenLook ⟨.colon, [58], 33⟩ (repeatedBytes.drop 34)
  let at34 := tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)
  let at71 := tokenLook ⟨.closeBrace, [125], 71⟩ []
  have key27 : wireKey at27 [literal "scope"] = .success (literal "page") := by
    exact wrJLiteralWireKey "page" wrJNamePage 27 (repeatedBytes.drop 34) [literal "scope"]
      (by decide) (by decide)
  have members27 := wireLastMember 70 1 3 [literal "scope"]
    at27 at33 at34 at71 (literal "page") ⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨71, (repeatedBytes.drop 71)⟩
    key27 wrJRepeatedStep33 rfl wrJRepeatedStep34 wrJRepeatedWire34 wrJRepeatedStep71 rfl
  have key1 : wireKey at1 [] = .success (literal "scope") := by
    exact wrJLiteralWireKey "scope" wrJNameScope 1 (repeatedBytes.drop 9) []
      (by decide) (by decide)
  have members1 := wireMoreMembers 71 1 1 []
    at1 at8 at9 at26 at27 (literal "scope") ⟨3, 2, [namedEvent 2 "projectId" 1]⟩
    ⟨6, 2, [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨26, (repeatedBytes.drop 26)⟩ ⟨72, []⟩
    key1 wrJRepeatedStep8 rfl wrJRepeatedStep9 wrJRepeatedWire9
    wrJRepeatedStep26 rfl wrJRepeatedStep27 members27
  exact wireNonemptyObject 72 0 0 0 (repeatedBytes.drop 1) at1
    ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨72, []⟩ (by decide) (by decide) wrJRepeatedStep1
    (show K.str ≠ K.closeBrace by decide) members1

private theorem wrJRepeatedCore0 :
    coreValue 73 0 (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1)) =
      .success (J.obj [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩,
        tokenLook ⟨.eof, [], 72⟩ [] (some .eof)) := by
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (repeatedBytes.drop 8)
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (repeatedBytes.drop 9)
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (repeatedBytes.drop 10)
  let at26 := tokenLook ⟨.comma, [44], 26⟩ (repeatedBytes.drop 27)
  let at27 := tokenLook ⟨.str, (literal "\"page\""), 27⟩ (repeatedBytes.drop 33)
  let at33 := tokenLook ⟨.colon, [58], 33⟩ (repeatedBytes.drop 34)
  let at34 := tokenLook ⟨.openBrace, [123], 34⟩ (repeatedBytes.drop 35)
  let at71 := tokenLook ⟨.closeBrace, [125], 71⟩ []
  let at72 := tokenLook ⟨.eof, [], 72⟩ [] (some .eof)
  have members27 := coreLastMember 70 1 [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))])] true
    at27 at33 at34 at71 (literal "page") (J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))]) ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    rfl (nextLiteralKey "page" wrJNamePage 27 (repeatedBytes.drop 34)).2.2 wrJRepeatedStep33 rfl wrJRepeatedStep34 wrJRepeatedCore34 rfl (by decide)
  have members1 := coreMoreMembers 71 1 [] [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])] false false
    at1 at8 at9 at26 at27 at71 (literal "scope") (J.obj [(literal "projectId", J.str (literal "P"))])
    ⟨1, 2, [namedEvent 2 "projectId" 1]⟩ 2 [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    rfl (nextLiteralKey "scope" wrJNameScope 1 (repeatedBytes.drop 9)).2.2 wrJRepeatedStep8 rfl wrJRepeatedStep9 wrJRepeatedCore9
    rfl (by decide) wrJRepeatedStep27 members27
  exact coreObject 72 0 0 (repeatedBytes.drop 1) at1 at71 at72
    [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])] 2 [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    (by decide) wrJRepeatedStep1 members1 rfl wrJRepeatedStep72

private theorem wrJRepeatedHead :
    repeatedBytes.head? = some 123 := rfl

private theorem wrJRepeatedLength :
    repeatedBytes.length = 72 := rfl

private theorem wrJRepeatedCanonical :
    CanonicalUtf8 repeatedBytes := asciiCanonical repeatedBytes rfl

private theorem wrJRepeatedBound :
    repeatedBytes.length ≤ 65536 := by
  rw [wrJRepeatedLength] <;> decide

private theorem repeatedPasses :
    let b := repeatedBytes
    let walk := ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    let finish : Tok := ⟨.eof, [], 72⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (repeatedObject, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (repeatedObject) := by
  exact parseFinishFromWalks repeatedBytes 65536 (tokenLook ⟨.openBrace, [123], 0⟩ (repeatedBytes.drop 1))
    ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1, namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    [(literal "scope", J.obj [(literal "projectId", J.str (literal "P"))]), (literal "page", J.obj [(literal "pageSize", J.integer 1000), (literal "nextPageToken", J.str (literal "P"))])]
    wrJRepeatedHead wrJRepeatedCanonical wrJRepeatedBound wrJRepeatedStep0
    wrJRepeatedWire0 wrJRepeatedCore0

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
    repeatedBytes.drop 25 = (literal "},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}") := rfl

private theorem wrJRepeatedStopTail50 :
    repeatedBytes.drop 50 = (literal ",\"nextPageToken\":\"P\"}}") := rfl

private theorem wrJRepeatedStopTail51 :
    repeatedBytes.drop 51 = (literal "\"nextPageToken\":\"P\"}}") := rfl

private theorem wrJRepeatedStopTail70 :
    repeatedBytes.drop 70 = [125, 125] := rfl

private theorem wrJRepeatedStopTail71 :
    repeatedBytes.drop 71 = [125] := rfl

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

private theorem wrJSizeTail45 :
    (fixtureBytes .tasksSize).drop 45 = [49, 125, 125] := rfl

private theorem wrJSizeTail46 :
    (fixtureBytes .tasksSize).drop 46 = [125, 125] := rfl

private theorem wrJSizeTail47 :
    (fixtureBytes .tasksSize).drop 47 = [125] := rfl

private theorem sizeOnlyTokenStops :
    let b := fixtureBytes .tasksSize
    next ⟨45, b.drop 45⟩ = .success (tokenLook ⟨.integer, [49], 45⟩ [125, 125]) ∧
    next ⟨46, b.drop 46⟩ = .success (tokenLook ⟨.closeBrace, [125], 46⟩ [125]) ∧
    next ⟨47, b.drop 47⟩ = .success (tokenLook ⟨.closeBrace, [125], 47⟩ []) := by
  exact ⟨wrJReadAt 45 _ _ _ wrJSizeTail45
      (nextPageDecimal 1 (by decide) (by decide) 45 [125, 125] (wrJPageCloseEnd [125])).1,
    wrJReadAt 46 _ _ _ wrJSizeTail46 (nextBracesAndSeparators 46 [125]).2.1,
    wrJReadAt 47 _ _ _ wrJSizeTail47 (nextBracesAndSeparators 47 []).2.1⟩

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

private theorem wrJEscapedDuplicateWireWalk :
    wireValue (escapedDuplicateBytes.length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (escapedDuplicateBytes.drop 1)) = .refuse .duplicate 10 := rfl

private theorem wrJEscapedDuplicateWire :
    preflight 65536 escapedDuplicateBytes = .refuse .duplicate 10 :=
  wrJWireRefusal escapedDuplicateBytes _ .duplicate 10 65536 rfl (by decide) rfl rfl
    wrJEscapedDuplicateStart wrJEscapedDuplicateWireWalk

private theorem wrJEscapedDuplicateCoreWalk :
    coreValue (escapedDuplicateBytes.length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (escapedDuplicateBytes.drop 1)) = .refuse .duplicate 23 := rfl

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

private theorem wrJNonAsciiDuplicateWireWalk :
    wireValue (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1)) = .refuse .duplicate 10 := rfl

private theorem wrJNonAsciiDuplicateWire :
    preflight 65536 ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}") = .refuse .duplicate 10 :=
  wrJWireRefusal ([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}") _ .duplicate 10 65536 rfl (by decide) rfl rfl
    wrJNonAsciiDuplicateStart wrJNonAsciiDuplicateWireWalk

private theorem wrJNonAsciiDuplicateCoreWalk :
    coreValue (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ (([123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}").drop 1)) = .refuse .duplicate 22 := rfl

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

private theorem wrJTrailingCommaWireWalk :
    wireValue ((literal "{\"id\":\"A\",}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",}").drop 1)) = .refuse .key 10 := rfl

private theorem wrJTrailingCommaWire :
    preflight 65536 (literal "{\"id\":\"A\",}") = .refuse .key 10 :=
  wrJWireRefusal (literal "{\"id\":\"A\",}") _ .key 10 65536 rfl (by decide) rfl rfl
    wrJTrailingCommaStart wrJTrailingCommaWireWalk

private theorem wrJTrailingCommaCoreWalk :
    coreValue ((literal "{\"id\":\"A\",}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\",}").drop 1)) = .refuse .close 10 := rfl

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

private theorem wrJMissingColonWireWalk :
    wireValue ((literal "{\"id\",\"A\"}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\",\"A\"}").drop 1)) = .refuse .colon 5 := rfl

private theorem wrJMissingColonWire :
    preflight 65536 (literal "{\"id\",\"A\"}") = .refuse .colon 5 :=
  wrJWireRefusal (literal "{\"id\",\"A\"}") _ .colon 5 65536 rfl (by decide) rfl rfl
    wrJMissingColonStart wrJMissingColonWireWalk

private theorem wrJMissingColonCoreWalk :
    coreValue ((literal "{\"id\",\"A\"}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\",\"A\"}").drop 1)) = .refuse .colon 5 := rfl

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

private theorem wrJMissingCommaWireWalk :
    wireValue ((literal "{\"id\":\"A\"\"k\":\"B\"}").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1)) = .refuse .separator 9 := rfl

private theorem wrJMissingCommaWire :
    preflight 65536 (literal "{\"id\":\"A\"\"k\":\"B\"}") = .refuse .separator 9 :=
  wrJWireRefusal (literal "{\"id\":\"A\"\"k\":\"B\"}") _ .separator 9 65536 rfl (by decide) rfl rfl
    wrJMissingCommaStart wrJMissingCommaWireWalk

private theorem wrJMissingCommaCoreWalk :
    coreValue ((literal "{\"id\":\"A\"\"k\":\"B\"}").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"\"k\":\"B\"}").drop 1)) = .refuse .close 9 := rfl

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

private theorem wrJMissingCloseWireWalk :
    wireValue ((literal "{\"id\":\"A\"").length + 1) 0 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"").drop 1)) = .refuse .separator 9 := rfl

private theorem wrJMissingCloseWire :
    preflight 65536 (literal "{\"id\":\"A\"") = .refuse .separator 9 :=
  wrJWireRefusal (literal "{\"id\":\"A\"") _ .separator 9 65536 rfl (by decide) rfl rfl
    wrJMissingCloseStart wrJMissingCloseWireWalk

private theorem wrJMissingCloseCoreWalk :
    coreValue ((literal "{\"id\":\"A\"").length + 1) 0 (tokenLook ⟨.openBrace, [123], 0⟩ ((literal "{\"id\":\"A\"").drop 1)) = .refuse .close 9 := rfl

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
    let good := 34 :: (List.replicate 510 65 ++ [34])
    let tooWide := 34 :: (List.replicate 511 65 ++ [34])
    wireKey (tokenLook ⟨.str, good, 0⟩ [58]) [] = .success (List.replicate 510 65) ∧
    wireKey (tokenLook ⟨.str, tooWide, 0⟩ [58]) [] = .refuse .keyWidth 0 := by
  have well (n : Nat) : wireString (34 :: (List.replicate n 65 ++ [34])) = true := by
    unfold wireString
    rw [tokenInteriorExact]
    exact wireInterior (repeatedAsciiInterior n) _ (Nat.le_refl _)
  refine ⟨wireKeyAccepted 0 _ _ [58] [] (well 510) (by simp) (by decide)
    (coreReadInterior (repeatedAsciiInterior 510))
    (quotedInteriorCanonical (repeatedAsciiInterior 510)) (by simp), ?_⟩
  have wide : 512 < (34 :: (List.replicate 511 65 ++ [34]) : Bytes).length := by simp
  exact wrJOverKeyWidth _ (well 511) wide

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
