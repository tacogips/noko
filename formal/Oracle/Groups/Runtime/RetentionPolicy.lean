import Oracle.Groups.Runtime.Codecs.RetentionPolicy
namespace Oracle.Groups.Runtime.RetentionPolicy
open Lean Oracle NokoSpec.Runtime.RetentionPolicy
private def obj := Json.mkObj
private def s := Json.str
private def terminalHandler (j : Json) : Except String Json := do
  Codec.object ["status"] j
  return toJson (terminal (← statusCodec.decode (← j.getObjVal? "status")))
private def capHandler (j : Json) : Except String Json := do
  Codec.object ["p", "remaining"] j
  return toJson (capEligible (← policyCodec.decode (← j.getObjVal? "p")) (← Codec.u64 (← j.getObjVal? "remaining")))
private def lockHandler (j : Json) : Except String Json := do
  Codec.object ["id", "allowRetired", "lockAvailable", "ts"] j
  return toJson (canAcquireSessionLock (← j.getObjValAs? String "id") (← j.getObjValAs? Bool "allowRetired") (← j.getObjValAs? Bool "lockAvailable") (← Codec.list tombstoneCodec.decode (← j.getObjVal? "ts")))
private def messageHandler (j : Json) : Except String Json := do
  Codec.object ["id", "ts"] j
  return toJson (canWriteMessageRow (← j.getObjValAs? String "id") (← Codec.list messageCodec.decode (← j.getObjVal? "ts")))
private def cleanupHandler (j : Json) : Except String Json := do
  Codec.object ["artifact", "memory", "t", "available"] j
  return toJson (canResumeCleanup (← j.getObjValAs? String "artifact") (← j.getObjValAs? String "memory") (← tombstoneCodec.decode (← j.getObjVal? "t")) (← j.getObjValAs? Bool "available"))
private def logEligibleHandler (j : Json) : Except String Json := do
  Codec.object ["now", "e"] j
  return toJson (logEligible (← Codec.u64 (← j.getObjVal? "now")) (← logCodec.decode (← j.getObjVal? "e")))
private def unlinkHandler (j : Json) : Except String Json := do
  Codec.object ["selected", "current"] j
  return toJson (shouldUnlinkLog (← logCodec.decode (← j.getObjVal? "selected")) (← Codec.optional logCodec.decode (← j.getObjVal? "current")))
private def sampleLogHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return logCodec.encode sampleLog
private def sampleTombHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return tombstoneCodec.encode sampleTombstone
private def ageHandler (j : Json) : Except String Json := do
  Codec.object ["p", "now", "f"] j
  return toJson (ageEligible (← policyCodec.decode (← j.getObjVal? "p")) (← Codec.u64 (← j.getObjVal? "now")) (← familyCodec.decode (← j.getObjVal? "f")))
private def sumHandler (j : Json) : Except String Json := do
  Codec.object ["fs"] j
  return Codec.encodeU64 (sumBytes (← Codec.list familyCodec.decode (← j.getObjVal? "fs")))
private def sampleFamilyHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return familyCodec.encode sampleFamily
private def flagJson : ProtectionFlag → Json
  | .keptWorkflow => variantJson "keptWorkflow" | .unresolvedLineage => variantJson "unresolvedLineage"
  | .rootOutsideScope => variantJson "rootOutsideScope" | .nonterminal => variantJson "nonterminal"
  | .unknownOrFutureTime => variantJson "unknownOrFutureTime" | .activeLease => variantJson "activeLease"
  | .activeWorkTask => variantJson "activeWorkTask" | .pendingHandover => variantJson "pendingHandover" | .pinned => variantJson "pinned"
where variantJson (v : String) : Json := Json.mkObj [("kind", Json.str v), ("fields", Json.mkObj [])]
private def classifyHandler (j : Json) : Except String Json := do
  Codec.object ["f", "now"] j
  return Codec.encodeOptional flagJson (classifyFamilyProtection (← familyCodec.decode (← j.getObjVal? "f")) (← Codec.u64 (← j.getObjVal? "now")))
