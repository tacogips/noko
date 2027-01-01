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

private theorem fixturePassesTasksAccount :
    let b := fixtureBytes .tasksAccount
    let walk := fixtureWalk .tasksAccount
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksAccount⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksAccount, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksAccount) := by
  let b := fixtureBytes .tasksAccount
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (b.drop 8)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (b.drop 9)
  have step8 : next ⟨8, b.drop 8⟩ = .success at8 := rfl
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (b.drop 10)
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.str, (literal "\"accountId\""), 10⟩ (b.drop 21)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  let at21 := tokenLook ⟨.colon, [58], 21⟩ (b.drop 22)
  have step21 : next ⟨21, b.drop 21⟩ = .success at21 := rfl
  let at22 := tokenLook ⟨.str, (literal "\"X\""), 22⟩ (b.drop 25)
  have step22 : next ⟨22, b.drop 22⟩ = .success at22 := rfl
  let at25 := tokenLook ⟨.closeBrace, [125], 25⟩ (b.drop 26)
  have step25 : next ⟨25, b.drop 25⟩ = .success at25 := rfl
  let at26 := tokenLook ⟨.closeBrace, [125], 26⟩ []
  have step26 : next ⟨26, b.drop 26⟩ = .success at26 := rfl
  let at27 := tokenLook ⟨.eof, [], 27⟩ [] (some .eof)
  have step27 : next ⟨27, b.drop 27⟩ = .success at27 := rfl
  have atom22 := stringPasses 23 2 2 22 (literal "\"X\"") (literal "X") (b.drop 25) at25
    (by decide) rfl rfl step25
  have key10 : wireKey at10 [] = .success (literal "accountId") := rfl
  have wireMembers10 := wireLastMember 24 2 2 [] at10 at21 at22 at25 (literal "accountId") _ _
    key10 step21 rfl step22 atom22.1 step25 rfl
  have coreMembers10 := coreLastMember 24 2 [] false at10 at21 at22 at25 (literal "accountId") _ _
    rfl rfl step21 rfl step22 atom22.2 rfl (by decide)
  have wireAt9 := wireNonemptyObject 25 1 1 9 (b.drop 10) at10 _ _
    (by decide) (by decide) step10 (show K.str ≠ K.closeBrace by decide) wireMembers10
  have coreAt9 := coreObject 25 1 9 (b.drop 10) at10 at25 at26 _ _ _
    (by decide) step10 coreMembers10 rfl step26
  have key1 : wireKey at1 [] = .success (literal "scope") := rfl
  have wireMembers1 := wireLastMember 26 1 1 [] at1 at8 at9 at26 (literal "scope") _ _
    key1 step8 rfl step9 wireAt9 step26 rfl
  have coreMembers1 := coreLastMember 26 1 [] false at1 at8 at9 at26 (literal "scope") _ _
    rfl rfl step8 rfl step9 coreAt9 rfl (by decide)
  have wireAt0 := wireNonemptyObject 27 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 27 0 0 (b.drop 1) at1 at26 at27 _ _ _
    (by decide) step1 coreMembers1 rfl step27
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 27 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesTasksSize :
    let b := fixtureBytes .tasksSize
    let walk := fixtureWalk .tasksSize
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksSize⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksSize, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksSize) := by
  let b := fixtureBytes .tasksSize
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (b.drop 8)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (b.drop 9)
  have step8 : next ⟨8, b.drop 8⟩ = .success at8 := rfl
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (b.drop 10)
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.str, (literal "\"folderId\""), 10⟩ (b.drop 20)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  let at20 := tokenLook ⟨.colon, [58], 20⟩ (b.drop 21)
  have step20 : next ⟨20, b.drop 20⟩ = .success at20 := rfl
  let at21 := tokenLook ⟨.str, (literal "\"F\""), 21⟩ (b.drop 24)
  have step21 : next ⟨21, b.drop 21⟩ = .success at21 := rfl
  let at24 := tokenLook ⟨.closeBrace, [125], 24⟩ (b.drop 25)
  have step24 : next ⟨24, b.drop 24⟩ = .success at24 := rfl
  let at25 := tokenLook ⟨.comma, [44], 25⟩ (b.drop 26)
  have step25 : next ⟨25, b.drop 25⟩ = .success at25 := rfl
  let at26 := tokenLook ⟨.str, (literal "\"page\""), 26⟩ (b.drop 32)
  have step26 : next ⟨26, b.drop 26⟩ = .success at26 := rfl
  let at32 := tokenLook ⟨.colon, [58], 32⟩ (b.drop 33)
  have step32 : next ⟨32, b.drop 32⟩ = .success at32 := rfl
  let at33 := tokenLook ⟨.openBrace, [123], 33⟩ (b.drop 34)
  have step33 : next ⟨33, b.drop 33⟩ = .success at33 := rfl
  let at34 := tokenLook ⟨.str, (literal "\"pageSize\""), 34⟩ (b.drop 44)
  have step34 : next ⟨34, b.drop 34⟩ = .success at34 := rfl
  let at44 := tokenLook ⟨.colon, [58], 44⟩ (b.drop 45)
  have step44 : next ⟨44, b.drop 44⟩ = .success at44 := rfl
  let at45 := tokenLook ⟨.integer, [49], 45⟩ (b.drop 46)
  have step45 : next ⟨45, b.drop 45⟩ = .success at45 := rfl
  let at46 := tokenLook ⟨.closeBrace, [125], 46⟩ (b.drop 47)
  have step46 : next ⟨46, b.drop 46⟩ = .success at46 := rfl
  let at47 := tokenLook ⟨.closeBrace, [125], 47⟩ []
  have step47 : next ⟨47, b.drop 47⟩ = .success at47 := rfl
  let at48 := tokenLook ⟨.eof, [], 48⟩ [] (some .eof)
  have step48 : next ⟨48, b.drop 48⟩ = .success at48 := rfl
  have atom21 := stringPasses 44 2 2 21 (literal "\"F\"") (literal "F") (b.drop 24) at24
    (by decide) rfl rfl step24
  have key10 : wireKey at10 [] = .success (literal "folderId") := rfl
  have wireMembers10 := wireLastMember 45 2 2 [] at10 at20 at21 at24 (literal "folderId") _ _
    key10 step20 rfl step21 atom21.1 step24 rfl
  have coreMembers10 := coreLastMember 45 2 [] false at10 at20 at21 at24 (literal "folderId") _ _
    rfl rfl step20 rfl step21 atom21.2 rfl (by decide)
  have wireAt9 := wireNonemptyObject 46 1 1 9 (b.drop 10) at10 _ _
    (by decide) (by decide) step10 (show K.str ≠ K.closeBrace by decide) wireMembers10
  have coreAt9 := coreObject 46 1 9 (b.drop 10) at10 at24 at25 _ _ _
    (by decide) step10 coreMembers10 rfl step25
  have key1 : wireKey at1 [] = .success (literal "scope") := rfl
  have atom45 := integerPasses 43 2 4 45 [49] (b.drop 46) 1 at46
    (by decide) rfl rfl step46
  have key34 : wireKey at34 [] = .success (literal "pageSize") := rfl
  have wireMembers34 := wireLastMember 44 2 4 [] at34 at44 at45 at46 (literal "pageSize") _ _
    key34 step44 rfl step45 atom45.1 step46 rfl
  have coreMembers34 := coreLastMember 44 2 [] false at34 at44 at45 at46 (literal "pageSize") _ _
    rfl rfl step44 rfl step45 atom45.2 rfl (by decide)
  have wireAt33 := wireNonemptyObject 45 1 3 33 (b.drop 34) at34 _ _
    (by decide) (by decide) step34 (show K.str ≠ K.closeBrace by decide) wireMembers34
  have coreAt33 := coreObject 45 1 33 (b.drop 34) at34 at46 at47 _ _ _
    (by decide) step34 coreMembers34 rfl step47
  have key26 : wireKey at26 [(literal "scope")] = .success (literal "page") := rfl
  have wireMembers26 := wireLastMember 46 1 3 [(literal "scope")] at26 at32 at33 at47 (literal "page") _ _
    key26 step32 rfl step33 wireAt33 step47 rfl
  have coreMembers26 := coreLastMember 46 1 [((literal "scope"), J.obj [((literal "folderId"), J.str (literal "F"))])] true at26 at32 at33 at47 (literal "page") _ _
    rfl rfl step32 rfl step33 coreAt33 rfl (by decide)
  have wireMembers1 := wireMoreMembers 47 1 1 [] at1 at8 at9 at25 at26 (literal "scope") _ _ _ _
    key1 step8 rfl step9 wireAt9 step25 rfl step26 wireMembers26
  have coreMembers1 := coreMoreMembers 47 1 [] _ false false at1 at8 at9 at25 at26 at47 (literal "scope") _ _ _ _
    rfl rfl step8 rfl step9 coreAt9 rfl (by decide) step26 coreMembers26
  have wireAt0 := wireNonemptyObject 48 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 48 0 0 (b.drop 1) at1 at47 at48 _ _ _
    (by decide) step1 coreMembers1 rfl step48
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 48 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesTasksCursor :
    let b := fixtureBytes .tasksCursor
    let walk := fixtureWalk .tasksCursor
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksCursor⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksCursor, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksCursor) := by
  let b := fixtureBytes .tasksCursor
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (b.drop 8)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (b.drop 9)
  have step8 : next ⟨8, b.drop 8⟩ = .success at8 := rfl
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (b.drop 10)
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.str, (literal "\"spaceId\""), 10⟩ (b.drop 19)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  let at19 := tokenLook ⟨.colon, [58], 19⟩ (b.drop 20)
  have step19 : next ⟨19, b.drop 19⟩ = .success at19 := rfl
  let at20 := tokenLook ⟨.str, (literal "\"S\""), 20⟩ (b.drop 23)
  have step20 : next ⟨20, b.drop 20⟩ = .success at20 := rfl
  let at23 := tokenLook ⟨.closeBrace, [125], 23⟩ (b.drop 24)
  have step23 : next ⟨23, b.drop 23⟩ = .success at23 := rfl
  let at24 := tokenLook ⟨.comma, [44], 24⟩ (b.drop 25)
  have step24 : next ⟨24, b.drop 24⟩ = .success at24 := rfl
  let at25 := tokenLook ⟨.str, (literal "\"page\""), 25⟩ (b.drop 31)
  have step25 : next ⟨25, b.drop 25⟩ = .success at25 := rfl
  let at31 := tokenLook ⟨.colon, [58], 31⟩ (b.drop 32)
  have step31 : next ⟨31, b.drop 31⟩ = .success at31 := rfl
  let at32 := tokenLook ⟨.openBrace, [123], 32⟩ (b.drop 33)
  have step32 : next ⟨32, b.drop 32⟩ = .success at32 := rfl
  let at33 := tokenLook ⟨.str, (literal "\"nextPageToken\""), 33⟩ (b.drop 48)
  have step33 : next ⟨33, b.drop 33⟩ = .success at33 := rfl
  let at48 := tokenLook ⟨.colon, [58], 48⟩ (b.drop 49)
  have step48 : next ⟨48, b.drop 48⟩ = .success at48 := rfl
  let at49 := tokenLook ⟨.str, (literal "\"a\\\"b\\\\c\""), 49⟩ (b.drop 58)
  have step49 : next ⟨49, b.drop 49⟩ = .success at49 := rfl
  let at58 := tokenLook ⟨.closeBrace, [125], 58⟩ (b.drop 59)
  have step58 : next ⟨58, b.drop 58⟩ = .success at58 := rfl
  let at59 := tokenLook ⟨.closeBrace, [125], 59⟩ []
  have step59 : next ⟨59, b.drop 59⟩ = .success at59 := rfl
  let at60 := tokenLook ⟨.eof, [], 60⟩ [] (some .eof)
  have step60 : next ⟨60, b.drop 60⟩ = .success at60 := rfl
  have atom20 := stringPasses 56 2 2 20 (literal "\"S\"") (literal "S") (b.drop 23) at23
    (by decide) rfl rfl step23
  have key10 : wireKey at10 [] = .success (literal "spaceId") := rfl
  have wireMembers10 := wireLastMember 57 2 2 [] at10 at19 at20 at23 (literal "spaceId") _ _
    key10 step19 rfl step20 atom20.1 step23 rfl
  have coreMembers10 := coreLastMember 57 2 [] false at10 at19 at20 at23 (literal "spaceId") _ _
    rfl rfl step19 rfl step20 atom20.2 rfl (by decide)
  have wireAt9 := wireNonemptyObject 58 1 1 9 (b.drop 10) at10 _ _
    (by decide) (by decide) step10 (show K.str ≠ K.closeBrace by decide) wireMembers10
  have coreAt9 := coreObject 58 1 9 (b.drop 10) at10 at23 at24 _ _ _
    (by decide) step10 coreMembers10 rfl step24
  have key1 : wireKey at1 [] = .success (literal "scope") := rfl
  have atom49 := stringPasses 55 2 4 49 (literal "\"a\\\"b\\\\c\"") (literal "a\"b\\c") (b.drop 58) at58
    (by decide) rfl rfl step58
  have key33 : wireKey at33 [] = .success (literal "nextPageToken") := rfl
  have wireMembers33 := wireLastMember 56 2 4 [] at33 at48 at49 at58 (literal "nextPageToken") _ _
    key33 step48 rfl step49 atom49.1 step58 rfl
  have coreMembers33 := coreLastMember 56 2 [] false at33 at48 at49 at58 (literal "nextPageToken") _ _
    rfl rfl step48 rfl step49 atom49.2 rfl (by decide)
  have wireAt32 := wireNonemptyObject 57 1 3 32 (b.drop 33) at33 _ _
    (by decide) (by decide) step33 (show K.str ≠ K.closeBrace by decide) wireMembers33
  have coreAt32 := coreObject 57 1 32 (b.drop 33) at33 at58 at59 _ _ _
    (by decide) step33 coreMembers33 rfl step59
  have key25 : wireKey at25 [(literal "scope")] = .success (literal "page") := rfl
  have wireMembers25 := wireLastMember 58 1 3 [(literal "scope")] at25 at31 at32 at59 (literal "page") _ _
    key25 step31 rfl step32 wireAt32 step59 rfl
  have coreMembers25 := coreLastMember 58 1 [((literal "scope"), J.obj [((literal "spaceId"), J.str (literal "S"))])] true at25 at31 at32 at59 (literal "page") _ _
    rfl rfl step31 rfl step32 coreAt32 rfl (by decide)
  have wireMembers1 := wireMoreMembers 59 1 1 [] at1 at8 at9 at24 at25 (literal "scope") _ _ _ _
    key1 step8 rfl step9 wireAt9 step24 rfl step25 wireMembers25
  have coreMembers1 := coreMoreMembers 59 1 [] _ false false at1 at8 at9 at24 at25 at59 (literal "scope") _ _ _ _
    rfl rfl step8 rfl step9 coreAt9 rfl (by decide) step25 coreMembers25
  have wireAt0 := wireNonemptyObject 60 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 60 0 0 (b.drop 1) at1 at59 at60 _ _ _
    (by decide) step1 coreMembers1 rfl step60
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 60 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesTasksBoth :
    let b := fixtureBytes .tasksBoth
    let walk := fixtureWalk .tasksBoth
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksBoth⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksBoth, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksBoth) := by
  let b := fixtureBytes .tasksBoth
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (b.drop 8)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (b.drop 9)
  have step8 : next ⟨8, b.drop 8⟩ = .success at8 := rfl
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (b.drop 10)
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.str, (literal "\"projectId\""), 10⟩ (b.drop 21)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  let at21 := tokenLook ⟨.colon, [58], 21⟩ (b.drop 22)
  have step21 : next ⟨21, b.drop 21⟩ = .success at21 := rfl
  let at22 := tokenLook ⟨.str, (literal "\"P\""), 22⟩ (b.drop 25)
  have step22 : next ⟨22, b.drop 22⟩ = .success at22 := rfl
  let at25 := tokenLook ⟨.closeBrace, [125], 25⟩ (b.drop 26)
  have step25 : next ⟨25, b.drop 25⟩ = .success at25 := rfl
  let at26 := tokenLook ⟨.comma, [44], 26⟩ (b.drop 27)
  have step26 : next ⟨26, b.drop 26⟩ = .success at26 := rfl
  let at27 := tokenLook ⟨.str, (literal "\"page\""), 27⟩ (b.drop 33)
  have step27 : next ⟨27, b.drop 27⟩ = .success at27 := rfl
  let at33 := tokenLook ⟨.colon, [58], 33⟩ (b.drop 34)
  have step33 : next ⟨33, b.drop 33⟩ = .success at33 := rfl
  let at34 := tokenLook ⟨.openBrace, [123], 34⟩ (b.drop 35)
  have step34 : next ⟨34, b.drop 34⟩ = .success at34 := rfl
  let at35 := tokenLook ⟨.str, (literal "\"pageSize\""), 35⟩ (b.drop 45)
  have step35 : next ⟨35, b.drop 35⟩ = .success at35 := rfl
  let at45 := tokenLook ⟨.colon, [58], 45⟩ (b.drop 46)
  have step45 : next ⟨45, b.drop 45⟩ = .success at45 := rfl
  let at46 := tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (b.drop 50)
  have step46 : next ⟨46, b.drop 46⟩ = .success at46 := rfl
  let at50 := tokenLook ⟨.comma, [44], 50⟩ (b.drop 51)
  have step50 : next ⟨50, b.drop 50⟩ = .success at50 := rfl
  let at51 := tokenLook ⟨.str, (literal "\"nextPageToken\""), 51⟩ (b.drop 66)
  have step51 : next ⟨51, b.drop 51⟩ = .success at51 := rfl
  let at66 := tokenLook ⟨.colon, [58], 66⟩ (b.drop 67)
  have step66 : next ⟨66, b.drop 66⟩ = .success at66 := rfl
  let at67 := tokenLook ⟨.str, (literal "\"next+? x\""), 67⟩ (b.drop 77)
  have step67 : next ⟨67, b.drop 67⟩ = .success at67 := rfl
  let at77 := tokenLook ⟨.closeBrace, [125], 77⟩ (b.drop 78)
  have step77 : next ⟨77, b.drop 77⟩ = .success at77 := rfl
  let at78 := tokenLook ⟨.closeBrace, [125], 78⟩ []
  have step78 : next ⟨78, b.drop 78⟩ = .success at78 := rfl
  let at79 := tokenLook ⟨.eof, [], 79⟩ [] (some .eof)
  have step79 : next ⟨79, b.drop 79⟩ = .success at79 := rfl
  have atom22 := stringPasses 75 2 2 22 (literal "\"P\"") (literal "P") (b.drop 25) at25
    (by decide) rfl rfl step25
  have key10 : wireKey at10 [] = .success (literal "projectId") := rfl
  have wireMembers10 := wireLastMember 76 2 2 [] at10 at21 at22 at25 (literal "projectId") _ _
    key10 step21 rfl step22 atom22.1 step25 rfl
  have coreMembers10 := coreLastMember 76 2 [] false at10 at21 at22 at25 (literal "projectId") _ _
    rfl rfl step21 rfl step22 atom22.2 rfl (by decide)
  have wireAt9 := wireNonemptyObject 77 1 1 9 (b.drop 10) at10 _ _
    (by decide) (by decide) step10 (show K.str ≠ K.closeBrace by decide) wireMembers10
  have coreAt9 := coreObject 77 1 9 (b.drop 10) at10 at25 at26 _ _ _
    (by decide) step10 coreMembers10 rfl step26
  have key1 : wireKey at1 [] = .success (literal "scope") := rfl
  have atom46 := integerPasses 74 2 4 46 [49, 48, 48, 48] (b.drop 50) 1000 at50
    (by decide) rfl rfl step50
  have key35 : wireKey at35 [] = .success (literal "pageSize") := rfl
  have atom67 := stringPasses 73 2 5 67 (literal "\"next+? x\"") (literal "next+? x") (b.drop 77) at77
    (by decide) rfl rfl step77
  have key51 : wireKey at51 [(literal "pageSize")] = .success (literal "nextPageToken") := rfl
  have wireMembers51 := wireLastMember 74 2 5 [(literal "pageSize")] at51 at66 at67 at77 (literal "nextPageToken") _ _
    key51 step66 rfl step67 atom67.1 step77 rfl
  have coreMembers51 := coreLastMember 74 2 [((literal "pageSize"), J.integer 1000)] true at51 at66 at67 at77 (literal "nextPageToken") _ _
    rfl rfl step66 rfl step67 atom67.2 rfl (by decide)
  have wireMembers35 := wireMoreMembers 75 2 4 [] at35 at45 at46 at50 at51 (literal "pageSize") _ _ _ _
    key35 step45 rfl step46 atom46.1 step50 rfl step51 wireMembers51
  have coreMembers35 := coreMoreMembers 75 2 [] _ false false at35 at45 at46 at50 at51 at77 (literal "pageSize") _ _ _ _
    rfl rfl step45 rfl step46 atom46.2 rfl (by decide) step51 coreMembers51
  have wireAt34 := wireNonemptyObject 76 1 3 34 (b.drop 35) at35 _ _
    (by decide) (by decide) step35 (show K.str ≠ K.closeBrace by decide) wireMembers35
  have coreAt34 := coreObject 76 1 34 (b.drop 35) at35 at77 at78 _ _ _
    (by decide) step35 coreMembers35 rfl step78
  have key27 : wireKey at27 [(literal "scope")] = .success (literal "page") := rfl
  have wireMembers27 := wireLastMember 77 1 3 [(literal "scope")] at27 at33 at34 at78 (literal "page") _ _
    key27 step33 rfl step34 wireAt34 step78 rfl
  have coreMembers27 := coreLastMember 77 1 [((literal "scope"), J.obj [((literal "projectId"), J.str (literal "P"))])] true at27 at33 at34 at78 (literal "page") _ _
    rfl rfl step33 rfl step34 coreAt34 rfl (by decide)
  have wireMembers1 := wireMoreMembers 78 1 1 [] at1 at8 at9 at26 at27 (literal "scope") _ _ _ _
    key1 step8 rfl step9 wireAt9 step26 rfl step27 wireMembers27
  have coreMembers1 := coreMoreMembers 78 1 [] _ false false at1 at8 at9 at26 at27 at78 (literal "scope") _ _ _ _
    rfl rfl step8 rfl step9 coreAt9 rfl (by decide) step27 coreMembers27
  have wireAt0 := wireNonemptyObject 79 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 79 0 0 (b.drop 1) at1 at78 at79 _ _ _
    (by decide) step1 coreMembers1 rfl step79
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 79 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesTasksGet :
    let b := fixtureBytes .tasksGet
    let walk := fixtureWalk .tasksGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .tasksGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .tasksGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .tasksGet) := by
  let b := fixtureBytes .tasksGet
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ (b.drop 5)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  have step5 : next ⟨5, b.drop 5⟩ = .success at5 := rfl
  let at6 := tokenLook ⟨.str, (literal "\"T\""), 6⟩ (b.drop 9)
  have step6 : next ⟨6, b.drop 6⟩ = .success at6 := rfl
  let at9 := tokenLook ⟨.closeBrace, [125], 9⟩ []
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.eof, [], 10⟩ [] (some .eof)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  have atom6 := stringPasses 8 1 1 6 (literal "\"T\"") (literal "T") (b.drop 9) at9
    (by decide) rfl rfl step9
  have key1 : wireKey at1 [] = .success (literal "id") := rfl
  have wireMembers1 := wireLastMember 9 1 1 [] at1 at5 at6 at9 (literal "id") _ _
    key1 step5 rfl step6 atom6.1 step9 rfl
  have coreMembers1 := coreLastMember 9 1 [] false at1 at5 at6 at9 (literal "id") _ _
    rfl rfl step5 rfl step6 atom6.2 rfl (by decide)
  have wireAt0 := wireNonemptyObject 10 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 10 0 0 (b.drop 1) at1 at9 at10 _ _ _
    (by decide) step1 coreMembers1 rfl step10
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 10 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesFoldersSpace :
    let b := fixtureBytes .foldersSpace
    let walk := fixtureWalk .foldersSpace
    let finish : Tok := ⟨.eof, [], fixtureEOF .foldersSpace⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .foldersSpace, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .foldersSpace) := by
  let b := fixtureBytes .foldersSpace
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (b.drop 8)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (b.drop 9)
  have step8 : next ⟨8, b.drop 8⟩ = .success at8 := rfl
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (b.drop 10)
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.str, (literal "\"spaceId\""), 10⟩ (b.drop 19)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  let at19 := tokenLook ⟨.colon, [58], 19⟩ (b.drop 20)
  have step19 : next ⟨19, b.drop 19⟩ = .success at19 := rfl
  let at20 := tokenLook ⟨.str, (literal "\"S\""), 20⟩ (b.drop 23)
  have step20 : next ⟨20, b.drop 20⟩ = .success at20 := rfl
  let at23 := tokenLook ⟨.closeBrace, [125], 23⟩ (b.drop 24)
  have step23 : next ⟨23, b.drop 23⟩ = .success at23 := rfl
  let at24 := tokenLook ⟨.closeBrace, [125], 24⟩ []
  have step24 : next ⟨24, b.drop 24⟩ = .success at24 := rfl
  let at25 := tokenLook ⟨.eof, [], 25⟩ [] (some .eof)
  have step25 : next ⟨25, b.drop 25⟩ = .success at25 := rfl
  have atom20 := stringPasses 21 2 2 20 (literal "\"S\"") (literal "S") (b.drop 23) at23
    (by decide) rfl rfl step23
  have key10 : wireKey at10 [] = .success (literal "spaceId") := rfl
  have wireMembers10 := wireLastMember 22 2 2 [] at10 at19 at20 at23 (literal "spaceId") _ _
    key10 step19 rfl step20 atom20.1 step23 rfl
  have coreMembers10 := coreLastMember 22 2 [] false at10 at19 at20 at23 (literal "spaceId") _ _
    rfl rfl step19 rfl step20 atom20.2 rfl (by decide)
  have wireAt9 := wireNonemptyObject 23 1 1 9 (b.drop 10) at10 _ _
    (by decide) (by decide) step10 (show K.str ≠ K.closeBrace by decide) wireMembers10
  have coreAt9 := coreObject 23 1 9 (b.drop 10) at10 at23 at24 _ _ _
    (by decide) step10 coreMembers10 rfl step24
  have key1 : wireKey at1 [] = .success (literal "scope") := rfl
  have wireMembers1 := wireLastMember 24 1 1 [] at1 at8 at9 at24 (literal "scope") _ _
    key1 step8 rfl step9 wireAt9 step24 rfl
  have coreMembers1 := coreLastMember 24 1 [] false at1 at8 at9 at24 (literal "scope") _ _
    rfl rfl step8 rfl step9 coreAt9 rfl (by decide)
  have wireAt0 := wireNonemptyObject 25 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 25 0 0 (b.drop 1) at1 at24 at25 _ _ _
    (by decide) step1 coreMembers1 rfl step25
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 25 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesFoldersGet :
    let b := fixtureBytes .foldersGet
    let walk := fixtureWalk .foldersGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .foldersGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .foldersGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .foldersGet) := by
  let b := fixtureBytes .foldersGet
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ (b.drop 5)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  have step5 : next ⟨5, b.drop 5⟩ = .success at5 := rfl
  let at6 := tokenLook ⟨.str, (literal "\"F\""), 6⟩ (b.drop 9)
  have step6 : next ⟨6, b.drop 6⟩ = .success at6 := rfl
  let at9 := tokenLook ⟨.closeBrace, [125], 9⟩ []
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.eof, [], 10⟩ [] (some .eof)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  have atom6 := stringPasses 8 1 1 6 (literal "\"F\"") (literal "F") (b.drop 9) at9
    (by decide) rfl rfl step9
  have key1 : wireKey at1 [] = .success (literal "id") := rfl
  have wireMembers1 := wireLastMember 9 1 1 [] at1 at5 at6 at9 (literal "id") _ _
    key1 step5 rfl step6 atom6.1 step9 rfl
  have coreMembers1 := coreLastMember 9 1 [] false at1 at5 at6 at9 (literal "id") _ _
    rfl rfl step5 rfl step6 atom6.2 rfl (by decide)
  have wireAt0 := wireNonemptyObject 10 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 10 0 0 (b.drop 1) at1 at9 at10 _ _ _
    (by decide) step1 coreMembers1 rfl step10
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 10 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesAttachmentsTask :
    let b := fixtureBytes .attachmentsTask
    let walk := fixtureWalk .attachmentsTask
    let finish : Tok := ⟨.eof, [], fixtureEOF .attachmentsTask⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .attachmentsTask, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .attachmentsTask) := by
  let b := fixtureBytes .attachmentsTask
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (b.drop 8)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (b.drop 9)
  have step8 : next ⟨8, b.drop 8⟩ = .success at8 := rfl
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (b.drop 10)
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.str, (literal "\"taskId\""), 10⟩ (b.drop 18)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  let at18 := tokenLook ⟨.colon, [58], 18⟩ (b.drop 19)
  have step18 : next ⟨18, b.drop 18⟩ = .success at18 := rfl
  let at19 := tokenLook ⟨.str, (literal "\"T\""), 19⟩ (b.drop 22)
  have step19 : next ⟨19, b.drop 19⟩ = .success at19 := rfl
  let at22 := tokenLook ⟨.closeBrace, [125], 22⟩ (b.drop 23)
  have step22 : next ⟨22, b.drop 22⟩ = .success at22 := rfl
  let at23 := tokenLook ⟨.closeBrace, [125], 23⟩ []
  have step23 : next ⟨23, b.drop 23⟩ = .success at23 := rfl
  let at24 := tokenLook ⟨.eof, [], 24⟩ [] (some .eof)
  have step24 : next ⟨24, b.drop 24⟩ = .success at24 := rfl
  have atom19 := stringPasses 20 2 2 19 (literal "\"T\"") (literal "T") (b.drop 22) at22
    (by decide) rfl rfl step22
  have key10 : wireKey at10 [] = .success (literal "taskId") := rfl
  have wireMembers10 := wireLastMember 21 2 2 [] at10 at18 at19 at22 (literal "taskId") _ _
    key10 step18 rfl step19 atom19.1 step22 rfl
  have coreMembers10 := coreLastMember 21 2 [] false at10 at18 at19 at22 (literal "taskId") _ _
    rfl rfl step18 rfl step19 atom19.2 rfl (by decide)
  have wireAt9 := wireNonemptyObject 22 1 1 9 (b.drop 10) at10 _ _
    (by decide) (by decide) step10 (show K.str ≠ K.closeBrace by decide) wireMembers10
  have coreAt9 := coreObject 22 1 9 (b.drop 10) at10 at22 at23 _ _ _
    (by decide) step10 coreMembers10 rfl step23
  have key1 : wireKey at1 [] = .success (literal "scope") := rfl
  have wireMembers1 := wireLastMember 23 1 1 [] at1 at8 at9 at23 (literal "scope") _ _
    key1 step8 rfl step9 wireAt9 step23 rfl
  have coreMembers1 := coreLastMember 23 1 [] false at1 at8 at9 at23 (literal "scope") _ _
    rfl rfl step8 rfl step9 coreAt9 rfl (by decide)
  have wireAt0 := wireNonemptyObject 24 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 24 0 0 (b.drop 1) at1 at23 at24 _ _ _
    (by decide) step1 coreMembers1 rfl step24
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 24 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesAttachmentsGet :
    let b := fixtureBytes .attachmentsGet
    let walk := fixtureWalk .attachmentsGet
    let finish : Tok := ⟨.eof, [], fixtureEOF .attachmentsGet⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .attachmentsGet, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .attachmentsGet) := by
  let b := fixtureBytes .attachmentsGet
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ (b.drop 5)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  have step5 : next ⟨5, b.drop 5⟩ = .success at5 := rfl
  let at6 := tokenLook ⟨.str, (literal "\"A\""), 6⟩ (b.drop 9)
  have step6 : next ⟨6, b.drop 6⟩ = .success at6 := rfl
  let at9 := tokenLook ⟨.closeBrace, [125], 9⟩ []
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.eof, [], 10⟩ [] (some .eof)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  have atom6 := stringPasses 8 1 1 6 (literal "\"A\"") (literal "A") (b.drop 9) at9
    (by decide) rfl rfl step9
  have key1 : wireKey at1 [] = .success (literal "id") := rfl
  have wireMembers1 := wireLastMember 9 1 1 [] at1 at5 at6 at9 (literal "id") _ _
    key1 step5 rfl step6 atom6.1 step9 rfl
  have coreMembers1 := coreLastMember 9 1 [] false at1 at5 at6 at9 (literal "id") _ _
    rfl rfl step5 rfl step6 atom6.2 rfl (by decide)
  have wireAt0 := wireNonemptyObject 10 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 10 0 0 (b.drop 1) at1 at9 at10 _ _ _
    (by decide) step1 coreMembers1 rfl step10
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 10 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixturePassesDownload :
    let b := fixtureBytes .download
    let walk := fixtureWalk .download
    let finish : Tok := ⟨.eof, [], fixtureEOF .download⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (fixtureObject .download, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (fixtureObject .download) := by
  let b := fixtureBytes .download
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"id\""), 1⟩ (b.drop 5)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at5 := tokenLook ⟨.colon, [58], 5⟩ (b.drop 6)
  have step5 : next ⟨5, b.drop 5⟩ = .success at5 := rfl
  let at6 := tokenLook ⟨.str, (literal "\"A\""), 6⟩ (b.drop 9)
  have step6 : next ⟨6, b.drop 6⟩ = .success at6 := rfl
  let at9 := tokenLook ⟨.comma, [44], 9⟩ (b.drop 10)
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.str, (literal "\"destination\""), 10⟩ (b.drop 23)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  let at23 := tokenLook ⟨.colon, [58], 23⟩ (b.drop 24)
  have step23 : next ⟨23, b.drop 23⟩ = .success at23 := rfl
  let at24 := tokenLook ⟨.str, (literal "\"/tmp/a\\\"b\\\\c\""), 24⟩ (b.drop 38)
  have step24 : next ⟨24, b.drop 24⟩ = .success at24 := rfl
  let at38 := tokenLook ⟨.closeBrace, [125], 38⟩ []
  have step38 : next ⟨38, b.drop 38⟩ = .success at38 := rfl
  let at39 := tokenLook ⟨.eof, [], 39⟩ [] (some .eof)
  have step39 : next ⟨39, b.drop 39⟩ = .success at39 := rfl
  have atom6 := stringPasses 37 1 1 6 (literal "\"A\"") (literal "A") (b.drop 9) at9
    (by decide) rfl rfl step9
  have key1 : wireKey at1 [] = .success (literal "id") := rfl
  have atom24 := stringPasses 36 1 2 24 (literal "\"/tmp/a\\\"b\\\\c\"") (literal "/tmp/a\"b\\c") (b.drop 38) at38
    (by decide) rfl rfl step38
  have key10 : wireKey at10 [(literal "id")] = .success (literal "destination") := rfl
  have wireMembers10 := wireLastMember 37 1 2 [(literal "id")] at10 at23 at24 at38 (literal "destination") _ _
    key10 step23 rfl step24 atom24.1 step38 rfl
  have coreMembers10 := coreLastMember 37 1 [((literal "id"), J.str (literal "A"))] true at10 at23 at24 at38 (literal "destination") _ _
    rfl rfl step23 rfl step24 atom24.2 rfl (by decide)
  have wireMembers1 := wireMoreMembers 38 1 1 [] at1 at5 at6 at9 at10 (literal "id") _ _ _ _
    key1 step5 rfl step6 atom6.1 step9 rfl step10 wireMembers10
  have coreMembers1 := coreMoreMembers 38 1 [] _ false false at1 at5 at6 at9 at10 at38 (literal "id") _ _ _ _
    rfl rfl step5 rfl step6 atom6.2 rfl (by decide) step10 coreMembers10
  have wireAt0 := wireNonemptyObject 39 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 39 0 0 (b.drop 1) at1 at38 at39 _ _ _
    (by decide) step1 coreMembers1 rfl step39
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 39 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

