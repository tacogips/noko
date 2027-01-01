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

private theorem wrFrontAccountDropJoin {raw tail : Bytes} {a s : Nat}
    (before : (fixtureBytes Fixture.tasksAccount).drop a = raw ++ tail)
    (following : (fixtureBytes Fixture.tasksAccount).drop s = tail) :
    (fixtureBytes Fixture.tasksAccount).drop a = raw ++ (fixtureBytes Fixture.tasksAccount).drop s :=
  before.trans (congrArg (fun z : Bytes => raw ++ z) following.symm)

private theorem wrFAccountSuffix0 :
    List.drop 0 (fixtureBytes Fixture.tasksAccount) =
      (([123] : Bytes) ++ (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"accountId\"" ++ (([58] : Bytes) ++ (literal "\"X\"" ++ (([125] : Bytes) ++
        (([125] : Bytes) ++ ([] : Bytes)))))))))) := by
  let flatScope (tail : Bytes) : Bytes :=
    [123, 34, 115, 99, 111, 112, 101, 34, 58, 123, 34, 97, 99, 99, 111,
      117, 110, 116, 73, 100, 34, 58, 34, 88, 34, 125, 125] ++ tail
  let scope (tail : Bytes) : Bytes :=
    (([123] : Bytes) ++ (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"accountId\"" ++ (([58] : Bytes) ++ (literal "\"X\"" ++ (([125] : Bytes)
      ++ (([125] : Bytes) ++ tail)))))))))
  have source : List.drop 0 (fixtureBytes Fixture.tasksAccount) =
      flatScope [] := rfl
  have scopeBytes (tail : Bytes) : flatScope tail = scope tail := rfl
  exact Eq.trans source (scopeBytes [])

private theorem wrFAccountSuffix1 :
    List.drop 1 (fixtureBytes Fixture.tasksAccount) =
      (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"accountId\"" ++
        (([58] : Bytes) ++ (literal "\"X\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
        ([] : Bytes))))))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFAccountSuffix0 rfl

private theorem wrFAccountSuffix8 :
    List.drop 8 (fixtureBytes Fixture.tasksAccount) =
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"accountId\"" ++ (([58] : Bytes) ++
        (literal "\"X\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFAccountSuffix1 rfl

private theorem wrFAccountSuffix9 :
    List.drop 9 (fixtureBytes Fixture.tasksAccount) =
      (([123] : Bytes) ++ (literal "\"accountId\"" ++ (([58] : Bytes) ++ (literal "\"X\"" ++
        (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))) :=
  wrFDropChunk (a := 8) (raw := [58]) wrFAccountSuffix8 rfl

private theorem wrFAccountSuffix10 :
    List.drop 10 (fixtureBytes Fixture.tasksAccount) =
      (literal "\"accountId\"" ++ (([58] : Bytes) ++ (literal "\"X\"" ++ (([125] : Bytes) ++
        (([125] : Bytes) ++ ([] : Bytes)))))) :=
  wrFDropChunk (a := 9) (raw := [123]) wrFAccountSuffix9 rfl

private theorem wrFAccountSuffix21 :
    List.drop 21 (fixtureBytes Fixture.tasksAccount) =
      (([58] : Bytes) ++ (literal "\"X\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))) :=
  wrFDropChunk (a := 10) (raw := (literal "\"accountId\"")) wrFAccountSuffix10 rfl

private theorem wrFAccountSuffix22 :
    List.drop 22 (fixtureBytes Fixture.tasksAccount) =
      (literal "\"X\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 21) (raw := [58]) wrFAccountSuffix21 rfl

private theorem wrFAccountSuffix25 :
    List.drop 25 (fixtureBytes Fixture.tasksAccount) =
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 22) (raw := (literal "\"X\"")) wrFAccountSuffix22 rfl

private theorem wrFAccountSuffix26 :
    List.drop 26 (fixtureBytes Fixture.tasksAccount) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 25) (raw := [125]) wrFAccountSuffix25 rfl

private theorem wrFAccountSuffix27 :
    List.drop 27 (fixtureBytes Fixture.tasksAccount) =
      ([] : Bytes) :=
  wrFDropChunk (a := 26) (raw := [125]) wrFAccountSuffix26 rfl

private theorem wrFrontAccountKeyRaw1 : (literal "\"scope\"") = keyToken "scope" := rfl

private theorem wrFrontAccountColonTail8 :
    List.drop 8 (fixtureBytes Fixture.tasksAccount) = 58 :: (List.drop 9 (fixtureBytes Fixture.tasksAccount)) :=
  wrFrontAccountDropJoin (raw := [58]) wrFAccountSuffix8 wrFAccountSuffix9

private theorem wrFrontAccountKeyRaw10 : (literal "\"accountId\"") = keyToken "accountId" := rfl

private theorem wrFrontAccountColonTail21 :
    List.drop 21 (fixtureBytes Fixture.tasksAccount) = 58 :: (List.drop 22 (fixtureBytes Fixture.tasksAccount)) :=
  wrFrontAccountDropJoin (raw := [58]) wrFAccountSuffix21 wrFAccountSuffix22

private theorem wrFAccount0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
        (fixtureBytes Fixture.tasksAccount))) :=
  wrFStep (wrFrontAccountDropJoin (raw := [123]) wrFAccountSuffix0 wrFAccountSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.tasksAccount))).1

private theorem wrFAccount1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
        (fixtureBytes Fixture.tasksAccount))) := by
  have rawStep : (List.drop 1 (fixtureBytes Fixture.tasksAccount)) = (literal "\"scope\"") ++ (List.drop
    8 (fixtureBytes Fixture.tasksAccount)) :=
    wrFrontAccountDropJoin (raw := (literal "\"scope\"")) wrFAccountSuffix1 wrFAccountSuffix8
  have before : (List.drop 1 (fixtureBytes Fixture.tasksAccount)) = keyToken "scope" ++ (58 ::
    (List.drop 9 (fixtureBytes Fixture.tasksAccount))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 8
      (fixtureBytes Fixture.tasksAccount)))
      wrFrontAccountKeyRaw1).trans (congrArg (fun z : Bytes => keyToken "scope" ++ z)
        wrFrontAccountColonTail8))
  have stepped := wrFStep before wrFrontAccountColonTail8
    (nextLiteralKey "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.tasksAccount))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 1⟩ (List.drop 8 (fixtureBytes Fixture.tasksAccount))))
      wrFrontAccountKeyRaw1.symm)

private theorem wrFAccount8 :
    next ⟨8, List.drop 8 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksAccount))) :=
  wrFStep wrFrontAccountColonTail8 rfl
    (nextBracesAndSeparators 8 (List.drop 9 (fixtureBytes Fixture.tasksAccount))).2.2.1

private theorem wrFAccount9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
        (fixtureBytes Fixture.tasksAccount))) :=
  wrFStep (wrFrontAccountDropJoin (raw := [123]) wrFAccountSuffix9 wrFAccountSuffix10) rfl
    (nextBracesAndSeparators 9 (List.drop 10 (fixtureBytes Fixture.tasksAccount))).1

private theorem wrFAccount10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"accountId\"") 10) (List.drop 21
        (fixtureBytes Fixture.tasksAccount))) := by
  have rawStep : (List.drop 10 (fixtureBytes Fixture.tasksAccount)) = (literal "\"accountId\"") ++
    (List.drop 21 (fixtureBytes Fixture.tasksAccount)) :=
    wrFrontAccountDropJoin (raw := (literal "\"accountId\"")) wrFAccountSuffix10 wrFAccountSuffix21
  have before : (List.drop 10 (fixtureBytes Fixture.tasksAccount)) = keyToken "accountId" ++ (58 ::
    (List.drop 22 (fixtureBytes Fixture.tasksAccount))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 21
      (fixtureBytes Fixture.tasksAccount)))
      wrFrontAccountKeyRaw10).trans (congrArg (fun z : Bytes => keyToken "accountId" ++ z)
        wrFrontAccountColonTail21))
  have stepped := wrFStep before wrFrontAccountColonTail21
    (nextLiteralKey "accountId" wrFKeyAccountId 10 (List.drop 22 (fixtureBytes Fixture.tasksAccount))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 10⟩ (List.drop 21 (fixtureBytes Fixture.tasksAccount))))
      wrFrontAccountKeyRaw10.symm)

private theorem wrFAccount21 :
    next ⟨21, List.drop 21 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 21) (List.drop 22 (fixtureBytes Fixture.tasksAccount)))
        :=
  wrFStep wrFrontAccountColonTail21 rfl
    (nextBracesAndSeparators 21 (List.drop 22 (fixtureBytes Fixture.tasksAccount))).2.2.1

private theorem wrFAccountScan22 :
    scanQ (literal "\"X\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) = some
      ((literal "\"X\""), (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) := by
  have scanned (tail : Bytes) : scanQ (literal "\"X\"" ++ tail) =
      some (literal "\"X\"", tail) := rfl
  exact scanned (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))

private theorem wrFAccount22 :
    next ⟨22, List.drop 22 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25
        (fixtureBytes Fixture.tasksAccount))) :=
  wrFStep wrFAccountSuffix22 wrFAccountSuffix25
    (wrFQuotedStep 22 ((literal "\"X\"").drop 1) _ wrFAccountScan22)

private theorem wrFAccount25 :
    next ⟨25, List.drop 25 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26
        (fixtureBytes Fixture.tasksAccount))) :=
  wrFStep (wrFrontAccountDropJoin (raw := [125]) wrFAccountSuffix25 wrFAccountSuffix26) rfl
    (nextBracesAndSeparators 25 (List.drop 26 (fixtureBytes Fixture.tasksAccount))).2.1

private theorem wrFAccount26 :
    next ⟨26, List.drop 26 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 26) []) :=
  wrFStep wrFAccountSuffix26 rfl
    (nextBracesAndSeparators 26 []).2.1

private theorem wrFAccount27 :
    next ⟨27, List.drop 27 (fixtureBytes Fixture.tasksAccount)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 27) [] (some TokenError.eof)) :=
  wrFStep wrFAccountSuffix27 rfl (nextEnd 27 []).1

private theorem wrFrontAccountAfter1 :
    next (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 (fixtureBytes Fixture.tasksAccount))).after =
      .success (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksAccount))) := by
  let tok : Tok := ⟨.str, (literal "\"scope\""), 1⟩
  have stopAt : tok.stop = 8 := rfl
  change next (C.mk tok.stop (List.drop 8 (fixtureBytes Fixture.tasksAccount))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 8 (fixtureBytes Fixture.tasksAccount)))) stopAt).trans
    wrFAccount8

private theorem wrFrontAccountAfter8 :
    next (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksAccount))).after =
      .success (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksAccount))) := by
  let tok : Tok := ⟨.colon, [58], 8⟩
  have stopAt : tok.stop = 9 := rfl
  change next (C.mk tok.stop (List.drop 9 (fixtureBytes Fixture.tasksAccount))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 9 (fixtureBytes Fixture.tasksAccount)))) stopAt).trans
    wrFAccount9

private theorem wrFrontAccountAfter10 :
    next (tokenLook (Tok.mk K.str (literal "\"accountId\"") 10) (List.drop 21 (fixtureBytes Fixture.tasksAccount))).after =
      .success (tokenLook (Tok.mk K.colon [58] 21) (List.drop 22 (fixtureBytes Fixture.tasksAccount))) := by
  let tok : Tok := ⟨.str, (literal "\"accountId\""), 10⟩
  have stopAt : tok.stop = 21 := rfl
  change next (C.mk tok.stop (List.drop 21 (fixtureBytes Fixture.tasksAccount))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 21 (fixtureBytes Fixture.tasksAccount)))) stopAt).trans
    wrFAccount21

private theorem wrFrontAccountAfter21 :
    next (tokenLook (Tok.mk K.colon [58] 21) (List.drop 22 (fixtureBytes Fixture.tasksAccount))).after =
      .success (tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25 (fixtureBytes Fixture.tasksAccount))) := by
  let tok : Tok := ⟨.colon, [58], 21⟩
  have stopAt : tok.stop = 22 := rfl
  change next (C.mk tok.stop (List.drop 22 (fixtureBytes Fixture.tasksAccount))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 22 (fixtureBytes Fixture.tasksAccount)))) stopAt).trans
    wrFAccount22

private theorem wrFrontAccountAfter25 :
    next (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26 (fixtureBytes Fixture.tasksAccount))).after =
      .success (tokenLook (Tok.mk K.closeBrace [125] 26) []) := by
  let tok : Tok := ⟨.closeBrace, [125], 25⟩
  have stopAt : tok.stop = 26 := rfl
  change next (C.mk tok.stop (List.drop 26 (fixtureBytes Fixture.tasksAccount))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 26 (fixtureBytes Fixture.tasksAccount)))) stopAt).trans
    wrFAccount26

private theorem wrFrontAccountAfter26 :
    next (tokenLook (Tok.mk K.closeBrace [125] 26) []).after =
      .success (tokenLook (Tok.mk K.eof [] 27) [] (some TokenError.eof)) := by
  let tok : Tok := ⟨.closeBrace, [125], 26⟩
  have stopAt : tok.stop = 27 := rfl
  change next (C.mk tok.stop ([] : Bytes)) = _
  have stepped : next (C.mk 27 ([] : Bytes)) = .success (tokenLook (Tok.mk K.eof [] 27) [] (some TokenError.eof)) :=
    (congrArg (fun tail : Bytes => next (C.mk 27 tail)) wrFAccountSuffix27).symm.trans
      wrFAccount27
  exact (congrArg (fun a : Nat => next (C.mk a ([] : Bytes))) stopAt).trans
    stepped

-- Consume only the displayed successors of q at each reader join.
private theorem wrFrontAccountAtom22 (q : Nat) :
    wireValue (q + 1) 2 2 (tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25
      (fixtureBytes Fixture.tasksAccount))) = .success
      (⟨3, 2, []⟩, ⟨25, List.drop 25 (fixtureBytes Fixture.tasksAccount)⟩) ∧
    coreValue (q + 1) 2 (tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25
      (fixtureBytes Fixture.tasksAccount))) = .success
      (.str (literal "X"), ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26
        (fixtureBytes Fixture.tasksAccount)))) :=
  stringPasses q 2 2 22 (literal "\"X\"") (literal "X") (List.drop 25
    (fixtureBytes Fixture.tasksAccount)) (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26
    (fixtureBytes Fixture.tasksAccount)))
    (by decide) wrFStringXWire wrFStringXCore wrFAccount25

private theorem wrFAccountAtom22 :
    wireValue 24 2 2 (tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25
      (fixtureBytes Fixture.tasksAccount))) = .success
      (⟨3, 2, []⟩, ⟨25, List.drop 25 (fixtureBytes Fixture.tasksAccount)⟩) ∧
    coreValue 24 2 (tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25
      (fixtureBytes Fixture.tasksAccount))) = .success
      (.str (literal "X"), ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26
        (fixtureBytes Fixture.tasksAccount)))) :=
  wrFrontAccountAtom22 23

private theorem wrFrontAccountWire9 (q : Nat) :
    wireValue (q + 3) 1 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksAccount))) = .success
      (⟨3, 2, [namedEvent 2 "accountId" 1]⟩, ⟨26, List.drop 26 (fixtureBytes Fixture.tasksAccount)⟩)
        := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"accountId\"") 10) (List.drop 21
    (fixtureBytes Fixture.tasksAccount))
  let at21 : Look := tokenLook (Tok.mk K.colon [58] 21) (List.drop 22
    (fixtureBytes Fixture.tasksAccount))
  let at22 : Look := tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25
    (fixtureBytes Fixture.tasksAccount))
  let at25 : Look := tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26
    (fixtureBytes Fixture.tasksAccount))
  have key10 : wireKey at10 [] = .success (literal "accountId") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 10⟩
      (List.drop 21 (fixtureBytes Fixture.tasksAccount))) []) wrFrontAccountKeyRaw10).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "accountId", 10⟩ z)
        []) wrFrontAccountColonTail21).trans
        (wrFKeyAccepted "accountId" wrFKeyAccountId 10 (List.drop 22
          (fixtureBytes Fixture.tasksAccount)) []
          (by decide) (by decide)))
  have members10 := wireLastMember (q + 1) 2 2 []
    at10 at21 at22 at25 (literal "accountId")
    ⟨3, 2, []⟩ ⟨25, List.drop 25 (fixtureBytes Fixture.tasksAccount)⟩
    key10 wrFrontAccountAfter10 rfl wrFrontAccountAfter21 (wrFrontAccountAtom22 q).1 wrFAccount25 rfl
  exact wireNonemptyObject (q + 2) 1 1 9 (List.drop 10 (fixtureBytes Fixture.tasksAccount)) at10
    ⟨3, 2, [namedEvent 2 "accountId" 1]⟩ ⟨26, List.drop 26 (fixtureBytes Fixture.tasksAccount)⟩
    (by decide) (by decide) wrFAccount10 (by decide) members10

private theorem wrFAccountWire9 :
    wireValue 26 1 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksAccount))) = .success
      (⟨3, 2, [namedEvent 2 "accountId" 1]⟩, ⟨26, List.drop 26 (fixtureBytes Fixture.tasksAccount)⟩) :=
  wrFrontAccountWire9 23

private theorem wrFrontAccountCore9 (q : Nat) :
    coreValue (q + 3) 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksAccount))) = .success
      (.obj [((literal "accountId"), .str (literal "X"))], ⟨1, 2, [namedEvent 2 "accountId" 1]⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 26) [])) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"accountId\"") 10) (List.drop 21
    (fixtureBytes Fixture.tasksAccount))
  let at21 : Look := tokenLook (Tok.mk K.colon [58] 21) (List.drop 22
    (fixtureBytes Fixture.tasksAccount))
  let at22 : Look := tokenLook (Tok.mk K.str (literal "\"X\"") 22) (List.drop 25
    (fixtureBytes Fixture.tasksAccount))
  let at25 : Look := tokenLook (Tok.mk K.closeBrace [125] 25) (List.drop 26
    (fixtureBytes Fixture.tasksAccount))
  let at26 : Look := tokenLook (Tok.mk K.closeBrace [125] 26) []
  have key10 : coreRead at10.token.raw = some (literal "accountId") :=
    (congrArg coreRead wrFrontAccountKeyRaw10).trans
      (nextLiteralKey "accountId" wrFKeyAccountId 10 []).2.2
  have members10 := coreLastMember (q + 1) 2 [] false
    at10 at21 at22 at25 (literal "accountId") (.str (literal "X"))
    ⟨2, 2, []⟩
    rfl key10 wrFrontAccountAfter10 rfl wrFrontAccountAfter21 (wrFrontAccountAtom22 q).2
    rfl (by decide)
  exact coreObject (q + 2) 1 9 (List.drop 10 (fixtureBytes Fixture.tasksAccount)) at10 at25 at26
    [((literal "accountId"), .str (literal "X"))] 2 [namedEvent 2 "accountId" 1]
    (by decide) wrFAccount10 members10 rfl wrFrontAccountAfter25

private theorem wrFAccountCore9 :
    coreValue 26 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksAccount))) = .success
      (.obj [((literal "accountId"), .str (literal "X"))], ⟨1, 2, [namedEvent 2 "accountId" 1]⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 26) [])) :=
  wrFrontAccountCore9 23

private theorem wrFrontAccountWire0 (q : Nat) :
    wireValue (q + 5) 0 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksAccount))) = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩, ⟨27, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
    (fixtureBytes Fixture.tasksAccount))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksAccount))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
    (fixtureBytes Fixture.tasksAccount))
  let at26 : Look := tokenLook (Tok.mk K.closeBrace [125] 26) []
  have key1 : wireKey at1 [] = .success (literal "scope") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 1⟩
      (List.drop 8 (fixtureBytes Fixture.tasksAccount))) []) wrFrontAccountKeyRaw1).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "scope", 1⟩ z)
        []) wrFrontAccountColonTail8).trans
        (wrFKeyAccepted "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.tasksAccount)) []
          (by decide) (by decide)))
  have members1 := wireLastMember (q + 3) 1 1 []
    at1 at8 at9 at26 (literal "scope")
    ⟨3, 2, [namedEvent 2 "accountId" 1]⟩ ⟨26, List.drop 26 (fixtureBytes Fixture.tasksAccount)⟩
    key1 wrFrontAccountAfter1 rfl wrFrontAccountAfter8 (wrFrontAccountWire9 q) wrFAccount26 rfl
  exact wireNonemptyObject (q + 4) 0 0 0 (List.drop 1 (fixtureBytes Fixture.tasksAccount)) at1
    ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩ ⟨27, []⟩
    (by decide) (by decide) wrFAccount1 (by decide) members1

private theorem wrFAccountWire0 :
    wireValue 28 0 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksAccount))) = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩, ⟨27, []⟩) :=
  wrFrontAccountWire0 23

private theorem wrFrontAccountCore0 (q : Nat) :
    coreValue (q + 5) 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksAccount))) = .success
      (.obj [((literal "scope"), .obj [((literal "accountId"), .str (literal "X"))])], ⟨0, 2,
        [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩, (tokenLook (Tok.mk K.eof [] 27) [] (some
        TokenError.eof))) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
    (fixtureBytes Fixture.tasksAccount))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksAccount))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
    (fixtureBytes Fixture.tasksAccount))
  let at26 : Look := tokenLook (Tok.mk K.closeBrace [125] 26) []
  let at27 : Look := tokenLook (Tok.mk K.eof [] 27) [] (some TokenError.eof)
  have key1 : coreRead at1.token.raw = some (literal "scope") :=
    (congrArg coreRead wrFrontAccountKeyRaw1).trans
      (nextLiteralKey "scope" wrFKeyScope 1 []).2.2
  have members1 := coreLastMember (q + 3) 1 [] false
    at1 at8 at9 at26 (literal "scope") (.obj [((literal "accountId"), .str (literal "X"))])
    ⟨1, 2, [namedEvent 2 "accountId" 1]⟩
    rfl key1 wrFrontAccountAfter1 rfl wrFrontAccountAfter8 (wrFrontAccountCore9 q)
    rfl (by decide)
  exact coreObject (q + 4) 0 0 (List.drop 1 (fixtureBytes Fixture.tasksAccount)) at1 at26 at27
    [((literal "scope"), .obj [((literal "accountId"), .str (literal "X"))])] 2 [namedEvent 1 "scope" 1,
      namedEvent 2 "accountId" 1]
    (by decide) wrFAccount1 members1 rfl wrFrontAccountAfter26

private theorem wrFAccountCore0 :
    coreValue 28 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksAccount))) = .success
      (.obj [((literal "scope"), .obj [((literal "accountId"), .str (literal "X"))])], ⟨0, 2,
        [namedEvent 1 "scope" 1, namedEvent 2 "accountId" 1]⟩, (tokenLook (Tok.mk K.eof [] 27) [] (some
        TokenError.eof))) :=
  wrFrontAccountCore0 23

private theorem wrFAccountHead : List.head? (fixtureBytes Fixture.tasksAccount) = some 123 := rfl

private theorem wrFAccountLength : List.length (fixtureBytes Fixture.tasksAccount) = 27 := rfl

private theorem wrFAccountCanonical : CanonicalUtf8 (fixtureBytes Fixture.tasksAccount) :=
  asciiCanonical (fixtureBytes Fixture.tasksAccount) rfl

private theorem wrFAccountBound : List.length (fixtureBytes Fixture.tasksAccount) ≤ 65536 := by
  rw [wrFAccountLength]
  decide

private theorem fixturePassesTasksAccount :
    let b := fixtureBytes .tasksAccount
    let walk := fixtureWalk .tasksAccount
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksAccount⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksAccount, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksAccount) := by
  have finishAtLength (b : Bytes) (m limit : Nat) (l : Look)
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
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
    (fixtureBytes Fixture.tasksAccount))
  have passes := finishAtLength (fixtureBytes Fixture.tasksAccount) 27 65536 first
    (fixtureWalk .tasksAccount)
    ⟨0, (fixtureWalk .tasksAccount).peak, (fixtureWalk .tasksAccount).events⟩
    [((literal "scope"), .obj [((literal "accountId"), .str (literal "X"))])]
    wrFAccountLength wrFAccountHead wrFAccountCanonical wrFAccountBound wrFAccount0 wrFAccountWire0
      wrFAccountCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

end

private theorem wrJPageCloseEnd (tail : Bytes) : PageNumberEnd (125 :: tail) :=
  Or.inr ⟨125, tail, Or.inr rfl, rfl⟩

section

private theorem wrFrontSizeDropJoin {raw tail : Bytes} {a s : Nat}
    (before : (fixtureBytes Fixture.tasksSize).drop a = raw ++ tail)
    (following : (fixtureBytes Fixture.tasksSize).drop s = tail) :
    (fixtureBytes Fixture.tasksSize).drop a = raw ++ (fixtureBytes Fixture.tasksSize).drop s :=
  before.trans (congrArg (fun z : Bytes => raw ++ z) following.symm)

