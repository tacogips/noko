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

private theorem wrJPageCloseEnd (tail : Bytes) : PageNumberEnd (125 :: tail) :=
  Or.inr ⟨125, tail, Or.inr rfl, rfl⟩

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
    (wrJPageCloseEnd wrFS47)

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

private theorem wrJSizeTail45 :
    (fixtureBytes .tasksSize).drop 45 = [49, 125, 125] :=
  wrFSizeSuffix45

private theorem wrJSizeTail46 :
    (fixtureBytes .tasksSize).drop 46 = [125, 125] :=
  wrFSizeSuffix46

private theorem wrJSizeTail47 :
    (fixtureBytes .tasksSize).drop 47 = [125] :=
  wrFSizeSuffix47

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

private theorem wrFrontDropJoin {b raw tail : Bytes} {a s : Nat}
    (before : b.drop a = raw ++ tail) (following : b.drop s = tail) :
    b.drop a = raw ++ b.drop s :=
  before.trans (congrArg (fun suffix : Bytes => raw ++ suffix) following.symm)

private theorem wrFrontReadAfter {tok : Tok} {z : Bytes} {err : Option TokenError}
    {s : Nat} {look : Look} (stopAt : tok.stop = s)
    (stepped : next (C.mk s z) = .success look) :
    next (tokenLook tok z err).after = .success look := by
  change next (C.mk tok.stop z) = .success look
  exact (congrArg (fun a : Nat => next (C.mk a z)) stopAt).trans stepped

private theorem wrFrontFinishAtLength (b : Bytes) (m limit : Nat) (l : Look)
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

section

private theorem wrFBothSuffix0 :
    List.drop 0 (fixtureBytes Fixture.tasksBoth) =
      (([123] : Bytes) ++
      (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"projectId\"" ++
      (([58] : Bytes) ++ (literal "\"P\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++
      (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
      (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))))))))))))))))))))) := by
  let flatScope (tail : Bytes) : Bytes :=
    [123, 34, 115, 99, 111, 112, 101, 34, 58, 123, 34, 112, 114, 111,
      106, 101, 99, 116, 73, 100, 34, 58, 34, 80, 34, 125, 44] ++ tail
  let flatPage (tail : Bytes) : Bytes :=
    [34, 112, 97, 103, 101, 34, 58, 123, 34, 112, 97, 103, 101, 83,
      105, 122, 101, 34, 58, 49, 48, 48, 48, 44] ++ tail
  let flatCursor (tail : Bytes) : Bytes :=
    [34, 110, 101, 120, 116, 80, 97, 103, 101, 84, 111, 107, 101, 110,
      34, 58, 34, 110, 101, 120, 116, 43, 63, 32, 120, 34, 125, 125] ++ tail
  let scope (tail : Bytes) : Bytes :=
    [123] ++ (literal "\"scope\"" ++ ([58] ++ ([123] ++ (literal "\"projectId\"" ++
      ([58] ++ (literal "\"P\"" ++ ([125] ++ ([44] ++ tail))))))))
  let page (tail : Bytes) : Bytes :=
    literal "\"page\"" ++ ([58] ++ ([123] ++ (literal "\"pageSize\"" ++
      ([58] ++ ([49, 48, 48, 48] ++ ([44] ++ tail))))))
  let cursor (tail : Bytes) : Bytes :=
    literal "\"nextPageToken\"" ++ ([58] ++ (literal "\"next+? x\"" ++
      ([125] ++ ([125] ++ tail))))
  have source : List.drop 0 (fixtureBytes Fixture.tasksBoth) =
      flatScope (flatPage (flatCursor [])) := rfl
  have scopeBytes (tail : Bytes) : flatScope tail = scope tail := rfl
  have pageBytes (tail : Bytes) : flatPage tail = page tail := rfl
  have cursorBytes (tail : Bytes) : flatCursor tail = cursor tail := rfl
  have expanded : flatScope (flatPage (flatCursor [])) = scope (page (cursor [])) :=
    (scopeBytes (flatPage (flatCursor []))).trans
      (congrArg scope ((pageBytes (flatCursor [])).trans (congrArg page (cursorBytes []))))
  exact Eq.trans source expanded

private theorem wrFBothSuffix1 :
    List.drop 1 (fixtureBytes Fixture.tasksBoth) =
      (literal "\"scope\"" ++
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"projectId\"" ++ (([58] : Bytes) ++ (literal "\"P\"" ++
      (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++
      (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes))))))))))))))))))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFBothSuffix0 rfl

private theorem wrFBothSuffix8 :
    List.drop 8 (fixtureBytes Fixture.tasksBoth) =
      (([58] : Bytes) ++
      (([123] : Bytes) ++ (literal "\"projectId\"" ++ (([58] : Bytes) ++ (literal "\"P\"" ++
      (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++
      (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes)))))))))))))))))))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFBothSuffix1 rfl

private theorem wrFBothSuffix9 :
    List.drop 9 (fixtureBytes Fixture.tasksBoth) =
      (([123] : Bytes) ++
      (literal "\"projectId\"" ++ (([58] : Bytes) ++ (literal "\"P\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++
      (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++
      (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++
      (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes))))))))))))))))))) :=
  wrFDropChunk (a := 8) (raw := [58]) wrFBothSuffix8 rfl

private theorem wrFBothSuffix10 :
    List.drop 10 (fixtureBytes Fixture.tasksBoth) =
      (literal "\"projectId\"" ++
      (([58] : Bytes) ++ (literal "\"P\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++
      (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
      (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))))))))) :=
  wrFDropChunk (a := 9) (raw := [123]) wrFBothSuffix9 rfl

private theorem wrFBothSuffix21 :
    List.drop 21 (fixtureBytes Fixture.tasksBoth) =
      (([58] : Bytes) ++
      (literal "\"P\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++
      (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++
      (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))))))))))))) :=
  wrFDropChunk (a := 10) (raw := (literal "\"projectId\"")) wrFBothSuffix10 rfl

private theorem wrFBothSuffix22 :
    List.drop 22 (fixtureBytes Fixture.tasksBoth) =
      (literal "\"P\"" ++
      (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++
      (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes)))))))))))))))) :=
  wrFDropChunk (a := 21) (raw := [58]) wrFBothSuffix21 rfl

private theorem wrFBothSuffix25 :
    List.drop 25 (fixtureBytes Fixture.tasksBoth) =
      (([125] : Bytes) ++
      (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++
      (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes))))))))))))))) :=
  wrFDropChunk (a := 22) (raw := (literal "\"P\"")) wrFBothSuffix22 rfl

private theorem wrFBothSuffix26 :
    List.drop 26 (fixtureBytes Fixture.tasksBoth) =
      (([44] : Bytes) ++
      (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++
      (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++
      (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))))))))))))) :=
  wrFDropChunk (a := 25) (raw := [125]) wrFBothSuffix25 rfl

private theorem wrFBothSuffix27 :
    List.drop 27 (fixtureBytes Fixture.tasksBoth) =
      (literal "\"page\"" ++
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++
      (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
      (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))))))))) :=
  wrFDropChunk (a := 26) (raw := [44]) wrFBothSuffix26 rfl

private theorem wrFBothSuffix33 :
    List.drop 33 (fixtureBytes Fixture.tasksBoth) =
      (([58] : Bytes) ++
      (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++
      (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))) :=
  wrFDropChunk (a := 27) (raw := (literal "\"page\"")) wrFBothSuffix27 rfl

private theorem wrFBothSuffix34 :
    List.drop 34 (fixtureBytes Fixture.tasksBoth) =
      (([123] : Bytes) ++
      (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++
      (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes))))))))))) :=
  wrFDropChunk (a := 33) (raw := [58]) wrFBothSuffix33 rfl

private theorem wrFBothSuffix35 :
    List.drop 35 (fixtureBytes Fixture.tasksBoth) =
      (literal "\"pageSize\"" ++
      (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++
      (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))))))))) :=
  wrFDropChunk (a := 34) (raw := [123]) wrFBothSuffix34 rfl