private theorem fixtureMeasurements (f : Fixture) :
    measureTree 3 0 (fixtureObject f) =
      some (fixtureWalk f, usedStrings (fixtureRequest f)) := by
  cases f <;> rfl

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
  refine ⟨concreteSaved f, fixtureSoundText, (scalarLiteralFixtures t f).2.1, ?_, ?_⟩
  · cases f <;> rfl
  · have measured := fixtureMeasurements f
    cases f with
    | tasksAccount =>
      obtain ⟨wire, core, result⟩ := fixturePassesTasksAccount
      exact ⟨wire, core, result, measured⟩
    | tasksSize =>
      obtain ⟨wire, core, result⟩ := fixturePassesTasksSize
      exact ⟨wire, core, result, measured⟩
    | tasksCursor =>
      obtain ⟨wire, core, result⟩ := fixturePassesTasksCursor
      exact ⟨wire, core, result, measured⟩
    | tasksBoth =>
      obtain ⟨wire, core, result⟩ := fixturePassesTasksBoth
      exact ⟨wire, core, result, measured⟩
    | tasksGet =>
      obtain ⟨wire, core, result⟩ := fixturePassesTasksGet
      exact ⟨wire, core, result, measured⟩
    | foldersSpace =>
      obtain ⟨wire, core, result⟩ := fixturePassesFoldersSpace
      exact ⟨wire, core, result, measured⟩
    | foldersGet =>
      obtain ⟨wire, core, result⟩ := fixturePassesFoldersGet
      exact ⟨wire, core, result, measured⟩
    | attachmentsTask =>
      obtain ⟨wire, core, result⟩ := fixturePassesAttachmentsTask
      exact ⟨wire, core, result, measured⟩
    | attachmentsGet =>
      obtain ⟨wire, core, result⟩ := fixturePassesAttachmentsGet
      exact ⟨wire, core, result, measured⟩
    | download =>
      obtain ⟨wire, core, result⟩ := fixturePassesDownload
      exact ⟨wire, core, result, measured⟩