private theorem wrFSizeSuffix0 :
    List.drop 0 (fixtureBytes Fixture.tasksSize) =
      (([123] : Bytes) ++ (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"folderId\"" ++ (([58] : Bytes) ++ (literal "\"F\"" ++ (([125] : Bytes) ++
        (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++
        (([125] : Bytes) ++ ([] : Bytes)))))))))))))))))) := by
  let flatScope (tail : Bytes) : Bytes :=
    [123, 34, 115, 99, 111, 112, 101, 34, 58, 123, 34, 102, 111, 108, 100,
      101, 114, 73, 100, 34, 58, 34, 70, 34, 125, 44] ++ tail
  let scope (tail : Bytes) : Bytes :=
    (([123] : Bytes) ++ (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"folderId\"" ++ (([58] : Bytes) ++ (literal "\"F\"" ++ (([125] : Bytes) ++
      (([44] : Bytes) ++ tail)))))))))
  let flatPage (tail : Bytes) : Bytes :=
    [34, 112, 97, 103, 101, 34, 58, 123, 34, 112, 97, 103, 101, 83, 105,
      122, 101, 34, 58, 49, 125, 125] ++ tail
  let page (tail : Bytes) : Bytes :=
    (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\""
      ++ (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      tail))))))))
  have source : List.drop 0 (fixtureBytes Fixture.tasksSize) =
      flatScope (flatPage []) := rfl
  have scopeBytes (tail : Bytes) : flatScope tail = scope tail := rfl
  have pageBytes (tail : Bytes) : flatPage tail = page tail := rfl
  have expanded : flatScope (flatPage []) = scope (page []) :=
    (scopeBytes (flatPage [])).trans (congrArg scope (pageBytes []))
  exact Eq.trans source expanded

private theorem wrFSizeSuffix1 :
    List.drop 1 (fixtureBytes Fixture.tasksSize) =
      (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"folderId\"" ++
        (([58] : Bytes) ++ (literal "\"F\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++
        (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++
        (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++
        ([] : Bytes))))))))))))))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFSizeSuffix0 rfl

private theorem wrFSizeSuffix8 :
    List.drop 8 (fixtureBytes Fixture.tasksSize) =
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"folderId\"" ++ (([58] : Bytes) ++
        (literal "\"F\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++
        (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++
        (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))))))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFSizeSuffix1 rfl

private theorem wrFSizeSuffix9 :
    List.drop 9 (fixtureBytes Fixture.tasksSize) =
      (([123] : Bytes) ++ (literal "\"folderId\"" ++ (([58] : Bytes) ++ (literal "\"F\"" ++
        (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++
        (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++
        (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))))))))))) :=
  wrFDropChunk (a := 8) (raw := [58]) wrFSizeSuffix8 rfl

private theorem wrFSizeSuffix10 :
    List.drop 10 (fixtureBytes Fixture.tasksSize) =
      (literal "\"folderId\"" ++ (([58] : Bytes) ++ (literal "\"F\"" ++ (([125] : Bytes) ++
        (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++
        (([125] : Bytes) ++ ([] : Bytes)))))))))))))) :=
  wrFDropChunk (a := 9) (raw := [123]) wrFSizeSuffix9 rfl

private theorem wrFSizeSuffix20 :
    List.drop 20 (fixtureBytes Fixture.tasksSize) =
      (([58] : Bytes) ++ (literal "\"F\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\""
        ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++
        (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))))))))) :=
  wrFDropChunk (a := 10) (raw := (literal "\"folderId\"")) wrFSizeSuffix10 rfl

private theorem wrFSizeSuffix21 :
    List.drop 21 (fixtureBytes Fixture.tasksSize) =
      (literal "\"F\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes)
        ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++
        (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))) :=
  wrFDropChunk (a := 20) (raw := [58]) wrFSizeSuffix20 rfl

private theorem wrFSizeSuffix24 :
    List.drop 24 (fixtureBytes Fixture.tasksSize) =
      (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes)
        ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++
        (([125] : Bytes) ++ ([] : Bytes))))))))))) :=
  wrFDropChunk (a := 21) (raw := (literal "\"F\"")) wrFSizeSuffix21 rfl

private theorem wrFSizeSuffix25 :
    List.drop 25 (fixtureBytes Fixture.tasksSize) =
      (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++
        (([125] : Bytes) ++ ([] : Bytes)))))))))) :=
  wrFDropChunk (a := 24) (raw := [125]) wrFSizeSuffix24 rfl

private theorem wrFSizeSuffix26 :
    List.drop 26 (fixtureBytes Fixture.tasksSize) =
      (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++
        (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++
        ([] : Bytes))))))))) :=
  wrFDropChunk (a := 25) (raw := [44]) wrFSizeSuffix25 rfl

private theorem wrFSizeSuffix32 :
    List.drop 32 (fixtureBytes Fixture.tasksSize) =
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++
        (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))) :=
  wrFDropChunk (a := 26) (raw := (literal "\"page\"")) wrFSizeSuffix26 rfl

private theorem wrFSizeSuffix33 :
    List.drop 33 (fixtureBytes Fixture.tasksSize) =
      (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++
        (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))) :=
  wrFDropChunk (a := 32) (raw := [58]) wrFSizeSuffix32 rfl

private theorem wrFSizeSuffix34 :
    List.drop 34 (fixtureBytes Fixture.tasksSize) =
      (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++
        (([125] : Bytes) ++ ([] : Bytes)))))) :=
  wrFDropChunk (a := 33) (raw := [123]) wrFSizeSuffix33 rfl

private theorem wrFSizeSuffix44 :
    List.drop 44 (fixtureBytes Fixture.tasksSize) =
      (([58] : Bytes) ++ (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))) :=
  wrFDropChunk (a := 34) (raw := (literal "\"pageSize\"")) wrFSizeSuffix34 rfl

private theorem wrFSizeSuffix45 :
    List.drop 45 (fixtureBytes Fixture.tasksSize) =
      (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 44) (raw := [58]) wrFSizeSuffix44 rfl

private theorem wrFSizeSuffix46 :
    List.drop 46 (fixtureBytes Fixture.tasksSize) =
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 45) (raw := [49]) wrFSizeSuffix45 rfl

private theorem wrFSizeSuffix47 :
    List.drop 47 (fixtureBytes Fixture.tasksSize) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 46) (raw := [125]) wrFSizeSuffix46 rfl

private theorem wrFSizeSuffix48 :
    List.drop 48 (fixtureBytes Fixture.tasksSize) =
      ([] : Bytes) :=
  wrFDropChunk (a := 47) (raw := [125]) wrFSizeSuffix47 rfl

private theorem wrFrontSizeKeyRaw1 : (literal "\"scope\"") = keyToken "scope" := rfl

private theorem wrFrontSizeColonTail8 :
    List.drop 8 (fixtureBytes Fixture.tasksSize) = 58 :: (List.drop 9 (fixtureBytes Fixture.tasksSize)) :=
  wrFrontSizeDropJoin (raw := [58]) wrFSizeSuffix8 wrFSizeSuffix9

private theorem wrFrontSizeKeyRaw10 : (literal "\"folderId\"") = keyToken "folderId" := rfl

private theorem wrFrontSizeColonTail20 :
    List.drop 20 (fixtureBytes Fixture.tasksSize) = 58 :: (List.drop 21 (fixtureBytes Fixture.tasksSize)) :=
  wrFrontSizeDropJoin (raw := [58]) wrFSizeSuffix20 wrFSizeSuffix21

private theorem wrFrontSizeKeyRaw26 : (literal "\"page\"") = keyToken "page" := rfl

private theorem wrFrontSizeColonTail32 :
    List.drop 32 (fixtureBytes Fixture.tasksSize) = 58 :: (List.drop 33 (fixtureBytes Fixture.tasksSize)) :=
  wrFrontSizeDropJoin (raw := [58]) wrFSizeSuffix32 wrFSizeSuffix33

private theorem wrFrontSizeKeyRaw34 : (literal "\"pageSize\"") = keyToken "pageSize" := rfl

private theorem wrFrontSizeColonTail44 :
    List.drop 44 (fixtureBytes Fixture.tasksSize) = 58 :: (List.drop 45 (fixtureBytes Fixture.tasksSize)) :=
  wrFrontSizeDropJoin (raw := [58]) wrFSizeSuffix44 wrFSizeSuffix45

private theorem wrFSize0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksSize)))
        :=
  wrFStep (wrFrontSizeDropJoin (raw := [123]) wrFSizeSuffix0 wrFSizeSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.tasksSize))).1

private theorem wrFSize1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
        (fixtureBytes Fixture.tasksSize))) := by
  have rawStep : (List.drop 1 (fixtureBytes Fixture.tasksSize)) = (literal "\"scope\"") ++ (List.drop 8
    (fixtureBytes Fixture.tasksSize)) :=
    wrFrontSizeDropJoin (raw := (literal "\"scope\"")) wrFSizeSuffix1 wrFSizeSuffix8
  have before : (List.drop 1 (fixtureBytes Fixture.tasksSize)) = keyToken "scope" ++ (58 :: (List.drop 9
    (fixtureBytes Fixture.tasksSize))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 8
      (fixtureBytes Fixture.tasksSize)))
      wrFrontSizeKeyRaw1).trans (congrArg (fun z : Bytes => keyToken "scope" ++ z)
        wrFrontSizeColonTail8))
  have stepped := wrFStep before wrFrontSizeColonTail8
    (nextLiteralKey "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.tasksSize))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 1⟩ (List.drop 8 (fixtureBytes Fixture.tasksSize))))
      wrFrontSizeKeyRaw1.symm)

private theorem wrFSize8 :
    next ⟨8, List.drop 8 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksSize))) :=
  wrFStep wrFrontSizeColonTail8 rfl
    (nextBracesAndSeparators 8 (List.drop 9 (fixtureBytes Fixture.tasksSize))).2.2.1

private theorem wrFSize9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksSize)))
        :=
  wrFStep (wrFrontSizeDropJoin (raw := [123]) wrFSizeSuffix9 wrFSizeSuffix10) rfl
    (nextBracesAndSeparators 9 (List.drop 10 (fixtureBytes Fixture.tasksSize))).1

private theorem wrFSize10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"folderId\"") 10) (List.drop 20
        (fixtureBytes Fixture.tasksSize))) := by
  have rawStep : (List.drop 10 (fixtureBytes Fixture.tasksSize)) = (literal "\"folderId\"") ++
    (List.drop 20 (fixtureBytes Fixture.tasksSize)) :=
    wrFrontSizeDropJoin (raw := (literal "\"folderId\"")) wrFSizeSuffix10 wrFSizeSuffix20
  have before : (List.drop 10 (fixtureBytes Fixture.tasksSize)) = keyToken "folderId" ++ (58 ::
    (List.drop 21 (fixtureBytes Fixture.tasksSize))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 20
      (fixtureBytes Fixture.tasksSize)))
      wrFrontSizeKeyRaw10).trans (congrArg (fun z : Bytes => keyToken "folderId" ++ z)
        wrFrontSizeColonTail20))
  have stepped := wrFStep before wrFrontSizeColonTail20
    (nextLiteralKey "folderId" wrFKeyFolderId 10 (List.drop 21 (fixtureBytes Fixture.tasksSize))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 10⟩ (List.drop 20 (fixtureBytes Fixture.tasksSize))))
      wrFrontSizeKeyRaw10.symm)

private theorem wrFSize20 :
    next ⟨20, List.drop 20 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 20) (List.drop 21 (fixtureBytes Fixture.tasksSize))) :=
  wrFStep wrFrontSizeColonTail20 rfl
    (nextBracesAndSeparators 20 (List.drop 21 (fixtureBytes Fixture.tasksSize))).2.2.1

private theorem wrFSizeScan21 :
    scanQ (literal "\"F\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++
      (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))) = some
      ((literal "\"F\""), (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes)
      ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))) := by
  have scanned (tail : Bytes) : scanQ (literal "\"F\"" ++ tail) =
      some (literal "\"F\"", tail) := rfl
  exact scanned (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes)
      ++ (([123] : Bytes) ++ (literal "\"pageSize\"" ++ (([58] : Bytes) ++ (([49] : Bytes) ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))

private theorem wrFSize21 :
    next ⟨21, List.drop 21 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24
        (fixtureBytes Fixture.tasksSize))) :=
  wrFStep wrFSizeSuffix21 wrFSizeSuffix24
    (wrFQuotedStep 21 ((literal "\"F\"").drop 1) _ wrFSizeScan21)

private theorem wrFSize24 :
    next ⟨24, List.drop 24 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 24) (List.drop 25
        (fixtureBytes Fixture.tasksSize))) :=
  wrFStep (wrFrontSizeDropJoin (raw := [125]) wrFSizeSuffix24 wrFSizeSuffix25) rfl
    (nextBracesAndSeparators 24 (List.drop 25 (fixtureBytes Fixture.tasksSize))).2.1

private theorem wrFSize25 :
    next ⟨25, List.drop 25 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 (fixtureBytes Fixture.tasksSize))) :=
  wrFStep (wrFrontSizeDropJoin (raw := [44]) wrFSizeSuffix25 wrFSizeSuffix26) rfl
    (nextBracesAndSeparators 25 (List.drop 26 (fixtureBytes Fixture.tasksSize))).2.2.2

private theorem wrFSize26 :
    next ⟨26, List.drop 26 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"page\"") 26) (List.drop 32
        (fixtureBytes Fixture.tasksSize))) := by
  have rawStep : (List.drop 26 (fixtureBytes Fixture.tasksSize)) = (literal "\"page\"") ++ (List.drop 32
    (fixtureBytes Fixture.tasksSize)) :=
    wrFrontSizeDropJoin (raw := (literal "\"page\"")) wrFSizeSuffix26 wrFSizeSuffix32
  have before : (List.drop 26 (fixtureBytes Fixture.tasksSize)) = keyToken "page" ++ (58 :: (List.drop
    33 (fixtureBytes Fixture.tasksSize))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 32
      (fixtureBytes Fixture.tasksSize)))
      wrFrontSizeKeyRaw26).trans (congrArg (fun z : Bytes => keyToken "page" ++ z)
        wrFrontSizeColonTail32))
  have stepped := wrFStep before wrFrontSizeColonTail32
    (nextLiteralKey "page" wrFKeyPage 26 (List.drop 33 (fixtureBytes Fixture.tasksSize))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 26⟩ (List.drop 32 (fixtureBytes Fixture.tasksSize))))
      wrFrontSizeKeyRaw26.symm)

private theorem wrFSize32 :
    next ⟨32, List.drop 32 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 32) (List.drop 33 (fixtureBytes Fixture.tasksSize))) :=
  wrFStep wrFrontSizeColonTail32 rfl
    (nextBracesAndSeparators 32 (List.drop 33 (fixtureBytes Fixture.tasksSize))).2.2.1

private theorem wrFSize33 :
    next ⟨33, List.drop 33 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34 (fixtureBytes Fixture.tasksSize)))
        :=
  wrFStep (wrFrontSizeDropJoin (raw := [123]) wrFSizeSuffix33 wrFSizeSuffix34) rfl
    (nextBracesAndSeparators 33 (List.drop 34 (fixtureBytes Fixture.tasksSize))).1

private theorem wrFSize34 :
    next ⟨34, List.drop 34 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"pageSize\"") 34) (List.drop 44
        (fixtureBytes Fixture.tasksSize))) := by
  have rawStep : (List.drop 34 (fixtureBytes Fixture.tasksSize)) = (literal "\"pageSize\"") ++
    (List.drop 44 (fixtureBytes Fixture.tasksSize)) :=
    wrFrontSizeDropJoin (raw := (literal "\"pageSize\"")) wrFSizeSuffix34 wrFSizeSuffix44
  have before : (List.drop 34 (fixtureBytes Fixture.tasksSize)) = keyToken "pageSize" ++ (58 ::
    (List.drop 45 (fixtureBytes Fixture.tasksSize))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 44
      (fixtureBytes Fixture.tasksSize)))
      wrFrontSizeKeyRaw34).trans (congrArg (fun z : Bytes => keyToken "pageSize" ++ z)
        wrFrontSizeColonTail44))
  have stepped := wrFStep before wrFrontSizeColonTail44
    (nextLiteralKey "pageSize" wrFKeyPageSize 34 (List.drop 45 (fixtureBytes Fixture.tasksSize))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 34⟩ (List.drop 44 (fixtureBytes Fixture.tasksSize))))
      wrFrontSizeKeyRaw34.symm)

private theorem wrFSize44 :
    next ⟨44, List.drop 44 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 44) (List.drop 45 (fixtureBytes Fixture.tasksSize))) :=
  wrFStep wrFrontSizeColonTail44 rfl
    (nextBracesAndSeparators 44 (List.drop 45 (fixtureBytes Fixture.tasksSize))).2.2.1

private theorem wrFSizeDecimal45 :
    next ⟨45, (([49] : Bytes) ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))⟩ = .success
      (tokenLook ⟨.integer, [49], 45⟩ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) ∧
    wireInteger [49] = true ∧ coreInt [49] = some (.integer 1) :=
  nextPageDecimal 1 (by decide) (by decide) 45 (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))
    (wrJPageCloseEnd (([125] : Bytes) ++ ([] : Bytes)))

private theorem wrFSize45 :
    next ⟨45, List.drop 45 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.integer [49] 45) (List.drop 46 (fixtureBytes Fixture.tasksSize))) :=
  wrFStep wrFSizeSuffix45 wrFSizeSuffix46
    wrFSizeDecimal45.1

private theorem wrFSize46 :
    next ⟨46, (fixtureBytes .tasksSize).drop 46⟩ =
      .success (tokenLook ⟨.closeBrace, [125], 46⟩ ((fixtureBytes .tasksSize).drop 47)) :=
  wrFStep (wrFrontSizeDropJoin (raw := [125]) wrFSizeSuffix46 wrFSizeSuffix47) rfl
    (nextBracesAndSeparators 46 (List.drop 47 (fixtureBytes Fixture.tasksSize))).2.1

private theorem wrFSize47 :
    next ⟨47, List.drop 47 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 47) []) :=
  wrFStep wrFSizeSuffix47 rfl
    (nextBracesAndSeparators 47 []).2.1

private theorem wrFSize48 :
    next ⟨48, List.drop 48 (fixtureBytes Fixture.tasksSize)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 48) [] (some TokenError.eof)) :=
  wrFStep wrFSizeSuffix48 rfl (nextEnd 48 []).1