private def admissionHandler (j : Json) : Except String Json := do
  Codec.object ["planned", "current", "now"] j
  let result := checkFamilyAdmission (← familyCodec.decode (← j.getObjVal? "planned")) (← familyCodec.decode (← j.getObjVal? "current")) (← Codec.u64 (← j.getObjVal? "now"))
  return Json.mkObj [("kind", Json.str (match result with | .allowed => "allowed" | .changedDuringAdmission => "changedDuringAdmission")), ("fields", Json.mkObj [])]
private def chooseHandler (j : Json) : Except String Json := do
  Codec.object ["p", "now", "limit", "remaining", "fs"] j
  return Codec.encodeList familyCodec.encode (choose (← policyCodec.decode (← j.getObjVal? "p")) (← Codec.u64 (← j.getObjVal? "now")) (← Codec.u64 (← j.getObjVal? "limit")) (← Codec.u64 (← j.getObjVal? "remaining")) (← Codec.list familyCodec.decode (← j.getObjVal? "fs")))
private def planHandler (j : Json) : Except String Json := do
  Codec.object ["p", "now", "fs"] j
  let x := planTerminalRetention (← policyCodec.decode (← j.getObjVal? "p")) (← Codec.u64 (← j.getObjVal? "now")) (← Codec.list familyCodec.decode (← j.getObjVal? "fs"))
  return Json.mkObj [("selected", Codec.encodeList familyCodec.encode x.selected), ("beforeBytes", Codec.encodeU64 x.beforeBytes), ("projectedRemainingBytes", Codec.encodeU64 x.projectedRemainingBytes)]
private def chooseLogsHandler (j : Json) : Except String Json := do
  Codec.object ["p", "now", "limit", "remaining", "entries"] j
  return Codec.encodeList logCodec.encode (chooseLogs (← policyCodec.decode (← j.getObjVal? "p")) (← Codec.u64 (← j.getObjVal? "now")) (← Codec.u64 (← j.getObjVal? "limit")) (← Codec.u64 (← j.getObjVal? "remaining")) (← Codec.list logCodec.decode (← j.getObjVal? "entries")))
private def planLogsHandler (j : Json) : Except String Json := do
  Codec.object ["p", "now", "entries"] j
  return Codec.encodeList logCodec.encode (planLogRetention (← policyCodec.decode (← j.getObjVal? "p")) (← Codec.u64 (← j.getObjVal? "now")) (← Codec.list logCodec.decode (← j.getObjVal? "entries")))
private def refsHandler (j : Json) : Except String Json := do
  Codec.object ["row"] j
  return toJson (rowSessionRefs (← rowCodec.decode (← j.getObjVal? "row")))
private def writeHandler (j : Json) : Except String Json := do
  Codec.object ["row", "ts"] j
  return toJson (canWriteSessionRow (← rowCodec.decode (← j.getObjVal? "row")) (← Codec.list tombstoneCodec.decode (← j.getObjVal? "ts")))
private def resumeHandler (j : Json) : Except String Json := do
  Codec.object ["artifact", "memory", "limit", "ts"] j
  let x := planTombstoneResume (← j.getObjValAs? String "artifact") (← j.getObjValAs? String "memory") (← Codec.u64 (← j.getObjVal? "limit")) (← Codec.list tombstoneCodec.decode (← j.getObjVal? "ts"))
  return Json.mkObj [("resumed", Codec.encodeList tombstoneCodec.encode x.resumed), ("skippedMismatch", Codec.encodeList tombstoneCodec.encode x.skippedMismatch)]
private def olderHandler (j : Json) : Except String Json := do
  Codec.object ["cutoff", "tree"] j
  return toJson (descendantsOlderThanCutoff (← Codec.u64 (← j.getObjVal? "cutoff")) (← treeCodec.decode (← j.getObjVal? "tree")))
private def unreadableHandler (j : Json) : Except String Json := do
  Codec.object ["tree"] j
  return toJson (containsUnreadable (← treeCodec.decode (← j.getObjVal? "tree")))