def repeatedBytes : Bytes :=
  literal "{\"scope\":{\"projectId\":\"P\"},\"page\":{\"pageSize\":1000,\"nextPageToken\":\"P\"}}"

def repeatedObject : J :=
  .obj [(literal "scope", .obj [(literal "projectId", .str (literal "P"))]),
    (literal "page", .obj [(literal "pageSize", .integer 1000),
      (literal "nextPageToken", .str (literal "P"))])]

private theorem repeatedPasses :
    let b := repeatedBytes
    let walk := ⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
      namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩
    let finish : Tok := ⟨.eof, [], 72⟩
    preflight 65536 b = .success (walk, finish) ∧
    parseCore b = .success (repeatedObject, ⟨0, walk.peak, walk.events⟩, finish) ∧
    wireObject 65536 b = .success (repeatedObject) := by
  let b := repeatedBytes
  let at0 := tokenLook ⟨.openBrace, [123], 0⟩ (b.drop 1)
  have step0 : next ⟨0, b.drop 0⟩ = .success at0 := rfl
  let at1 := tokenLook ⟨.str, (literal "\"scope\""), 1⟩ (b.drop 8)
  have step1 : next ⟨1, b.drop 1⟩ = .success at1 := rfl
  let at8 := tokenLook ⟨.colon, [58], 8⟩ (b.drop 9)
  have step8 : next ⟨8, b.drop 8⟩ = .success at8 := rfl
  let at9 := tokenLook ⟨.openBrace, [123], 9⟩ (b.drop 10)
  have step9 : next ⟨9, b.drop 9⟩ = .success at9 := rfl
  let at10 := tokenLook ⟨.str, (literal "\"projectId\""), 10⟩ (b.drop 21)
  have step10 : next ⟨10, b.drop 10⟩ = .success at10 := rfl
  let at21 := tokenLook ⟨.colon, [58], 21⟩ (b.drop 22)
  have step21 : next ⟨21, b.drop 21⟩ = .success at21 := rfl
  let at22 := tokenLook ⟨.str, (literal "\"P\""), 22⟩ (b.drop 25)
  have step22 : next ⟨22, b.drop 22⟩ = .success at22 := rfl
  let at25 := tokenLook ⟨.closeBrace, [125], 25⟩ (b.drop 26)
  have step25 : next ⟨25, b.drop 25⟩ = .success at25 := rfl
  let at26 := tokenLook ⟨.comma, [44], 26⟩ (b.drop 27)
  have step26 : next ⟨26, b.drop 26⟩ = .success at26 := rfl
  let at27 := tokenLook ⟨.str, (literal "\"page\""), 27⟩ (b.drop 33)
  have step27 : next ⟨27, b.drop 27⟩ = .success at27 := rfl
  let at33 := tokenLook ⟨.colon, [58], 33⟩ (b.drop 34)
  have step33 : next ⟨33, b.drop 33⟩ = .success at33 := rfl
  let at34 := tokenLook ⟨.openBrace, [123], 34⟩ (b.drop 35)
  have step34 : next ⟨34, b.drop 34⟩ = .success at34 := rfl
  let at35 := tokenLook ⟨.str, (literal "\"pageSize\""), 35⟩ (b.drop 45)
  have step35 : next ⟨35, b.drop 35⟩ = .success at35 := rfl
  let at45 := tokenLook ⟨.colon, [58], 45⟩ (b.drop 46)
  have step45 : next ⟨45, b.drop 45⟩ = .success at45 := rfl
  let at46 := tokenLook ⟨.integer, [49, 48, 48, 48], 46⟩ (b.drop 50)
  have step46 : next ⟨46, b.drop 46⟩ = .success at46 := rfl
  let at50 := tokenLook ⟨.comma, [44], 50⟩ (b.drop 51)
  have step50 : next ⟨50, b.drop 50⟩ = .success at50 := rfl
  let at51 := tokenLook ⟨.str, (literal "\"nextPageToken\""), 51⟩ (b.drop 66)
  have step51 : next ⟨51, b.drop 51⟩ = .success at51 := rfl
  let at66 := tokenLook ⟨.colon, [58], 66⟩ (b.drop 67)
  have step66 : next ⟨66, b.drop 66⟩ = .success at66 := rfl
  let at67 := tokenLook ⟨.str, (literal "\"P\""), 67⟩ (b.drop 70)
  have step67 : next ⟨67, b.drop 67⟩ = .success at67 := rfl
  let at70 := tokenLook ⟨.closeBrace, [125], 70⟩ (b.drop 71)
  have step70 : next ⟨70, b.drop 70⟩ = .success at70 := rfl
  let at71 := tokenLook ⟨.closeBrace, [125], 71⟩ []
  have step71 : next ⟨71, b.drop 71⟩ = .success at71 := rfl
  let at72 := tokenLook ⟨.eof, [], 72⟩ [] (some .eof)
  have step72 : next ⟨72, b.drop 72⟩ = .success at72 := rfl
  have atom22 := stringPasses 68 2 2 22 (literal "\"P\"") (literal "P") (b.drop 25) at25
    (by decide) rfl rfl step25
  have key10 : wireKey at10 [] = .success (literal "projectId") := rfl
  have wireMembers10 := wireLastMember 69 2 2 [] at10 at21 at22 at25 (literal "projectId") _ _
    key10 step21 rfl step22 atom22.1 step25 rfl
  have coreMembers10 := coreLastMember 69 2 [] false at10 at21 at22 at25 (literal "projectId") _ _
    rfl rfl step21 rfl step22 atom22.2 rfl (by decide)
  have wireAt9 := wireNonemptyObject 70 1 1 9 (b.drop 10) at10 _ _
    (by decide) (by decide) step10 (show K.str ≠ K.closeBrace by decide) wireMembers10
  have coreAt9 := coreObject 70 1 9 (b.drop 10) at10 at25 at26 _ _ _
    (by decide) step10 coreMembers10 rfl step26
  have key1 : wireKey at1 [] = .success (literal "scope") := rfl
  have atom46 := integerPasses 67 2 4 46 [49, 48, 48, 48] (b.drop 50) 1000 at50
    (by decide) rfl rfl step50
  have key35 : wireKey at35 [] = .success (literal "pageSize") := rfl
  have atom67 := stringPasses 66 2 5 67 (literal "\"P\"") (literal "P") (b.drop 70) at70
    (by decide) rfl rfl step70
  have key51 : wireKey at51 [(literal "pageSize")] = .success (literal "nextPageToken") := rfl
  have wireMembers51 := wireLastMember 67 2 5 [(literal "pageSize")] at51 at66 at67 at70 (literal "nextPageToken") _ _
    key51 step66 rfl step67 atom67.1 step70 rfl
  have coreMembers51 := coreLastMember 67 2 [((literal "pageSize"), J.integer 1000)] true at51 at66 at67 at70 (literal "nextPageToken") _ _
    rfl rfl step66 rfl step67 atom67.2 rfl (by decide)
  have wireMembers35 := wireMoreMembers 68 2 4 [] at35 at45 at46 at50 at51 (literal "pageSize") _ _ _ _
    key35 step45 rfl step46 atom46.1 step50 rfl step51 wireMembers51
  have coreMembers35 := coreMoreMembers 68 2 [] _ false false at35 at45 at46 at50 at51 at70 (literal "pageSize") _ _ _ _
    rfl rfl step45 rfl step46 atom46.2 rfl (by decide) step51 coreMembers51
  have wireAt34 := wireNonemptyObject 69 1 3 34 (b.drop 35) at35 _ _
    (by decide) (by decide) step35 (show K.str ≠ K.closeBrace by decide) wireMembers35
  have coreAt34 := coreObject 69 1 34 (b.drop 35) at35 at70 at71 _ _ _
    (by decide) step35 coreMembers35 rfl step71
  have key27 : wireKey at27 [(literal "scope")] = .success (literal "page") := rfl
  have wireMembers27 := wireLastMember 70 1 3 [(literal "scope")] at27 at33 at34 at71 (literal "page") _ _
    key27 step33 rfl step34 wireAt34 step71 rfl
  have coreMembers27 := coreLastMember 70 1 [((literal "scope"), J.obj [((literal "projectId"), J.str (literal "P"))])] true at27 at33 at34 at71 (literal "page") _ _
    rfl rfl step33 rfl step34 coreAt34 rfl (by decide)
  have wireMembers1 := wireMoreMembers 71 1 1 [] at1 at8 at9 at26 at27 (literal "scope") _ _ _ _
    key1 step8 rfl step9 wireAt9 step26 rfl step27 wireMembers27
  have coreMembers1 := coreMoreMembers 71 1 [] _ false false at1 at8 at9 at26 at27 at71 (literal "scope") _ _ _ _
    rfl rfl step8 rfl step9 coreAt9 rfl (by decide) step27 coreMembers27
  have wireAt0 := wireNonemptyObject 72 0 0 0 (b.drop 1) at1 _ _
    (by decide) (by decide) step1 (show K.str ≠ K.closeBrace by decide) wireMembers1
  have coreAt0 := coreObject 72 0 0 (b.drop 1) at1 at71 at72 _ _ _
    (by decide) step1 coreMembers1 rfl step72
  have canonical : CanonicalUtf8 b := asciiCanonical b rfl
  exact parseFinishFromWalks b 65536 at0 _ _ _ rfl canonical (show 72 ≤ 65536 by decide)
    step0 wireAt0 coreAt0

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
  obtain ⟨wire, core, result⟩ := repeatedPasses
  have measured : measureTree 3 0 repeatedObject =
      some (⟨6, 2, [namedEvent 1 "scope" 1, namedEvent 2 "projectId" 1,
        namedEvent 1 "page" 2, namedEvent 2 "pageSize" 1, namedEvent 2 "nextPageToken" 2]⟩,
        [[80], [80]]) := rfl
  exact ⟨repeatedSaved, fixtureSoundText, (repeatedStringPlacement t).1, rfl,
    wire, core, result, measured⟩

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
    next ⟨72, repeatedBytes.drop 72⟩ = .success (tokenLook ⟨.eof, [], 72⟩ [] (some .eof)) :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem sizeOnlyTokenStops :
    let b := fixtureBytes .tasksSize
    next ⟨45, b.drop 45⟩ = .success (tokenLook ⟨.integer, [49], 45⟩ [125, 125]) ∧
    next ⟨46, b.drop 46⟩ = .success (tokenLook ⟨.closeBrace, [125], 46⟩ [125]) ∧
    next ⟨47, b.drop 47⟩ = .success (tokenLook ⟨.closeBrace, [125], 47⟩ []) :=
  ⟨rfl, rfl, rfl⟩