private theorem wrFBothSuffix45 :
    List.drop 45 (fixtureBytes Fixture.tasksBoth) =
      (([58] : Bytes) ++
      (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
      (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))))) :=
  wrFDropChunk (a := 35) (raw := (literal "\"pageSize\"")) wrFBothSuffix35 rfl

private theorem wrFBothSuffix46 :
    List.drop 46 (fixtureBytes Fixture.tasksBoth) =
      (([49, 48, 48, 48] : Bytes) ++
      (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))) :=
  wrFDropChunk (a := 45) (raw := [58]) wrFBothSuffix45 rfl

private theorem wrFBothSuffix50 :
    List.drop 50 (fixtureBytes Fixture.tasksBoth) =
      (([44] : Bytes) ++
      (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes))))))) :=
  wrFDropChunk (a := 46) (raw := [49, 48, 48, 48]) wrFBothSuffix46 rfl

private theorem wrFBothSuffix51 :
    List.drop 51 (fixtureBytes Fixture.tasksBoth) =
      (literal "\"nextPageToken\"" ++
      (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))))) :=
  wrFDropChunk (a := 50) (raw := [44]) wrFBothSuffix50 rfl

private theorem wrFBothSuffix66 :
    List.drop 66 (fixtureBytes Fixture.tasksBoth) =
      (([58] : Bytes) ++
      (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))) :=
  wrFDropChunk (a := 51) (raw := (literal "\"nextPageToken\"")) wrFBothSuffix51 rfl

private theorem wrFBothSuffix67 :
    List.drop 67 (fixtureBytes Fixture.tasksBoth) =
      (literal "\"next+? x\"" ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 66) (raw := [58]) wrFBothSuffix66 rfl

private theorem wrFBothSuffix77 :
    List.drop 77 (fixtureBytes Fixture.tasksBoth) =
      (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 67) (raw := (literal "\"next+? x\"")) wrFBothSuffix67 rfl

private theorem wrFBothSuffix78 :
    List.drop 78 (fixtureBytes Fixture.tasksBoth) =
      (([125] : Bytes) ++
      ([] : Bytes)) :=
  wrFDropChunk (a := 77) (raw := [125]) wrFBothSuffix77 rfl

private theorem wrFBothSuffix79 :
    List.drop 79 (fixtureBytes Fixture.tasksBoth) =
      ([] : Bytes) :=
  wrFDropChunk (a := 78) (raw := [125]) wrFBothSuffix78 rfl

-- Match the punctuation and key reads against cursor drops throughout the walks.
private theorem wrFrontBothKeyStep {b raw : Bytes} {a colon first : Nat}
    (name : String) (mem : name ∈ literalKeyNames)
    (rawMatches : raw = keyToken name)
    (before : b.drop a = raw ++ b.drop colon)
    (colonTail : b.drop colon = 58 :: b.drop first) :
    next ⟨a, b.drop a⟩ = .success (tokenLook ⟨.str, raw, a⟩ (b.drop colon)) := by
  cases rawMatches
  have suffix : b.drop a = keyToken name ++ (58 :: b.drop first) :=
    before.trans (congrArg (fun z : Bytes => keyToken name ++ z) colonTail)
  exact wrFStep suffix colonTail (nextLiteralKey name mem a (b.drop first)).1

private theorem wrFrontBothWireKey {raw suffix z : Bytes} {a : Nat}
    (name : String) (mem : name ∈ literalKeyNames) (keys : List Bytes)
    (rawMatches : raw = keyToken name) (colonTail : suffix = 58 :: z)
    (room : keys.length ≠ 128) (fresh : literal name ∉ keys) :
    wireKey (tokenLook ⟨.str, raw, a⟩ suffix) keys = .success (literal name) := by
  cases rawMatches
  cases colonTail
  exact wrFKeyAccepted name mem a z keys room fresh

private theorem wrFrontBothKeyRaw1 : literal "\"scope\"" = keyToken "scope" := rfl

private theorem wrFrontBothColonTail8 :
    List.drop 8 (fixtureBytes Fixture.tasksBoth) = 58 :: (List.drop 9 (fixtureBytes Fixture.tasksBoth)) :=
  wrFrontDropJoin (raw := [58]) wrFBothSuffix8 wrFBothSuffix9

private theorem wrFrontBothKeyRaw10 : literal "\"projectId\"" = keyToken "projectId" := rfl

private theorem wrFrontBothColonTail21 :
    List.drop 21 (fixtureBytes Fixture.tasksBoth) = 58 :: (List.drop 22 (fixtureBytes Fixture.tasksBoth)) :=
  wrFrontDropJoin (raw := [58]) wrFBothSuffix21 wrFBothSuffix22

private theorem wrFrontBothKeyRaw27 : literal "\"page\"" = keyToken "page" := rfl

private theorem wrFrontBothColonTail33 :
    List.drop 33 (fixtureBytes Fixture.tasksBoth) = 58 :: (List.drop 34 (fixtureBytes Fixture.tasksBoth)) :=
  wrFrontDropJoin (raw := [58]) wrFBothSuffix33 wrFBothSuffix34

private theorem wrFrontBothKeyRaw35 : literal "\"pageSize\"" = keyToken "pageSize" := rfl

private theorem wrFrontBothColonTail45 :
    List.drop 45 (fixtureBytes Fixture.tasksBoth) = 58 :: (List.drop 46 (fixtureBytes Fixture.tasksBoth)) :=
  wrFrontDropJoin (raw := [58]) wrFBothSuffix45 wrFBothSuffix46

private theorem wrFrontBothKeyRaw51 : literal "\"nextPageToken\"" = keyToken "nextPageToken" := rfl

private theorem wrFrontBothColonTail66 :
    List.drop 66 (fixtureBytes Fixture.tasksBoth) = 58 :: (List.drop 67 (fixtureBytes Fixture.tasksBoth)) :=
  wrFrontDropJoin (raw := [58]) wrFBothSuffix66 wrFBothSuffix67

private theorem wrFBoth0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFBothSuffix0 wrFBothSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.tasksBoth))).1

private theorem wrFBoth1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 (fixtureBytes Fixture.tasksBoth))) :=
  wrFrontBothKeyStep "scope" wrFKeyScope wrFrontBothKeyRaw1
    (wrFrontDropJoin wrFBothSuffix1 wrFBothSuffix8) wrFrontBothColonTail8

private theorem wrFBoth8 :
    next ⟨8, List.drop 8 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep wrFrontBothColonTail8 rfl
    (nextBracesAndSeparators 8 (List.drop 9 (fixtureBytes Fixture.tasksBoth))).2.2.1

private theorem wrFBoth9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFBothSuffix9 wrFBothSuffix10) rfl
    (nextBracesAndSeparators 9 (List.drop 10 (fixtureBytes Fixture.tasksBoth))).1

private theorem wrFBoth10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"projectId\"") 10) (List.drop 21 (fixtureBytes Fixture.tasksBoth))) :=
  wrFrontBothKeyStep "projectId" wrFKeyProjectId wrFrontBothKeyRaw10
    (wrFrontDropJoin wrFBothSuffix10 wrFBothSuffix21) wrFrontBothColonTail21

private theorem wrFBoth21 :
    next ⟨21, List.drop 21 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 21) (List.drop 22 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep wrFrontBothColonTail21 rfl
    (nextBracesAndSeparators 21 (List.drop 22 (fixtureBytes Fixture.tasksBoth))).2.2.1

private theorem wrFBothScan22 :
    scanQ (literal "\"P\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++
      (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++
      (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++
      (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))))))))))))))) = some ((literal "\"P\""), (([125] : Bytes) ++ (([44] : Bytes) ++
      (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++
      (([58] : Bytes) ++ (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++
      (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))))))))))))))) := rfl