private def graceHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return Codec.encodeU64 logGraceInterval
private def variant (name : String) := obj [("kind", s name), ("fields", obj [])]
private def policy := obj [("maxAge", .null), ("maxBytes", s "10"), ("familyLimit", s "1")]
private def tomb := obj [("sessionId", s "x"), ("artifactRoot", s "a"), ("memoryRoot", s "m"), ("cleanupPending", toJson true)]
private def log := obj [("name", s "log"), ("kind", variant "regular"), ("hidden", toJson false),
  ("device", s "1"), ("inode", s "2"), ("size", s "3"), ("modifiedAt", s "4")]
private def sampleTomb := obj [("sessionId", s "retired"), ("artifactRoot", s "artifacts"),
  ("memoryRoot", s "memory"), ("cleanupPending", toJson true)]
private def family := obj [("rootId", s "root"), ("memberIds", toJson [s "root"]),
  ("memberStatuses", toJson [variant "completed"]), ("updatedAt", s "1"), ("bytes", s "10"),
  ("hasActiveLease", toJson false), ("hasActiveTask", toJson false), ("hasPendingHandover", toJson false),
  ("isPinned", toJson false), ("inKeptWorkflow", toJson false), ("lineageValid", toJson true), ("rootInScope", toJson true)]
private def agePolicy := obj [("maxAge", s "5"), ("maxBytes", .null), ("familyLimit", s "1")]
private def row := obj [("kind", s "nestedInvocation"), ("fields", obj [("a", s "x"), ("b", s "y")])]
-- Terminal states include completed but not running. The cap is exceeded strictly,
-- so 11 exceeds 10 while 10 does not. A retired id blocks ordinary locks/writes;
-- an available lock permits matching pending cleanup, but a missing lock cannot.
def entries : List OracleEntry := [
  ⟨"Runtime.RetentionPolicy", "terminal", ``NokoSpec.Runtime.RetentionPolicy.terminal, terminalHandler,
    [(obj [("status", variant "completed")], toJson true), (obj [("status", variant "running")], toJson false)]⟩,
  ⟨"Runtime.RetentionPolicy", "capEligible", ``NokoSpec.Runtime.RetentionPolicy.capEligible, capHandler,
    [(obj [("p", policy), ("remaining", s "11")], toJson true), (obj [("p", policy), ("remaining", s "10")], toJson false)]⟩,
  ⟨"Runtime.RetentionPolicy", "canAcquireSessionLock", ``NokoSpec.Runtime.RetentionPolicy.canAcquireSessionLock, lockHandler,
    [(obj [("id", s "x"), ("allowRetired", toJson false), ("lockAvailable", toJson true), ("ts", toJson ([] : List Json))], toJson true),
     (obj [("id", s "x"), ("allowRetired", toJson false), ("lockAvailable", toJson true), ("ts", toJson [tomb])], toJson false)]⟩,
  ⟨"Runtime.RetentionPolicy", "canWriteMessageRow", ``NokoSpec.Runtime.RetentionPolicy.canWriteMessageRow, messageHandler,
    [(obj [("id", s "x"), ("ts", toJson ([] : List Json))], toJson true),
     (obj [("id", s "x"), ("ts", toJson [obj [("sessionId", s "x")]])], toJson false)]⟩,
  ⟨"Runtime.RetentionPolicy", "canResumeCleanup", ``NokoSpec.Runtime.RetentionPolicy.canResumeCleanup, cleanupHandler,
    [(obj [("artifact", s "a"), ("memory", s "m"), ("t", tomb), ("available", toJson true)], toJson true),
     (obj [("artifact", s "a"), ("memory", s "m"), ("t", tomb), ("available", toJson false)], toJson false)]⟩,
  -- A regular visible log modified at 4 becomes eligible at 86404, not 86403.
  ⟨"Runtime.RetentionPolicy", "logEligible", ``NokoSpec.Runtime.RetentionPolicy.logEligible, logEligibleHandler,
    [(obj [("now", s "86404"), ("e", log)], toJson true), (obj [("now", s "86403"), ("e", log)], toJson false)]⟩,
  -- Identical regular file metadata permits unlinking; a missing file does not.
  ⟨"Runtime.RetentionPolicy", "shouldUnlinkLog", ``NokoSpec.Runtime.RetentionPolicy.shouldUnlinkLog, unlinkHandler,
    [(obj [("selected", log), ("current", log)], toJson true), (obj [("selected", log), ("current", .null)], toJson false)]⟩,
  -- The sample constants have the literal fields specified in the model.
  ⟨"Runtime.RetentionPolicy", "sampleLog", ``NokoSpec.Runtime.RetentionPolicy.sampleLog, sampleLogHandler,
    [(obj [], log), (obj [], log)]⟩,
  ⟨"Runtime.RetentionPolicy", "sampleTombstone", ``NokoSpec.Runtime.RetentionPolicy.sampleTombstone, sampleTombHandler,
    [(obj [], sampleTomb), (obj [], sampleTomb)]⟩,
  -- The update time 1 plus age 5 reaches the boundary at 6; it is not eligible at 5.
  ⟨"Runtime.RetentionPolicy", "ageEligible", ``NokoSpec.Runtime.RetentionPolicy.ageEligible, ageHandler,
    [(obj [("p", agePolicy), ("now", s "6"), ("f", family)], toJson true), (obj [("p", agePolicy), ("now", s "5"), ("f", family)], toJson false)]⟩,
  -- One family contributes 10 bytes; an empty list contributes zero.
  ⟨"Runtime.RetentionPolicy", "sumBytes", ``NokoSpec.Runtime.RetentionPolicy.sumBytes, sumHandler,
    [(obj [("fs", toJson [family])], s "10"), (obj [("fs", toJson ([] : List Json))], s "0")]⟩,
  -- The sample is the literal root family with ten bytes and a completed member.
  ⟨"Runtime.RetentionPolicy", "sampleFamily", ``NokoSpec.Runtime.RetentionPolicy.sampleFamily, sampleFamilyHandler,
    [(obj [], family), (obj [], family)]⟩,
  -- The sample is complete, in scope, and unprotected at time 6, but its timestamp is future at time 0.
  ⟨"Runtime.RetentionPolicy", "classifyFamilyProtection", ``NokoSpec.Runtime.RetentionPolicy.classifyFamilyProtection, classifyHandler,
    [(obj [("f", family), ("now", s "6")], .null), (obj [("f", family), ("now", s "0")], variant "unknownOrFutureTime")]⟩,
  -- An unchanged unprotected family is admitted; future timestamps prevent admission.
  ⟨"Runtime.RetentionPolicy", "checkFamilyAdmission", ``NokoSpec.Runtime.RetentionPolicy.checkFamilyAdmission, admissionHandler,
    [(obj [("planned", family), ("current", family), ("now", s "6")], variant "allowed"), (obj [("planned", family), ("current", family), ("now", s "0")], variant "changedDuringAdmission")]⟩,
  -- Age 5 selects the family at time 6; zero limit always selects nothing.
  ⟨"Runtime.RetentionPolicy", "choose", ``NokoSpec.Runtime.RetentionPolicy.choose, chooseHandler,
    [(obj [("p", agePolicy), ("now", s "6"), ("limit", s "1"), ("remaining", s "10"), ("fs", toJson [family])], toJson [family]),
     (obj [("p", agePolicy), ("now", s "6"), ("limit", s "0"), ("remaining", s "10"), ("fs", toJson [family])], toJson ([] : List Json))]⟩,
  -- The selected family removes all ten bytes; an empty input starts and ends at zero.
  ⟨"Runtime.RetentionPolicy", "planTerminalRetention", ``NokoSpec.Runtime.RetentionPolicy.planTerminalRetention, planHandler,
    [(obj [("p", agePolicy), ("now", s "6"), ("fs", toJson [family])], obj [("selected", toJson [family]), ("beforeBytes", s "10"), ("projectedRemainingBytes", s "0")]),
     (obj [("p", agePolicy), ("now", s "6"), ("fs", toJson ([] : List Json))], obj [("selected", toJson ([] : List Json)), ("beforeBytes", s "0"), ("projectedRemainingBytes", s "0")])]⟩,
  -- At 86404 the log passes grace and age; limit zero prevents selection.
  ⟨"Runtime.RetentionPolicy", "chooseLogs", ``NokoSpec.Runtime.RetentionPolicy.chooseLogs, chooseLogsHandler,
    [(obj [("p", agePolicy), ("now", s "86404"), ("limit", s "1"), ("remaining", s "3"), ("entries", toJson [log])], toJson [log]),
     (obj [("p", agePolicy), ("now", s "86404"), ("limit", s "0"), ("remaining", s "3"), ("entries", toJson [log])], toJson ([] : List Json))]⟩,
  -- The eligible singleton is selected; before the grace boundary it remains.
  ⟨"Runtime.RetentionPolicy", "planLogRetention", ``NokoSpec.Runtime.RetentionPolicy.planLogRetention, planLogsHandler,
    [(obj [("p", agePolicy), ("now", s "86404"), ("entries", toJson [log])], toJson [log]),
     (obj [("p", agePolicy), ("now", s "86403"), ("entries", toJson [log])], toJson ([] : List Json))]⟩,
  -- Nested invocations reference both parent and child, whereas a CLI row has one id.
  ⟨"Runtime.RetentionPolicy", "rowSessionRefs", ``NokoSpec.Runtime.RetentionPolicy.rowSessionRefs, refsHandler,
    [(obj [("row", row)], toJson [s "x", s "y"]), (obj [("row", obj [("kind", s "cliSession"), ("fields", obj [("id", s "x")])])], toJson [s "x"])]⟩,
  -- A nested row is writable without tombstones; retiring its parent blocks it.
  ⟨"Runtime.RetentionPolicy", "canWriteSessionRow", ``NokoSpec.Runtime.RetentionPolicy.canWriteSessionRow, writeHandler,
    [(obj [("row", row), ("ts", toJson ([] : List Json))], toJson true), (obj [("row", row), ("ts", toJson [tomb])], toJson false)]⟩,
  -- Matching roots resume the pending tombstone; a different artifact root skips it.
  ⟨"Runtime.RetentionPolicy", "planTombstoneResume", ``NokoSpec.Runtime.RetentionPolicy.planTombstoneResume, resumeHandler,
    [(obj [("artifact", s "a"), ("memory", s "m"), ("limit", s "1"), ("ts", toJson [tomb])], obj [("resumed", toJson [tomb]), ("skippedMismatch", toJson ([] : List Json))]),
     (obj [("artifact", s "other"), ("memory", s "m"), ("limit", s "1"), ("ts", toJson [tomb])], obj [("resumed", toJson ([] : List Json)), ("skippedMismatch", toJson [tomb])])]⟩,
  -- A file at 4 is older than cutoff 5; unreadable descendants prevent deletion.
  ⟨"Runtime.RetentionPolicy", "descendantsOlderThanCutoff", ``NokoSpec.Runtime.RetentionPolicy.descendantsOlderThanCutoff, olderHandler,
    [(obj [("cutoff", s "5"), ("tree", obj [("kind", s "file"), ("fields", obj [("mtime", s "4")])])], toJson true),
     (obj [("cutoff", s "5"), ("tree", variant "unreadable")], toJson false)]⟩,
  -- An unreadable leaf is detected; an empty directory has no unreadable children.
  ⟨"Runtime.RetentionPolicy", "containsUnreadable", ``NokoSpec.Runtime.RetentionPolicy.containsUnreadable, unreadableHandler,
    [(obj [("tree", variant "unreadable")], toJson true), (obj [("tree", obj [("kind", s "dir"), ("fields", obj [("children", toJson ([] : List Json))])])], toJson false)]⟩,
  -- The grace interval is a fixed 24 * 60 * 60 seconds.
  ⟨"Runtime.RetentionPolicy", "logGraceInterval", ``NokoSpec.Runtime.RetentionPolicy.logGraceInterval, graceHandler,
    [(obj [], s "86400"), (obj [], s "86400")]⟩]
end Oracle.Groups.Runtime.RetentionPolicy