def escapedDuplicateBytes : Bytes := literal "{\"id\":\"A\",\"\\u0069d\":\"B\"}"

private theorem wireDuplicateControl :
    preflight 65536 escapedDuplicateBytes = .refuse .duplicate 10 := rfl

private theorem coreDuplicateControl :
    parseCore escapedDuplicateBytes = .refuse .duplicate 23 := rfl

private theorem distinctEscapedKeyControl :
    let b := literal "{\"id\":\"A\",\"\\u0069D\":\"B\"}"
    let entries : List (Bytes × J) := [(literal "id", .str [65]), (literal "iD", .str [66])]
    let events := [namedEvent 1 "id" 1, namedEvent 1 "iD" 2]
    preflight 65536 b = .success (⟨3, 1, events⟩, ⟨.eof, [], 24⟩) ∧
    parseCore b = .success (.obj entries, ⟨0, 1, events⟩, ⟨.eof, [], 24⟩) :=
  ⟨rfl, rfl⟩

private theorem localKeyControl :
    let b := literal "{\"id\":{\"id\":\"A\"}}"
    let j := J.obj [(literal "id", .obj [(literal "id", .str [65])])]
    let events := [namedEvent 1 "id" 1, namedEvent 2 "id" 1]
    preflight 65536 b = .success (⟨3, 2, events⟩, ⟨.eof, [], 17⟩) ∧
    parseCore b = .success (j, ⟨0, 2, events⟩, ⟨.eof, [], 17⟩) :=
  ⟨rfl, rfl⟩