private theorem wrFBoth22 :
    next ⟨22, List.drop 22 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"P\"") 22) (List.drop 25 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep wrFBothSuffix22 wrFBothSuffix25
    (wrFQuotedStep 22 ((literal "\"P\"").drop 1) _ wrFBothScan22)

private theorem wrFBoth25 :
    next ⟨25, List.drop 25 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep (wrFrontDropJoin (raw := [125]) wrFBothSuffix25 wrFBothSuffix26) rfl
    (nextBracesAndSeparators 25 (List.drop 26 (fixtureBytes Fixture.tasksBoth))).2.1

private theorem wrFBoth26 :
    next ⟨26, List.drop 26 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.comma [44] 26) (List.drop 27 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep (wrFrontDropJoin (raw := [44]) wrFBothSuffix26 wrFBothSuffix27) rfl
    (nextBracesAndSeparators 26 (List.drop 27 (fixtureBytes Fixture.tasksBoth))).2.2.2

private theorem wrFBoth27 :
    next ⟨27, List.drop 27 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"page\"") 27) (List.drop 33 (fixtureBytes Fixture.tasksBoth))) :=
  wrFrontBothKeyStep "page" wrFKeyPage wrFrontBothKeyRaw27
    (wrFrontDropJoin wrFBothSuffix27 wrFBothSuffix33) wrFrontBothColonTail33

private theorem wrFBoth33 :
    next ⟨33, List.drop 33 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 33) (List.drop 34 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep wrFrontBothColonTail33 rfl
    (nextBracesAndSeparators 33 (List.drop 34 (fixtureBytes Fixture.tasksBoth))).2.2.1

private theorem wrFBoth34 :
    next ⟨34, List.drop 34 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 34) (List.drop 35 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFBothSuffix34 wrFBothSuffix35) rfl
    (nextBracesAndSeparators 34 (List.drop 35 (fixtureBytes Fixture.tasksBoth))).1

private theorem wrFBoth35 :
    next ⟨35, List.drop 35 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"pageSize\"") 35) (List.drop 45 (fixtureBytes Fixture.tasksBoth))) :=
  wrFrontBothKeyStep "pageSize" wrFKeyPageSize wrFrontBothKeyRaw35
    (wrFrontDropJoin wrFBothSuffix35 wrFBothSuffix45) wrFrontBothColonTail45

private theorem wrFBoth45 :
    next ⟨45, List.drop 45 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 45) (List.drop 46 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep wrFrontBothColonTail45 rfl
    (nextBracesAndSeparators 45 (List.drop 46 (fixtureBytes Fixture.tasksBoth))).2.2.1

private theorem wrFBothDecimal46 :
    next ⟨46, (([49, 48, 48, 48] : Bytes) ++ (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++
      (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes))))))))⟩ = .success (tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (([44] : Bytes) ++
      (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes)))))))) ∧
    wireInteger [49, 48, 48, 48] = true ∧ coreInt [49, 48, 48, 48] = some (.integer 1000) :=
  nextPageDecimal 1000 (by decide) (by decide) 46 (([44] : Bytes) ++ (literal "\"nextPageToken\"" ++
      (([58] : Bytes) ++ (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))))))
    (Or.inr ⟨44, (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"next+? x\"" ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))), Or.inl rfl, rfl⟩)

private theorem wrFBoth46 :
    next ⟨46, List.drop 46 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.integer [49, 48, 48, 48] 46) (List.drop 50 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep wrFBothSuffix46 wrFBothSuffix50 wrFBothDecimal46.1

private theorem wrFBoth50 :
    next ⟨50, List.drop 50 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.comma [44] 50) (List.drop 51 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep (wrFrontDropJoin (raw := [44]) wrFBothSuffix50 wrFBothSuffix51) rfl
    (nextBracesAndSeparators 50 (List.drop 51 (fixtureBytes Fixture.tasksBoth))).2.2.2

private theorem wrFBoth51 :
    next ⟨51, List.drop 51 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 51) (List.drop 66 (fixtureBytes Fixture.tasksBoth))) :=
  wrFrontBothKeyStep "nextPageToken" wrFKeyNextPageToken wrFrontBothKeyRaw51
    (wrFrontDropJoin wrFBothSuffix51 wrFBothSuffix66) wrFrontBothColonTail66

private theorem wrFBoth66 :
    next ⟨66, List.drop 66 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 66) (List.drop 67 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep wrFrontBothColonTail66 rfl
    (nextBracesAndSeparators 66 (List.drop 67 (fixtureBytes Fixture.tasksBoth))).2.2.1

private theorem wrFBothScan67 :
    scanQ (literal "\"next+? x\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))) = some ((literal "\"next+? x\""), (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes)))) := rfl

private theorem wrFBoth67 :
    next ⟨67, List.drop 67 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"next+? x\"") 67) (List.drop 77 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep wrFBothSuffix67 wrFBothSuffix77
    (wrFQuotedStep 67 ((literal "\"next+? x\"").drop 1) _ wrFBothScan67)

private theorem wrFBoth77 :
    next ⟨77, List.drop 77 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 77) (List.drop 78 (fixtureBytes Fixture.tasksBoth))) :=
  wrFStep (wrFrontDropJoin (raw := [125]) wrFBothSuffix77 wrFBothSuffix78) rfl
    (nextBracesAndSeparators 77 (List.drop 78 (fixtureBytes Fixture.tasksBoth))).2.1

private theorem wrFBoth78 :
    next ⟨78, List.drop 78 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 78) []) :=
  wrFStep wrFBothSuffix78 rfl (nextBracesAndSeparators 78 []).2.1

private theorem wrFBoth79 :
    next ⟨79, List.drop 79 (fixtureBytes Fixture.tasksBoth)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 79) [] (some TokenError.eof)) :=
  wrFStep wrFBothSuffix79 rfl (nextEnd 79 []).1

-- The join lemmas consume only the displayed successors of q.
private theorem wrFrontBothAtom22 (q : Nat) :
    wireValue (q + 1) 2 2
      (tokenLook (Tok.mk K.str (literal "\"P\"") 22) (List.drop 25 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨3, 2, []⟩, ⟨25, List.drop 25 (fixtureBytes Fixture.tasksBoth)⟩) ∧
    coreValue (q + 1) 2
      (tokenLook (Tok.mk K.str (literal "\"P\"") 22) (List.drop 25 (fixtureBytes Fixture.tasksBoth))) = .success
      (.str (literal "P"), ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26 (fixtureBytes Fixture.tasksBoth)))) :=
  stringPasses q 2 2 22 (literal "\"P\"") (literal "P") (List.drop 25 (fixtureBytes Fixture.tasksBoth))
    (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26 (fixtureBytes Fixture.tasksBoth)))
    (by decide) wrFStringPWire wrFStringPCore wrFBoth25

private theorem wrFBothAtom22 :
    wireValue 76 2 2
      (tokenLook (Tok.mk K.str (literal "\"P\"") 22) (List.drop 25 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨3, 2, []⟩, ⟨25, List.drop 25 (fixtureBytes Fixture.tasksBoth)⟩) ∧
    coreValue 76 2
      (tokenLook (Tok.mk K.str (literal "\"P\"") 22) (List.drop 25 (fixtureBytes Fixture.tasksBoth))) = .success
      (.str (literal "P"), ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26 (fixtureBytes Fixture.tasksBoth)))) :=
  wrFrontBothAtom22 75

