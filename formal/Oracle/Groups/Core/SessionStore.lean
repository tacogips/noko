import Oracle.Groups.Core.Codecs.SessionStore
import Oracle.Groups.Core.Eval
namespace Oracle.Groups.Core.SessionStore
open Lean Oracle NokoSpec.Core.SessionStore
private def obj := Json.mkObj
private def variant (k : String) := obj [("kind", toJson k), ("fields", obj [])]
private def terminalHandler (j : Json) : Except String Json := do
  Codec.object ["_a"] j
  return toJson (SessionStatus.isTerminal (← statusCodec.decode (← j.getObjVal? "_a")))
private def freshHandler (j : Json) : Except String Json := do
  Codec.object ["f"] j
  return toJson (canCreateFreshStore (← diskCodec.decode (← j.getObjVal? "f")))
private def recoveryHandler (j : Json) : Except String Json := do
  Codec.object ["admitted", "evidence"] j
  return settlementCodec.encode (decideGitRecovery (← j.getObjValAs? Bool "admitted") (← evidenceCodec.decode (← j.getObjVal? "evidence")))
private def disk (m w s : Bool) := obj [("mainDbPresent", toJson m), ("walPresent", toJson w), ("shmPresent", toJson s), ("walCommittedIntact", toJson false)]
private def ids (j : Json) : Except String (List Nat) := Codec.list Codec.u64 j
private def edges (j : Json) : Except String (List (Nat × Nat)) :=
  Codec.list (fun x => do
    let a ← x.getArr?
    if a.size != 2 then throw "expected pair"
    return (← Codec.u64 a[0]!, ← Codec.u64 a[1]!)) j
private def table (j : Json) : Except String SessionTable :=
  Codec.list (fun x => do
    let a ← x.getArr?
    if a.size != 2 then throw "expected pair"
    return (← Codec.u64 a[0]!, ← rowCodec.decode a[1]!)) j
private def encodeTable (t : SessionTable) : Json :=
  toJson (t.map fun (id, row) => toJson [Codec.encodeU64 id, rowCodec.encode row])
private def refHandler (j : Json) : Except String Json := do
  Codec.object ["directRefs", "fragEdges", "p"] j
  return toJson (isReferenced (← ids (← j.getObjVal? "directRefs"))
    (← edges (← j.getObjVal? "fragEdges")) (← Codec.u64 (← j.getObjVal? "p")))
private def familyHandler (j : Json) : Except String Json := do
  Codec.object ["family", "tbl"] j
  return familyDecisionCodec.encode (decideFamilyDeletion (← ids (← j.getObjVal? "family")) (← table (← j.getObjVal? "tbl")))
private def eraseHandler (j : Json) : Except String Json := do
  Codec.object ["family", "tbl"] j
  return encodeTable (eraseFamily (← ids (← j.getObjVal? "family")) (← table (← j.getObjVal? "tbl")))
private def deleteHandler (j : Json) : Except String Json := do
  Codec.object ["family", "tbl"] j
  return encodeTable (deleteFamily (← ids (← j.getObjVal? "family")) (← table (← j.getObjVal? "tbl")))
private def row (running pinned : Bool) := obj [("running", toJson running), ("pinned", toJson pinned), ("references", toJson ([] : List Json))]
private def tableOne (r : Json) := toJson [toJson [toJson "1", r]]
private def familyArgs (r : Json) := obj [("family", toJson [toJson "1"]), ("tbl", tableOne r)]
private def sweepHandler (j : Json) : Except String Json := do
  Codec.object ["directRefs", "payloads", "fragEdges"] j
  let (ps, es) := sweepStep (← ids (← j.getObjVal? "directRefs")) (← ids (← j.getObjVal? "payloads")) (← edges (← j.getObjVal? "fragEdges"))
  return toJson [toJson (ps.map Codec.encodeU64), toJson (es.map fun (a, b) => toJson [Codec.encodeU64 a, Codec.encodeU64 b])]
-- The generation comparison limits the range in decideDiscard to at most 15 steps.
private def discardHandler (j : Json) : Except String Json := do
  Codec.object ["writable", "stamped", "sources", "hasDefinitionHeads", "hasQualifyingLegacyTable"] j
  return toJson (decideDiscard (← j.getObjValAs? Bool "writable") (← Codec.u64 (← j.getObjVal? "stamped"))
    (← ids (← j.getObjVal? "sources")) (← j.getObjValAs? Bool "hasDefinitionHeads") (← j.getObjValAs? Bool "hasQualifyingLegacyTable"))