private theorem nonAsciiDuplicateControl :
    let b := [123, 34, 195, 169] ++ literal "\":\"A\",\"\\u00e9\":\"B\"}"
    preflight 65536 b = .refuse .duplicate 10 ∧
    parseCore b = .refuse .duplicate 22 :=
  ⟨rfl, rfl⟩

private theorem trailingCommaControl :
    let b := literal "{\"id\":\"A\",}"
    preflight 65536 b = .refuse .key 10 ∧ parseCore b = .refuse .close 10 :=
  ⟨rfl, rfl⟩

private theorem missingColonControl :
    let b := literal "{\"id\",\"A\"}"
    preflight 65536 b = .refuse .colon 5 ∧ parseCore b = .refuse .colon 5 :=
  ⟨rfl, rfl⟩

private theorem missingCommaControl :
    let b := literal "{\"id\":\"A\"\"k\":\"B\"}"
    preflight 65536 b = .refuse .separator 9 ∧ parseCore b = .refuse .close 9 :=
  ⟨rfl, rfl⟩

private theorem missingCloseControl :
    let b := literal "{\"id\":\"A\""
    preflight 65536 b = .refuse .separator 9 ∧ parseCore b = .refuse .close 9 :=
  ⟨rfl, rfl⟩

private theorem wireSourceGuardControls :
    let b := literal "{\"id\":\"T\"}"
    preflight 65536 [] = .refuse .empty 0 ∧
    preflight 10 b = .success (⟨2, 1, [namedEvent 1 "id" 1]⟩, ⟨.eof, [], 10⟩) ∧
    preflight 9 b = .refuse .limit 0 ∧
    preflight 65536 ([239, 187, 191] ++ b) = .refuse .bom 0 ∧
    preflight 65536 (literal "{\"id\":\"" ++ [255] ++ literal "\"}") = .refuse .utf8 0 :=
  ⟨rfl, rfl, rfl, rfl, rfl⟩