private theorem wrFrontBothWire9 (q : Nat) :
    wireValue (q + 3) 1 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨3, 2, [namedEvent 2 "projectId" 1]⟩, ⟨26, List.drop 26 (fixtureBytes Fixture.tasksBoth)⟩) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"projectId\"") 10)
    (List.drop 21 (fixtureBytes Fixture.tasksBoth))
  let at21 : Look := tokenLook (Tok.mk K.colon [58] 21) (List.drop 22 (fixtureBytes Fixture.tasksBoth))
  let at22 : Look := tokenLook (Tok.mk K.str (literal "\"P\"") 22)
    (List.drop 25 (fixtureBytes Fixture.tasksBoth))
  let at25 : Look := tokenLook (Tok.mk K.closeBrace [125] 25)
    (List.drop 26 (fixtureBytes Fixture.tasksBoth))
  have after10 : next at10.after = .success at21 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"projectId\""), 10⟩) (err := none) (s := 21) rfl wrFBoth21
  have after21 : next at21.after = .success at22 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 21⟩) (err := none) (s := 22) rfl wrFBoth22
  have key10 : wireKey at10 [] = .success (literal "projectId") :=
    wrFrontBothWireKey "projectId" wrFKeyProjectId []
      wrFrontBothKeyRaw10 wrFrontBothColonTail21 (by decide) (by decide)
  have members10 := wireLastMember (q + 1) 2 2 []
    at10 at21 at22 at25 (literal "projectId")
    ⟨3, 2, []⟩ ⟨25, List.drop 25 (fixtureBytes Fixture.tasksBoth)⟩
    key10 after10 rfl after21 (wrFrontBothAtom22 q).1 wrFBoth25 rfl
  exact wireNonemptyObject (q + 2) 1 1 9 (List.drop 10 (fixtureBytes Fixture.tasksBoth)) at10
    ⟨3, 2, [namedEvent 2 "projectId" 1]⟩ ⟨26, List.drop 26 (fixtureBytes Fixture.tasksBoth)⟩
    (by decide) (by decide) wrFBoth10 (by decide) members10

private theorem wrFBothWire9 :
    wireValue 78 1 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨3, 2, [namedEvent 2 "projectId" 1]⟩, ⟨26, List.drop 26 (fixtureBytes Fixture.tasksBoth)⟩) :=
  wrFrontBothWire9 75

private theorem wrFrontBothCore9 (q : Nat) :
    coreValue (q + 3) 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksBoth))) = .success
      (.obj [((literal "projectId"), .str (literal "P"))], ⟨1, 2, [namedEvent 2 "projectId" 1]⟩, (tokenLook (Tok.mk K.comma [44] 26) (List.drop 27 (fixtureBytes Fixture.tasksBoth)))) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"projectId\"") 10)
    (List.drop 21 (fixtureBytes Fixture.tasksBoth))
  let at21 : Look := tokenLook (Tok.mk K.colon [58] 21) (List.drop 22 (fixtureBytes Fixture.tasksBoth))
  let at22 : Look := tokenLook (Tok.mk K.str (literal "\"P\"") 22)
    (List.drop 25 (fixtureBytes Fixture.tasksBoth))
  let at25 : Look := tokenLook (Tok.mk K.closeBrace [125] 25)
    (List.drop 26 (fixtureBytes Fixture.tasksBoth))
  let at26 : Look := tokenLook (Tok.mk K.comma [44] 26) (List.drop 27 (fixtureBytes Fixture.tasksBoth))
  have after10 : next at10.after = .success at21 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"projectId\""), 10⟩) (err := none) (s := 21) rfl wrFBoth21
  have after21 : next at21.after = .success at22 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 21⟩) (err := none) (s := 22) rfl wrFBoth22
  have after25 : next at25.after = .success at26 :=
    wrFrontReadAfter (tok := ⟨.closeBrace, [125], 25⟩) (err := none) (s := 26) rfl wrFBoth26
  have key10 : coreRead at10.token.raw = some (literal "projectId") :=
    (congrArg coreRead wrFrontBothKeyRaw10).trans
      (nextLiteralKey "projectId" wrFKeyProjectId 10 (List.drop 22 (fixtureBytes Fixture.tasksBoth))).2.2
  have members10 := coreLastMember (q + 1) 2 [] false
    at10 at21 at22 at25 (literal "projectId") (.str (literal "P"))
    ⟨2, 2, []⟩
    rfl key10 after10 rfl after21 (wrFrontBothAtom22 q).2
    rfl (by decide)
  exact coreObject (q + 2) 1 9 (List.drop 10 (fixtureBytes Fixture.tasksBoth)) at10 at25 at26
    [((literal "projectId"), .str (literal "P"))] 2 [namedEvent 2 "projectId" 1]
    (by decide) wrFBoth10 members10 rfl after25

private theorem wrFBothCore9 :
    coreValue 78 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksBoth))) = .success
      (.obj [((literal "projectId"), .str (literal "P"))], ⟨1, 2, [namedEvent 2 "projectId" 1]⟩, (tokenLook (Tok.mk K.comma [44] 26) (List.drop 27 (fixtureBytes Fixture.tasksBoth)))) :=
  wrFrontBothCore9 75

private theorem wrFrontBothAtom46 (q : Nat) :
    wireValue (q + 1) 2 4
      (tokenLook (Tok.mk K.integer [49, 48, 48, 48] 46) (List.drop 50 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨5, 2, []⟩, ⟨50, List.drop 50 (fixtureBytes Fixture.tasksBoth)⟩) ∧
    coreValue (q + 1) 2
      (tokenLook (Tok.mk K.integer [49, 48, 48, 48] 46) (List.drop 50 (fixtureBytes Fixture.tasksBoth))) = .success
      (.integer 1000, ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.comma [44] 50) (List.drop 51 (fixtureBytes Fixture.tasksBoth)))) :=
  integerPasses q 2 4 46 [49, 48, 48, 48] (List.drop 50 (fixtureBytes Fixture.tasksBoth)) 1000
    (tokenLook (Tok.mk K.comma [44] 50) (List.drop 51 (fixtureBytes Fixture.tasksBoth)))
    (by decide) wrFBothDecimal46.2.1 wrFBothDecimal46.2.2 wrFBoth50

private theorem wrFBothAtom46 :
    wireValue 75 2 4
      (tokenLook (Tok.mk K.integer [49, 48, 48, 48] 46) (List.drop 50 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨5, 2, []⟩, ⟨50, List.drop 50 (fixtureBytes Fixture.tasksBoth)⟩) ∧
    coreValue 75 2
      (tokenLook (Tok.mk K.integer [49, 48, 48, 48] 46) (List.drop 50 (fixtureBytes Fixture.tasksBoth))) = .success
      (.integer 1000, ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.comma [44] 50) (List.drop 51 (fixtureBytes Fixture.tasksBoth)))) :=
  wrFrontBothAtom46 74

private theorem wrFrontBothAtom67 (q : Nat) :
    wireValue (q + 1) 2 5
      (tokenLook (Tok.mk K.str (literal "\"next+? x\"") 67) (List.drop 77 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨6, 2, []⟩, ⟨77, List.drop 77 (fixtureBytes Fixture.tasksBoth)⟩) ∧
    coreValue (q + 1) 2
      (tokenLook (Tok.mk K.str (literal "\"next+? x\"") 67) (List.drop 77 (fixtureBytes Fixture.tasksBoth))) = .success
      (.str (literal "next+? x"), ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 77) (List.drop 78 (fixtureBytes Fixture.tasksBoth)))) :=
  stringPasses q 2 5 67 (literal "\"next+? x\"") (literal "next+? x") (List.drop 77 (fixtureBytes Fixture.tasksBoth))
    (tokenLook (Tok.mk K.closeBrace [125] 77) (List.drop 78 (fixtureBytes Fixture.tasksBoth)))
    (by decide) wrFStringNextWire wrFStringNextCore wrFBoth77

private theorem wrFBothAtom67 :
    wireValue 74 2 5
      (tokenLook (Tok.mk K.str (literal "\"next+? x\"") 67) (List.drop 77 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨6, 2, []⟩, ⟨77, List.drop 77 (fixtureBytes Fixture.tasksBoth)⟩) ∧
    coreValue 74 2
      (tokenLook (Tok.mk K.str (literal "\"next+? x\"") 67) (List.drop 77 (fixtureBytes Fixture.tasksBoth))) = .success
      (.str (literal "next+? x"), ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 77) (List.drop 78 (fixtureBytes Fixture.tasksBoth)))) :=
  wrFrontBothAtom67 73