-- releasePayloads uses the input payload count as fuel.
private def releaseHandler (j : Json) : Except String Json := do
  Codec.object ["directRefs", "payloads", "edges"] j
  return toJson ((releasePayloads (← ids (← j.getObjVal? "directRefs")) (← ids (← j.getObjVal? "payloads"))
    (← edges (← j.getObjVal? "edges"))).map Codec.encodeU64)
private def discardArgs (w : Bool) := obj [("writable", toJson w), ("stamped", toJson "2"), ("sources", toJson (NokoSpec.Core.SessionStore.registeredSources.map Codec.encodeU64)), ("hasDefinitionHeads", toJson false), ("hasQualifyingLegacyTable", toJson true)]
private def releaseArgs (refs ps es : Json) := obj [("directRefs", refs), ("payloads", ps), ("edges", es)]
private def emptyList := toJson ([] : List Json)
private def one := toJson [toJson "1"]
private def fuelHandler (j : Json) : Except String Json := do
  Codec.object ["directRefs", "fuel", "payloads", "edges"] j
  return toJson ((Oracle.Groups.Core.releaseFuelSafe (← ids (← j.getObjVal? "directRefs"))
    (← Codec.u64 (← j.getObjVal? "fuel")) (← ids (← j.getObjVal? "payloads"))
    (← edges (← j.getObjVal? "edges"))).map Codec.encodeU64)
private def fuelArgs (fuel : String) := obj [("directRefs", one), ("fuel", toJson fuel), ("payloads", toJson [toJson "1", toJson "2"]), ("edges", emptyList)]
private def pathHandler (j : Json) : Except String Json := do
  Codec.object ["stamped", "target", "sources"] j
  return toJson (Oracle.Groups.Core.hasCompletePathSafe (← Codec.u64 (← j.getObjVal? "stamped"))
    (← Codec.u64 (← j.getObjVal? "target")) (← ids (← j.getObjVal? "sources")))
private def pathArgs (stamped : String) := obj [("stamped", toJson stamped), ("target", toJson "15"),
  ("sources", toJson (NokoSpec.Core.SessionStore.registeredSources.map Codec.encodeU64))]
private def gitHandler (j : Json) : Except String Json := do
  Codec.object ["rootRun", "liveClaim", "requestedClaim", "persisted", "requested"] j
  return toJson (admitsGitRecovery (← j.getObjValAs? Bool "rootRun") (← Codec.optional Codec.u64 (← j.getObjVal? "liveClaim"))
    (← Codec.u64 (← j.getObjVal? "requestedClaim")) (← gitBindingCodec.decode (← j.getObjVal? "persisted")) (← gitBindingCodec.decode (← j.getObjVal? "requested")))
private def routeHandler (j : Json) : Except String Json := do
  Codec.object ["active", "requested", "snapshotMatches", "executionRunning", "ancestorsActive", "hostIdentity"] j
  return toJson (admitsDirectRoute (← Codec.optional dispatchCodec.decode (← j.getObjVal? "active")) (← dispatchCodec.decode (← j.getObjVal? "requested"))
    (← j.getObjValAs? Bool "snapshotMatches") (← j.getObjValAs? Bool "executionRunning") (← j.getObjValAs? Bool "ancestorsActive") (← j.getObjValAs? String "hostIdentity"))
private def gitBinding := obj [("owner", toJson "a"), ("rootRun", toJson "b"), ("revision", toJson "c"), ("execution", toJson "d"), ("capability", toJson "e")]
private def gitArgs (claim : Json) := obj [("rootRun", toJson true), ("liveClaim", claim), ("requestedClaim", toJson "1"), ("persisted", gitBinding), ("requested", gitBinding)]
private def dispatch := obj [("session", toJson "s"), ("owner", toJson "o"), ("execution", toJson "e"), ("generation", toJson "g")]
private def routeArgs (active : Json) := obj [("active", active), ("requested", dispatch), ("snapshotMatches", toJson true), ("executionRunning", toJson true), ("ancestorsActive", toJson true), ("hostIdentity", toJson "host")]
-- With no references a sweep removes payload 1; direct reference 1 preserves it.
-- Both admissions require an exact live binding; missing claim or active binding denies them.
private def executeHandler (j : Json) : Except String Json := do
  Codec.object ["auth", "eligible", "files", "faults"] j
  let (o, f) := executeDiscard (← authorityCodec.decode (← j.getObjVal? "auth")) (← j.getObjValAs? Bool "eligible")
    (← diskCodec.decode (← j.getObjVal? "files")) (← faultsCodec.decode (← j.getObjVal? "faults"))
  return toJson [outcomeCodec.encode o, diskCodec.encode f]