private theorem wrFrontSizeAfter1 :
    next (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.str, (literal "\"scope\""), 1⟩
  have stopAt : tok.stop = 8 := rfl
  change next (C.mk tok.stop (List.drop 8 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 8 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize8

private theorem wrFrontSizeAfter8 :
    next (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.colon, [58], 8⟩
  have stopAt : tok.stop = 9 := rfl
  change next (C.mk tok.stop (List.drop 9 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 9 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize9

private theorem wrFrontSizeAfter10 :
    next (tokenLook (Tok.mk K.str (literal "\"folderId\"") 10) (List.drop 20 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.colon [58] 20) (List.drop 21 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.str, (literal "\"folderId\""), 10⟩
  have stopAt : tok.stop = 20 := rfl
  change next (C.mk tok.stop (List.drop 20 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 20 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize20

private theorem wrFrontSizeAfter20 :
    next (tokenLook (Tok.mk K.colon [58] 20) (List.drop 21 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.colon, [58], 20⟩
  have stopAt : tok.stop = 21 := rfl
  change next (C.mk tok.stop (List.drop 21 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 21 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize21

private theorem wrFrontSizeAfter24 :
    next (tokenLook (Tok.mk K.closeBrace [125] 24) (List.drop 25 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.closeBrace, [125], 24⟩
  have stopAt : tok.stop = 25 := rfl
  change next (C.mk tok.stop (List.drop 25 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 25 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize25

private theorem wrFrontSizeAfter25 :
    next (tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.str (literal "\"page\"") 26) (List.drop 32 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.comma, [44], 25⟩
  have stopAt : tok.stop = 26 := rfl
  change next (C.mk tok.stop (List.drop 26 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 26 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize26

private theorem wrFrontSizeAfter26 :
    next (tokenLook (Tok.mk K.str (literal "\"page\"") 26) (List.drop 32 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.colon [58] 32) (List.drop 33 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.str, (literal "\"page\""), 26⟩
  have stopAt : tok.stop = 32 := rfl
  change next (C.mk tok.stop (List.drop 32 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 32 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize32

private theorem wrFrontSizeAfter32 :
    next (tokenLook (Tok.mk K.colon [58] 32) (List.drop 33 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.colon, [58], 32⟩
  have stopAt : tok.stop = 33 := rfl
  change next (C.mk tok.stop (List.drop 33 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 33 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize33

private theorem wrFrontSizeAfter34 :
    next (tokenLook (Tok.mk K.str (literal "\"pageSize\"") 34) (List.drop 44 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.colon [58] 44) (List.drop 45 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.str, (literal "\"pageSize\""), 34⟩
  have stopAt : tok.stop = 44 := rfl
  change next (C.mk tok.stop (List.drop 44 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 44 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize44

private theorem wrFrontSizeAfter44 :
    next (tokenLook (Tok.mk K.colon [58] 44) (List.drop 45 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.integer [49] 45) (List.drop 46 (fixtureBytes Fixture.tasksSize))) := by
  let tok : Tok := ⟨.colon, [58], 44⟩
  have stopAt : tok.stop = 45 := rfl
  change next (C.mk tok.stop (List.drop 45 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 45 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize45

private theorem wrFrontSizeAfter46 :
    next (tokenLook (Tok.mk K.closeBrace [125] 46) (List.drop 47 (fixtureBytes Fixture.tasksSize))).after =
      .success (tokenLook (Tok.mk K.closeBrace [125] 47) []) := by
  let tok : Tok := ⟨.closeBrace, [125], 46⟩
  have stopAt : tok.stop = 47 := rfl
  change next (C.mk tok.stop (List.drop 47 (fixtureBytes Fixture.tasksSize))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 47 (fixtureBytes Fixture.tasksSize)))) stopAt).trans
    wrFSize47

private theorem wrFrontSizeAfter47 :
    next (tokenLook (Tok.mk K.closeBrace [125] 47) []).after =
      .success (tokenLook (Tok.mk K.eof [] 48) [] (some TokenError.eof)) := by
  let tok : Tok := ⟨.closeBrace, [125], 47⟩
  have stopAt : tok.stop = 48 := rfl
  change next (C.mk tok.stop ([] : Bytes)) = _
  have stepped : next (C.mk 48 ([] : Bytes)) = .success (tokenLook (Tok.mk K.eof [] 48) [] (some TokenError.eof)) :=
    (congrArg (fun tail : Bytes => next (C.mk 48 tail)) wrFSizeSuffix48).symm.trans
      wrFSize48
  exact (congrArg (fun a : Nat => next (C.mk a ([] : Bytes))) stopAt).trans
    stepped

-- Consume only the displayed successors of q at each reader join.
private theorem wrFrontSizeAtom21 (q : Nat) :
    wireValue (q + 1) 2 2 (tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨3, 2, []⟩, ⟨24, List.drop 24 (fixtureBytes Fixture.tasksSize)⟩) ∧
    coreValue (q + 1) 2 (tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24
      (fixtureBytes Fixture.tasksSize))) = .success
      (.str (literal "F"), ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 24) (List.drop 25
        (fixtureBytes Fixture.tasksSize)))) :=
  stringPasses q 2 2 21 (literal "\"F\"") (literal "F") (List.drop 24 (fixtureBytes Fixture.tasksSize))
    (tokenLook (Tok.mk K.closeBrace [125] 24) (List.drop 25 (fixtureBytes Fixture.tasksSize)))
    (by decide) wrFStringFWire wrFStringFCore wrFSize24

private theorem wrFSizeAtom21 :
    wireValue 45 2 2 (tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨3, 2, []⟩, ⟨24, List.drop 24 (fixtureBytes Fixture.tasksSize)⟩) ∧
    coreValue 45 2 (tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24
      (fixtureBytes Fixture.tasksSize))) = .success
      (.str (literal "F"), ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 24) (List.drop 25
        (fixtureBytes Fixture.tasksSize)))) :=
  wrFrontSizeAtom21 44

private theorem wrFrontSizeWire9 (q : Nat) :
    wireValue (q + 3) 1 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨3, 2, [namedEvent 2 "folderId" 1]⟩, ⟨25, List.drop 25 (fixtureBytes Fixture.tasksSize)⟩) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"folderId\"") 10) (List.drop 20
    (fixtureBytes Fixture.tasksSize))
  let at20 : Look := tokenLook (Tok.mk K.colon [58] 20) (List.drop 21 (fixtureBytes Fixture.tasksSize))
  let at21 : Look := tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24
    (fixtureBytes Fixture.tasksSize))
  let at24 : Look := tokenLook (Tok.mk K.closeBrace [125] 24) (List.drop 25
    (fixtureBytes Fixture.tasksSize))
  have key10 : wireKey at10 [] = .success (literal "folderId") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 10⟩
      (List.drop 20 (fixtureBytes Fixture.tasksSize))) []) wrFrontSizeKeyRaw10).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "folderId", 10⟩ z)
        []) wrFrontSizeColonTail20).trans
        (wrFKeyAccepted "folderId" wrFKeyFolderId 10 (List.drop 21 (fixtureBytes Fixture.tasksSize)) []
          (by decide) (by decide)))
  have members10 := wireLastMember (q + 1) 2 2 []
    at10 at20 at21 at24 (literal "folderId")
    ⟨3, 2, []⟩ ⟨24, List.drop 24 (fixtureBytes Fixture.tasksSize)⟩
    key10 wrFrontSizeAfter10 rfl wrFrontSizeAfter20 (wrFrontSizeAtom21 q).1 wrFSize24 rfl
  exact wireNonemptyObject (q + 2) 1 1 9 (List.drop 10 (fixtureBytes Fixture.tasksSize)) at10
    ⟨3, 2, [namedEvent 2 "folderId" 1]⟩ ⟨25, List.drop 25 (fixtureBytes Fixture.tasksSize)⟩
    (by decide) (by decide) wrFSize10 (by decide) members10

private theorem wrFSizeWire9 :
    wireValue 47 1 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨3, 2, [namedEvent 2 "folderId" 1]⟩, ⟨25, List.drop 25 (fixtureBytes Fixture.tasksSize)⟩) :=
  wrFrontSizeWire9 44

private theorem wrFrontSizeCore9 (q : Nat) :
    coreValue (q + 3) 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksSize))) = .success
      (.obj [((literal "folderId"), .str (literal "F"))], ⟨1, 2, [namedEvent 2 "folderId" 1]⟩,
        (tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 (fixtureBytes Fixture.tasksSize)))) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"folderId\"") 10) (List.drop 20
    (fixtureBytes Fixture.tasksSize))
  let at20 : Look := tokenLook (Tok.mk K.colon [58] 20) (List.drop 21 (fixtureBytes Fixture.tasksSize))
  let at21 : Look := tokenLook (Tok.mk K.str (literal "\"F\"") 21) (List.drop 24
    (fixtureBytes Fixture.tasksSize))
  let at24 : Look := tokenLook (Tok.mk K.closeBrace [125] 24) (List.drop 25
    (fixtureBytes Fixture.tasksSize))
  let at25 : Look := tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 (fixtureBytes Fixture.tasksSize))
  have key10 : coreRead at10.token.raw = some (literal "folderId") :=
    (congrArg coreRead wrFrontSizeKeyRaw10).trans
      (nextLiteralKey "folderId" wrFKeyFolderId 10 []).2.2
  have members10 := coreLastMember (q + 1) 2 [] false
    at10 at20 at21 at24 (literal "folderId") (.str (literal "F"))
    ⟨2, 2, []⟩
    rfl key10 wrFrontSizeAfter10 rfl wrFrontSizeAfter20 (wrFrontSizeAtom21 q).2
    rfl (by decide)
  exact coreObject (q + 2) 1 9 (List.drop 10 (fixtureBytes Fixture.tasksSize)) at10 at24 at25
    [((literal "folderId"), .str (literal "F"))] 2 [namedEvent 2 "folderId" 1]
    (by decide) wrFSize10 members10 rfl wrFrontSizeAfter24

private theorem wrFSizeCore9 :
    coreValue 47 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksSize))) = .success
      (.obj [((literal "folderId"), .str (literal "F"))], ⟨1, 2, [namedEvent 2 "folderId" 1]⟩,
        (tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 (fixtureBytes Fixture.tasksSize)))) :=
  wrFrontSizeCore9 44

private theorem wrFrontSizeAtom45 (q : Nat) :
    wireValue (q + 1) 2 4 (tokenLook (Tok.mk K.integer [49] 45) (List.drop 46
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨5, 2, []⟩, ⟨46, List.drop 46 (fixtureBytes Fixture.tasksSize)⟩) ∧
    coreValue (q + 1) 2 (tokenLook (Tok.mk K.integer [49] 45) (List.drop 46
      (fixtureBytes Fixture.tasksSize))) = .success
      (.integer 1, ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 46) (List.drop 47
        (fixtureBytes Fixture.tasksSize)))) :=
  integerPasses q 2 4 45 [49] (List.drop 46 (fixtureBytes Fixture.tasksSize)) 1 (tokenLook (Tok.mk
    K.closeBrace [125] 46) (List.drop 47 (fixtureBytes Fixture.tasksSize)))
    (by decide) wrFSizeDecimal45.2.1 wrFSizeDecimal45.2.2 wrFSize46

private theorem wrFSizeAtom45 :
    wireValue 44 2 4 (tokenLook (Tok.mk K.integer [49] 45) (List.drop 46
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨5, 2, []⟩, ⟨46, List.drop 46 (fixtureBytes Fixture.tasksSize)⟩) ∧
    coreValue 44 2 (tokenLook (Tok.mk K.integer [49] 45) (List.drop 46
      (fixtureBytes Fixture.tasksSize))) = .success
      (.integer 1, ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 46) (List.drop 47
        (fixtureBytes Fixture.tasksSize)))) :=
  wrFrontSizeAtom45 43

private theorem wrFrontSizeWire33 (q : Nat) :
    wireValue (q + 3) 1 3 (tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨5, 2, [namedEvent 2 "pageSize" 1]⟩, ⟨47, List.drop 47 (fixtureBytes Fixture.tasksSize)⟩) := by
  let at34 : Look := tokenLook (Tok.mk K.str (literal "\"pageSize\"") 34) (List.drop 44
    (fixtureBytes Fixture.tasksSize))
  let at44 : Look := tokenLook (Tok.mk K.colon [58] 44) (List.drop 45 (fixtureBytes Fixture.tasksSize))
  let at45 : Look := tokenLook (Tok.mk K.integer [49] 45) (List.drop 46
    (fixtureBytes Fixture.tasksSize))
  let at46 : Look := tokenLook (Tok.mk K.closeBrace [125] 46) (List.drop 47
    (fixtureBytes Fixture.tasksSize))
  have key34 : wireKey at34 [] = .success (literal "pageSize") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 34⟩
      (List.drop 44 (fixtureBytes Fixture.tasksSize))) []) wrFrontSizeKeyRaw34).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "pageSize", 34⟩ z)
        []) wrFrontSizeColonTail44).trans
        (wrFKeyAccepted "pageSize" wrFKeyPageSize 34 (List.drop 45 (fixtureBytes Fixture.tasksSize)) []
          (by decide) (by decide)))
  have members34 := wireLastMember (q + 1) 2 4 []
    at34 at44 at45 at46 (literal "pageSize")
    ⟨5, 2, []⟩ ⟨46, List.drop 46 (fixtureBytes Fixture.tasksSize)⟩
    key34 wrFrontSizeAfter34 rfl wrFrontSizeAfter44 (wrFrontSizeAtom45 q).1 wrFSize46 rfl
  exact wireNonemptyObject (q + 2) 1 3 33 (List.drop 34 (fixtureBytes Fixture.tasksSize)) at34
    ⟨5, 2, [namedEvent 2 "pageSize" 1]⟩ ⟨47, List.drop 47 (fixtureBytes Fixture.tasksSize)⟩
    (by decide) (by decide) wrFSize34 (by decide) members34

private theorem wrFSizeWire33 :
    wireValue 46 1 3 (tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨5, 2, [namedEvent 2 "pageSize" 1]⟩, ⟨47, List.drop 47 (fixtureBytes Fixture.tasksSize)⟩) :=
  wrFrontSizeWire33 43

private theorem wrFrontSizeCore33 (q : Nat) :
    coreValue (q + 3) 1 (tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34
      (fixtureBytes Fixture.tasksSize))) = .success
      (.obj [((literal "pageSize"), .integer 1)], ⟨1, 2, [namedEvent 2 "pageSize" 1]⟩, (tokenLook
        (Tok.mk K.closeBrace [125] 47) [])) := by
  let at34 : Look := tokenLook (Tok.mk K.str (literal "\"pageSize\"") 34) (List.drop 44
    (fixtureBytes Fixture.tasksSize))
  let at44 : Look := tokenLook (Tok.mk K.colon [58] 44) (List.drop 45 (fixtureBytes Fixture.tasksSize))
  let at45 : Look := tokenLook (Tok.mk K.integer [49] 45) (List.drop 46
    (fixtureBytes Fixture.tasksSize))
  let at46 : Look := tokenLook (Tok.mk K.closeBrace [125] 46) (List.drop 47
    (fixtureBytes Fixture.tasksSize))
  let at47 : Look := tokenLook (Tok.mk K.closeBrace [125] 47) []
  have key34 : coreRead at34.token.raw = some (literal "pageSize") :=
    (congrArg coreRead wrFrontSizeKeyRaw34).trans
      (nextLiteralKey "pageSize" wrFKeyPageSize 34 []).2.2
  have members34 := coreLastMember (q + 1) 2 [] false
    at34 at44 at45 at46 (literal "pageSize") (.integer 1)
    ⟨2, 2, []⟩
    rfl key34 wrFrontSizeAfter34 rfl wrFrontSizeAfter44 (wrFrontSizeAtom45 q).2
    rfl (by decide)
  exact coreObject (q + 2) 1 33 (List.drop 34 (fixtureBytes Fixture.tasksSize)) at34 at46 at47
    [((literal "pageSize"), .integer 1)] 2 [namedEvent 2 "pageSize" 1]
    (by decide) wrFSize34 members34 rfl wrFrontSizeAfter46

private theorem wrFSizeCore33 :
    coreValue 46 1 (tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34
      (fixtureBytes Fixture.tasksSize))) = .success
      (.obj [((literal "pageSize"), .integer 1)], ⟨1, 2, [namedEvent 2 "pageSize" 1]⟩, (tokenLook
        (Tok.mk K.closeBrace [125] 47) [])) :=
  wrFrontSizeCore33 43

private theorem wrFrontSizeWire0 (q : Nat) :
    wireValue (q + 6) 0 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]⟩, ⟨48, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
    (fixtureBytes Fixture.tasksSize))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksSize))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
    (fixtureBytes Fixture.tasksSize))
  let at25 : Look := tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 (fixtureBytes Fixture.tasksSize))
  let at26 : Look := tokenLook (Tok.mk K.str (literal "\"page\"") 26) (List.drop 32
    (fixtureBytes Fixture.tasksSize))
  let at32 : Look := tokenLook (Tok.mk K.colon [58] 32) (List.drop 33 (fixtureBytes Fixture.tasksSize))
  let at33 : Look := tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34
    (fixtureBytes Fixture.tasksSize))
  let at47 : Look := tokenLook (Tok.mk K.closeBrace [125] 47) []
  have key26 : wireKey at26 [(literal "scope")] = .success (literal "page") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 26⟩
      (List.drop 32 (fixtureBytes Fixture.tasksSize))) [(literal "scope")]) wrFrontSizeKeyRaw26).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "page", 26⟩ z)
        [(literal "scope")]) wrFrontSizeColonTail32).trans
        (wrFKeyAccepted "page" wrFKeyPage 26 (List.drop 33 (fixtureBytes Fixture.tasksSize))
          [(literal "scope")]
          (by decide) (by decide)))
  have members26 := wireLastMember (q + 3) 1 3 [(literal "scope")]
    at26 at32 at33 at47 (literal "page")
    ⟨5, 2, [namedEvent 2 "pageSize" 1]⟩ ⟨47, List.drop 47 (fixtureBytes Fixture.tasksSize)⟩
    key26 wrFrontSizeAfter26 rfl wrFrontSizeAfter32 (wrFrontSizeWire33 q) wrFSize47 rfl
  have key1 : wireKey at1 [] = .success (literal "scope") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 1⟩
      (List.drop 8 (fixtureBytes Fixture.tasksSize))) []) wrFrontSizeKeyRaw1).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "scope", 1⟩ z)
        []) wrFrontSizeColonTail8).trans
        (wrFKeyAccepted "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.tasksSize)) []
          (by decide) (by decide)))
  have members1 := wireMoreMembers (q + 4) 1 1 []
    at1 at8 at9 at25 at26 (literal "scope")
    ⟨3, 2, [namedEvent 2 "folderId" 1]⟩ ⟨5, 2, [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1]⟩
    ⟨25, List.drop 25 (fixtureBytes Fixture.tasksSize)⟩ ⟨48, []⟩
    key1 wrFrontSizeAfter1 rfl wrFrontSizeAfter8 (wrFrontSizeWire9 (q + 1)) wrFSize25 rfl
    wrFrontSizeAfter25 members26
  exact wireNonemptyObject (q + 5) 0 0 0 (List.drop 1 (fixtureBytes Fixture.tasksSize)) at1
    ⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]⟩ ⟨48, []⟩
    (by decide) (by decide) wrFSize1 (by decide) members1

private theorem wrFSizeWire0 :
    wireValue 49 0 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksSize))) = .success
      (⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]⟩, ⟨48, []⟩) :=
  wrFrontSizeWire0 43

private theorem wrFrontSizeCore0 (q : Nat) :
    coreValue (q + 6) 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksSize))) = .success
      (.obj [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])], ⟨0, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]⟩, (tokenLook (Tok.mk K.eof [] 48) [] (some TokenError.eof))) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
    (fixtureBytes Fixture.tasksSize))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksSize))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
    (fixtureBytes Fixture.tasksSize))
  let at25 : Look := tokenLook (Tok.mk K.comma [44] 25) (List.drop 26 (fixtureBytes Fixture.tasksSize))
  let at26 : Look := tokenLook (Tok.mk K.str (literal "\"page\"") 26) (List.drop 32
    (fixtureBytes Fixture.tasksSize))
  let at32 : Look := tokenLook (Tok.mk K.colon [58] 32) (List.drop 33 (fixtureBytes Fixture.tasksSize))
  let at33 : Look := tokenLook (Tok.mk K.openBrace [123] 33) (List.drop 34
    (fixtureBytes Fixture.tasksSize))
  let at47 : Look := tokenLook (Tok.mk K.closeBrace [125] 47) []
  let at48 : Look := tokenLook (Tok.mk K.eof [] 48) [] (some TokenError.eof)
  have key26 : coreRead at26.token.raw = some (literal "page") :=
    (congrArg coreRead wrFrontSizeKeyRaw26).trans
      (nextLiteralKey "page" wrFKeyPage 26 []).2.2
  have key1 : coreRead at1.token.raw = some (literal "scope") :=
    (congrArg coreRead wrFrontSizeKeyRaw1).trans
      (nextLiteralKey "scope" wrFKeyScope 1 []).2.2
  have members26 := coreLastMember (q + 3) 1 [((literal "scope"), .obj [((literal "folderId"), .str
    (literal "F"))])] true
    at26 at32 at33 at47 (literal "page") (.obj [((literal "pageSize"), .integer 1)])
    ⟨1, 2, [namedEvent 2 "pageSize" 1]⟩
    rfl key26 wrFrontSizeAfter26 rfl wrFrontSizeAfter32 (wrFrontSizeCore33 q)
    rfl (by decide)
  have members1 := coreMoreMembers (q + 4) 1 [] [((literal "scope"), .obj [((literal "folderId"), .str
    (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])] false false
    at1 at8 at9 at25 at26 at47
    (literal "scope") (.obj [((literal "folderId"), .str (literal "F"))]) ⟨1, 2, [namedEvent 2
      "folderId" 1]⟩ 2 [namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1]
    rfl key1 wrFrontSizeAfter1 rfl wrFrontSizeAfter8 (wrFrontSizeCore9 (q + 1))
    rfl (by decide) wrFrontSizeAfter25 members26
  exact coreObject (q + 5) 0 0 (List.drop 1 (fixtureBytes Fixture.tasksSize)) at1 at47 at48
    [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])] 2 [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]
    (by decide) wrFSize1 members1 rfl wrFrontSizeAfter47

private theorem wrFSizeCore0 :
    coreValue 49 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksSize))) = .success
      (.obj [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])], ⟨0, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "folderId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "pageSize" 1]⟩, (tokenLook (Tok.mk K.eof [] 48) [] (some TokenError.eof))) :=
  wrFrontSizeCore0 43

private theorem wrFSizeHead : List.head? (fixtureBytes Fixture.tasksSize) = some 123 := rfl

private theorem wrFSizeLength : List.length (fixtureBytes Fixture.tasksSize) = 48 := rfl

private theorem wrFSizeCanonical : CanonicalUtf8 (fixtureBytes Fixture.tasksSize) := asciiCanonical
  (fixtureBytes Fixture.tasksSize) rfl

private theorem wrFSizeBound : List.length (fixtureBytes Fixture.tasksSize) ≤ 65536 := by
  rw [wrFSizeLength]
  decide

private theorem fixturePassesTasksSize :
    let b := fixtureBytes .tasksSize
    let walk := fixtureWalk .tasksSize
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksSize⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksSize, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksSize) := by
  have finishAtLength (b : Bytes) (m limit : Nat) (l : Look)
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
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
    (fixtureBytes Fixture.tasksSize))
  have passes := finishAtLength (fixtureBytes Fixture.tasksSize) 48 65536 first (fixtureWalk .tasksSize)
    ⟨0, (fixtureWalk .tasksSize).peak, (fixtureWalk .tasksSize).events⟩
    [((literal "scope"), .obj [((literal "folderId"), .str (literal "F"))]),
        ((literal "page"), .obj [((literal "pageSize"), .integer 1)])]
    wrFSizeLength wrFSizeHead wrFSizeCanonical wrFSizeBound wrFSize0 wrFSizeWire0 wrFSizeCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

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

private theorem wrFrontCursorDropJoin {raw tail : Bytes} {a s : Nat}
    (before : (fixtureBytes Fixture.tasksCursor).drop a = raw ++ tail)
    (following : (fixtureBytes Fixture.tasksCursor).drop s = tail) :
    (fixtureBytes Fixture.tasksCursor).drop a = raw ++ (fixtureBytes Fixture.tasksCursor).drop s :=
  before.trans (congrArg (fun z : Bytes => raw ++ z) following.symm)

private theorem wrFCursorSuffix0 :
    List.drop 0 (fixtureBytes Fixture.tasksCursor) =
      (([123] : Bytes) ++ (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"spaceId\"" ++ (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++
        (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++
        (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))))))))) := by
  let flatScope (tail : Bytes) : Bytes :=
    [123, 34, 115, 99, 111, 112, 101, 34, 58, 123, 34, 115, 112, 97, 99,
      101, 73, 100, 34, 58, 34, 83, 34, 125, 44] ++ tail
  let scope (tail : Bytes) : Bytes :=
    (([123] : Bytes) ++ (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"spaceId\"" ++ (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++
      (([44] : Bytes) ++ tail)))))))))
  let flatPage (tail : Bytes) : Bytes :=
    [34, 112, 97, 103, 101, 34, 58, 123, 34, 110, 101, 120, 116, 80, 97,
      103, 101, 84, 111, 107, 101, 110, 34] ++ tail
  let page (tail : Bytes) : Bytes :=
    (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal
      "\"nextPageToken\"" ++ tail))))
  let flatCursor (tail : Bytes) : Bytes :=
    [58, 34, 97, 92, 34, 98, 92, 92, 99, 34, 125, 125] ++ tail
  let cursor (tail : Bytes) : Bytes :=
    (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes)
      ++ tail))))
  have source : List.drop 0 (fixtureBytes Fixture.tasksCursor) =
      flatScope (flatPage (flatCursor [])) := rfl
  have scopeBytes (tail : Bytes) : flatScope tail = scope tail := rfl
  have pageBytes (tail : Bytes) : flatPage tail = page tail := rfl
  have cursorBytes (tail : Bytes) : flatCursor tail = cursor tail := rfl
  have expanded : flatScope (flatPage (flatCursor [])) = scope (page (cursor [])) :=
    (scopeBytes (flatPage (flatCursor []))).trans
      (congrArg scope ((pageBytes (flatCursor [])).trans (congrArg page (cursorBytes []))))
  exact Eq.trans source expanded

private theorem wrFCursorSuffix1 :
    List.drop 1 (fixtureBytes Fixture.tasksCursor) =
      (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"spaceId\"" ++
        (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++
        (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++
        (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
        ([] : Bytes))))))))))))))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFCursorSuffix0 rfl

private theorem wrFCursorSuffix8 :
    List.drop 8 (fixtureBytes Fixture.tasksCursor) =
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"spaceId\"" ++ (([58] : Bytes) ++
        (literal "\"S\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++
        (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
        (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
        ([] : Bytes)))))))))))))))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFCursorSuffix1 rfl

private theorem wrFCursorSuffix9 :
    List.drop 9 (fixtureBytes Fixture.tasksCursor) =
      (([123] : Bytes) ++ (literal "\"spaceId\"" ++ (([58] : Bytes) ++ (literal "\"S\"" ++
        (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++
        (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
        (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))))))
        :=
  wrFDropChunk (a := 8) (raw := [58]) wrFCursorSuffix8 rfl

private theorem wrFCursorSuffix10 :
    List.drop 10 (fixtureBytes Fixture.tasksCursor) =
      (literal "\"spaceId\"" ++ (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++
        (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++
        (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))))) :=
  wrFDropChunk (a := 9) (raw := [123]) wrFCursorSuffix9 rfl

private theorem wrFCursorSuffix19 :
    List.drop 19 (fixtureBytes Fixture.tasksCursor) =
      (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\""
        ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
        (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))))
        :=
  wrFDropChunk (a := 10) (raw := (literal "\"spaceId\"")) wrFCursorSuffix10 rfl

private theorem wrFCursorSuffix20 :
    List.drop 20 (fixtureBytes Fixture.tasksCursor) =
      (literal "\"S\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes)
        ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
        (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))) :=
  wrFDropChunk (a := 19) (raw := [58]) wrFCursorSuffix19 rfl

private theorem wrFCursorSuffix23 :
    List.drop 23 (fixtureBytes Fixture.tasksCursor) =
      (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes)
        ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++
        (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))))))) :=
  wrFDropChunk (a := 20) (raw := (literal "\"S\"")) wrFCursorSuffix20 rfl

private theorem wrFCursorSuffix24 :
    List.drop 24 (fixtureBytes Fixture.tasksCursor) =
      (([44] : Bytes) ++ (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
        (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++
        (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))) :=
  wrFDropChunk (a := 23) (raw := [125]) wrFCursorSuffix23 rfl

private theorem wrFCursorSuffix25 :
    List.drop 25 (fixtureBytes Fixture.tasksCursor) =
      (literal "\"page\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++
        (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
        ([] : Bytes))))))))) :=
  wrFDropChunk (a := 24) (raw := [44]) wrFCursorSuffix24 rfl

private theorem wrFCursorSuffix31 :
    List.drop 31 (fixtureBytes Fixture.tasksCursor) =
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
        (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))) :=
  wrFDropChunk (a := 25) (raw := (literal "\"page\"")) wrFCursorSuffix25 rfl

private theorem wrFCursorSuffix32 :
    List.drop 32 (fixtureBytes Fixture.tasksCursor) =
      (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\""
        ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))) :=
  wrFDropChunk (a := 31) (raw := [58]) wrFCursorSuffix31 rfl

private theorem wrFCursorSuffix33 :
    List.drop 33 (fixtureBytes Fixture.tasksCursor) =
      (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes)
        ++ (([125] : Bytes) ++ ([] : Bytes)))))) :=
  wrFDropChunk (a := 32) (raw := [123]) wrFCursorSuffix32 rfl

private theorem wrFCursorSuffix48 :
    List.drop 48 (fixtureBytes Fixture.tasksCursor) =
      (([58] : Bytes) ++ (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
        ([] : Bytes))))) :=
  wrFDropChunk (a := 33) (raw := (literal "\"nextPageToken\"")) wrFCursorSuffix33 rfl

private theorem wrFCursorSuffix49 :
    List.drop 49 (fixtureBytes Fixture.tasksCursor) =
      (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 48) (raw := [58]) wrFCursorSuffix48 rfl

private theorem wrFCursorSuffix58 :
    List.drop 58 (fixtureBytes Fixture.tasksCursor) =
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 49) (raw := (literal "\"a\\\"b\\\\c\"")) wrFCursorSuffix49 rfl

private theorem wrFCursorSuffix59 :
    List.drop 59 (fixtureBytes Fixture.tasksCursor) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 58) (raw := [125]) wrFCursorSuffix58 rfl

private theorem wrFCursorSuffix60 :
    List.drop 60 (fixtureBytes Fixture.tasksCursor) =
      ([] : Bytes) :=
  wrFDropChunk (a := 59) (raw := [125]) wrFCursorSuffix59 rfl

private theorem wrFrontCursorKeyRaw1 : (literal "\"scope\"") = keyToken "scope" := rfl

private theorem wrFrontCursorColonTail8 :
    List.drop 8 (fixtureBytes Fixture.tasksCursor) = 58 :: (List.drop 9 (fixtureBytes Fixture.tasksCursor)) :=
  wrFrontCursorDropJoin (raw := [58]) wrFCursorSuffix8 wrFCursorSuffix9

private theorem wrFrontCursorKeyRaw10 : (literal "\"spaceId\"") = keyToken "spaceId" := rfl