private theorem wrFrontBothWire34 (q : Nat) :
    wireValue (q + 4) 1 3
      (tokenLook (Tok.mk K.openBrace [123] 34) (List.drop 35 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨78, List.drop 78 (fixtureBytes Fixture.tasksBoth)⟩) := by
  let at35 : Look := tokenLook (Tok.mk K.str (literal "\"pageSize\"") 35)
    (List.drop 45 (fixtureBytes Fixture.tasksBoth))
  let at45 : Look := tokenLook (Tok.mk K.colon [58] 45) (List.drop 46 (fixtureBytes Fixture.tasksBoth))
  let at46 : Look := tokenLook (Tok.mk K.integer [49, 48, 48, 48] 46)
    (List.drop 50 (fixtureBytes Fixture.tasksBoth))
  let at50 : Look := tokenLook (Tok.mk K.comma [44] 50) (List.drop 51 (fixtureBytes Fixture.tasksBoth))
  let at51 : Look := tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 51)
    (List.drop 66 (fixtureBytes Fixture.tasksBoth))
  let at66 : Look := tokenLook (Tok.mk K.colon [58] 66) (List.drop 67 (fixtureBytes Fixture.tasksBoth))
  let at67 : Look := tokenLook (Tok.mk K.str (literal "\"next+? x\"") 67)
    (List.drop 77 (fixtureBytes Fixture.tasksBoth))
  let at77 : Look := tokenLook (Tok.mk K.closeBrace [125] 77)
    (List.drop 78 (fixtureBytes Fixture.tasksBoth))
  have after35 : next at35.after = .success at45 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"pageSize\""), 35⟩) (err := none) (s := 45) rfl wrFBoth45
  have after45 : next at45.after = .success at46 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 45⟩) (err := none) (s := 46) rfl wrFBoth46
  have after50 : next at50.after = .success at51 :=
    wrFrontReadAfter (tok := ⟨.comma, [44], 50⟩) (err := none) (s := 51) rfl wrFBoth51
  have after51 : next at51.after = .success at66 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"nextPageToken\""), 51⟩) (err := none) (s := 66) rfl wrFBoth66
  have after66 : next at66.after = .success at67 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 66⟩) (err := none) (s := 67) rfl wrFBoth67
  have key51 : wireKey at51 [(literal "pageSize")] = .success (literal "nextPageToken") :=
    wrFrontBothWireKey "nextPageToken" wrFKeyNextPageToken [(literal "pageSize")]
      wrFrontBothKeyRaw51 wrFrontBothColonTail66 (by decide) (by decide)
  have members51 := wireLastMember (q + 1) 2 5 [(literal "pageSize")]
    at51 at66 at67 at77 (literal "nextPageToken")
    ⟨6, 2, []⟩ ⟨77, List.drop 77 (fixtureBytes Fixture.tasksBoth)⟩
    key51 after51 rfl after66 (wrFrontBothAtom67 q).1 wrFBoth77 rfl
  have key35 : wireKey at35 [] = .success (literal "pageSize") :=
    wrFrontBothWireKey "pageSize" wrFKeyPageSize []
      wrFrontBothKeyRaw35 wrFrontBothColonTail45 (by decide) (by decide)
  have members35 := wireMoreMembers (q + 2) 2 4 []
    at35 at45 at46 at50 at51 (literal "pageSize")
    ⟨5, 2, []⟩ ⟨6, 2, [namedEvent 2 "nextPageToken" 2]⟩
    ⟨50, List.drop 50 (fixtureBytes Fixture.tasksBoth)⟩ ⟨78, List.drop 78 (fixtureBytes Fixture.tasksBoth)⟩
    key35 after35 rfl after45 (wrFrontBothAtom46 (q + 1)).1 wrFBoth50 rfl
    after50 members51
  exact wireNonemptyObject (q + 3) 1 3 34 (List.drop 35 (fixtureBytes Fixture.tasksBoth)) at35
    ⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨78, List.drop 78 (fixtureBytes Fixture.tasksBoth)⟩
    (by decide) (by decide) wrFBoth35 (by decide) members35

private theorem wrFBothWire34 :
    wireValue 77 1 3
      (tokenLook (Tok.mk K.openBrace [123] 34) (List.drop 35 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, ⟨78, List.drop 78 (fixtureBytes Fixture.tasksBoth)⟩) :=
  wrFrontBothWire34 73

private theorem wrFrontBothCore34 (q : Nat) :
    coreValue (q + 4) 1
      (tokenLook (Tok.mk K.openBrace [123] 34) (List.drop 35 (fixtureBytes Fixture.tasksBoth))) = .success
      (.obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))], ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, (tokenLook (Tok.mk K.closeBrace [125] 78) [])) := by
  let at35 : Look := tokenLook (Tok.mk K.str (literal "\"pageSize\"") 35)
    (List.drop 45 (fixtureBytes Fixture.tasksBoth))
  let at45 : Look := tokenLook (Tok.mk K.colon [58] 45) (List.drop 46 (fixtureBytes Fixture.tasksBoth))
  let at46 : Look := tokenLook (Tok.mk K.integer [49, 48, 48, 48] 46)
    (List.drop 50 (fixtureBytes Fixture.tasksBoth))
  let at50 : Look := tokenLook (Tok.mk K.comma [44] 50) (List.drop 51 (fixtureBytes Fixture.tasksBoth))
  let at51 : Look := tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 51)
    (List.drop 66 (fixtureBytes Fixture.tasksBoth))
  let at66 : Look := tokenLook (Tok.mk K.colon [58] 66) (List.drop 67 (fixtureBytes Fixture.tasksBoth))
  let at67 : Look := tokenLook (Tok.mk K.str (literal "\"next+? x\"") 67)
    (List.drop 77 (fixtureBytes Fixture.tasksBoth))
  let at77 : Look := tokenLook (Tok.mk K.closeBrace [125] 77)
    (List.drop 78 (fixtureBytes Fixture.tasksBoth))
  let at78 : Look := tokenLook (Tok.mk K.closeBrace [125] 78) []
  have after35 : next at35.after = .success at45 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"pageSize\""), 35⟩) (err := none) (s := 45) rfl wrFBoth45
  have after45 : next at45.after = .success at46 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 45⟩) (err := none) (s := 46) rfl wrFBoth46
  have after50 : next at50.after = .success at51 :=
    wrFrontReadAfter (tok := ⟨.comma, [44], 50⟩) (err := none) (s := 51) rfl wrFBoth51
  have after51 : next at51.after = .success at66 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"nextPageToken\""), 51⟩) (err := none) (s := 66) rfl wrFBoth66
  have after66 : next at66.after = .success at67 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 66⟩) (err := none) (s := 67) rfl wrFBoth67
  have after77 : next at77.after = .success at78 :=
    wrFrontReadAfter (tok := ⟨.closeBrace, [125], 77⟩) (err := none) (s := 78) rfl wrFBoth78
  have key51 : coreRead at51.token.raw = some (literal "nextPageToken") :=
    (congrArg coreRead wrFrontBothKeyRaw51).trans
      (nextLiteralKey "nextPageToken" wrFKeyNextPageToken 51 (List.drop 67 (fixtureBytes Fixture.tasksBoth))).2.2
  have key35 : coreRead at35.token.raw = some (literal "pageSize") :=
    (congrArg coreRead wrFrontBothKeyRaw35).trans
      (nextLiteralKey "pageSize" wrFKeyPageSize 35 (List.drop 46 (fixtureBytes Fixture.tasksBoth))).2.2
  have members51 := coreLastMember (q + 1) 2 [((literal "pageSize"), .integer 1000)] true
    at51 at66 at67 at77 (literal "nextPageToken") (.str (literal "next+? x"))
    ⟨2, 2, []⟩
    rfl key51 after51 rfl after66 (wrFrontBothAtom67 q).2
    rfl (by decide)
  have members35 := coreMoreMembers (q + 2) 2 [] [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))] false false
    at35 at45 at46 at50 at51 at77
    (literal "pageSize") (.integer 1000) ⟨2, 2, []⟩ 2 [namedEvent 2 "nextPageToken" 2]
    rfl key35 after35 rfl after45 (wrFrontBothAtom46 (q + 1)).2
    rfl (by decide) after50 members51
  exact coreObject (q + 3) 1 34 (List.drop 35 (fixtureBytes Fixture.tasksBoth)) at35 at77 at78
    [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))] 2 [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    (by decide) wrFBoth35 members35 rfl after77

private theorem wrFBothCore34 :
    coreValue 77 1
      (tokenLook (Tok.mk K.openBrace [123] 34) (List.drop 35 (fixtureBytes Fixture.tasksBoth))) = .success
      (.obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))], ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩, (tokenLook (Tok.mk K.closeBrace [125] 78) [])) :=
  wrFrontBothCore34 73