private def reopenHandler (j : Json) : Except String Json := do
  Codec.object ["exclusiveDirectoryControl", "holdsLock", "privateRoot", "sidecarsVerified", "files", "faults"] j
  let (o, f) := reopenOrphanSidecars (← j.getObjValAs? Bool "exclusiveDirectoryControl") (← j.getObjValAs? Bool "holdsLock")
    (← j.getObjValAs? Bool "privateRoot") (← j.getObjValAs? Bool "sidecarsVerified") (← diskCodec.decode (← j.getObjVal? "files")) (← faultsCodec.decode (← j.getObjVal? "faults"))
  return toJson [outcomeCodec.encode o, diskCodec.encode f]
private def auth := obj [("exclusiveDirectoryControl", toJson true), ("holdsSchemaLock", toJson true), ("privateOwnerRoot", toJson true), ("dbEntryVerified", toJson true), ("sidecarsVerified", toJson true)]
private def faults := obj [("mainUnlinkFails", toJson false), ("walUnlinkFails", toJson false), ("shmUnlinkFails", toJson false)]
private def executeArgs (eligible : Bool) := obj [("auth", auth), ("eligible", toJson eligible), ("files", disk true false false), ("faults", faults)]
private def reopenArgs (file : Json) := obj [("exclusiveDirectoryControl", toJson true), ("holdsLock", toJson true), ("privateRoot", toJson true), ("sidecarsVerified", toJson true), ("files", file), ("faults", faults)]
-- Full authority and eligibility remove files; ineligibility preserves them.
-- An orphan WAL is removed under authority, while a present main database makes reopening a no-op.
private def terminalWriteHandler (j : Json) : Except String Json := do
  Codec.object ["hasAttempt", "stored", "incoming", "pendingCancel", "pendingHandover", "isCancellation"] j
  return terminalDecisionCodec.encode (decideTerminalWrite (← j.getObjValAs? Bool "hasAttempt")
    (← Codec.optional snapshotCodec.decode (← j.getObjVal? "stored")) (← snapshotCodec.decode (← j.getObjVal? "incoming"))
    (← j.getObjValAs? Bool "pendingCancel") (← j.getObjValAs? Bool "pendingHandover") (← j.getObjValAs? Bool "isCancellation"))