private theorem wrFrontCursorColonTail19 :
    List.drop 19 (fixtureBytes Fixture.tasksCursor) = 58 :: (List.drop 20 (fixtureBytes Fixture.tasksCursor)) :=
  wrFrontCursorDropJoin (raw := [58]) wrFCursorSuffix19 wrFCursorSuffix20

private theorem wrFrontCursorKeyRaw25 : (literal "\"page\"") = keyToken "page" := rfl

private theorem wrFrontCursorColonTail31 :
    List.drop 31 (fixtureBytes Fixture.tasksCursor) = 58 :: (List.drop 32 (fixtureBytes Fixture.tasksCursor)) :=
  wrFrontCursorDropJoin (raw := [58]) wrFCursorSuffix31 wrFCursorSuffix32

private theorem wrFrontCursorKeyRaw33 : (literal "\"nextPageToken\"") = keyToken "nextPageToken" := rfl

private theorem wrFrontCursorColonTail48 :
    List.drop 48 (fixtureBytes Fixture.tasksCursor) = 58 :: (List.drop 49 (fixtureBytes Fixture.tasksCursor)) :=
  wrFrontCursorDropJoin (raw := [58]) wrFCursorSuffix48 wrFCursorSuffix49

private theorem wrFCursor0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.tasksCursor)))
        :=
  wrFStep (wrFrontCursorDropJoin (raw := [123]) wrFCursorSuffix0 wrFCursorSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.tasksCursor))).1

private theorem wrFCursor1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
        (fixtureBytes Fixture.tasksCursor))) := by
  have rawStep : (List.drop 1 (fixtureBytes Fixture.tasksCursor)) = (literal "\"scope\"") ++ (List.drop
    8 (fixtureBytes Fixture.tasksCursor)) :=
    wrFrontCursorDropJoin (raw := (literal "\"scope\"")) wrFCursorSuffix1 wrFCursorSuffix8
  have before : (List.drop 1 (fixtureBytes Fixture.tasksCursor)) = keyToken "scope" ++ (58 :: (List.drop
    9 (fixtureBytes Fixture.tasksCursor))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 8
      (fixtureBytes Fixture.tasksCursor)))
      wrFrontCursorKeyRaw1).trans (congrArg (fun z : Bytes => keyToken "scope" ++ z)
        wrFrontCursorColonTail8))
  have stepped := wrFStep before wrFrontCursorColonTail8
    (nextLiteralKey "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.tasksCursor))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 1⟩ (List.drop 8 (fixtureBytes Fixture.tasksCursor))))
      wrFrontCursorKeyRaw1.symm)

private theorem wrFCursor8 :
    next ⟨8, List.drop 8 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep wrFrontCursorColonTail8 rfl
    (nextBracesAndSeparators 8 (List.drop 9 (fixtureBytes Fixture.tasksCursor))).2.2.1

private theorem wrFCursor9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
        (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep (wrFrontCursorDropJoin (raw := [123]) wrFCursorSuffix9 wrFCursorSuffix10) rfl
    (nextBracesAndSeparators 9 (List.drop 10 (fixtureBytes Fixture.tasksCursor))).1

private theorem wrFCursor10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10) (List.drop 19
        (fixtureBytes Fixture.tasksCursor))) := by
  have rawStep : (List.drop 10 (fixtureBytes Fixture.tasksCursor)) = (literal "\"spaceId\"") ++
    (List.drop 19 (fixtureBytes Fixture.tasksCursor)) :=
    wrFrontCursorDropJoin (raw := (literal "\"spaceId\"")) wrFCursorSuffix10 wrFCursorSuffix19
  have before : (List.drop 10 (fixtureBytes Fixture.tasksCursor)) = keyToken "spaceId" ++ (58 ::
    (List.drop 20 (fixtureBytes Fixture.tasksCursor))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 19
      (fixtureBytes Fixture.tasksCursor)))
      wrFrontCursorKeyRaw10).trans (congrArg (fun z : Bytes => keyToken "spaceId" ++ z)
        wrFrontCursorColonTail19))
  have stepped := wrFStep before wrFrontCursorColonTail19
    (nextLiteralKey "spaceId" wrFKeySpaceId 10 (List.drop 20 (fixtureBytes Fixture.tasksCursor))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 10⟩ (List.drop 19 (fixtureBytes Fixture.tasksCursor))))
      wrFrontCursorKeyRaw10.symm)

private theorem wrFCursor19 :
    next ⟨19, List.drop 19 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 19) (List.drop 20 (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep wrFrontCursorColonTail19 rfl
    (nextBracesAndSeparators 19 (List.drop 20 (fixtureBytes Fixture.tasksCursor))).2.2.1

private theorem wrFCursorScan20 :
    scanQ (literal "\"S\"" ++ (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
      (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))) =
      some ((literal "\"S\""), (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
      (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))) := by
  have scanned (tail : Bytes) : scanQ (literal "\"S\"" ++ tail) =
      some (literal "\"S\"", tail) := rfl
  exact scanned (([125] : Bytes) ++ (([44] : Bytes) ++ (literal "\"page\"" ++
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"nextPageToken\"" ++ (([58] : Bytes) ++
      (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))))))

private theorem wrFCursor20 :
    next ⟨20, List.drop 20 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23
        (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep wrFCursorSuffix20 wrFCursorSuffix23
    (wrFQuotedStep 20 ((literal "\"S\"").drop 1) _ wrFCursorScan20)

private theorem wrFCursor23 :
    next ⟨23, List.drop 23 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24
        (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep (wrFrontCursorDropJoin (raw := [125]) wrFCursorSuffix23 wrFCursorSuffix24) rfl
    (nextBracesAndSeparators 23 (List.drop 24 (fixtureBytes Fixture.tasksCursor))).2.1

private theorem wrFCursor24 :
    next ⟨24, List.drop 24 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.comma [44] 24) (List.drop 25 (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep (wrFrontCursorDropJoin (raw := [44]) wrFCursorSuffix24 wrFCursorSuffix25) rfl
    (nextBracesAndSeparators 24 (List.drop 25 (fixtureBytes Fixture.tasksCursor))).2.2.2

private theorem wrFCursor25 :
    next ⟨25, List.drop 25 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"page\"") 25) (List.drop 31
        (fixtureBytes Fixture.tasksCursor))) := by
  have rawStep : (List.drop 25 (fixtureBytes Fixture.tasksCursor)) = (literal "\"page\"") ++ (List.drop
    31 (fixtureBytes Fixture.tasksCursor)) :=
    wrFrontCursorDropJoin (raw := (literal "\"page\"")) wrFCursorSuffix25 wrFCursorSuffix31
  have before : (List.drop 25 (fixtureBytes Fixture.tasksCursor)) = keyToken "page" ++ (58 :: (List.drop
    32 (fixtureBytes Fixture.tasksCursor))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 31
      (fixtureBytes Fixture.tasksCursor)))
      wrFrontCursorKeyRaw25).trans (congrArg (fun z : Bytes => keyToken "page" ++ z)
        wrFrontCursorColonTail31))
  have stepped := wrFStep before wrFrontCursorColonTail31
    (nextLiteralKey "page" wrFKeyPage 25 (List.drop 32 (fixtureBytes Fixture.tasksCursor))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 25⟩ (List.drop 31 (fixtureBytes Fixture.tasksCursor))))
      wrFrontCursorKeyRaw25.symm)

private theorem wrFCursor31 :
    next ⟨31, List.drop 31 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 31) (List.drop 32 (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep wrFrontCursorColonTail31 rfl
    (nextBracesAndSeparators 31 (List.drop 32 (fixtureBytes Fixture.tasksCursor))).2.2.1

private theorem wrFCursor32 :
    next ⟨32, List.drop 32 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33
        (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep (wrFrontCursorDropJoin (raw := [123]) wrFCursorSuffix32 wrFCursorSuffix33) rfl
    (nextBracesAndSeparators 32 (List.drop 33 (fixtureBytes Fixture.tasksCursor))).1

private theorem wrFCursor33 :
    next ⟨33, List.drop 33 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 33) (List.drop 48
        (fixtureBytes Fixture.tasksCursor))) := by
  have rawStep : (List.drop 33 (fixtureBytes Fixture.tasksCursor)) = (literal "\"nextPageToken\"") ++
    (List.drop 48 (fixtureBytes Fixture.tasksCursor)) :=
    wrFrontCursorDropJoin (raw := (literal "\"nextPageToken\"")) wrFCursorSuffix33 wrFCursorSuffix48
  have before : (List.drop 33 (fixtureBytes Fixture.tasksCursor)) = keyToken "nextPageToken" ++ (58 ::
    (List.drop 49 (fixtureBytes Fixture.tasksCursor))) :=
    rawStep.trans ((congrArg (fun bytes : Bytes => bytes ++ (List.drop 48
      (fixtureBytes Fixture.tasksCursor)))
      wrFrontCursorKeyRaw33).trans (congrArg (fun z : Bytes => keyToken "nextPageToken" ++ z)
        wrFrontCursorColonTail48))
  have stepped := wrFStep before wrFrontCursorColonTail48
    (nextLiteralKey "nextPageToken" wrFKeyNextPageToken 33 (List.drop 49
      (fixtureBytes Fixture.tasksCursor))).1
  exact stepped.trans (congrArg (fun bytes : Bytes =>
    Step.success (tokenLook ⟨.str, bytes, 33⟩ (List.drop 48 (fixtureBytes Fixture.tasksCursor))))
      wrFrontCursorKeyRaw33.symm)

private theorem wrFCursor48 :
    next ⟨48, List.drop 48 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 48) (List.drop 49 (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep wrFrontCursorColonTail48 rfl
    (nextBracesAndSeparators 48 (List.drop 49 (fixtureBytes Fixture.tasksCursor))).2.2.1

private theorem wrFCursorScan49 :
    scanQ (literal "\"a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) = some
      ((literal "\"a\\\"b\\\\c\""), (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) := rfl

private theorem wrFCursor49 :
    next ⟨49, List.drop 49 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58
        (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep wrFCursorSuffix49 wrFCursorSuffix58
    (wrFQuotedStep 49 ((literal "\"a\\\"b\\\\c\"").drop 1) _ wrFCursorScan49)

private theorem wrFCursor58 :
    next ⟨58, List.drop 58 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 58) (List.drop 59
        (fixtureBytes Fixture.tasksCursor))) :=
  wrFStep (wrFrontCursorDropJoin (raw := [125]) wrFCursorSuffix58 wrFCursorSuffix59) rfl
    (nextBracesAndSeparators 58 (List.drop 59 (fixtureBytes Fixture.tasksCursor))).2.1

private theorem wrFCursor59 :
    next ⟨59, List.drop 59 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 59) []) :=
  wrFStep wrFCursorSuffix59 rfl
    (nextBracesAndSeparators 59 []).2.1

private theorem wrFCursor60 :
    next ⟨60, List.drop 60 (fixtureBytes Fixture.tasksCursor)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 60) [] (some TokenError.eof)) :=
  wrFStep wrFCursorSuffix60 rfl (nextEnd 60 []).1

private theorem wrFrontCursorAfter1 :
    next (tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.str, (literal "\"scope\""), 1⟩
  have stopAt : tok.stop = 8 := rfl
  change next (C.mk tok.stop (List.drop 8 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 8 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor8

private theorem wrFrontCursorAfter8 :
    next (tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.colon, [58], 8⟩
  have stopAt : tok.stop = 9 := rfl
  change next (C.mk tok.stop (List.drop 9 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 9 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor9

private theorem wrFrontCursorAfter10 :
    next (tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10) (List.drop 19 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.colon [58] 19) (List.drop 20 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.str, (literal "\"spaceId\""), 10⟩
  have stopAt : tok.stop = 19 := rfl
  change next (C.mk tok.stop (List.drop 19 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 19 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor19

private theorem wrFrontCursorAfter19 :
    next (tokenLook (Tok.mk K.colon [58] 19) (List.drop 20 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.colon, [58], 19⟩
  have stopAt : tok.stop = 20 := rfl
  change next (C.mk tok.stop (List.drop 20 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 20 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor20

private theorem wrFrontCursorAfter23 :
    next (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.comma [44] 24) (List.drop 25 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.closeBrace, [125], 23⟩
  have stopAt : tok.stop = 24 := rfl
  change next (C.mk tok.stop (List.drop 24 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 24 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor24

private theorem wrFrontCursorAfter24 :
    next (tokenLook (Tok.mk K.comma [44] 24) (List.drop 25 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.str (literal "\"page\"") 25) (List.drop 31 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.comma, [44], 24⟩
  have stopAt : tok.stop = 25 := rfl
  change next (C.mk tok.stop (List.drop 25 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 25 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor25

private theorem wrFrontCursorAfter25 :
    next (tokenLook (Tok.mk K.str (literal "\"page\"") 25) (List.drop 31 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.colon [58] 31) (List.drop 32 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.str, (literal "\"page\""), 25⟩
  have stopAt : tok.stop = 31 := rfl
  change next (C.mk tok.stop (List.drop 31 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 31 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor31

private theorem wrFrontCursorAfter31 :
    next (tokenLook (Tok.mk K.colon [58] 31) (List.drop 32 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.colon, [58], 31⟩
  have stopAt : tok.stop = 32 := rfl
  change next (C.mk tok.stop (List.drop 32 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 32 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor32

private theorem wrFrontCursorAfter33 :
    next (tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 33) (List.drop 48 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.colon [58] 48) (List.drop 49 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.str, (literal "\"nextPageToken\""), 33⟩
  have stopAt : tok.stop = 48 := rfl
  change next (C.mk tok.stop (List.drop 48 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 48 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor48

private theorem wrFrontCursorAfter48 :
    next (tokenLook (Tok.mk K.colon [58] 48) (List.drop 49 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58 (fixtureBytes Fixture.tasksCursor))) := by
  let tok : Tok := ⟨.colon, [58], 48⟩
  have stopAt : tok.stop = 49 := rfl
  change next (C.mk tok.stop (List.drop 49 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 49 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor49

private theorem wrFrontCursorAfter58 :
    next (tokenLook (Tok.mk K.closeBrace [125] 58) (List.drop 59 (fixtureBytes Fixture.tasksCursor))).after =
      .success (tokenLook (Tok.mk K.closeBrace [125] 59) []) := by
  let tok : Tok := ⟨.closeBrace, [125], 58⟩
  have stopAt : tok.stop = 59 := rfl
  change next (C.mk tok.stop (List.drop 59 (fixtureBytes Fixture.tasksCursor))) = _
  exact (congrArg (fun a : Nat => next (C.mk a (List.drop 59 (fixtureBytes Fixture.tasksCursor)))) stopAt).trans
    wrFCursor59

private theorem wrFrontCursorAfter59 :
    next (tokenLook (Tok.mk K.closeBrace [125] 59) []).after =
      .success (tokenLook (Tok.mk K.eof [] 60) [] (some TokenError.eof)) := by
  let tok : Tok := ⟨.closeBrace, [125], 59⟩
  have stopAt : tok.stop = 60 := rfl
  change next (C.mk tok.stop ([] : Bytes)) = _
  have stepped : next (C.mk 60 ([] : Bytes)) = .success (tokenLook (Tok.mk K.eof [] 60) [] (some TokenError.eof)) :=
    (congrArg (fun tail : Bytes => next (C.mk 60 tail)) wrFCursorSuffix60).symm.trans
      wrFCursor60
  exact (congrArg (fun a : Nat => next (C.mk a ([] : Bytes))) stopAt).trans
    stepped

-- Consume only the displayed successors of q at each reader join.
private theorem wrFrontCursorAtom20 (q : Nat) :
    wireValue (q + 1) 2 2 (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨3, 2, []⟩, ⟨23, List.drop 23 (fixtureBytes Fixture.tasksCursor)⟩) ∧
    coreValue (q + 1) 2 (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.str (literal "S"), ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24
        (fixtureBytes Fixture.tasksCursor)))) :=
  stringPasses q 2 2 20 (literal "\"S\"") (literal "S") (List.drop 23
    (fixtureBytes Fixture.tasksCursor)) (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24
    (fixtureBytes Fixture.tasksCursor)))
    (by decide) wrFStringSWire wrFStringSCore wrFCursor23

private theorem wrFCursorAtom20 :
    wireValue 57 2 2 (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨3, 2, []⟩, ⟨23, List.drop 23 (fixtureBytes Fixture.tasksCursor)⟩) ∧
    coreValue 57 2 (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.str (literal "S"), ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24
        (fixtureBytes Fixture.tasksCursor)))) :=
  wrFrontCursorAtom20 56

private theorem wrFrontCursorWire9 (q : Nat) :
    wireValue (q + 3) 1 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨3, 2, [namedEvent 2 "spaceId" 1]⟩, ⟨24, List.drop 24 (fixtureBytes Fixture.tasksCursor)⟩) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10) (List.drop 19
    (fixtureBytes Fixture.tasksCursor))
  let at19 : Look := tokenLook (Tok.mk K.colon [58] 19) (List.drop 20
    (fixtureBytes Fixture.tasksCursor))
  let at20 : Look := tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23
    (fixtureBytes Fixture.tasksCursor))
  let at23 : Look := tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24
    (fixtureBytes Fixture.tasksCursor))
  have key10 : wireKey at10 [] = .success (literal "spaceId") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 10⟩
      (List.drop 19 (fixtureBytes Fixture.tasksCursor))) []) wrFrontCursorKeyRaw10).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "spaceId", 10⟩ z)
        []) wrFrontCursorColonTail19).trans
        (wrFKeyAccepted "spaceId" wrFKeySpaceId 10 (List.drop 20 (fixtureBytes Fixture.tasksCursor)) []
          (by decide) (by decide)))
  have members10 := wireLastMember (q + 1) 2 2 []
    at10 at19 at20 at23 (literal "spaceId")
    ⟨3, 2, []⟩ ⟨23, List.drop 23 (fixtureBytes Fixture.tasksCursor)⟩
    key10 wrFrontCursorAfter10 rfl wrFrontCursorAfter19 (wrFrontCursorAtom20 q).1 wrFCursor23 rfl
  exact wireNonemptyObject (q + 2) 1 1 9 (List.drop 10 (fixtureBytes Fixture.tasksCursor)) at10
    ⟨3, 2, [namedEvent 2 "spaceId" 1]⟩ ⟨24, List.drop 24 (fixtureBytes Fixture.tasksCursor)⟩
    (by decide) (by decide) wrFCursor10 (by decide) members10

private theorem wrFCursorWire9 :
    wireValue 59 1 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨3, 2, [namedEvent 2 "spaceId" 1]⟩, ⟨24, List.drop 24 (fixtureBytes Fixture.tasksCursor)⟩) :=
  wrFrontCursorWire9 56

private theorem wrFrontCursorCore9 (q : Nat) :
    coreValue (q + 3) 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.obj [((literal "spaceId"), .str (literal "S"))], ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩, (tokenLook
        (Tok.mk K.comma [44] 24) (List.drop 25 (fixtureBytes Fixture.tasksCursor)))) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10) (List.drop 19
    (fixtureBytes Fixture.tasksCursor))
  let at19 : Look := tokenLook (Tok.mk K.colon [58] 19) (List.drop 20
    (fixtureBytes Fixture.tasksCursor))
  let at20 : Look := tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23
    (fixtureBytes Fixture.tasksCursor))
  let at23 : Look := tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24
    (fixtureBytes Fixture.tasksCursor))
  let at24 : Look := tokenLook (Tok.mk K.comma [44] 24) (List.drop 25
    (fixtureBytes Fixture.tasksCursor))
  have key10 : coreRead at10.token.raw = some (literal "spaceId") :=
    (congrArg coreRead wrFrontCursorKeyRaw10).trans
      (nextLiteralKey "spaceId" wrFKeySpaceId 10 []).2.2
  have members10 := coreLastMember (q + 1) 2 [] false
    at10 at19 at20 at23 (literal "spaceId") (.str (literal "S"))
    ⟨2, 2, []⟩
    rfl key10 wrFrontCursorAfter10 rfl wrFrontCursorAfter19 (wrFrontCursorAtom20 q).2
    rfl (by decide)
  exact coreObject (q + 2) 1 9 (List.drop 10 (fixtureBytes Fixture.tasksCursor)) at10 at23 at24
    [((literal "spaceId"), .str (literal "S"))] 2 [namedEvent 2 "spaceId" 1]
    (by decide) wrFCursor10 members10 rfl wrFrontCursorAfter23

private theorem wrFCursorCore9 :
    coreValue 59 1 (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.obj [((literal "spaceId"), .str (literal "S"))], ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩, (tokenLook
        (Tok.mk K.comma [44] 24) (List.drop 25 (fixtureBytes Fixture.tasksCursor)))) :=
  wrFrontCursorCore9 56

private theorem wrFrontCursorAtom49 (q : Nat) :
    wireValue (q + 1) 2 4 (tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨5, 2, []⟩, ⟨58, List.drop 58 (fixtureBytes Fixture.tasksCursor)⟩) ∧
    coreValue (q + 1) 2 (tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.str (literal "a\"b\\c"), ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 58) (List.drop 59
        (fixtureBytes Fixture.tasksCursor)))) :=
  stringPasses q 2 4 49 (literal "\"a\\\"b\\\\c\"") (literal "a\"b\\c") (List.drop 58
    (fixtureBytes Fixture.tasksCursor)) (tokenLook (Tok.mk K.closeBrace [125] 58) (List.drop 59
    (fixtureBytes Fixture.tasksCursor)))
    (by decide) wrFStringCursorWire wrFStringCursorCore wrFCursor58

private theorem wrFCursorAtom49 :
    wireValue 56 2 4 (tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨5, 2, []⟩, ⟨58, List.drop 58 (fixtureBytes Fixture.tasksCursor)⟩) ∧
    coreValue 56 2 (tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.str (literal "a\"b\\c"), ⟨2, 2, []⟩, (tokenLook (Tok.mk K.closeBrace [125] 58) (List.drop 59
        (fixtureBytes Fixture.tasksCursor)))) :=
  wrFrontCursorAtom49 55

private theorem wrFrontCursorWire32 (q : Nat) :
    wireValue (q + 3) 1 3 (tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨5, 2, [namedEvent 2 "nextPageToken" 1]⟩, ⟨59, List.drop 59 (fixtureBytes Fixture.tasksCursor)⟩)
        := by
  let at33 : Look := tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 33) (List.drop 48
    (fixtureBytes Fixture.tasksCursor))
  let at48 : Look := tokenLook (Tok.mk K.colon [58] 48) (List.drop 49
    (fixtureBytes Fixture.tasksCursor))
  let at49 : Look := tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58
    (fixtureBytes Fixture.tasksCursor))
  let at58 : Look := tokenLook (Tok.mk K.closeBrace [125] 58) (List.drop 59
    (fixtureBytes Fixture.tasksCursor))
  have key33 : wireKey at33 [] = .success (literal "nextPageToken") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 33⟩
      (List.drop 48 (fixtureBytes Fixture.tasksCursor))) []) wrFrontCursorKeyRaw33).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "nextPageToken", 33⟩ z)
        []) wrFrontCursorColonTail48).trans
        (wrFKeyAccepted "nextPageToken" wrFKeyNextPageToken 33 (List.drop 49
          (fixtureBytes Fixture.tasksCursor)) []
          (by decide) (by decide)))
  have members33 := wireLastMember (q + 1) 2 4 []
    at33 at48 at49 at58 (literal "nextPageToken")
    ⟨5, 2, []⟩ ⟨58, List.drop 58 (fixtureBytes Fixture.tasksCursor)⟩
    key33 wrFrontCursorAfter33 rfl wrFrontCursorAfter48 (wrFrontCursorAtom49 q).1 wrFCursor58 rfl
  exact wireNonemptyObject (q + 2) 1 3 32 (List.drop 33 (fixtureBytes Fixture.tasksCursor)) at33
    ⟨5, 2, [namedEvent 2 "nextPageToken" 1]⟩ ⟨59, List.drop 59 (fixtureBytes Fixture.tasksCursor)⟩
    (by decide) (by decide) wrFCursor33 (by decide) members33

private theorem wrFCursorWire32 :
    wireValue 58 1 3 (tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨5, 2, [namedEvent 2 "nextPageToken" 1]⟩, ⟨59, List.drop 59 (fixtureBytes Fixture.tasksCursor)⟩)
        :=
  wrFrontCursorWire32 55

private theorem wrFrontCursorCore32 (q : Nat) :
    coreValue (q + 3) 1 (tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))], ⟨1, 2, [namedEvent 2
        "nextPageToken" 1]⟩, (tokenLook (Tok.mk K.closeBrace [125] 59) [])) := by
  let at33 : Look := tokenLook (Tok.mk K.str (literal "\"nextPageToken\"") 33) (List.drop 48
    (fixtureBytes Fixture.tasksCursor))
  let at48 : Look := tokenLook (Tok.mk K.colon [58] 48) (List.drop 49
    (fixtureBytes Fixture.tasksCursor))
  let at49 : Look := tokenLook (Tok.mk K.str (literal "\"a\\\"b\\\\c\"") 49) (List.drop 58
    (fixtureBytes Fixture.tasksCursor))
  let at58 : Look := tokenLook (Tok.mk K.closeBrace [125] 58) (List.drop 59
    (fixtureBytes Fixture.tasksCursor))
  let at59 : Look := tokenLook (Tok.mk K.closeBrace [125] 59) []
  have key33 : coreRead at33.token.raw = some (literal "nextPageToken") :=
    (congrArg coreRead wrFrontCursorKeyRaw33).trans
      (nextLiteralKey "nextPageToken" wrFKeyNextPageToken 33 []).2.2
  have members33 := coreLastMember (q + 1) 2 [] false
    at33 at48 at49 at58 (literal "nextPageToken") (.str (literal "a\"b\\c"))
    ⟨2, 2, []⟩
    rfl key33 wrFrontCursorAfter33 rfl wrFrontCursorAfter48 (wrFrontCursorAtom49 q).2
    rfl (by decide)
  exact coreObject (q + 2) 1 32 (List.drop 33 (fixtureBytes Fixture.tasksCursor)) at33 at58 at59
    [((literal "nextPageToken"), .str (literal "a\"b\\c"))] 2 [namedEvent 2 "nextPageToken" 1]
    (by decide) wrFCursor33 members33 rfl wrFrontCursorAfter58