private theorem wrFrontBothWire0 (q : Nat) :
    wireValue (q + 7) 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨6, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]⟩, ⟨79, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1)
    (List.drop 8 (fixtureBytes Fixture.tasksBoth))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksBoth))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksBoth))
  let at26 : Look := tokenLook (Tok.mk K.comma [44] 26) (List.drop 27 (fixtureBytes Fixture.tasksBoth))
  let at27 : Look := tokenLook (Tok.mk K.str (literal "\"page\"") 27)
    (List.drop 33 (fixtureBytes Fixture.tasksBoth))
  let at33 : Look := tokenLook (Tok.mk K.colon [58] 33) (List.drop 34 (fixtureBytes Fixture.tasksBoth))
  let at34 : Look := tokenLook (Tok.mk K.openBrace [123] 34) (List.drop 35 (fixtureBytes Fixture.tasksBoth))
  let at78 : Look := tokenLook (Tok.mk K.closeBrace [125] 78) []
  have after1 : next at1.after = .success at8 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"scope\""), 1⟩) (err := none) (s := 8) rfl wrFBoth8
  have after8 : next at8.after = .success at9 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 8⟩) (err := none) (s := 9) rfl wrFBoth9
  have after26 : next at26.after = .success at27 :=
    wrFrontReadAfter (tok := ⟨.comma, [44], 26⟩) (err := none) (s := 27) rfl wrFBoth27
  have after27 : next at27.after = .success at33 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"page\""), 27⟩) (err := none) (s := 33) rfl wrFBoth33
  have after33 : next at33.after = .success at34 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 33⟩) (err := none) (s := 34) rfl wrFBoth34
  have key27 : wireKey at27 [(literal "scope")] = .success (literal "page") :=
    wrFrontBothWireKey "page" wrFKeyPage [(literal "scope")]
      wrFrontBothKeyRaw27 wrFrontBothColonTail33 (by decide) (by decide)
  have members27 := wireLastMember (q + 4) 1 3 [(literal "scope")]
    at27 at33 at34 at78 (literal "page")
    ⟨6, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩ ⟨78, List.drop 78 (fixtureBytes Fixture.tasksBoth)⟩
    key27 after27 rfl after33 (wrFrontBothWire34 q) wrFBoth78 rfl
  have key1 : wireKey at1 [] = .success (literal "scope") :=
    wrFrontBothWireKey "scope" wrFKeyScope []
      wrFrontBothKeyRaw1 wrFrontBothColonTail8 (by decide) (by decide)
  have members1 := wireMoreMembers (q + 5) 1 1 []
    at1 at8 at9 at26 at27 (literal "scope")
    ⟨3, 2, [namedEvent 2 "projectId" 1]⟩ ⟨6, 2, [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    ⟨26, List.drop 26 (fixtureBytes Fixture.tasksBoth)⟩ ⟨79, []⟩
    key1 after1 rfl after8 (wrFrontBothWire9 (q + 2)) wrFBoth26 rfl
    after26 members27
  exact wireNonemptyObject (q + 6) 0 0 0 (List.drop 1 (fixtureBytes Fixture.tasksBoth)) at1
    ⟨6, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]⟩ ⟨79, []⟩
    (by decide) (by decide) wrFBoth1 (by decide) members1

private theorem wrFBothWire0 :
    wireValue 80 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksBoth))) = .success
      (⟨6, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]⟩, ⟨79, []⟩) :=
  wrFrontBothWire0 73

private theorem wrFrontBothCore0 (q : Nat) :
    coreValue (q + 7) 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksBoth))) = .success
      (.obj [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])], ⟨0, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]⟩, (tokenLook (Tok.mk K.eof [] 79) [] (some TokenError.eof))) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1)
    (List.drop 8 (fixtureBytes Fixture.tasksBoth))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksBoth))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksBoth))
  let at26 : Look := tokenLook (Tok.mk K.comma [44] 26) (List.drop 27 (fixtureBytes Fixture.tasksBoth))
  let at27 : Look := tokenLook (Tok.mk K.str (literal "\"page\"") 27)
    (List.drop 33 (fixtureBytes Fixture.tasksBoth))
  let at33 : Look := tokenLook (Tok.mk K.colon [58] 33) (List.drop 34 (fixtureBytes Fixture.tasksBoth))
  let at34 : Look := tokenLook (Tok.mk K.openBrace [123] 34) (List.drop 35 (fixtureBytes Fixture.tasksBoth))
  let at78 : Look := tokenLook (Tok.mk K.closeBrace [125] 78) []
  let at79 : Look := tokenLook (Tok.mk K.eof [] 79) [] (some TokenError.eof)
  have after1 : next at1.after = .success at8 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"scope\""), 1⟩) (err := none) (s := 8) rfl wrFBoth8
  have after8 : next at8.after = .success at9 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 8⟩) (err := none) (s := 9) rfl wrFBoth9
  have after26 : next at26.after = .success at27 :=
    wrFrontReadAfter (tok := ⟨.comma, [44], 26⟩) (err := none) (s := 27) rfl wrFBoth27
  have after27 : next at27.after = .success at33 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"page\""), 27⟩) (err := none) (s := 33) rfl wrFBoth33
  have after33 : next at33.after = .success at34 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 33⟩) (err := none) (s := 34) rfl wrFBoth34
  have after78 : next at78.after = .success at79 := by
    have stepped : next (C.mk 79 ([] : Bytes)) = .success at79 :=
      (congrArg (fun z : Bytes => next (C.mk 79 z)) wrFBothSuffix79).symm.trans
        wrFBoth79
    exact wrFrontReadAfter (tok := ⟨.closeBrace, [125], 78⟩) (err := none) (s := 79) rfl stepped
  have key27 : coreRead at27.token.raw = some (literal "page") :=
    (congrArg coreRead wrFrontBothKeyRaw27).trans
      (nextLiteralKey "page" wrFKeyPage 27 (List.drop 34 (fixtureBytes Fixture.tasksBoth))).2.2
  have key1 : coreRead at1.token.raw = some (literal "scope") :=
    (congrArg coreRead wrFrontBothKeyRaw1).trans
      (nextLiteralKey "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.tasksBoth))).2.2
  have members27 := coreLastMember (q + 4) 1 [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))])] true
    at27 at33 at34 at78 (literal "page") (.obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])
    ⟨1, 2, [namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    rfl key27 after27 rfl after33 (wrFrontBothCore34 q)
    rfl (by decide)
  have members1 := coreMoreMembers (q + 5) 1 [] [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])] false false
    at1 at8 at9 at26 at27 at78
    (literal "scope") (.obj [((literal "projectId"), .str (literal "P"))]) ⟨1, 2, [namedEvent 2 "projectId" 1]⟩ 2 [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]
    rfl key1 after1 rfl after8 (wrFrontBothCore9 (q + 2))
    rfl (by decide) after26 members27
  exact coreObject (q + 6) 0 0 (List.drop 1 (fixtureBytes Fixture.tasksBoth)) at1 at78 at79
    [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])] 2 [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]
    (by decide) wrFBoth1 members1 rfl after78