private theorem coreInitialBOMControl :
    parseCore ([239, 187, 191] ++ literal "{}") =
      .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [], 5⟩) := rfl

private theorem jsonWhitespaceEndControl :
    preflight 65536 [123, 125, 32, 10] = .success (⟨1, 1, []⟩, ⟨.eof, [], 4⟩) ∧
    parseCore [123, 125, 32, 10] = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [], 4⟩) :=
  ⟨rfl, rfl⟩

private theorem jsonNulEndControl :
    preflight 65536 [123, 125, 0] = .refuse .finish 2 ∧
    parseCore [123, 125, 0] = .success (.obj [], ⟨0, 1, []⟩, ⟨.eof, [0], 2⟩) ∧
    parseCore [123, 125, 0, 123, 125] = .refuse .finish 2 :=
  ⟨rfl, rfl, rfl⟩

private theorem jsonSecondValueControl :
    preflight 65536 (literal "{}{}") = .refuse .finish 2 ∧
    parseCore (literal "{}{}") = .refuse .finish 2 :=
  ⟨rfl, rfl⟩

private theorem objectAssertionControl :
    let b := literal "\"T\""
    preflight 65536 b = .success (⟨1, 0, []⟩, ⟨.eof, [], 3⟩) ∧
    parseCore b = .success (.str [84], ⟨0, 0, []⟩, ⟨.eof, [], 3⟩) ∧
    wireObject 65536 b = .refuse .object 3 :=
  ⟨rfl, rfl, rfl⟩