private theorem wrFCursorCore32 :
    coreValue 58 1 (tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))], ⟨1, 2, [namedEvent 2
        "nextPageToken" 1]⟩, (tokenLook (Tok.mk K.closeBrace [125] 59) [])) :=
  wrFrontCursorCore32 55

private theorem wrFrontCursorWire0 (q : Nat) :
    wireValue (q + 6) 0 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]⟩, ⟨60, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
    (fixtureBytes Fixture.tasksCursor))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksCursor))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
    (fixtureBytes Fixture.tasksCursor))
  let at24 : Look := tokenLook (Tok.mk K.comma [44] 24) (List.drop 25
    (fixtureBytes Fixture.tasksCursor))
  let at25 : Look := tokenLook (Tok.mk K.str (literal "\"page\"") 25) (List.drop 31
    (fixtureBytes Fixture.tasksCursor))
  let at31 : Look := tokenLook (Tok.mk K.colon [58] 31) (List.drop 32
    (fixtureBytes Fixture.tasksCursor))
  let at32 : Look := tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33
    (fixtureBytes Fixture.tasksCursor))
  let at59 : Look := tokenLook (Tok.mk K.closeBrace [125] 59) []
  have key25 : wireKey at25 [(literal "scope")] = .success (literal "page") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 25⟩
      (List.drop 31 (fixtureBytes Fixture.tasksCursor))) [(literal "scope")])
        wrFrontCursorKeyRaw25).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "page", 25⟩ z)
        [(literal "scope")]) wrFrontCursorColonTail31).trans
        (wrFKeyAccepted "page" wrFKeyPage 25 (List.drop 32 (fixtureBytes Fixture.tasksCursor))
          [(literal "scope")]
          (by decide) (by decide)))
  have members25 := wireLastMember (q + 3) 1 3 [(literal "scope")]
    at25 at31 at32 at59 (literal "page")
    ⟨5, 2, [namedEvent 2 "nextPageToken" 1]⟩ ⟨59, List.drop 59 (fixtureBytes Fixture.tasksCursor)⟩
    key25 wrFrontCursorAfter25 rfl wrFrontCursorAfter31 (wrFrontCursorWire32 q) wrFCursor59 rfl
  have key1 : wireKey at1 [] = .success (literal "scope") :=
    (congrArg (fun bytes : Bytes => wireKey (tokenLook ⟨.str, bytes, 1⟩
      (List.drop 8 (fixtureBytes Fixture.tasksCursor))) []) wrFrontCursorKeyRaw1).trans
      ((congrArg (fun z : Bytes => wireKey (tokenLook ⟨.str, keyToken "scope", 1⟩ z)
        []) wrFrontCursorColonTail8).trans
        (wrFKeyAccepted "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.tasksCursor)) []
          (by decide) (by decide)))
  have members1 := wireMoreMembers (q + 4) 1 1 []
    at1 at8 at9 at24 at25 (literal "scope")
    ⟨3, 2, [namedEvent 2 "spaceId" 1]⟩ ⟨5, 2, [namedEvent 1 "page" 2, namedEvent 2 "nextPageToken" 1]⟩
    ⟨24, List.drop 24 (fixtureBytes Fixture.tasksCursor)⟩ ⟨60, []⟩
    key1 wrFrontCursorAfter1 rfl wrFrontCursorAfter8 (wrFrontCursorWire9 (q + 1)) wrFCursor24 rfl
    wrFrontCursorAfter24 members25
  exact wireNonemptyObject (q + 5) 0 0 0 (List.drop 1 (fixtureBytes Fixture.tasksCursor)) at1
    ⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]⟩ ⟨60, []⟩
    (by decide) (by decide) wrFCursor1 (by decide) members1

private theorem wrFCursorWire0 :
    wireValue 61 0 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksCursor))) = .success
      (⟨5, 2, [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]⟩, ⟨60, []⟩) :=
  wrFrontCursorWire0 55

private theorem wrFrontCursorCore0 (q : Nat) :
    coreValue (q + 6) 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.obj [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])], ⟨0, 2,
          [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]⟩, (tokenLook (Tok.mk K.eof [] 60) [] (some TokenError.eof)))
          := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1) (List.drop 8
    (fixtureBytes Fixture.tasksCursor))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8) (List.drop 9 (fixtureBytes Fixture.tasksCursor))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10
    (fixtureBytes Fixture.tasksCursor))
  let at24 : Look := tokenLook (Tok.mk K.comma [44] 24) (List.drop 25
    (fixtureBytes Fixture.tasksCursor))
  let at25 : Look := tokenLook (Tok.mk K.str (literal "\"page\"") 25) (List.drop 31
    (fixtureBytes Fixture.tasksCursor))
  let at31 : Look := tokenLook (Tok.mk K.colon [58] 31) (List.drop 32
    (fixtureBytes Fixture.tasksCursor))
  let at32 : Look := tokenLook (Tok.mk K.openBrace [123] 32) (List.drop 33
    (fixtureBytes Fixture.tasksCursor))
  let at59 : Look := tokenLook (Tok.mk K.closeBrace [125] 59) []
  let at60 : Look := tokenLook (Tok.mk K.eof [] 60) [] (some TokenError.eof)
  have key25 : coreRead at25.token.raw = some (literal "page") :=
    (congrArg coreRead wrFrontCursorKeyRaw25).trans
      (nextLiteralKey "page" wrFKeyPage 25 []).2.2
  have key1 : coreRead at1.token.raw = some (literal "scope") :=
    (congrArg coreRead wrFrontCursorKeyRaw1).trans
      (nextLiteralKey "scope" wrFKeyScope 1 []).2.2
  have members25 := coreLastMember (q + 3) 1 [((literal "scope"), .obj [((literal "spaceId"), .str
    (literal "S"))])] true
    at25 at31 at32 at59 (literal "page") (.obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])
    ⟨1, 2, [namedEvent 2 "nextPageToken" 1]⟩
    rfl key25 wrFrontCursorAfter25 rfl wrFrontCursorAfter31 (wrFrontCursorCore32 q)
    rfl (by decide)
  have members1 := coreMoreMembers (q + 4) 1 [] [((literal "scope"), .obj [((literal "spaceId"), .str
    (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])] false false
    at1 at8 at9 at24 at25 at59
    (literal "scope") (.obj [((literal "spaceId"), .str (literal "S"))]) ⟨1, 2, [namedEvent 2 "spaceId"
      1]⟩ 2 [namedEvent 1 "page" 2, namedEvent 2 "nextPageToken" 1]
    rfl key1 wrFrontCursorAfter1 rfl wrFrontCursorAfter8 (wrFrontCursorCore9 (q + 1))
    rfl (by decide) wrFrontCursorAfter24 members25
  exact coreObject (q + 5) 0 0 (List.drop 1 (fixtureBytes Fixture.tasksCursor)) at1 at59 at60
    [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])] 2 [namedEvent
          1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]
    (by decide) wrFCursor1 members1 rfl wrFrontCursorAfter59

private theorem wrFCursorCore0 :
    coreValue 61 0 (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
      (fixtureBytes Fixture.tasksCursor))) = .success
      (.obj [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])], ⟨0, 2,
          [namedEvent 1 "scope" 1,
        namedEvent 2 "spaceId" 1,
        namedEvent 1 "page" 2,
        namedEvent 2 "nextPageToken" 1]⟩, (tokenLook (Tok.mk K.eof [] 60) [] (some TokenError.eof))) :=
  wrFrontCursorCore0 55

private theorem wrFCursorHead : List.head? (fixtureBytes Fixture.tasksCursor) = some 123 := rfl

private theorem wrFCursorLength : List.length (fixtureBytes Fixture.tasksCursor) = 60 := rfl

private theorem wrFCursorCanonical : CanonicalUtf8 (fixtureBytes Fixture.tasksCursor) := asciiCanonical
  (fixtureBytes Fixture.tasksCursor) rfl

private theorem wrFCursorBound : List.length (fixtureBytes Fixture.tasksCursor) ≤ 65536 := by
  rw [wrFCursorLength]
  decide

private theorem fixturePassesTasksCursor :
    let b := fixtureBytes .tasksCursor
    let walk := fixtureWalk .tasksCursor
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksCursor⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksCursor, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksCursor) := by
  have finishAtLength (b : Bytes) (m limit : Nat) (l : Look)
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
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1
    (fixtureBytes Fixture.tasksCursor))
  have passes := finishAtLength (fixtureBytes Fixture.tasksCursor) 60 65536 first (fixtureWalk
    .tasksCursor)
    ⟨0, (fixtureWalk .tasksCursor).peak, (fixtureWalk .tasksCursor).events⟩
    [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))]),
        ((literal "page"), .obj [((literal "nextPageToken"), .str (literal "a\"b\\c"))])]
    wrFCursorLength wrFCursorHead wrFCursorCanonical wrFCursorBound wrFCursor0 wrFCursorWire0
      wrFCursorCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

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

private theorem wrFFoldersSpaceSuffix0 :
    List.drop 0 (fixtureBytes Fixture.foldersSpace) =
      (([123] : Bytes) ++ (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"spaceId\"" ++ (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes)))))))))) := by
  let flat1 (tail : Bytes) : Bytes :=
    [123, 34, 115, 99, 111, 112, 101, 34, 58] ++ tail
  let flat2 (tail : Bytes) : Bytes :=
    [123, 34, 115, 112, 97, 99, 101, 73, 100, 34, 58, 34, 83, 34, 125, 125] ++ tail
  let chunks1 (tail : Bytes) : Bytes :=
    [123] ++ ((literal "\"scope\"") ++ ([58] ++ tail))
  let chunks2 (tail : Bytes) : Bytes :=
    [123] ++ ((literal "\"spaceId\"") ++ ([58] ++ ((literal "\"S\"") ++ ([125] ++ ([125] ++
      tail)))))
  have source : List.drop 0 (fixtureBytes Fixture.foldersSpace) = (flat1 (flat2 [])) := rfl
  have chunkBytes1 (tail : Bytes) : flat1 tail = chunks1 tail := rfl
  have chunkBytes2 (tail : Bytes) : flat2 tail = chunks2 tail := rfl
  have expanded : (flat1 (flat2 [])) = (chunks1 (chunks2 [])) :=
    (chunkBytes1 (flat2 [])).trans (congrArg chunks1 (chunkBytes2 []))
  exact source.trans expanded

private theorem wrFFoldersSpaceSuffix1 :
    List.drop 1 (fixtureBytes Fixture.foldersSpace) =
      (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"spaceId\"" ++
      (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes))))))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFFoldersSpaceSuffix0 rfl

private theorem wrFFoldersSpaceSuffix8 :
    List.drop 8 (fixtureBytes Fixture.foldersSpace) =
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"spaceId\"" ++ (([58] : Bytes) ++
      (literal "\"S\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFFoldersSpaceSuffix1 rfl

private theorem wrFFoldersSpaceSuffix9 :
    List.drop 9 (fixtureBytes Fixture.foldersSpace) =
      (([123] : Bytes) ++ (literal "\"spaceId\"" ++ (([58] : Bytes) ++ (literal "\"S\"" ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))) :=
  wrFDropChunk (a := 8) (raw := [58]) wrFFoldersSpaceSuffix8 rfl

private theorem wrFFoldersSpaceSuffix10 :
    List.drop 10 (fixtureBytes Fixture.foldersSpace) =
      (literal "\"spaceId\"" ++ (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes)))))) :=
  wrFDropChunk (a := 9) (raw := [123]) wrFFoldersSpaceSuffix9 rfl

private theorem wrFFoldersSpaceSuffix19 :
    List.drop 19 (fixtureBytes Fixture.foldersSpace) =
      (([58] : Bytes) ++ (literal "\"S\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes))))) :=
  wrFDropChunk (a := 10) (raw := (literal "\"spaceId\"")) wrFFoldersSpaceSuffix10 rfl

private theorem wrFFoldersSpaceSuffix20 :
    List.drop 20 (fixtureBytes Fixture.foldersSpace) =
      (literal "\"S\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 19) (raw := [58]) wrFFoldersSpaceSuffix19 rfl

private theorem wrFFoldersSpaceSuffix23 :
    List.drop 23 (fixtureBytes Fixture.foldersSpace) =
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 20) (raw := (literal "\"S\"")) wrFFoldersSpaceSuffix20 rfl

private theorem wrFFoldersSpaceSuffix24 :
    List.drop 24 (fixtureBytes Fixture.foldersSpace) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 23) (raw := [125]) wrFFoldersSpaceSuffix23 rfl

private theorem wrFFoldersSpaceSuffix25 :
    List.drop 25 (fixtureBytes Fixture.foldersSpace) =
      ([] : Bytes) :=
  wrFDropChunk (a := 24) (raw := [125]) wrFFoldersSpaceSuffix24 rfl

private theorem wrFrontFoldersSpaceKeyRaw1 : literal "\"scope\"" = keyToken "scope" := rfl

private theorem wrFrontFoldersSpaceColonTail8 :
    List.drop 8 (fixtureBytes Fixture.foldersSpace) = 58 :: (List.drop 9 (fixtureBytes Fixture.foldersSpace)) :=
  wrFrontDropJoin (raw := [58]) wrFFoldersSpaceSuffix8 wrFFoldersSpaceSuffix9

private theorem wrFrontFoldersSpaceKeyRaw10 : literal "\"spaceId\"" = keyToken "spaceId" := rfl

private theorem wrFrontFoldersSpaceColonTail19 :
    List.drop 19 (fixtureBytes Fixture.foldersSpace) = 58 :: (List.drop 20 (fixtureBytes Fixture.foldersSpace)) :=
  wrFrontDropJoin (raw := [58]) wrFFoldersSpaceSuffix19 wrFFoldersSpaceSuffix20

private theorem wrFFoldersSpace0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0)
        (List.drop 1 (fixtureBytes Fixture.foldersSpace))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFFoldersSpaceSuffix0 wrFFoldersSpaceSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.foldersSpace))).1

private theorem wrFFoldersSpace1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"scope\"") 1)
        (List.drop 8 (fixtureBytes Fixture.foldersSpace))) :=
  wrFrontBothKeyStep "scope" wrFKeyScope wrFrontFoldersSpaceKeyRaw1
    (wrFrontDropJoin wrFFoldersSpaceSuffix1 wrFFoldersSpaceSuffix8) wrFrontFoldersSpaceColonTail8

private theorem wrFFoldersSpace8 :
    next ⟨8, List.drop 8 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 8)
        (List.drop 9 (fixtureBytes Fixture.foldersSpace))) :=
  wrFStep wrFrontFoldersSpaceColonTail8 rfl
    (nextBracesAndSeparators 8 (List.drop 9 (fixtureBytes Fixture.foldersSpace))).2.2.1

private theorem wrFFoldersSpace9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 9)
        (List.drop 10 (fixtureBytes Fixture.foldersSpace))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFFoldersSpaceSuffix9 wrFFoldersSpaceSuffix10) rfl
    (nextBracesAndSeparators 9 (List.drop 10 (fixtureBytes Fixture.foldersSpace))).1

private theorem wrFFoldersSpace10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10)
        (List.drop 19 (fixtureBytes Fixture.foldersSpace))) :=
  wrFrontBothKeyStep "spaceId" wrFKeySpaceId wrFrontFoldersSpaceKeyRaw10
    (wrFrontDropJoin wrFFoldersSpaceSuffix10 wrFFoldersSpaceSuffix19) wrFrontFoldersSpaceColonTail19

private theorem wrFFoldersSpace19 :
    next ⟨19, List.drop 19 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 19)
        (List.drop 20 (fixtureBytes Fixture.foldersSpace))) :=
  wrFStep wrFrontFoldersSpaceColonTail19 rfl
    (nextBracesAndSeparators 19 (List.drop 20 (fixtureBytes Fixture.foldersSpace))).2.2.1

private theorem wrFFoldersSpaceScan20 :
    scanQ (literal "\"S\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) =
      some ((literal "\"S\""), (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) := rfl

private theorem wrFFoldersSpace20 :
    next ⟨20, List.drop 20 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"S\"") 20)
        (List.drop 23 (fixtureBytes Fixture.foldersSpace))) :=
  wrFStep wrFFoldersSpaceSuffix20 wrFFoldersSpaceSuffix23
    (wrFQuotedStep 20 ((literal "\"S\"").drop 1) _ wrFFoldersSpaceScan20)

private theorem wrFFoldersSpace23 :
    next ⟨23, List.drop 23 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 23)
        (List.drop 24 (fixtureBytes Fixture.foldersSpace))) :=
  wrFStep (wrFrontDropJoin (raw := [125]) wrFFoldersSpaceSuffix23 wrFFoldersSpaceSuffix24) rfl
    (nextBracesAndSeparators 23 (List.drop 24 (fixtureBytes Fixture.foldersSpace))).2.1

private theorem wrFFoldersSpace24 :
    next ⟨24, List.drop 24 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 24) []) :=
  wrFStep wrFFoldersSpaceSuffix24 rfl (nextBracesAndSeparators 24 []).2.1

private theorem wrFFoldersSpace25 :
    next ⟨25, List.drop 25 (fixtureBytes Fixture.foldersSpace)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 25) [] (some TokenError.eof)) :=
  wrFStep wrFFoldersSpaceSuffix25 rfl (nextEnd 25 []).1

private theorem wrFrontFoldersSpaceAtom20 (q : Nat) :
    wireValue (q + 1) 2 2
      (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23 (fixtureBytes Fixture.foldersSpace))) = .success
      (⟨3, 2, []⟩, ⟨23, List.drop 23 (fixtureBytes Fixture.foldersSpace)⟩) ∧
    coreValue (q + 1) 2
      (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23 (fixtureBytes Fixture.foldersSpace))) = .success
      (.str (literal "S"), ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24 (fixtureBytes Fixture.foldersSpace)))) :=
  stringPasses q 2 2 20 (literal "\"S\"") (literal "S") (List.drop 23 (fixtureBytes Fixture.foldersSpace)) (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24 (fixtureBytes Fixture.foldersSpace)))
    (by decide) wrFStringSWire wrFStringSCore wrFFoldersSpace23

private theorem wrFFoldersSpaceAtom20 :
    wireValue 22 2 2
      (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23 (fixtureBytes Fixture.foldersSpace))) = .success
      (⟨3, 2, []⟩, ⟨23, List.drop 23 (fixtureBytes Fixture.foldersSpace)⟩) ∧
    coreValue 22 2
      (tokenLook (Tok.mk K.str (literal "\"S\"") 20) (List.drop 23 (fixtureBytes Fixture.foldersSpace))) = .success
      (.str (literal "S"), ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 23) (List.drop 24 (fixtureBytes Fixture.foldersSpace)))) :=
  wrFrontFoldersSpaceAtom20 21

private theorem wrFrontFoldersSpaceWire9 (q : Nat) :
    wireValue (q + 3) 1 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.foldersSpace))) = .success
      (⟨3, 2, [namedEvent 2 "spaceId" 1]⟩, ⟨24, List.drop 24 (fixtureBytes Fixture.foldersSpace)⟩) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10)
    (List.drop 19 (fixtureBytes Fixture.foldersSpace))
  let at19 : Look := tokenLook (Tok.mk K.colon [58] 19)
    (List.drop 20 (fixtureBytes Fixture.foldersSpace))
  let at20 : Look := tokenLook (Tok.mk K.str (literal "\"S\"") 20)
    (List.drop 23 (fixtureBytes Fixture.foldersSpace))
  let at23 : Look := tokenLook (Tok.mk K.closeBrace [125] 23)
    (List.drop 24 (fixtureBytes Fixture.foldersSpace))
  have after10 : next at10.after = .success at19 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"spaceId\""), 10⟩) (err := none) (s := 19) rfl wrFFoldersSpace19
  have after19 : next at19.after = .success at20 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 19⟩) (err := none) (s := 20) rfl wrFFoldersSpace20
  have key10 : wireKey at10 [] = .success (literal "spaceId") :=
    wrFrontBothWireKey "spaceId" wrFKeySpaceId []
      wrFrontFoldersSpaceKeyRaw10 wrFrontFoldersSpaceColonTail19 (by decide) (by decide)
  have members10 := wireLastMember (q + 1) 2 2 []
    at10 at19 at20 at23 (literal "spaceId")
    ⟨3, 2, []⟩ ⟨23, List.drop 23 (fixtureBytes Fixture.foldersSpace)⟩
    key10 after10 rfl after19 (wrFrontFoldersSpaceAtom20 q).1 wrFFoldersSpace23 rfl
  exact wireNonemptyObject (q + 2) 1 1 9 (List.drop 10 (fixtureBytes Fixture.foldersSpace)) at10
    ⟨3, 2, [namedEvent 2 "spaceId" 1]⟩ ⟨24, List.drop 24 (fixtureBytes Fixture.foldersSpace)⟩
    (by decide) (by decide) wrFFoldersSpace10 (by decide) members10

private theorem wrFFoldersSpaceWire9 :
    wireValue 24 1 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.foldersSpace))) = .success
      (⟨3, 2, [namedEvent 2 "spaceId" 1]⟩, ⟨24, List.drop 24 (fixtureBytes Fixture.foldersSpace)⟩) :=
  wrFrontFoldersSpaceWire9 21

private theorem wrFrontFoldersSpaceCore9 (q : Nat) :
    coreValue (q + 3) 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.foldersSpace))) = .success
      (.obj [((literal "spaceId"), .str (literal "S"))], ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 24) [])) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"spaceId\"") 10)
    (List.drop 19 (fixtureBytes Fixture.foldersSpace))
  let at19 : Look := tokenLook (Tok.mk K.colon [58] 19)
    (List.drop 20 (fixtureBytes Fixture.foldersSpace))
  let at20 : Look := tokenLook (Tok.mk K.str (literal "\"S\"") 20)
    (List.drop 23 (fixtureBytes Fixture.foldersSpace))
  let at23 : Look := tokenLook (Tok.mk K.closeBrace [125] 23)
    (List.drop 24 (fixtureBytes Fixture.foldersSpace))
  let at24 : Look := tokenLook (Tok.mk K.closeBrace [125] 24) []
  have after10 : next at10.after = .success at19 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"spaceId\""), 10⟩) (err := none) (s := 19) rfl wrFFoldersSpace19
  have after19 : next at19.after = .success at20 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 19⟩) (err := none) (s := 20) rfl wrFFoldersSpace20
  have after23 : next at23.after = .success at24 :=
    wrFrontReadAfter (tok := ⟨.closeBrace, [125], 23⟩) (err := none) (s := 24) rfl wrFFoldersSpace24
  have key10 : coreRead at10.token.raw = some (literal "spaceId") :=
    (congrArg coreRead wrFrontFoldersSpaceKeyRaw10).trans
      (nextLiteralKey "spaceId" wrFKeySpaceId 10 (List.drop 20 (fixtureBytes Fixture.foldersSpace))).2.2
  have members10 := coreLastMember (q + 1) 2 [] false
    at10 at19 at20 at23 (literal "spaceId") (.str (literal "S"))
    ⟨2, 2, []⟩
    rfl key10 after10 rfl after19 (wrFrontFoldersSpaceAtom20 q).2
    rfl (by decide)
  exact coreObject (q + 2) 1 9 (List.drop 10 (fixtureBytes Fixture.foldersSpace)) at10 at23 at24
    [((literal "spaceId"), .str (literal "S"))] 2 [namedEvent 2 "spaceId" 1]
    (by decide) wrFFoldersSpace10 members10 rfl after23

private theorem wrFFoldersSpaceCore9 :
    coreValue 24 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.foldersSpace))) = .success
      (.obj [((literal "spaceId"), .str (literal "S"))], ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 24) [])) :=
  wrFrontFoldersSpaceCore9 21