private theorem wrFBothCore0 :
    coreValue 80 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksBoth))) = .success
      (.obj [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])], ⟨0, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1,
        namedEvent 2 "nextPageToken" 2]⟩, (tokenLook (Tok.mk K.eof [] 79) [] (some TokenError.eof))) :=
  wrFrontBothCore0 73

private theorem wrFBothHead : List.head? (fixtureBytes Fixture.tasksBoth) = some 123 := rfl

private theorem wrFBothLength : List.length (fixtureBytes Fixture.tasksBoth) = 79 := rfl

private theorem wrFBothCanonical : CanonicalUtf8 (fixtureBytes Fixture.tasksBoth) :=
  asciiCanonical (fixtureBytes Fixture.tasksBoth) rfl

private theorem wrFBothBound : List.length (fixtureBytes Fixture.tasksBoth) ≤ 65536 := by
  rw [wrFBothLength]
  decide

private theorem fixturePassesTasksBoth :
    let b := fixtureBytes .tasksBoth
    let walk := fixtureWalk .tasksBoth
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksBoth⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksBoth, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksBoth) := by
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksBoth))
  have passes := wrFrontFinishAtLength (fixtureBytes Fixture.tasksBoth) 79 65536 first (fixtureWalk .tasksBoth)
    ⟨0, (fixtureWalk .tasksBoth).peak, (fixtureWalk .tasksBoth).events⟩
    [((literal "scope"), .obj [((literal "projectId"), .str (literal "P"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1000),
        ((literal "nextPageToken"), .str (literal "next+? x"))])]
    wrFBothLength wrFBothHead wrFBothCanonical wrFBothBound wrFBoth0 wrFBothWire0 wrFBothCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

end

private theorem wrFTasksGetSuffix0 :
    List.drop 0 (fixtureBytes Fixture.tasksGet) =
      (([123] : Bytes) ++ (literal "\"id\"" ++ (([58] : Bytes) ++ (literal "\"T\"" ++ (([125] : Bytes) ++ ([] : Bytes)))))) := rfl

private theorem wrFTasksGetSuffix1 :
    List.drop 1 (fixtureBytes Fixture.tasksGet) =
      (literal "\"id\"" ++ (([58] : Bytes) ++ (literal "\"T\"" ++ (([125] : Bytes) ++ ([] : Bytes))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFTasksGetSuffix0 rfl

private theorem wrFTasksGetSuffix5 :
    List.drop 5 (fixtureBytes Fixture.tasksGet) =
      (([58] : Bytes) ++ (literal "\"T\"" ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"id\"")) wrFTasksGetSuffix1 rfl

private theorem wrFTasksGetSuffix6 :
    List.drop 6 (fixtureBytes Fixture.tasksGet) =
      (literal "\"T\"" ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 5) (raw := [58]) wrFTasksGetSuffix5 rfl

private theorem wrFTasksGetSuffix9 :
    List.drop 9 (fixtureBytes Fixture.tasksGet) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 6) (raw := (literal "\"T\"")) wrFTasksGetSuffix6 rfl

private theorem wrFTasksGetSuffix10 :
    List.drop 10 (fixtureBytes Fixture.tasksGet) =
      ([] : Bytes) :=
  wrFDropChunk (a := 9) (raw := [125]) wrFTasksGetSuffix9 rfl

private theorem wrFrontTasksGetKeyRaw : literal "\"id\"" = keyToken "id" := rfl

private theorem wrFrontTasksGetColonTail :
    List.drop 5 (fixtureBytes Fixture.tasksGet) = 58 :: List.drop 6 (fixtureBytes Fixture.tasksGet) :=
  wrFTasksGetSuffix5.trans
    (congrArg (fun z : Bytes => 58 :: z) wrFTasksGetSuffix6.symm)

private theorem wrFTasksGet0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.tasksGet)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksGet))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFTasksGetSuffix0 wrFTasksGetSuffix1)
    rfl (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.tasksGet))).1

private theorem wrFTasksGet1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.tasksGet)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"id\"") 1) (List.drop 5 (fixtureBytes Fixture.tasksGet))) := by
  have before : List.drop 1 (fixtureBytes Fixture.tasksGet) =
      keyToken "id" ++ (58 :: List.drop 6 (fixtureBytes Fixture.tasksGet)) :=
    calc
      _ = (literal "\"id\"") ++ List.drop 5 (fixtureBytes Fixture.tasksGet) :=
        wrFrontDropJoin wrFTasksGetSuffix1 wrFTasksGetSuffix5
      _ = keyToken "id" ++ List.drop 5 (fixtureBytes Fixture.tasksGet) :=
        congrArg (fun raw : Bytes => raw ++ List.drop 5 (fixtureBytes Fixture.tasksGet))
          wrFrontTasksGetKeyRaw
      _ = _ := congrArg (fun z : Bytes => keyToken "id" ++ z) wrFrontTasksGetColonTail
  have stepped := wrFStep before wrFrontTasksGetColonTail
    (nextLiteralKey "id" wrFKeyId 1 (List.drop 6 (fixtureBytes Fixture.tasksGet))).1
  exact stepped.trans (congrArg (fun raw : Bytes =>
    Step.success (tokenLook ⟨.str, raw, 1⟩ (List.drop 5 (fixtureBytes Fixture.tasksGet))))
    wrFrontTasksGetKeyRaw.symm)

private theorem wrFTasksGet5 :
    next ⟨5, List.drop 5 (fixtureBytes Fixture.tasksGet)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 5) (List.drop 6 (fixtureBytes Fixture.tasksGet))) :=
  wrFStep wrFrontTasksGetColonTail rfl
    (nextBracesAndSeparators 5 (List.drop 6 (fixtureBytes Fixture.tasksGet))).2.2.1

private theorem wrFTasksGetScan6 :
    scanQ (literal "\"T\"" ++ (([125] : Bytes) ++ ([] : Bytes))) =
      some ((literal "\"T\""), (([125] : Bytes) ++ ([] : Bytes))) := rfl

private theorem wrFTasksGet6 :
    next ⟨6, List.drop 6 (fixtureBytes Fixture.tasksGet)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"T\"") 6) (List.drop 9 (fixtureBytes Fixture.tasksGet))) :=
  wrFStep wrFTasksGetSuffix6 wrFTasksGetSuffix9
    (wrFQuotedStep 6 ((literal "\"T\"").drop 1) _ wrFTasksGetScan6)

private theorem wrFTasksGet9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.tasksGet)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 9) []) :=
  wrFStep wrFTasksGetSuffix9 rfl (nextBracesAndSeparators 9 []).2.1

private theorem wrFTasksGet10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.tasksGet)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof)) :=
  wrFStep wrFTasksGetSuffix10 rfl (nextEnd 10 []).1

private theorem wrFrontTasksGetAtom6 (q : Nat) :
    wireValue (q + 1) 1 1 (tokenLook (Tok.mk K.str (literal "\"T\"") 6) (List.drop 9 (fixtureBytes Fixture.tasksGet))) =
      .success (⟨2, 1, []⟩, ⟨9, List.drop 9 (fixtureBytes Fixture.tasksGet)⟩) ∧
    coreValue (q + 1) 1 (tokenLook (Tok.mk K.str (literal "\"T\"") 6) (List.drop 9 (fixtureBytes Fixture.tasksGet))) =
      .success (.str (literal "T"), ⟨1, 1, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 9) [])) :=
  stringPasses q 1 1 6 (literal "\"T\"") (literal "T")
    (List.drop 9 (fixtureBytes Fixture.tasksGet)) (tokenLook (Tok.mk K.closeBrace [125] 9) [])
    (by decide) wrFStringTWire wrFStringTCore wrFTasksGet9