private theorem wireSeededBudgetControls :
    let str := tokenLook ⟨.str, [34, 65, 34], 0⟩ []
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    wireValue 1 0 199999 str = .success (⟨200000, 0, []⟩, ⟨3, []⟩) ∧
    wireValue 1 0 200000 str = .refuse .nodes 0 ∧
    wireValue 1 31 0 obj = .success (⟨1, 32, []⟩, ⟨2, []⟩) ∧
    wireValue 1 32 0 obj = .refuse .depth 0 ∧
    wireValue 1 32 0 str = .success (⟨1, 32, []⟩, ⟨3, []⟩) ∧
    wireValue 0 0 0 str = .outside :=
  ⟨rfl, rfl, rfl, rfl, rfl, rfl⟩

private theorem coreSeededBudgetControls :
    let obj := tokenLook ⟨.openBrace, [123], 0⟩ [125]
    coreValue 2 127 obj = .success (.obj [], ⟨127, 128, []⟩,
      tokenLook ⟨.eof, [], 2⟩ [] (some .eof)) ∧
    coreValue 2 128 obj = .refuse .depth 0 ∧
    coreValue 1 127 obj = .outside :=
  ⟨rfl, rfl, rfl⟩

def priorKeys (count : Nat) : List Bytes :=
  (List.range count).map (fun n => List.replicate (n + 1) 66)