private theorem wrFrontFoldersSpaceWire0 (q : Nat) :
    wireValue (q + 5) 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersSpace))) = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩, ⟨25, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1)
    (List.drop 8 (fixtureBytes Fixture.foldersSpace))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8)
    (List.drop 9 (fixtureBytes Fixture.foldersSpace))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9)
    (List.drop 10 (fixtureBytes Fixture.foldersSpace))
  let at24 : Look := tokenLook (Tok.mk K.closeBrace [125] 24) []
  have after1 : next at1.after = .success at8 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"scope\""), 1⟩) (err := none) (s := 8) rfl wrFFoldersSpace8
  have after8 : next at8.after = .success at9 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 8⟩) (err := none) (s := 9) rfl wrFFoldersSpace9
  have key1 : wireKey at1 [] = .success (literal "scope") :=
    wrFrontBothWireKey "scope" wrFKeyScope []
      wrFrontFoldersSpaceKeyRaw1 wrFrontFoldersSpaceColonTail8 (by decide) (by decide)
  have members1 := wireLastMember (q + 3) 1 1 []
    at1 at8 at9 at24 (literal "scope")
    ⟨3, 2, [namedEvent 2 "spaceId" 1]⟩ ⟨24, List.drop 24 (fixtureBytes Fixture.foldersSpace)⟩
    key1 after1 rfl after8 (wrFrontFoldersSpaceWire9 q) wrFFoldersSpace24 rfl
  exact wireNonemptyObject (q + 4) 0 0 0 (List.drop 1 (fixtureBytes Fixture.foldersSpace)) at1
    ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩ ⟨25, []⟩
    (by decide) (by decide) wrFFoldersSpace1 (by decide) members1

private theorem wrFFoldersSpaceWire0 :
    wireValue 26 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersSpace))) = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩, ⟨25, []⟩) :=
  wrFrontFoldersSpaceWire0 21

private theorem wrFrontFoldersSpaceCore0 (q : Nat) :
    coreValue (q + 5) 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersSpace))) = .success
      (.obj [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 25) [] (some TokenError.eof))) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1)
    (List.drop 8 (fixtureBytes Fixture.foldersSpace))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8)
    (List.drop 9 (fixtureBytes Fixture.foldersSpace))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9)
    (List.drop 10 (fixtureBytes Fixture.foldersSpace))
  let at24 : Look := tokenLook (Tok.mk K.closeBrace [125] 24) []
  let at25 : Look := tokenLook (Tok.mk K.eof [] 25) [] (some TokenError.eof)
  have after1 : next at1.after = .success at8 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"scope\""), 1⟩) (err := none) (s := 8) rfl wrFFoldersSpace8
  have after8 : next at8.after = .success at9 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 8⟩) (err := none) (s := 9) rfl wrFFoldersSpace9
  have after24 : next at24.after = .success at25 := by
    have stepped : next (C.mk 25 ([] : Bytes)) = .success at25 :=
      (congrArg (fun z : Bytes => next (C.mk 25 z)) wrFFoldersSpaceSuffix25).symm.trans
        wrFFoldersSpace25
    exact wrFrontReadAfter (tok := ⟨.closeBrace, [125], 24⟩) (err := none) (s := 25) rfl stepped
  have key1 : coreRead at1.token.raw = some (literal "scope") :=
    (congrArg coreRead wrFrontFoldersSpaceKeyRaw1).trans
      (nextLiteralKey "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.foldersSpace))).2.2
  have members1 := coreLastMember (q + 3) 1 [] false
    at1 at8 at9 at24 (literal "scope") (.obj [((literal "spaceId"), .str (literal "S"))])
    ⟨1, 2, [namedEvent 2 "spaceId" 1]⟩
    rfl key1 after1 rfl after8 (wrFrontFoldersSpaceCore9 q)
    rfl (by decide)
  exact coreObject (q + 4) 0 0 (List.drop 1 (fixtureBytes Fixture.foldersSpace)) at1 at24 at25
    [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))])] 2 [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]
    (by decide) wrFFoldersSpace1 members1 rfl after24

private theorem wrFFoldersSpaceCore0 :
    coreValue 26 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersSpace))) = .success
      (.obj [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 25) [] (some TokenError.eof))) :=
  wrFrontFoldersSpaceCore0 21

private theorem wrFFoldersSpaceHead : List.head? (fixtureBytes Fixture.foldersSpace) = some 123 := rfl

private theorem wrFFoldersSpaceLength : List.length (fixtureBytes Fixture.foldersSpace) = 25 := rfl

private theorem wrFFoldersSpaceCanonical : CanonicalUtf8 (fixtureBytes Fixture.foldersSpace) := asciiCanonical (fixtureBytes Fixture.foldersSpace) rfl

private theorem wrFFoldersSpaceBound : List.length (fixtureBytes Fixture.foldersSpace) ≤ 65536 := by
  rw [wrFFoldersSpaceLength]
  decide

private theorem fixturePassesFoldersSpace :
    let b := fixtureBytes .foldersSpace
    let walk := fixtureWalk .foldersSpace
    let finish : Tok := ⟨.eof, [], fixtureEOF .foldersSpace⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .foldersSpace, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .foldersSpace) := by
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersSpace))
  have passes := wrFrontFinishAtLength (fixtureBytes Fixture.foldersSpace) 25 65536 first
    ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩
    ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "spaceId" 1]⟩
    [((literal "scope"), .obj [((literal "spaceId"), .str (literal "S"))])]
    wrFFoldersSpaceLength wrFFoldersSpaceHead wrFFoldersSpaceCanonical wrFFoldersSpaceBound
    wrFFoldersSpace0 wrFFoldersSpaceWire0 wrFFoldersSpaceCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

end

section

private theorem wrFFoldersGetSuffix0 :
    List.drop 0 (fixtureBytes Fixture.foldersGet) =
      (([123] : Bytes) ++ (literal "\"id\"" ++ (([58] : Bytes) ++ (literal "\"F\"" ++
      (([125] : Bytes) ++ ([] : Bytes)))))) := by
  let flat1 (tail : Bytes) : Bytes :=
    [123, 34, 105, 100, 34, 58, 34, 70, 34, 125] ++ tail
  let chunks1 (tail : Bytes) : Bytes :=
    [123] ++ ((literal "\"id\"") ++ ([58] ++ ((literal "\"F\"") ++ ([125] ++ tail))))
  have source : List.drop 0 (fixtureBytes Fixture.foldersGet) = (flat1 []) := rfl
  have chunkBytes1 (tail : Bytes) : flat1 tail = chunks1 tail := rfl
  have expanded : (flat1 []) = (chunks1 []) :=
    chunkBytes1 []
  exact source.trans expanded

private theorem wrFFoldersGetSuffix1 :
    List.drop 1 (fixtureBytes Fixture.foldersGet) =
      (literal "\"id\"" ++ (([58] : Bytes) ++ (literal "\"F\"" ++ (([125] : Bytes) ++
      ([] : Bytes))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFFoldersGetSuffix0 rfl

private theorem wrFFoldersGetSuffix5 :
    List.drop 5 (fixtureBytes Fixture.foldersGet) =
      (([58] : Bytes) ++ (literal "\"F\"" ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"id\"")) wrFFoldersGetSuffix1 rfl

private theorem wrFFoldersGetSuffix6 :
    List.drop 6 (fixtureBytes Fixture.foldersGet) =
      (literal "\"F\"" ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 5) (raw := [58]) wrFFoldersGetSuffix5 rfl

private theorem wrFFoldersGetSuffix9 :
    List.drop 9 (fixtureBytes Fixture.foldersGet) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 6) (raw := (literal "\"F\"")) wrFFoldersGetSuffix6 rfl

private theorem wrFFoldersGetSuffix10 :
    List.drop 10 (fixtureBytes Fixture.foldersGet) =
      ([] : Bytes) :=
  wrFDropChunk (a := 9) (raw := [125]) wrFFoldersGetSuffix9 rfl

private theorem wrFrontFoldersGetKeyRaw1 : literal "\"id\"" = keyToken "id" := rfl

private theorem wrFrontFoldersGetColonTail5 :
    List.drop 5 (fixtureBytes Fixture.foldersGet) = 58 :: (List.drop 6 (fixtureBytes Fixture.foldersGet)) :=
  wrFrontDropJoin (raw := [58]) wrFFoldersGetSuffix5 wrFFoldersGetSuffix6

private theorem wrFFoldersGet0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.foldersGet)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0)
        (List.drop 1 (fixtureBytes Fixture.foldersGet))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFFoldersGetSuffix0 wrFFoldersGetSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.foldersGet))).1

private theorem wrFFoldersGet1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.foldersGet)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"id\"") 1)
        (List.drop 5 (fixtureBytes Fixture.foldersGet))) :=
  wrFrontBothKeyStep "id" wrFKeyId wrFrontFoldersGetKeyRaw1
    (wrFrontDropJoin wrFFoldersGetSuffix1 wrFFoldersGetSuffix5) wrFrontFoldersGetColonTail5

private theorem wrFFoldersGet5 :
    next ⟨5, List.drop 5 (fixtureBytes Fixture.foldersGet)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 5)
        (List.drop 6 (fixtureBytes Fixture.foldersGet))) :=
  wrFStep wrFrontFoldersGetColonTail5 rfl
    (nextBracesAndSeparators 5 (List.drop 6 (fixtureBytes Fixture.foldersGet))).2.2.1

private theorem wrFFoldersGetScan6 :
    scanQ (literal "\"F\"" ++ (([125] : Bytes) ++ ([] : Bytes))) =
      some ((literal "\"F\""), (([125] : Bytes) ++ ([] : Bytes))) := rfl

private theorem wrFFoldersGet6 :
    next ⟨6, List.drop 6 (fixtureBytes Fixture.foldersGet)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"F\"") 6)
        (List.drop 9 (fixtureBytes Fixture.foldersGet))) :=
  wrFStep wrFFoldersGetSuffix6 wrFFoldersGetSuffix9
    (wrFQuotedStep 6 ((literal "\"F\"").drop 1) _ wrFFoldersGetScan6)

private theorem wrFFoldersGet9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.foldersGet)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 9) []) :=
  wrFStep wrFFoldersGetSuffix9 rfl (nextBracesAndSeparators 9 []).2.1

private theorem wrFFoldersGet10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.foldersGet)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof)) :=
  wrFStep wrFFoldersGetSuffix10 rfl (nextEnd 10 []).1

private theorem wrFrontFoldersGetAtom6 (q : Nat) :
    wireValue (q + 1) 1 1
      (tokenLook (Tok.mk K.str (literal "\"F\"") 6) (List.drop 9 (fixtureBytes Fixture.foldersGet))) = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 (fixtureBytes Fixture.foldersGet)⟩) ∧
    coreValue (q + 1) 1
      (tokenLook (Tok.mk K.str (literal "\"F\"") 6) (List.drop 9 (fixtureBytes Fixture.foldersGet))) = .success
      (.str (literal "F"), ⟨1, 1, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 9) [])) :=
  stringPasses q 1 1 6 (literal "\"F\"") (literal "F") (List.drop 9 (fixtureBytes Fixture.foldersGet)) (tokenLook (Tok.mk K.closeBrace [125] 9) [])
    (by decide) wrFStringFWire wrFStringFCore wrFFoldersGet9

private theorem wrFFoldersGetAtom6 :
    wireValue 9 1 1
      (tokenLook (Tok.mk K.str (literal "\"F\"") 6) (List.drop 9 (fixtureBytes Fixture.foldersGet))) = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 (fixtureBytes Fixture.foldersGet)⟩) ∧
    coreValue 9 1
      (tokenLook (Tok.mk K.str (literal "\"F\"") 6) (List.drop 9 (fixtureBytes Fixture.foldersGet))) = .success
      (.str (literal "F"), ⟨1, 1, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 9) [])) :=
  wrFrontFoldersGetAtom6 8

private theorem wrFrontFoldersGetWire0 (q : Nat) :
    wireValue (q + 3) 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersGet))) = .success
      (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"id\"") 1)
    (List.drop 5 (fixtureBytes Fixture.foldersGet))
  let at5 : Look := tokenLook (Tok.mk K.colon [58] 5)
    (List.drop 6 (fixtureBytes Fixture.foldersGet))
  let at6 : Look := tokenLook (Tok.mk K.str (literal "\"F\"") 6)
    (List.drop 9 (fixtureBytes Fixture.foldersGet))
  let at9 : Look := tokenLook (Tok.mk K.closeBrace [125] 9) []
  have after1 : next at1.after = .success at5 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"id\""), 1⟩) (err := none) (s := 5) rfl wrFFoldersGet5
  have after5 : next at5.after = .success at6 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 5⟩) (err := none) (s := 6) rfl wrFFoldersGet6
  have key1 : wireKey at1 [] = .success (literal "id") :=
    wrFrontBothWireKey "id" wrFKeyId []
      wrFrontFoldersGetKeyRaw1 wrFrontFoldersGetColonTail5 (by decide) (by decide)
  have members1 := wireLastMember (q + 1) 1 1 []
    at1 at5 at6 at9 (literal "id")
    ⟨2, 1, []⟩ ⟨9, List.drop 9 (fixtureBytes Fixture.foldersGet)⟩
    key1 after1 rfl after5 (wrFrontFoldersGetAtom6 q).1 wrFFoldersGet9 rfl
  exact wireNonemptyObject (q + 2) 0 0 0 (List.drop 1 (fixtureBytes Fixture.foldersGet)) at1
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨10, []⟩
    (by decide) (by decide) wrFFoldersGet1 (by decide) members1

private theorem wrFFoldersGetWire0 :
    wireValue 11 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersGet))) = .success
      (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) :=
  wrFrontFoldersGetWire0 8

private theorem wrFrontFoldersGetCore0 (q : Nat) :
    coreValue (q + 3) 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersGet))) = .success
      (.obj [((literal "id"), .str (literal "F"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"id\"") 1)
    (List.drop 5 (fixtureBytes Fixture.foldersGet))
  let at5 : Look := tokenLook (Tok.mk K.colon [58] 5)
    (List.drop 6 (fixtureBytes Fixture.foldersGet))
  let at6 : Look := tokenLook (Tok.mk K.str (literal "\"F\"") 6)
    (List.drop 9 (fixtureBytes Fixture.foldersGet))
  let at9 : Look := tokenLook (Tok.mk K.closeBrace [125] 9) []
  let at10 : Look := tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof)
  have after1 : next at1.after = .success at5 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"id\""), 1⟩) (err := none) (s := 5) rfl wrFFoldersGet5
  have after5 : next at5.after = .success at6 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 5⟩) (err := none) (s := 6) rfl wrFFoldersGet6
  have after9 : next at9.after = .success at10 := by
    have stepped : next (C.mk 10 ([] : Bytes)) = .success at10 :=
      (congrArg (fun z : Bytes => next (C.mk 10 z)) wrFFoldersGetSuffix10).symm.trans
        wrFFoldersGet10
    exact wrFrontReadAfter (tok := ⟨.closeBrace, [125], 9⟩) (err := none) (s := 10) rfl stepped
  have key1 : coreRead at1.token.raw = some (literal "id") :=
    (congrArg coreRead wrFrontFoldersGetKeyRaw1).trans
      (nextLiteralKey "id" wrFKeyId 1 (List.drop 6 (fixtureBytes Fixture.foldersGet))).2.2
  have members1 := coreLastMember (q + 1) 1 [] false
    at1 at5 at6 at9 (literal "id") (.str (literal "F"))
    ⟨1, 1, []⟩
    rfl key1 after1 rfl after5 (wrFrontFoldersGetAtom6 q).2
    rfl (by decide)
  exact coreObject (q + 2) 0 0 (List.drop 1 (fixtureBytes Fixture.foldersGet)) at1 at9 at10
    [((literal "id"), .str (literal "F"))] 1 [namedEvent 1 "id" 1]
    (by decide) wrFFoldersGet1 members1 rfl after9

private theorem wrFFoldersGetCore0 :
    coreValue 11 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersGet))) = .success
      (.obj [((literal "id"), .str (literal "F"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))) :=
  wrFrontFoldersGetCore0 8

private theorem wrFFoldersGetHead : List.head? (fixtureBytes Fixture.foldersGet) = some 123 := rfl

private theorem wrFFoldersGetLength : List.length (fixtureBytes Fixture.foldersGet) = 10 := rfl

private theorem wrFFoldersGetCanonical : CanonicalUtf8 (fixtureBytes Fixture.foldersGet) := asciiCanonical (fixtureBytes Fixture.foldersGet) rfl

private theorem wrFFoldersGetBound : List.length (fixtureBytes Fixture.foldersGet) ≤ 65536 := by
  rw [wrFFoldersGetLength]
  decide

private theorem fixturePassesFoldersGet :
    let b := fixtureBytes .foldersGet
    let walk := fixtureWalk .foldersGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .foldersGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .foldersGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .foldersGet) := by
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.foldersGet))
  have passes := wrFrontFinishAtLength (fixtureBytes Fixture.foldersGet) 10 65536 first
    ⟨2, 1, [namedEvent 1 "id" 1]⟩
    ⟨0, 1, [namedEvent 1 "id" 1]⟩
    [((literal "id"), .str (literal "F"))]
    wrFFoldersGetLength wrFFoldersGetHead wrFFoldersGetCanonical wrFFoldersGetBound
    wrFFoldersGet0 wrFFoldersGetWire0 wrFFoldersGetCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

end

section

private theorem wrFAttachmentsTaskSuffix0 :
    List.drop 0 (fixtureBytes Fixture.attachmentsTask) =
      (([123] : Bytes) ++ (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++
      (literal "\"taskId\"" ++ (([58] : Bytes) ++ (literal "\"T\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes)))))))))) := by
  let flat1 (tail : Bytes) : Bytes :=
    [123, 34, 115, 99, 111, 112, 101, 34, 58] ++ tail
  let flat2 (tail : Bytes) : Bytes :=
    [123, 34, 116, 97, 115, 107, 73, 100, 34, 58, 34, 84, 34, 125, 125] ++ tail
  let chunks1 (tail : Bytes) : Bytes :=
    [123] ++ ((literal "\"scope\"") ++ ([58] ++ tail))
  let chunks2 (tail : Bytes) : Bytes :=
    [123] ++ ((literal "\"taskId\"") ++ ([58] ++ ((literal "\"T\"") ++ ([125] ++ ([125] ++
      tail)))))
  have source : List.drop 0 (fixtureBytes Fixture.attachmentsTask) = (flat1 (flat2 [])) := rfl
  have chunkBytes1 (tail : Bytes) : flat1 tail = chunks1 tail := rfl
  have chunkBytes2 (tail : Bytes) : flat2 tail = chunks2 tail := rfl
  have expanded : (flat1 (flat2 [])) = (chunks1 (chunks2 [])) :=
    (chunkBytes1 (flat2 [])).trans (congrArg chunks1 (chunkBytes2 []))
  exact source.trans expanded

private theorem wrFAttachmentsTaskSuffix1 :
    List.drop 1 (fixtureBytes Fixture.attachmentsTask) =
      (literal "\"scope\"" ++ (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"taskId\"" ++
      (([58] : Bytes) ++ (literal "\"T\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes))))))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFAttachmentsTaskSuffix0 rfl

private theorem wrFAttachmentsTaskSuffix8 :
    List.drop 8 (fixtureBytes Fixture.attachmentsTask) =
      (([58] : Bytes) ++ (([123] : Bytes) ++ (literal "\"taskId\"" ++ (([58] : Bytes) ++
      (literal "\"T\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))))))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"scope\"")) wrFAttachmentsTaskSuffix1 rfl

private theorem wrFAttachmentsTaskSuffix9 :
    List.drop 9 (fixtureBytes Fixture.attachmentsTask) =
      (([123] : Bytes) ++ (literal "\"taskId\"" ++ (([58] : Bytes) ++ (literal "\"T\"" ++
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))))))) :=
  wrFDropChunk (a := 8) (raw := [58]) wrFAttachmentsTaskSuffix8 rfl

private theorem wrFAttachmentsTaskSuffix10 :
    List.drop 10 (fixtureBytes Fixture.attachmentsTask) =
      (literal "\"taskId\"" ++ (([58] : Bytes) ++ (literal "\"T\"" ++ (([125] : Bytes) ++
      (([125] : Bytes) ++ ([] : Bytes)))))) :=
  wrFDropChunk (a := 9) (raw := [123]) wrFAttachmentsTaskSuffix9 rfl

private theorem wrFAttachmentsTaskSuffix18 :
    List.drop 18 (fixtureBytes Fixture.attachmentsTask) =
      (([58] : Bytes) ++ (literal "\"T\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++
      ([] : Bytes))))) :=
  wrFDropChunk (a := 10) (raw := (literal "\"taskId\"")) wrFAttachmentsTaskSuffix10 rfl

private theorem wrFAttachmentsTaskSuffix19 :
    List.drop 19 (fixtureBytes Fixture.attachmentsTask) =
      (literal "\"T\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 18) (raw := [58]) wrFAttachmentsTaskSuffix18 rfl

private theorem wrFAttachmentsTaskSuffix22 :
    List.drop 22 (fixtureBytes Fixture.attachmentsTask) =
      (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 19) (raw := (literal "\"T\"")) wrFAttachmentsTaskSuffix19 rfl

private theorem wrFAttachmentsTaskSuffix23 :
    List.drop 23 (fixtureBytes Fixture.attachmentsTask) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 22) (raw := [125]) wrFAttachmentsTaskSuffix22 rfl

private theorem wrFAttachmentsTaskSuffix24 :
    List.drop 24 (fixtureBytes Fixture.attachmentsTask) =
      ([] : Bytes) :=
  wrFDropChunk (a := 23) (raw := [125]) wrFAttachmentsTaskSuffix23 rfl

private theorem wrFrontAttachmentsTaskKeyRaw1 : literal "\"scope\"" = keyToken "scope" := rfl

private theorem wrFrontAttachmentsTaskColonTail8 :
    List.drop 8 (fixtureBytes Fixture.attachmentsTask) = 58 :: (List.drop 9 (fixtureBytes Fixture.attachmentsTask)) :=
  wrFrontDropJoin (raw := [58]) wrFAttachmentsTaskSuffix8 wrFAttachmentsTaskSuffix9

private theorem wrFrontAttachmentsTaskKeyRaw10 : literal "\"taskId\"" = keyToken "taskId" := rfl

private theorem wrFrontAttachmentsTaskColonTail18 :
    List.drop 18 (fixtureBytes Fixture.attachmentsTask) = 58 :: (List.drop 19 (fixtureBytes Fixture.attachmentsTask)) :=
  wrFrontDropJoin (raw := [58]) wrFAttachmentsTaskSuffix18 wrFAttachmentsTaskSuffix19

private theorem wrFAttachmentsTask0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0)
        (List.drop 1 (fixtureBytes Fixture.attachmentsTask))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFAttachmentsTaskSuffix0 wrFAttachmentsTaskSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.attachmentsTask))).1

private theorem wrFAttachmentsTask1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"scope\"") 1)
        (List.drop 8 (fixtureBytes Fixture.attachmentsTask))) :=
  wrFrontBothKeyStep "scope" wrFKeyScope wrFrontAttachmentsTaskKeyRaw1
    (wrFrontDropJoin wrFAttachmentsTaskSuffix1 wrFAttachmentsTaskSuffix8) wrFrontAttachmentsTaskColonTail8

private theorem wrFAttachmentsTask8 :
    next ⟨8, List.drop 8 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 8)
        (List.drop 9 (fixtureBytes Fixture.attachmentsTask))) :=
  wrFStep wrFrontAttachmentsTaskColonTail8 rfl
    (nextBracesAndSeparators 8 (List.drop 9 (fixtureBytes Fixture.attachmentsTask))).2.2.1

private theorem wrFAttachmentsTask9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 9)
        (List.drop 10 (fixtureBytes Fixture.attachmentsTask))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFAttachmentsTaskSuffix9 wrFAttachmentsTaskSuffix10) rfl
    (nextBracesAndSeparators 9 (List.drop 10 (fixtureBytes Fixture.attachmentsTask))).1

private theorem wrFAttachmentsTask10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"taskId\"") 10)
        (List.drop 18 (fixtureBytes Fixture.attachmentsTask))) :=
  wrFrontBothKeyStep "taskId" wrFKeyTaskId wrFrontAttachmentsTaskKeyRaw10
    (wrFrontDropJoin wrFAttachmentsTaskSuffix10 wrFAttachmentsTaskSuffix18) wrFrontAttachmentsTaskColonTail18

private theorem wrFAttachmentsTask18 :
    next ⟨18, List.drop 18 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 18)
        (List.drop 19 (fixtureBytes Fixture.attachmentsTask))) :=
  wrFStep wrFrontAttachmentsTaskColonTail18 rfl
    (nextBracesAndSeparators 18 (List.drop 19 (fixtureBytes Fixture.attachmentsTask))).2.2.1

private theorem wrFAttachmentsTaskScan19 :
    scanQ (literal "\"T\"" ++ (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) =
      some ((literal "\"T\""), (([125] : Bytes) ++ (([125] : Bytes) ++ ([] : Bytes)))) := rfl

private theorem wrFAttachmentsTask19 :
    next ⟨19, List.drop 19 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"T\"") 19)
        (List.drop 22 (fixtureBytes Fixture.attachmentsTask))) :=
  wrFStep wrFAttachmentsTaskSuffix19 wrFAttachmentsTaskSuffix22
    (wrFQuotedStep 19 ((literal "\"T\"").drop 1) _ wrFAttachmentsTaskScan19)