private theorem wrFTasksGetAtom6 :
    wireValue 9 1 1 (tokenLook (Tok.mk K.str (literal "\"T\"") 6) (List.drop 9 (fixtureBytes Fixture.tasksGet))) =
      .success (⟨2, 1, []⟩, ⟨9, List.drop 9 (fixtureBytes Fixture.tasksGet)⟩) ∧
    coreValue 9 1 (tokenLook (Tok.mk K.str (literal "\"T\"") 6) (List.drop 9 (fixtureBytes Fixture.tasksGet))) =
      .success (.str (literal "T"), ⟨1, 1, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 9) [])) :=
  wrFrontTasksGetAtom6 8

private theorem wrFrontTasksGetWire0 (q : Nat) :
    wireValue (q + 3) 0 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksGet))) =
      .success (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) := by
  let current : Look := (tokenLook (Tok.mk K.str (literal "\"id\"") 1) (List.drop 5 (fixtureBytes Fixture.tasksGet)))
  let colon : Look := (tokenLook (Tok.mk K.colon [58] 5) (List.drop 6 (fixtureBytes Fixture.tasksGet)))
  let first : Look := (tokenLook (Tok.mk K.str (literal "\"T\"") 6) (List.drop 9 (fixtureBytes Fixture.tasksGet)))
  let close : Look := (tokenLook (Tok.mk K.closeBrace [125] 9) [])
  have key : wireKey current [] = .success (literal "id") :=
    calc
      _ = wireKey (tokenLook ⟨.str, keyToken "id", 1⟩
            (List.drop 5 (fixtureBytes Fixture.tasksGet))) [] :=
        congrArg (fun raw : Bytes => wireKey (tokenLook ⟨.str, raw, 1⟩
          (List.drop 5 (fixtureBytes Fixture.tasksGet))) []) wrFrontTasksGetKeyRaw
      _ = wireKey (tokenLook ⟨.str, keyToken "id", 1⟩
            (58 :: List.drop 6 (fixtureBytes Fixture.tasksGet))) [] :=
        congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "id", 1⟩ z) [])
          wrFrontTasksGetColonTail
      _ = _ :=
        wrFKeyAccepted "id" wrFKeyId 1 (List.drop 6 (fixtureBytes Fixture.tasksGet)) []
          (by decide) (by decide)
  have afterKey : next current.after = .success colon :=
    wrFrontReadAfter (tok := ⟨.str, literal "\"id\"", 1⟩) (err := none) (s := 5) rfl wrFTasksGet5
  have afterColon : next colon.after = .success first :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 5⟩) (err := none) (s := 6) rfl wrFTasksGet6
  have members := wireLastMember (q + 1) 1 1 [] current colon first close
    (literal "id") ⟨2, 1, []⟩ ⟨9, List.drop 9 (fixtureBytes Fixture.tasksGet)⟩
    key afterKey rfl afterColon (wrFrontTasksGetAtom6 q).1 wrFTasksGet9 rfl
  exact wireNonemptyObject (q + 2) 0 0 0 (List.drop 1 (fixtureBytes Fixture.tasksGet)) current
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨10, []⟩
    (by decide) (by decide) wrFTasksGet1 (by decide) members

private theorem wrFTasksGetWire0 :
    wireValue 11 0 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksGet))) =
      .success (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) :=
  wrFrontTasksGetWire0 8

private theorem wrFrontTasksGetCore0 (q : Nat) :
    coreValue (q + 3) 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksGet))) =
      .success (.obj [((literal "id"), .str (literal "T"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))) := by
  let current : Look := (tokenLook (Tok.mk K.str (literal "\"id\"") 1) (List.drop 5 (fixtureBytes Fixture.tasksGet)))
  let colon : Look := (tokenLook (Tok.mk K.colon [58] 5) (List.drop 6 (fixtureBytes Fixture.tasksGet)))
  let first : Look := (tokenLook (Tok.mk K.str (literal "\"T\"") 6) (List.drop 9 (fixtureBytes Fixture.tasksGet)))
  let close : Look := (tokenLook (Tok.mk K.closeBrace [125] 9) [])
  let following : Look := (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))
  have key : coreRead current.token.raw = some (literal "id") := by
    change coreRead (literal "\"id\"") = _
    rw [wrFrontTasksGetKeyRaw]
    exact (nextLiteralKey "id" wrFKeyId 1 []).2.2
  have afterKey : next current.after = .success colon :=
    wrFrontReadAfter (tok := ⟨.str, literal "\"id\"", 1⟩) (err := none) (s := 5) rfl wrFTasksGet5
  have afterColon : next colon.after = .success first :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 5⟩) (err := none) (s := 6) rfl wrFTasksGet6
  have afterClose : next close.after = .success following := by
    have stepped : next (C.mk 10 ([] : Bytes)) = .success following :=
      (congrArg (fun z : Bytes => next (C.mk 10 z)) wrFTasksGetSuffix10).symm.trans
        wrFTasksGet10
    exact wrFrontReadAfter (tok := ⟨.closeBrace, [125], 9⟩) (err := none) (s := 10) rfl stepped
  have members := coreLastMember (q + 1) 1 [] false current colon first close
    (literal "id") (.str (literal "T")) ⟨1, 1, []⟩
    rfl key afterKey rfl afterColon (wrFrontTasksGetAtom6 q).2 rfl (by decide)
  exact coreObject (q + 2) 0 0 (List.drop 1 (fixtureBytes Fixture.tasksGet)) current close following
    [((literal "id"), .str (literal "T"))] 1 [namedEvent 1 "id" 1]
    (by decide) wrFTasksGet1 members rfl afterClose

private theorem wrFTasksGetCore0 :
    coreValue 11 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksGet))) =
      .success (.obj [((literal "id"), .str (literal "T"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))) :=
  wrFrontTasksGetCore0 8

private theorem wrFTasksGetHead : List.head? (fixtureBytes Fixture.tasksGet) = some 123 := rfl
private theorem wrFTasksGetLength : List.length (fixtureBytes Fixture.tasksGet) = 10 := rfl
private theorem wrFTasksGetCanonical : CanonicalUtf8 (fixtureBytes Fixture.tasksGet) := asciiCanonical (fixtureBytes Fixture.tasksGet) rfl
private theorem wrFTasksGetBound : List.length (fixtureBytes Fixture.tasksGet) ≤ 65536 := by
  rw [wrFTasksGetLength]
  decide

private theorem fixturePassesTasksGet :
    let b := fixtureBytes .tasksGet
    let walk := fixtureWalk .tasksGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksGet) := by
  let first : Look := (tokenLook (Tok.mk K.openBrace [123] 0)
    (List.drop 1 (fixtureBytes Fixture.tasksGet)))
  have passes := wrFrontFinishAtLength (fixtureBytes Fixture.tasksGet) 10 65536 first
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨0, 1, [namedEvent 1 "id" 1]⟩
    [((literal "id"), .str (literal "T"))]
    wrFTasksGetLength wrFTasksGetHead wrFTasksGetCanonical wrFTasksGetBound
    wrFTasksGet0 wrFTasksGetWire0 wrFTasksGetCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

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

private theorem sizeOnlyTokenStops :
    let b := fixtureBytes .tasksSize
    next ⟨45, b.drop 45⟩ = .success (tokenLook ⟨.integer, [49], 45⟩ [125, 125]) ∧
    next ⟨46, b.drop 46⟩ = .success (tokenLook ⟨.closeBrace, [125], 46⟩ [125]) ∧
    next ⟨47, b.drop 47⟩ = .success (tokenLook ⟨.closeBrace, [125], 47⟩ []) := by
  exact ⟨wrFSize45.trans (congrArg
      (fun rest : Bytes => Step.success (tokenLook ⟨.integer, [49], 45⟩ rest)) wrJSizeTail46),
    wrFSize46.trans (congrArg
      (fun rest : Bytes => Step.success (tokenLook ⟨.closeBrace, [125], 46⟩ rest)) wrJSizeTail47),
    wrFSize47⟩

end WrikeVariables