private theorem freshSeedKey (count : Nat) : [65] ∉ priorKeys count := by
  intro mem
  obtain ⟨n, _, eq⟩ := List.mem_map.mp mem
  change 66 :: List.replicate n 66 = [65] at eq
  have first : some (66 : UInt8) = some 65 := congrArg List.head? eq
  exact (by decide : (66 : UInt8) ≠ 65) (Option.some.inj first)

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
    have valid : frozenUtf8Valid [65] = true := rfl
    simp [wireKey, tokenLook, accepts, distinct, well, read, valid]
  · have full : (priorKeys 128).length = 128 := by simp [priorKeys]
    have well : wireString [34, 65, 34] = true := rfl
    simp [wireKey, tokenLook, well, full]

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
  simp [wireKey, tokenLook, well, wide]

private theorem reversedDistinctKeyControl :
    let b := literal "{\"destination\":\"/tmp/a\\\"b\\\\c\",\"id\":\"A\"}"
    let j := J.obj [(literal "destination", .str (literal "/tmp/a\"b\\c")),
      (literal "id", .str [65])]
    let events := [namedEvent 1 "destination" 1, namedEvent 1 "id" 2]
    preflight 65536 b = .success (⟨3, 1, events⟩, ⟨.eof, [], 39⟩) ∧
    parseCore b = .success (j, ⟨0, 1, events⟩, ⟨.eof, [], 39⟩) ∧
    events.map EntryEvent.key ≠ (savedKeyOrder .attachmentsDownload (fixtureTail .download)).map literal :=
  ⟨rfl, rfl, by decide⟩

end WrikeVariables