private theorem wrFAttachmentsTask22 :
    next ⟨22, List.drop 22 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 22)
        (List.drop 23 (fixtureBytes Fixture.attachmentsTask))) :=
  wrFStep (wrFrontDropJoin (raw := [125]) wrFAttachmentsTaskSuffix22 wrFAttachmentsTaskSuffix23) rfl
    (nextBracesAndSeparators 22 (List.drop 23 (fixtureBytes Fixture.attachmentsTask))).2.1

private theorem wrFAttachmentsTask23 :
    next ⟨23, List.drop 23 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 23) []) :=
  wrFStep wrFAttachmentsTaskSuffix23 rfl (nextBracesAndSeparators 23 []).2.1

private theorem wrFAttachmentsTask24 :
    next ⟨24, List.drop 24 (fixtureBytes Fixture.attachmentsTask)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 24) [] (some TokenError.eof)) :=
  wrFStep wrFAttachmentsTaskSuffix24 rfl (nextEnd 24 []).1

private theorem wrFrontAttachmentsTaskAtom19 (q : Nat) :
    wireValue (q + 1) 2 2
      (tokenLook (Tok.mk K.str (literal "\"T\"") 19) (List.drop 22 (fixtureBytes Fixture.attachmentsTask))) = .success
      (⟨3, 2, []⟩, ⟨22, List.drop 22 (fixtureBytes Fixture.attachmentsTask)⟩) ∧
    coreValue (q + 1) 2
      (tokenLook (Tok.mk K.str (literal "\"T\"") 19) (List.drop 22 (fixtureBytes Fixture.attachmentsTask))) = .success
      (.str (literal "T"), ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 22) (List.drop 23 (fixtureBytes Fixture.attachmentsTask)))) :=
  stringPasses q 2 2 19 (literal "\"T\"") (literal "T") (List.drop 22 (fixtureBytes Fixture.attachmentsTask)) (tokenLook (Tok.mk K.closeBrace [125] 22) (List.drop 23 (fixtureBytes Fixture.attachmentsTask)))
    (by decide) wrFStringTWire wrFStringTCore wrFAttachmentsTask22

private theorem wrFAttachmentsTaskAtom19 :
    wireValue 21 2 2
      (tokenLook (Tok.mk K.str (literal "\"T\"") 19) (List.drop 22 (fixtureBytes Fixture.attachmentsTask))) = .success
      (⟨3, 2, []⟩, ⟨22, List.drop 22 (fixtureBytes Fixture.attachmentsTask)⟩) ∧
    coreValue 21 2
      (tokenLook (Tok.mk K.str (literal "\"T\"") 19) (List.drop 22 (fixtureBytes Fixture.attachmentsTask))) = .success
      (.str (literal "T"), ⟨2, 2, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 22) (List.drop 23 (fixtureBytes Fixture.attachmentsTask)))) :=
  wrFrontAttachmentsTaskAtom19 20

private theorem wrFrontAttachmentsTaskWire9 (q : Nat) :
    wireValue (q + 3) 1 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.attachmentsTask))) = .success
      (⟨3, 2, [namedEvent 2 "taskId" 1]⟩, ⟨23, List.drop 23 (fixtureBytes Fixture.attachmentsTask)⟩) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"taskId\"") 10)
    (List.drop 18 (fixtureBytes Fixture.attachmentsTask))
  let at18 : Look := tokenLook (Tok.mk K.colon [58] 18)
    (List.drop 19 (fixtureBytes Fixture.attachmentsTask))
  let at19 : Look := tokenLook (Tok.mk K.str (literal "\"T\"") 19)
    (List.drop 22 (fixtureBytes Fixture.attachmentsTask))
  let at22 : Look := tokenLook (Tok.mk K.closeBrace [125] 22)
    (List.drop 23 (fixtureBytes Fixture.attachmentsTask))
  have after10 : next at10.after = .success at18 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"taskId\""), 10⟩) (err := none) (s := 18) rfl wrFAttachmentsTask18
  have after18 : next at18.after = .success at19 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 18⟩) (err := none) (s := 19) rfl wrFAttachmentsTask19
  have key10 : wireKey at10 [] = .success (literal "taskId") :=
    wrFrontBothWireKey "taskId" wrFKeyTaskId []
      wrFrontAttachmentsTaskKeyRaw10 wrFrontAttachmentsTaskColonTail18 (by decide) (by decide)
  have members10 := wireLastMember (q + 1) 2 2 []
    at10 at18 at19 at22 (literal "taskId")
    ⟨3, 2, []⟩ ⟨22, List.drop 22 (fixtureBytes Fixture.attachmentsTask)⟩
    key10 after10 rfl after18 (wrFrontAttachmentsTaskAtom19 q).1 wrFAttachmentsTask22 rfl
  exact wireNonemptyObject (q + 2) 1 1 9 (List.drop 10 (fixtureBytes Fixture.attachmentsTask)) at10
    ⟨3, 2, [namedEvent 2 "taskId" 1]⟩ ⟨23, List.drop 23 (fixtureBytes Fixture.attachmentsTask)⟩
    (by decide) (by decide) wrFAttachmentsTask10 (by decide) members10

private theorem wrFAttachmentsTaskWire9 :
    wireValue 23 1 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.attachmentsTask))) = .success
      (⟨3, 2, [namedEvent 2 "taskId" 1]⟩, ⟨23, List.drop 23 (fixtureBytes Fixture.attachmentsTask)⟩) :=
  wrFrontAttachmentsTaskWire9 20

private theorem wrFrontAttachmentsTaskCore9 (q : Nat) :
    coreValue (q + 3) 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.attachmentsTask))) = .success
      (.obj [((literal "taskId"), .str (literal "T"))], ⟨1, 2, [namedEvent 2 "taskId" 1]⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 23) [])) := by
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"taskId\"") 10)
    (List.drop 18 (fixtureBytes Fixture.attachmentsTask))
  let at18 : Look := tokenLook (Tok.mk K.colon [58] 18)
    (List.drop 19 (fixtureBytes Fixture.attachmentsTask))
  let at19 : Look := tokenLook (Tok.mk K.str (literal "\"T\"") 19)
    (List.drop 22 (fixtureBytes Fixture.attachmentsTask))
  let at22 : Look := tokenLook (Tok.mk K.closeBrace [125] 22)
    (List.drop 23 (fixtureBytes Fixture.attachmentsTask))
  let at23 : Look := tokenLook (Tok.mk K.closeBrace [125] 23) []
  have after10 : next at10.after = .success at18 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"taskId\""), 10⟩) (err := none) (s := 18) rfl wrFAttachmentsTask18
  have after18 : next at18.after = .success at19 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 18⟩) (err := none) (s := 19) rfl wrFAttachmentsTask19
  have after22 : next at22.after = .success at23 :=
    wrFrontReadAfter (tok := ⟨.closeBrace, [125], 22⟩) (err := none) (s := 23) rfl wrFAttachmentsTask23
  have key10 : coreRead at10.token.raw = some (literal "taskId") :=
    (congrArg coreRead wrFrontAttachmentsTaskKeyRaw10).trans
      (nextLiteralKey "taskId" wrFKeyTaskId 10 (List.drop 19 (fixtureBytes Fixture.attachmentsTask))).2.2
  have members10 := coreLastMember (q + 1) 2 [] false
    at10 at18 at19 at22 (literal "taskId") (.str (literal "T"))
    ⟨2, 2, []⟩
    rfl key10 after10 rfl after18 (wrFrontAttachmentsTaskAtom19 q).2
    rfl (by decide)
  exact coreObject (q + 2) 1 9 (List.drop 10 (fixtureBytes Fixture.attachmentsTask)) at10 at22 at23
    [((literal "taskId"), .str (literal "T"))] 2 [namedEvent 2 "taskId" 1]
    (by decide) wrFAttachmentsTask10 members10 rfl after22

private theorem wrFAttachmentsTaskCore9 :
    coreValue 23 1
      (tokenLook (Tok.mk K.openBrace [123] 9) (List.drop 10 (fixtureBytes Fixture.attachmentsTask))) = .success
      (.obj [((literal "taskId"), .str (literal "T"))], ⟨1, 2, [namedEvent 2 "taskId" 1]⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 23) [])) :=
  wrFrontAttachmentsTaskCore9 20

private theorem wrFrontAttachmentsTaskWire0 (q : Nat) :
    wireValue (q + 5) 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsTask))) = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩, ⟨24, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1)
    (List.drop 8 (fixtureBytes Fixture.attachmentsTask))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8)
    (List.drop 9 (fixtureBytes Fixture.attachmentsTask))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9)
    (List.drop 10 (fixtureBytes Fixture.attachmentsTask))
  let at23 : Look := tokenLook (Tok.mk K.closeBrace [125] 23) []
  have after1 : next at1.after = .success at8 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"scope\""), 1⟩) (err := none) (s := 8) rfl wrFAttachmentsTask8
  have after8 : next at8.after = .success at9 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 8⟩) (err := none) (s := 9) rfl wrFAttachmentsTask9
  have key1 : wireKey at1 [] = .success (literal "scope") :=
    wrFrontBothWireKey "scope" wrFKeyScope []
      wrFrontAttachmentsTaskKeyRaw1 wrFrontAttachmentsTaskColonTail8 (by decide) (by decide)
  have members1 := wireLastMember (q + 3) 1 1 []
    at1 at8 at9 at23 (literal "scope")
    ⟨3, 2, [namedEvent 2 "taskId" 1]⟩ ⟨23, List.drop 23 (fixtureBytes Fixture.attachmentsTask)⟩
    key1 after1 rfl after8 (wrFrontAttachmentsTaskWire9 q) wrFAttachmentsTask23 rfl
  exact wireNonemptyObject (q + 4) 0 0 0 (List.drop 1 (fixtureBytes Fixture.attachmentsTask)) at1
    ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩ ⟨24, []⟩
    (by decide) (by decide) wrFAttachmentsTask1 (by decide) members1

private theorem wrFAttachmentsTaskWire0 :
    wireValue 25 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsTask))) = .success
      (⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩, ⟨24, []⟩) :=
  wrFrontAttachmentsTaskWire0 20

private theorem wrFrontAttachmentsTaskCore0 (q : Nat) :
    coreValue (q + 5) 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsTask))) = .success
      (.obj [((literal "scope"), .obj [((literal "taskId"), .str (literal "T"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 24) [] (some TokenError.eof))) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"scope\"") 1)
    (List.drop 8 (fixtureBytes Fixture.attachmentsTask))
  let at8 : Look := tokenLook (Tok.mk K.colon [58] 8)
    (List.drop 9 (fixtureBytes Fixture.attachmentsTask))
  let at9 : Look := tokenLook (Tok.mk K.openBrace [123] 9)
    (List.drop 10 (fixtureBytes Fixture.attachmentsTask))
  let at23 : Look := tokenLook (Tok.mk K.closeBrace [125] 23) []
  let at24 : Look := tokenLook (Tok.mk K.eof [] 24) [] (some TokenError.eof)
  have after1 : next at1.after = .success at8 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"scope\""), 1⟩) (err := none) (s := 8) rfl wrFAttachmentsTask8
  have after8 : next at8.after = .success at9 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 8⟩) (err := none) (s := 9) rfl wrFAttachmentsTask9
  have after23 : next at23.after = .success at24 := by
    have stepped : next (C.mk 24 ([] : Bytes)) = .success at24 :=
      (congrArg (fun z : Bytes => next (C.mk 24 z)) wrFAttachmentsTaskSuffix24).symm.trans
        wrFAttachmentsTask24
    exact wrFrontReadAfter (tok := ⟨.closeBrace, [125], 23⟩) (err := none) (s := 24) rfl stepped
  have key1 : coreRead at1.token.raw = some (literal "scope") :=
    (congrArg coreRead wrFrontAttachmentsTaskKeyRaw1).trans
      (nextLiteralKey "scope" wrFKeyScope 1 (List.drop 9 (fixtureBytes Fixture.attachmentsTask))).2.2
  have members1 := coreLastMember (q + 3) 1 [] false
    at1 at8 at9 at23 (literal "scope") (.obj [((literal "taskId"), .str (literal "T"))])
    ⟨1, 2, [namedEvent 2 "taskId" 1]⟩
    rfl key1 after1 rfl after8 (wrFrontAttachmentsTaskCore9 q)
    rfl (by decide)
  exact coreObject (q + 4) 0 0 (List.drop 1 (fixtureBytes Fixture.attachmentsTask)) at1 at23 at24
    [((literal "scope"), .obj [((literal "taskId"), .str (literal "T"))])] 2 [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]
    (by decide) wrFAttachmentsTask1 members1 rfl after23

private theorem wrFAttachmentsTaskCore0 :
    coreValue 25 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsTask))) = .success
      (.obj [((literal "scope"), .obj [((literal "taskId"), .str (literal "T"))])], ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 24) [] (some TokenError.eof))) :=
  wrFrontAttachmentsTaskCore0 20

private theorem wrFAttachmentsTaskHead : List.head? (fixtureBytes Fixture.attachmentsTask) = some 123 := rfl

private theorem wrFAttachmentsTaskLength : List.length (fixtureBytes Fixture.attachmentsTask) = 24 := rfl

private theorem wrFAttachmentsTaskCanonical : CanonicalUtf8 (fixtureBytes Fixture.attachmentsTask) := asciiCanonical (fixtureBytes Fixture.attachmentsTask) rfl

private theorem wrFAttachmentsTaskBound : List.length (fixtureBytes Fixture.attachmentsTask) ≤ 65536 := by
  rw [wrFAttachmentsTaskLength]
  decide

private theorem fixturePassesAttachmentsTask :
    let b := fixtureBytes .attachmentsTask
    let walk := fixtureWalk .attachmentsTask
    let finish : Tok := ⟨.eof, [], fixtureEOF .attachmentsTask⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .attachmentsTask, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .attachmentsTask) := by
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsTask))
  have passes := wrFrontFinishAtLength (fixtureBytes Fixture.attachmentsTask) 24 65536 first
    ⟨3, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩
    ⟨0, 2, [namedEvent 1 "scope" 1, namedEvent 2 "taskId" 1]⟩
    [((literal "scope"), .obj [((literal "taskId"), .str (literal "T"))])]
    wrFAttachmentsTaskLength wrFAttachmentsTaskHead wrFAttachmentsTaskCanonical wrFAttachmentsTaskBound
    wrFAttachmentsTask0 wrFAttachmentsTaskWire0 wrFAttachmentsTaskCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

end

section

private theorem wrFAttachmentsGetSuffix0 :
    List.drop 0 (fixtureBytes Fixture.attachmentsGet) =
      (([123] : Bytes) ++ (literal "\"id\"" ++ (([58] : Bytes) ++ (literal "\"A\"" ++
      (([125] : Bytes) ++ ([] : Bytes)))))) := by
  let flat1 (tail : Bytes) : Bytes :=
    [123, 34, 105, 100, 34, 58, 34, 65, 34, 125] ++ tail
  let chunks1 (tail : Bytes) : Bytes :=
    [123] ++ ((literal "\"id\"") ++ ([58] ++ ((literal "\"A\"") ++ ([125] ++ tail))))
  have source : List.drop 0 (fixtureBytes Fixture.attachmentsGet) = (flat1 []) := rfl
  have chunkBytes1 (tail : Bytes) : flat1 tail = chunks1 tail := rfl
  have expanded : (flat1 []) = (chunks1 []) :=
    chunkBytes1 []
  exact source.trans expanded

private theorem wrFAttachmentsGetSuffix1 :
    List.drop 1 (fixtureBytes Fixture.attachmentsGet) =
      (literal "\"id\"" ++ (([58] : Bytes) ++ (literal "\"A\"" ++ (([125] : Bytes) ++
      ([] : Bytes))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFAttachmentsGetSuffix0 rfl

private theorem wrFAttachmentsGetSuffix5 :
    List.drop 5 (fixtureBytes Fixture.attachmentsGet) =
      (([58] : Bytes) ++ (literal "\"A\"" ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"id\"")) wrFAttachmentsGetSuffix1 rfl

private theorem wrFAttachmentsGetSuffix6 :
    List.drop 6 (fixtureBytes Fixture.attachmentsGet) =
      (literal "\"A\"" ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 5) (raw := [58]) wrFAttachmentsGetSuffix5 rfl

private theorem wrFAttachmentsGetSuffix9 :
    List.drop 9 (fixtureBytes Fixture.attachmentsGet) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 6) (raw := (literal "\"A\"")) wrFAttachmentsGetSuffix6 rfl

private theorem wrFAttachmentsGetSuffix10 :
    List.drop 10 (fixtureBytes Fixture.attachmentsGet) =
      ([] : Bytes) :=
  wrFDropChunk (a := 9) (raw := [125]) wrFAttachmentsGetSuffix9 rfl

private theorem wrFrontAttachmentsGetKeyRaw1 : literal "\"id\"" = keyToken "id" := rfl

private theorem wrFrontAttachmentsGetColonTail5 :
    List.drop 5 (fixtureBytes Fixture.attachmentsGet) = 58 :: (List.drop 6 (fixtureBytes Fixture.attachmentsGet)) :=
  wrFrontDropJoin (raw := [58]) wrFAttachmentsGetSuffix5 wrFAttachmentsGetSuffix6

private theorem wrFAttachmentsGet0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.attachmentsGet)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0)
        (List.drop 1 (fixtureBytes Fixture.attachmentsGet))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFAttachmentsGetSuffix0 wrFAttachmentsGetSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.attachmentsGet))).1

private theorem wrFAttachmentsGet1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.attachmentsGet)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"id\"") 1)
        (List.drop 5 (fixtureBytes Fixture.attachmentsGet))) :=
  wrFrontBothKeyStep "id" wrFKeyId wrFrontAttachmentsGetKeyRaw1
    (wrFrontDropJoin wrFAttachmentsGetSuffix1 wrFAttachmentsGetSuffix5) wrFrontAttachmentsGetColonTail5

private theorem wrFAttachmentsGet5 :
    next ⟨5, List.drop 5 (fixtureBytes Fixture.attachmentsGet)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 5)
        (List.drop 6 (fixtureBytes Fixture.attachmentsGet))) :=
  wrFStep wrFrontAttachmentsGetColonTail5 rfl
    (nextBracesAndSeparators 5 (List.drop 6 (fixtureBytes Fixture.attachmentsGet))).2.2.1

private theorem wrFAttachmentsGetScan6 :
    scanQ (literal "\"A\"" ++ (([125] : Bytes) ++ ([] : Bytes))) =
      some ((literal "\"A\""), (([125] : Bytes) ++ ([] : Bytes))) := rfl

private theorem wrFAttachmentsGet6 :
    next ⟨6, List.drop 6 (fixtureBytes Fixture.attachmentsGet)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"A\"") 6)
        (List.drop 9 (fixtureBytes Fixture.attachmentsGet))) :=
  wrFStep wrFAttachmentsGetSuffix6 wrFAttachmentsGetSuffix9
    (wrFQuotedStep 6 ((literal "\"A\"").drop 1) _ wrFAttachmentsGetScan6)

private theorem wrFAttachmentsGet9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.attachmentsGet)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 9) []) :=
  wrFStep wrFAttachmentsGetSuffix9 rfl (nextBracesAndSeparators 9 []).2.1

private theorem wrFAttachmentsGet10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.attachmentsGet)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof)) :=
  wrFStep wrFAttachmentsGetSuffix10 rfl (nextEnd 10 []).1

private theorem wrFrontAttachmentsGetAtom6 (q : Nat) :
    wireValue (q + 1) 1 1
      (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 (fixtureBytes Fixture.attachmentsGet))) = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 (fixtureBytes Fixture.attachmentsGet)⟩) ∧
    coreValue (q + 1) 1
      (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 (fixtureBytes Fixture.attachmentsGet))) = .success
      (.str (literal "A"), ⟨1, 1, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 9) [])) :=
  stringPasses q 1 1 6 (literal "\"A\"") (literal "A") (List.drop 9 (fixtureBytes Fixture.attachmentsGet)) (tokenLook (Tok.mk K.closeBrace [125] 9) [])
    (by decide) wrFStringAWire wrFStringACore wrFAttachmentsGet9

private theorem wrFAttachmentsGetAtom6 :
    wireValue 9 1 1
      (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 (fixtureBytes Fixture.attachmentsGet))) = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 (fixtureBytes Fixture.attachmentsGet)⟩) ∧
    coreValue 9 1
      (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 (fixtureBytes Fixture.attachmentsGet))) = .success
      (.str (literal "A"), ⟨1, 1, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 9) [])) :=
  wrFrontAttachmentsGetAtom6 8

private theorem wrFrontAttachmentsGetWire0 (q : Nat) :
    wireValue (q + 3) 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsGet))) = .success
      (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"id\"") 1)
    (List.drop 5 (fixtureBytes Fixture.attachmentsGet))
  let at5 : Look := tokenLook (Tok.mk K.colon [58] 5)
    (List.drop 6 (fixtureBytes Fixture.attachmentsGet))
  let at6 : Look := tokenLook (Tok.mk K.str (literal "\"A\"") 6)
    (List.drop 9 (fixtureBytes Fixture.attachmentsGet))
  let at9 : Look := tokenLook (Tok.mk K.closeBrace [125] 9) []
  have after1 : next at1.after = .success at5 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"id\""), 1⟩) (err := none) (s := 5) rfl wrFAttachmentsGet5
  have after5 : next at5.after = .success at6 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 5⟩) (err := none) (s := 6) rfl wrFAttachmentsGet6
  have key1 : wireKey at1 [] = .success (literal "id") :=
    wrFrontBothWireKey "id" wrFKeyId []
      wrFrontAttachmentsGetKeyRaw1 wrFrontAttachmentsGetColonTail5 (by decide) (by decide)
  have members1 := wireLastMember (q + 1) 1 1 []
    at1 at5 at6 at9 (literal "id")
    ⟨2, 1, []⟩ ⟨9, List.drop 9 (fixtureBytes Fixture.attachmentsGet)⟩
    key1 after1 rfl after5 (wrFrontAttachmentsGetAtom6 q).1 wrFAttachmentsGet9 rfl
  exact wireNonemptyObject (q + 2) 0 0 0 (List.drop 1 (fixtureBytes Fixture.attachmentsGet)) at1
    ⟨2, 1, [namedEvent 1 "id" 1]⟩ ⟨10, []⟩
    (by decide) (by decide) wrFAttachmentsGet1 (by decide) members1

private theorem wrFAttachmentsGetWire0 :
    wireValue 11 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsGet))) = .success
      (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨10, []⟩) :=
  wrFrontAttachmentsGetWire0 8

private theorem wrFrontAttachmentsGetCore0 (q : Nat) :
    coreValue (q + 3) 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsGet))) = .success
      (.obj [((literal "id"), .str (literal "A"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"id\"") 1)
    (List.drop 5 (fixtureBytes Fixture.attachmentsGet))
  let at5 : Look := tokenLook (Tok.mk K.colon [58] 5)
    (List.drop 6 (fixtureBytes Fixture.attachmentsGet))
  let at6 : Look := tokenLook (Tok.mk K.str (literal "\"A\"") 6)
    (List.drop 9 (fixtureBytes Fixture.attachmentsGet))
  let at9 : Look := tokenLook (Tok.mk K.closeBrace [125] 9) []
  let at10 : Look := tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof)
  have after1 : next at1.after = .success at5 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"id\""), 1⟩) (err := none) (s := 5) rfl wrFAttachmentsGet5
  have after5 : next at5.after = .success at6 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 5⟩) (err := none) (s := 6) rfl wrFAttachmentsGet6
  have after9 : next at9.after = .success at10 := by
    have stepped : next (C.mk 10 ([] : Bytes)) = .success at10 :=
      (congrArg (fun z : Bytes => next (C.mk 10 z)) wrFAttachmentsGetSuffix10).symm.trans
        wrFAttachmentsGet10
    exact wrFrontReadAfter (tok := ⟨.closeBrace, [125], 9⟩) (err := none) (s := 10) rfl stepped
  have key1 : coreRead at1.token.raw = some (literal "id") :=
    (congrArg coreRead wrFrontAttachmentsGetKeyRaw1).trans
      (nextLiteralKey "id" wrFKeyId 1 (List.drop 6 (fixtureBytes Fixture.attachmentsGet))).2.2
  have members1 := coreLastMember (q + 1) 1 [] false
    at1 at5 at6 at9 (literal "id") (.str (literal "A"))
    ⟨1, 1, []⟩
    rfl key1 after1 rfl after5 (wrFrontAttachmentsGetAtom6 q).2
    rfl (by decide)
  exact coreObject (q + 2) 0 0 (List.drop 1 (fixtureBytes Fixture.attachmentsGet)) at1 at9 at10
    [((literal "id"), .str (literal "A"))] 1 [namedEvent 1 "id" 1]
    (by decide) wrFAttachmentsGet1 members1 rfl after9