private def snapshot (status : String) := obj [("status", variant status), ("failureKind", .null), ("updatedAt", toJson "1")]
private def terminalArgs (attempt : Bool) := obj [("hasAttempt", toJson attempt), ("stored", snapshot "completed"), ("incoming", snapshot "running"), ("pendingCancel", toJson false), ("pendingHandover", toJson false), ("isCancellation", toJson false)]
-- A nonterminal update conflicts with a terminal snapshot; without an attempt the guard is bypassed.
-- A direct reference keeps payload 1, whereas an empty graph does not.
-- A running family member blocks deletion; otherwise erasure removes its only row.
-- Completed is terminal but running is not. A fresh store requires all three files absent.
-- An admitted attributed commit settles; an unadmitted attempt always remains pending.
def entries : List OracleEntry := [
  -- Sources 9 through 14 exist; source 4 is missing from the path starting at 2.
  ⟨"Core.SessionStore", "hasCompletePath", ``NokoSpec.Core.SessionStore.hasCompletePath, pathHandler,
    [(pathArgs "9", toJson true), (pathArgs "14", toJson true), (pathArgs "15", toJson true),
     (pathArgs "2", toJson false)]⟩,
  -- Zero sweeps preserve both payloads; one sweep keeps only the direct reference.
  ⟨"Core.SessionStore", "releaseFuel", ``NokoSpec.Core.SessionStore.releaseFuel, fuelHandler,
    [(fuelArgs "0", toJson [toJson "1", toJson "2"]), (fuelArgs "1", one)]⟩,
  -- Missing source 4 blocks the migration path; a read-only store cannot be discarded.
  ⟨"Core.SessionStore", "decideDiscard", ``NokoSpec.Core.SessionStore.decideDiscard, discardHandler,
    [(discardArgs true, toJson true), (discardArgs false, toJson false)]⟩,
  -- A direct reference retains 1 and removes 2; a self-edge retains its source.
  ⟨"Core.SessionStore", "releasePayloads", ``NokoSpec.Core.SessionStore.releasePayloads, releaseHandler,
    [(releaseArgs one (toJson [toJson "1", toJson "2"]) emptyList, one),
     (releaseArgs emptyList one (toJson [toJson [toJson "1", toJson "1"]]), one)]⟩,
  ⟨"Core.SessionStore", "decideTerminalWrite", ``NokoSpec.Core.SessionStore.decideTerminalWrite, terminalWriteHandler,
    [(terminalArgs false, variant "allowed"), (terminalArgs true, variant "terminalSnapshotConflict")]⟩,
  ⟨"Core.SessionStore", "executeDiscard", ``NokoSpec.Core.SessionStore.executeDiscard, executeHandler,
    [(executeArgs true, toJson [variant "discarded", disk false false false]), (executeArgs false, toJson [variant "noOp", disk true false false])]⟩,
  ⟨"Core.SessionStore", "reopenOrphanSidecars", ``NokoSpec.Core.SessionStore.reopenOrphanSidecars, reopenHandler,
    [(reopenArgs (disk false true false), toJson [variant "discarded", disk false false false]), (reopenArgs (disk true false false), toJson [variant "noOp", disk true false false])]⟩,
  ⟨"Core.SessionStore", "sweepStep", ``NokoSpec.Core.SessionStore.sweepStep, sweepHandler,
    [(obj [("directRefs", toJson [toJson "1"]), ("payloads", toJson [toJson "1"]), ("fragEdges", toJson ([] : List Json))], toJson [toJson [toJson "1"], toJson ([] : List Json)]),
     (obj [("directRefs", toJson ([] : List Json)), ("payloads", toJson [toJson "1"]), ("fragEdges", toJson ([] : List Json))], toJson [toJson ([] : List Json), toJson ([] : List Json)])]⟩,
  ⟨"Core.SessionStore", "admitsGitRecovery", ``NokoSpec.Core.SessionStore.admitsGitRecovery, gitHandler,
    [(gitArgs (toJson "1"), toJson true), (gitArgs .null, toJson false)]⟩,
  ⟨"Core.SessionStore", "admitsDirectRoute", ``NokoSpec.Core.SessionStore.admitsDirectRoute, routeHandler,
    [(routeArgs dispatch, toJson true), (routeArgs .null, toJson false)]⟩,
  ⟨"Core.SessionStore", "isReferenced", ``NokoSpec.Core.SessionStore.isReferenced, refHandler,
    [(obj [("directRefs", toJson [toJson "1"]), ("fragEdges", toJson ([] : List Json)), ("p", toJson "1")], toJson true),
     (obj [("directRefs", toJson ([] : List Json)), ("fragEdges", toJson ([] : List Json)), ("p", toJson "1")], toJson false)]⟩,
  ⟨"Core.SessionStore", "decideFamilyDeletion", ``NokoSpec.Core.SessionStore.decideFamilyDeletion, familyHandler,
    [(familyArgs (row false false), variant "allowed"), (familyArgs (row true false), variant "blockedRunning")]⟩,
  ⟨"Core.SessionStore", "eraseFamily", ``NokoSpec.Core.SessionStore.eraseFamily, eraseHandler,
    [(familyArgs (row false false), toJson ([] : List Json)),
     (obj [("family", toJson ([] : List Json)), ("tbl", tableOne (row true false))], tableOne (row true false))]⟩,
  ⟨"Core.SessionStore", "deleteFamily", ``NokoSpec.Core.SessionStore.deleteFamily, deleteHandler,
    [(familyArgs (row false false), toJson ([] : List Json)), (familyArgs (row true false), tableOne (row true false))]⟩,
  ⟨"Core.SessionStore", "SessionStatus.isTerminal", ``NokoSpec.Core.SessionStore.SessionStatus.isTerminal, terminalHandler,
    [(obj [("_a", variant "completed")], toJson true), (obj [("_a", variant "running")], toJson false)]⟩,
  ⟨"Core.SessionStore", "canCreateFreshStore", ``NokoSpec.Core.SessionStore.canCreateFreshStore, freshHandler,
    [(obj [("f", disk false false false)], toJson true), (obj [("f", disk false true false)], toJson false)]⟩,
  ⟨"Core.SessionStore", "decideGitRecovery", ``NokoSpec.Core.SessionStore.decideGitRecovery, recoveryHandler,
    [(obj [("admitted", toJson true), ("evidence", variant "attributedCommit")], variant "settleCommit"),
     (obj [("admitted", toJson false), ("evidence", variant "checkedNoEffect")], variant "retainAttempt")]⟩]
end Oracle.Groups.Core.SessionStore