private theorem wrFAttachmentsGetCore0 :
    coreValue 11 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsGet))) = .success
      (.obj [((literal "id"), .str (literal "A"))], ⟨0, 1, [namedEvent 1 "id" 1]⟩,
        (tokenLook (Tok.mk K.eof [] 10) [] (some TokenError.eof))) :=
  wrFrontAttachmentsGetCore0 8

private theorem wrFAttachmentsGetHead : List.head? (fixtureBytes Fixture.attachmentsGet) = some 123 := rfl

private theorem wrFAttachmentsGetLength : List.length (fixtureBytes Fixture.attachmentsGet) = 10 := rfl

private theorem wrFAttachmentsGetCanonical : CanonicalUtf8 (fixtureBytes Fixture.attachmentsGet) := asciiCanonical (fixtureBytes Fixture.attachmentsGet) rfl

private theorem wrFAttachmentsGetBound : List.length (fixtureBytes Fixture.attachmentsGet) ≤ 65536 := by
  rw [wrFAttachmentsGetLength]
  decide

private theorem fixturePassesAttachmentsGet :
    let b := fixtureBytes .attachmentsGet
    let walk := fixtureWalk .attachmentsGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .attachmentsGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .attachmentsGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .attachmentsGet) := by
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.attachmentsGet))
  have passes := wrFrontFinishAtLength (fixtureBytes Fixture.attachmentsGet) 10 65536 first
    ⟨2, 1, [namedEvent 1 "id" 1]⟩
    ⟨0, 1, [namedEvent 1 "id" 1]⟩
    [((literal "id"), .str (literal "A"))]
    wrFAttachmentsGetLength wrFAttachmentsGetHead wrFAttachmentsGetCanonical wrFAttachmentsGetBound
    wrFAttachmentsGet0 wrFAttachmentsGetWire0 wrFAttachmentsGetCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

end

section

private theorem wrFDownloadSuffix0 :
    List.drop 0 (fixtureBytes Fixture.download) =
      (([123] : Bytes) ++ (literal "\"id\"" ++ (([58] : Bytes) ++ (literal "\"A\"" ++
      (([44] : Bytes) ++ (literal "\"destination\"" ++ (([58] : Bytes) ++
      (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ ([] : Bytes)))))))))) := by
  let flat1 (tail : Bytes) : Bytes :=
    [123, 34, 105, 100, 34, 58, 34, 65, 34] ++ tail
  let flat2 (tail : Bytes) : Bytes :=
    [44, 34, 100, 101, 115, 116, 105, 110, 97, 116, 105, 111, 110, 34, 58] ++ tail
  let flat3 (tail : Bytes) : Bytes :=
    [34, 47, 116, 109, 112, 47, 97, 92, 34, 98, 92, 92, 99, 34, 125] ++ tail
  let chunks1 (tail : Bytes) : Bytes :=
    [123] ++ ((literal "\"id\"") ++ ([58] ++ ((literal "\"A\"") ++ tail)))
  let chunks2 (tail : Bytes) : Bytes :=
    [44] ++ ((literal "\"destination\"") ++ ([58] ++ tail))
  let chunks3 (tail : Bytes) : Bytes :=
    (literal "\"/tmp/a\\\"b\\\\c\"") ++ ([125] ++ tail)
  have source : List.drop 0 (fixtureBytes Fixture.download) = (flat1 (flat2 (flat3 []))) := rfl
  have chunkBytes1 (tail : Bytes) : flat1 tail = chunks1 tail := rfl
  have chunkBytes2 (tail : Bytes) : flat2 tail = chunks2 tail := rfl
  have chunkBytes3 (tail : Bytes) : flat3 tail = chunks3 tail := rfl
  have expanded : (flat1 (flat2 (flat3 []))) = (chunks1 (chunks2 (chunks3 []))) :=
    (chunkBytes1 (flat2 (flat3 []))).trans (congrArg chunks1 ((chunkBytes2 (flat3 [])).trans (congrArg chunks2 (chunkBytes3 []))))
  exact source.trans expanded

private theorem wrFDownloadSuffix1 :
    List.drop 1 (fixtureBytes Fixture.download) =
      (literal "\"id\"" ++ (([58] : Bytes) ++ (literal "\"A\"" ++ (([44] : Bytes) ++
      (literal "\"destination\"" ++ (([58] : Bytes) ++ (literal "\"/tmp/a\\\"b\\\\c\"" ++
      (([125] : Bytes) ++ ([] : Bytes))))))))) :=
  wrFDropChunk (a := 0) (raw := [123]) wrFDownloadSuffix0 rfl

private theorem wrFDownloadSuffix5 :
    List.drop 5 (fixtureBytes Fixture.download) =
      (([58] : Bytes) ++ (literal "\"A\"" ++ (([44] : Bytes) ++ (literal "\"destination\"" ++
      (([58] : Bytes) ++ (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++
      ([] : Bytes)))))))) :=
  wrFDropChunk (a := 1) (raw := (literal "\"id\"")) wrFDownloadSuffix1 rfl

private theorem wrFDownloadSuffix6 :
    List.drop 6 (fixtureBytes Fixture.download) =
      (literal "\"A\"" ++ (([44] : Bytes) ++ (literal "\"destination\"" ++ (([58] : Bytes) ++
      (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ ([] : Bytes))))))) :=
  wrFDropChunk (a := 5) (raw := [58]) wrFDownloadSuffix5 rfl

private theorem wrFDownloadSuffix9 :
    List.drop 9 (fixtureBytes Fixture.download) =
      (([44] : Bytes) ++ (literal "\"destination\"" ++ (([58] : Bytes) ++
      (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ ([] : Bytes)))))) :=
  wrFDropChunk (a := 6) (raw := (literal "\"A\"")) wrFDownloadSuffix6 rfl

private theorem wrFDownloadSuffix10 :
    List.drop 10 (fixtureBytes Fixture.download) =
      (literal "\"destination\"" ++ (([58] : Bytes) ++ (literal "\"/tmp/a\\\"b\\\\c\"" ++
      (([125] : Bytes) ++ ([] : Bytes))))) :=
  wrFDropChunk (a := 9) (raw := [44]) wrFDownloadSuffix9 rfl

private theorem wrFDownloadSuffix23 :
    List.drop 23 (fixtureBytes Fixture.download) =
      (([58] : Bytes) ++ (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ ([] : Bytes)))) :=
  wrFDropChunk (a := 10) (raw := (literal "\"destination\"")) wrFDownloadSuffix10 rfl

private theorem wrFDownloadSuffix24 :
    List.drop 24 (fixtureBytes Fixture.download) =
      (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ ([] : Bytes))) :=
  wrFDropChunk (a := 23) (raw := [58]) wrFDownloadSuffix23 rfl

private theorem wrFDownloadSuffix38 :
    List.drop 38 (fixtureBytes Fixture.download) =
      (([125] : Bytes) ++ ([] : Bytes)) :=
  wrFDropChunk (a := 24) (raw := (literal "\"/tmp/a\\\"b\\\\c\"")) wrFDownloadSuffix24 rfl

private theorem wrFDownloadSuffix39 :
    List.drop 39 (fixtureBytes Fixture.download) =
      ([] : Bytes) :=
  wrFDropChunk (a := 38) (raw := [125]) wrFDownloadSuffix38 rfl

private theorem wrFrontDownloadKeyRaw1 : literal "\"id\"" = keyToken "id" := rfl

private theorem wrFrontDownloadColonTail5 :
    List.drop 5 (fixtureBytes Fixture.download) = 58 :: (List.drop 6 (fixtureBytes Fixture.download)) :=
  wrFrontDropJoin (raw := [58]) wrFDownloadSuffix5 wrFDownloadSuffix6

private theorem wrFrontDownloadKeyRaw10 : literal "\"destination\"" = keyToken "destination" := rfl

private theorem wrFrontDownloadColonTail23 :
    List.drop 23 (fixtureBytes Fixture.download) = 58 :: (List.drop 24 (fixtureBytes Fixture.download)) :=
  wrFrontDropJoin (raw := [58]) wrFDownloadSuffix23 wrFDownloadSuffix24

private theorem wrFDownload0 :
    next ⟨0, List.drop 0 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.openBrace [123] 0)
        (List.drop 1 (fixtureBytes Fixture.download))) :=
  wrFStep (wrFrontDropJoin (raw := [123]) wrFDownloadSuffix0 wrFDownloadSuffix1) rfl
    (nextBracesAndSeparators 0 (List.drop 1 (fixtureBytes Fixture.download))).1

private theorem wrFDownload1 :
    next ⟨1, List.drop 1 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"id\"") 1)
        (List.drop 5 (fixtureBytes Fixture.download))) :=
  wrFrontBothKeyStep "id" wrFKeyId wrFrontDownloadKeyRaw1
    (wrFrontDropJoin wrFDownloadSuffix1 wrFDownloadSuffix5) wrFrontDownloadColonTail5

private theorem wrFDownload5 :
    next ⟨5, List.drop 5 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 5)
        (List.drop 6 (fixtureBytes Fixture.download))) :=
  wrFStep wrFrontDownloadColonTail5 rfl
    (nextBracesAndSeparators 5 (List.drop 6 (fixtureBytes Fixture.download))).2.2.1

private theorem wrFDownloadScan6 :
    scanQ (literal "\"A\"" ++ (([44] : Bytes) ++ (literal "\"destination\"" ++ (([58] : Bytes) ++ (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ ([] : Bytes))))))) =
      some ((literal "\"A\""), (([44] : Bytes) ++ (literal "\"destination\"" ++ (([58] : Bytes) ++ (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ ([] : Bytes))))))) := rfl

private theorem wrFDownload6 :
    next ⟨6, List.drop 6 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"A\"") 6)
        (List.drop 9 (fixtureBytes Fixture.download))) :=
  wrFStep wrFDownloadSuffix6 wrFDownloadSuffix9
    (wrFQuotedStep 6 ((literal "\"A\"").drop 1) _ wrFDownloadScan6)

private theorem wrFDownload9 :
    next ⟨9, List.drop 9 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.comma [44] 9)
        (List.drop 10 (fixtureBytes Fixture.download))) :=
  wrFStep (wrFrontDropJoin (raw := [44]) wrFDownloadSuffix9 wrFDownloadSuffix10) rfl
    (nextBracesAndSeparators 9 (List.drop 10 (fixtureBytes Fixture.download))).2.2.2

private theorem wrFDownload10 :
    next ⟨10, List.drop 10 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"destination\"") 10)
        (List.drop 23 (fixtureBytes Fixture.download))) :=
  wrFrontBothKeyStep "destination" wrFKeyDestination wrFrontDownloadKeyRaw10
    (wrFrontDropJoin wrFDownloadSuffix10 wrFDownloadSuffix23) wrFrontDownloadColonTail23

private theorem wrFDownload23 :
    next ⟨23, List.drop 23 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.colon [58] 23)
        (List.drop 24 (fixtureBytes Fixture.download))) :=
  wrFStep wrFrontDownloadColonTail23 rfl
    (nextBracesAndSeparators 23 (List.drop 24 (fixtureBytes Fixture.download))).2.2.1

private theorem wrFDownloadScan24 :
    scanQ (literal "\"/tmp/a\\\"b\\\\c\"" ++ (([125] : Bytes) ++ ([] : Bytes))) =
      some ((literal "\"/tmp/a\\\"b\\\\c\""), (([125] : Bytes) ++ ([] : Bytes))) := rfl

private theorem wrFDownload24 :
    next ⟨24, List.drop 24 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.str (literal "\"/tmp/a\\\"b\\\\c\"") 24)
        (List.drop 38 (fixtureBytes Fixture.download))) :=
  wrFStep wrFDownloadSuffix24 wrFDownloadSuffix38
    (wrFQuotedStep 24 ((literal "\"/tmp/a\\\"b\\\\c\"").drop 1) _ wrFDownloadScan24)

private theorem wrFDownload38 :
    next ⟨38, List.drop 38 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.closeBrace [125] 38) []) :=
  wrFStep wrFDownloadSuffix38 rfl (nextBracesAndSeparators 38 []).2.1

private theorem wrFDownload39 :
    next ⟨39, List.drop 39 (fixtureBytes Fixture.download)⟩ =
      .success (tokenLook (Tok.mk K.eof [] 39) [] (some TokenError.eof)) :=
  wrFStep wrFDownloadSuffix39 rfl (nextEnd 39 []).1

private theorem wrFrontDownloadAtom6 (q : Nat) :
    wireValue (q + 1) 1 1
      (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 (fixtureBytes Fixture.download))) = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 (fixtureBytes Fixture.download)⟩) ∧
    coreValue (q + 1) 1
      (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 (fixtureBytes Fixture.download))) = .success
      (.str (literal "A"), ⟨1, 1, []⟩,
        (tokenLook (Tok.mk K.comma [44] 9) (List.drop 10 (fixtureBytes Fixture.download)))) :=
  stringPasses q 1 1 6 (literal "\"A\"") (literal "A") (List.drop 9 (fixtureBytes Fixture.download)) (tokenLook (Tok.mk K.comma [44] 9) (List.drop 10 (fixtureBytes Fixture.download)))
    (by decide) wrFStringAWire wrFStringACore wrFDownload9

private theorem wrFDownloadAtom6 :
    wireValue 38 1 1
      (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 (fixtureBytes Fixture.download))) = .success
      (⟨2, 1, []⟩, ⟨9, List.drop 9 (fixtureBytes Fixture.download)⟩) ∧
    coreValue 38 1
      (tokenLook (Tok.mk K.str (literal "\"A\"") 6) (List.drop 9 (fixtureBytes Fixture.download))) = .success
      (.str (literal "A"), ⟨1, 1, []⟩,
        (tokenLook (Tok.mk K.comma [44] 9) (List.drop 10 (fixtureBytes Fixture.download)))) :=
  wrFrontDownloadAtom6 37

private theorem wrFrontDownloadAtom24 (q : Nat) :
    wireValue (q + 1) 1 2
      (tokenLook (Tok.mk K.str (literal "\"/tmp/a\\\"b\\\\c\"") 24) (List.drop 38 (fixtureBytes Fixture.download))) = .success
      (⟨3, 1, []⟩, ⟨38, List.drop 38 (fixtureBytes Fixture.download)⟩) ∧
    coreValue (q + 1) 1
      (tokenLook (Tok.mk K.str (literal "\"/tmp/a\\\"b\\\\c\"") 24) (List.drop 38 (fixtureBytes Fixture.download))) = .success
      (.str (literal "/tmp/a\"b\\c"), ⟨1, 1, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 38) [])) :=
  stringPasses q 1 2 24 (literal "\"/tmp/a\\\"b\\\\c\"") (literal "/tmp/a\"b\\c") (List.drop 38 (fixtureBytes Fixture.download)) (tokenLook (Tok.mk K.closeBrace [125] 38) [])
    (by decide) wrFStringDestinationWire wrFStringDestinationCore wrFDownload38

private theorem wrFDownloadAtom24 :
    wireValue 37 1 2
      (tokenLook (Tok.mk K.str (literal "\"/tmp/a\\\"b\\\\c\"") 24) (List.drop 38 (fixtureBytes Fixture.download))) = .success
      (⟨3, 1, []⟩, ⟨38, List.drop 38 (fixtureBytes Fixture.download)⟩) ∧
    coreValue 37 1
      (tokenLook (Tok.mk K.str (literal "\"/tmp/a\\\"b\\\\c\"") 24) (List.drop 38 (fixtureBytes Fixture.download))) = .success
      (.str (literal "/tmp/a\"b\\c"), ⟨1, 1, []⟩,
        (tokenLook (Tok.mk K.closeBrace [125] 38) [])) :=
  wrFrontDownloadAtom24 36

private theorem wrFrontDownloadWire0 (q : Nat) :
    wireValue (q + 4) 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.download))) = .success
      (⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩, ⟨39, []⟩) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"id\"") 1)
    (List.drop 5 (fixtureBytes Fixture.download))
  let at5 : Look := tokenLook (Tok.mk K.colon [58] 5)
    (List.drop 6 (fixtureBytes Fixture.download))
  let at6 : Look := tokenLook (Tok.mk K.str (literal "\"A\"") 6)
    (List.drop 9 (fixtureBytes Fixture.download))
  let at9 : Look := tokenLook (Tok.mk K.comma [44] 9)
    (List.drop 10 (fixtureBytes Fixture.download))
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"destination\"") 10)
    (List.drop 23 (fixtureBytes Fixture.download))
  let at23 : Look := tokenLook (Tok.mk K.colon [58] 23)
    (List.drop 24 (fixtureBytes Fixture.download))
  let at24 : Look := tokenLook (Tok.mk K.str (literal "\"/tmp/a\\\"b\\\\c\"") 24)
    (List.drop 38 (fixtureBytes Fixture.download))
  let at38 : Look := tokenLook (Tok.mk K.closeBrace [125] 38) []
  have after1 : next at1.after = .success at5 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"id\""), 1⟩) (err := none) (s := 5) rfl wrFDownload5
  have after5 : next at5.after = .success at6 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 5⟩) (err := none) (s := 6) rfl wrFDownload6
  have after9 : next at9.after = .success at10 :=
    wrFrontReadAfter (tok := ⟨.comma, [44], 9⟩) (err := none) (s := 10) rfl wrFDownload10
  have after10 : next at10.after = .success at23 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"destination\""), 10⟩) (err := none) (s := 23) rfl wrFDownload23
  have after23 : next at23.after = .success at24 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 23⟩) (err := none) (s := 24) rfl wrFDownload24
  have key10 : wireKey at10 [(literal "id")] = .success (literal "destination") :=
    wrFrontBothWireKey "destination" wrFKeyDestination [(literal "id")]
      wrFrontDownloadKeyRaw10 wrFrontDownloadColonTail23 (by decide) (by decide)
  have members10 := wireLastMember (q + 1) 1 2 [(literal "id")]
    at10 at23 at24 at38 (literal "destination")
    ⟨3, 1, []⟩ ⟨38, List.drop 38 (fixtureBytes Fixture.download)⟩
    key10 after10 rfl after23 (wrFrontDownloadAtom24 q).1 wrFDownload38 rfl
  have key1 : wireKey at1 [] = .success (literal "id") :=
    wrFrontBothWireKey "id" wrFKeyId []
      wrFrontDownloadKeyRaw1 wrFrontDownloadColonTail5 (by decide) (by decide)
  have members1 := wireMoreMembers (q + 2) 1 1 []
    at1 at5 at6 at9 at10 (literal "id")
    ⟨2, 1, []⟩ ⟨3, 1, [namedEvent 1 "destination" 2]⟩
    ⟨9, List.drop 9 (fixtureBytes Fixture.download)⟩ ⟨39, []⟩
    key1 after1 rfl after5 (wrFrontDownloadAtom6 (q + 1)).1 wrFDownload9 rfl
    after9 members10
  exact wireNonemptyObject (q + 3) 0 0 0 (List.drop 1 (fixtureBytes Fixture.download)) at1
    ⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩ ⟨39, []⟩
    (by decide) (by decide) wrFDownload1 (by decide) members1

private theorem wrFDownloadWire0 :
    wireValue 40 0 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.download))) = .success
      (⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩, ⟨39, []⟩) :=
  wrFrontDownloadWire0 36

private theorem wrFrontDownloadCore0 (q : Nat) :
    coreValue (q + 4) 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.download))) = .success
      (.obj [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))], ⟨0, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩,
        (tokenLook (Tok.mk K.eof [] 39) [] (some TokenError.eof))) := by
  let at1 : Look := tokenLook (Tok.mk K.str (literal "\"id\"") 1)
    (List.drop 5 (fixtureBytes Fixture.download))
  let at5 : Look := tokenLook (Tok.mk K.colon [58] 5)
    (List.drop 6 (fixtureBytes Fixture.download))
  let at6 : Look := tokenLook (Tok.mk K.str (literal "\"A\"") 6)
    (List.drop 9 (fixtureBytes Fixture.download))
  let at9 : Look := tokenLook (Tok.mk K.comma [44] 9)
    (List.drop 10 (fixtureBytes Fixture.download))
  let at10 : Look := tokenLook (Tok.mk K.str (literal "\"destination\"") 10)
    (List.drop 23 (fixtureBytes Fixture.download))
  let at23 : Look := tokenLook (Tok.mk K.colon [58] 23)
    (List.drop 24 (fixtureBytes Fixture.download))
  let at24 : Look := tokenLook (Tok.mk K.str (literal "\"/tmp/a\\\"b\\\\c\"") 24)
    (List.drop 38 (fixtureBytes Fixture.download))
  let at38 : Look := tokenLook (Tok.mk K.closeBrace [125] 38) []
  let at39 : Look := tokenLook (Tok.mk K.eof [] 39) [] (some TokenError.eof)
  have after1 : next at1.after = .success at5 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"id\""), 1⟩) (err := none) (s := 5) rfl wrFDownload5
  have after5 : next at5.after = .success at6 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 5⟩) (err := none) (s := 6) rfl wrFDownload6
  have after9 : next at9.after = .success at10 :=
    wrFrontReadAfter (tok := ⟨.comma, [44], 9⟩) (err := none) (s := 10) rfl wrFDownload10
  have after10 : next at10.after = .success at23 :=
    wrFrontReadAfter (tok := ⟨.str, (literal "\"destination\""), 10⟩) (err := none) (s := 23) rfl wrFDownload23
  have after23 : next at23.after = .success at24 :=
    wrFrontReadAfter (tok := ⟨.colon, [58], 23⟩) (err := none) (s := 24) rfl wrFDownload24
  have after38 : next at38.after = .success at39 := by
    have stepped : next (C.mk 39 ([] : Bytes)) = .success at39 :=
      (congrArg (fun z : Bytes => next (C.mk 39 z)) wrFDownloadSuffix39).symm.trans
        wrFDownload39
    exact wrFrontReadAfter (tok := ⟨.closeBrace, [125], 38⟩) (err := none) (s := 39) rfl stepped
  have key1 : coreRead at1.token.raw = some (literal "id") :=
    (congrArg coreRead wrFrontDownloadKeyRaw1).trans
      (nextLiteralKey "id" wrFKeyId 1 (List.drop 6 (fixtureBytes Fixture.download))).2.2
  have key10 : coreRead at10.token.raw = some (literal "destination") :=
    (congrArg coreRead wrFrontDownloadKeyRaw10).trans
      (nextLiteralKey "destination" wrFKeyDestination 10 (List.drop 24 (fixtureBytes Fixture.download))).2.2
  have members10 := coreLastMember (q + 1) 1 [((literal "id"), .str (literal "A"))] true
    at10 at23 at24 at38 (literal "destination") (.str (literal "/tmp/a\"b\\c"))
    ⟨1, 1, []⟩
    rfl key10 after10 rfl after23 (wrFrontDownloadAtom24 q).2
    rfl (by decide)
  have members1 := coreMoreMembers (q + 2) 1 [] [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))] false false
    at1 at5 at6 at9 at10 at38
    (literal "id") (.str (literal "A")) ⟨1, 1, []⟩ 1 [namedEvent 1 "destination" 2]
    rfl key1 after1 rfl after5 (wrFrontDownloadAtom6 (q + 1)).2
    rfl (by decide) after9 members10
  exact coreObject (q + 3) 0 0 (List.drop 1 (fixtureBytes Fixture.download)) at1 at38 at39
    [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))] 1 [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]
    (by decide) wrFDownload1 members1 rfl after38

private theorem wrFDownloadCore0 :
    coreValue 40 0
      (tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.download))) = .success
      (.obj [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))], ⟨0, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩,
        (tokenLook (Tok.mk K.eof [] 39) [] (some TokenError.eof))) :=
  wrFrontDownloadCore0 36

private theorem wrFDownloadHead : List.head? (fixtureBytes Fixture.download) = some 123 := rfl

private theorem wrFDownloadLength : List.length (fixtureBytes Fixture.download) = 39 := rfl

private theorem wrFDownloadCanonical : CanonicalUtf8 (fixtureBytes Fixture.download) := asciiCanonical (fixtureBytes Fixture.download) rfl

private theorem wrFDownloadBound : List.length (fixtureBytes Fixture.download) ≤ 65536 := by
  rw [wrFDownloadLength]
  decide

private theorem fixturePassesDownload :
    let b := fixtureBytes .download
    let walk := fixtureWalk .download
    let finish : Tok := ⟨.eof, [], fixtureEOF .download⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .download, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .download) := by
  let first : Look := tokenLook (Tok.mk K.openBrace [123] 0) (List.drop 1 (fixtureBytes Fixture.download))
  have passes := wrFrontFinishAtLength (fixtureBytes Fixture.download) 39 65536 first
    ⟨3, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩
    ⟨0, 1, [namedEvent 1 "id" 1, namedEvent 1 "destination" 2]⟩
    [((literal "id"), .str (literal "A")),
        ((literal "destination"), .str (literal "/tmp/a\"b\\c"))]
    wrFDownloadLength wrFDownloadHead wrFDownloadCanonical wrFDownloadBound
    wrFDownload0 wrFDownloadWire0 wrFDownloadCore0
  exact ⟨passes.1, passes.2.1, passes.2.2⟩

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
