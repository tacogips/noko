import Oracle.Groups.AgentsProtocol.Codecs.CodexIsolatedResume
namespace Oracle.Groups.AgentsProtocol.CodexIsolatedResume
open Lean Oracle NokoSpec.Agents.CodexIsolatedResume
private def obj := Json.mkObj
private def s := Json.str
private def b (x : Bool) : Json := toJson x
private def arr (xs : List Json) := toJson xs
private def v (kind : String) := obj [("kind", s kind), ("fields", obj [])]
private def shared (digest : String) (durable : Bool) := obj [("digest", s digest), ("durable", b durable)]
private def plan (home ephemeral : Bool) (auth : String) (links : List Json) := obj [("privateHome", b home), ("ephemeral", b ephemeral), ("authStageMode", v auth), ("linkedEntries", arr links)]
private def invalidParamsCodeHandler (j : Json) : Except String Json := do
  Codec.object [] j
  return OracleEncode.encode (invalidParamsCode)
private def translateFlagHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let x : CodexFlag ← OracleDecode.decode (← j.getObjVal? "x")
  return OracleEncode.encode (translateFlag x)
private def translateSessionHandler (j : Json) : Except String Json := do
  Codec.object ["flags", "hasResumeId"] j
  let flags : List CodexFlag ← OracleDecode.decode (← j.getObjVal? "flags")
  let hasResumeId : Bool ← OracleDecode.decode (← j.getObjVal? "hasResumeId")
  return OracleEncode.encode (translateSession flags hasResumeId)
private def authStagePermissionsHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let x : AuthStageMode ← OracleDecode.decode (← j.getObjVal? "x")
  return OracleEncode.encode (authStagePermissions x)
private def planIsolationHandler (j : Json) : Except String Json := do
  Codec.object ["flags", "authPresent"] j
  let flags : List CodexFlag ← OracleDecode.decode (← j.getObjVal? "flags")
  let authPresent : Bool ← OracleDecode.decode (← j.getObjVal? "authPresent")
  return OracleEncode.encode (planIsolation flags authPresent)
private def applyChildWriteHandler (j : Json) : Except String Json := do
  Codec.object ["shared", "privateDigest", "newDigest", "_kind"] j
  let shared : Nat ← OracleDecode.decode (← j.getObjVal? "shared")
  let privateDigest : Nat ← OracleDecode.decode (← j.getObjVal? "privateDigest")
  let newDigest : Nat ← OracleDecode.decode (← j.getObjVal? "newDigest")
  let _kind : ChildWriteKind ← OracleDecode.decode (← j.getObjVal? "_kind")
  return OracleEncode.encode (applyChildWrite shared privateDigest newDigest _kind)
private def cleanupHandler (j : Json) : Except String Json := do
  Codec.object ["baseline", "candidate", "stage", "coord", "shared", "wb", "sync"] j
  let baseline : Nat ← OracleDecode.decode (← j.getObjVal? "baseline")
  let candidate : Nat ← OracleDecode.decode (← j.getObjVal? "candidate")
  let stage : StagedAuthState ← OracleDecode.decode (← j.getObjVal? "stage")
  let coord : CoordinationState ← OracleDecode.decode (← j.getObjVal? "coord")
  let shared : SharedAuthState ← OracleDecode.decode (← j.getObjVal? "shared")
  let wb : WriteBackResult ← OracleDecode.decode (← j.getObjVal? "wb")
  let sync : SyncResult ← OracleDecode.decode (← j.getObjVal? "sync")
  return OracleEncode.encode (cleanup baseline candidate stage coord shared wb sync)
private def teardownPlanHandler (j : Json) : Except String Json := do
  Codec.object ["links"] j
  let links : List HomeEntry ← OracleDecode.decode (← j.getObjVal? "links")
  return OracleEncode.encode (teardownPlan links)
private def applyTeardownHandler (j : Json) : Except String Json := do
  Codec.object ["userHome", "_op"] j
  let userHome : Nat ← OracleDecode.decode (← j.getObjVal? "userHome")
  let _op : TeardownOp ← OracleDecode.decode (← j.getObjVal? "_op")
  return OracleEncode.encode (applyTeardown userHome _op)
private def onCrashHandler (j : Json) : Except String Json := do
  Codec.object ["ephemeral"] j
  let ephemeral : Bool ← OracleDecode.decode (← j.getObjVal? "ephemeral")
  return OracleEncode.encode (onCrash ephemeral)
private def canStartTurnHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let x : SessionPhase ← OracleDecode.decode (← j.getObjVal? "x")
  return OracleEncode.encode (canStartTurn x)
private def mapApprovalHandler (j : Json) : Except String Json := do
  Codec.object ["x"] j
  let x : ApprovalInput ← OracleDecode.decode (← j.getObjVal? "x")
  return OracleEncode.encode (mapApproval x)
-- Expected results follow the specification branches: flags gate resume, isolated
-- homes link only session data, cleanup publishes only with verified coordination,
-- and teardown retains the home. Empty and rejecting cases exercise the boundaries.
def entries : List OracleEntry := [
  -- The protocol error code is fixed at -32602 for every call.
  ⟨"Agents.CodexIsolatedResume", "invalidParamsCode", ``NokoSpec.Agents.CodexIsolatedResume.invalidParamsCode, invalidParamsCodeHandler,
   [(obj (List.zip [] []), s "-32602"), (obj (List.zip [] []), s "-32602")]⟩,
  -- A config flag maps; JSON is deliberately a no-op.
  ⟨"Agents.CodexIsolatedResume", "translateFlag", ``NokoSpec.Agents.CodexIsolatedResume.translateFlag, translateFlagHandler,
   [(obj (List.zip ["x"] [v "config"]), v "mapped"), (obj (List.zip ["x"] [v "json"]), v "noop")]⟩,
  -- No flags permit a session; ephemeral with a resume ID is rejected.
  ⟨"Agents.CodexIsolatedResume", "translateSession", ``NokoSpec.Agents.CodexIsolatedResume.translateSession, translateSessionHandler,
   [(obj (List.zip ["flags", "hasResumeId"] [arr [], b false]), v "mapped"), (obj (List.zip ["flags", "hasResumeId"] [arr [v "ephemeral"], b true]), v "invalidParams")]⟩,
  -- A private copy uses octal 600 (decimal 384); absent auth has no mode.
  ⟨"Agents.CodexIsolatedResume", "authStagePermissions", ``NokoSpec.Agents.CodexIsolatedResume.authStagePermissions, authStagePermissionsHandler,
   [(obj (List.zip ["x"] [v "privateFileCopy"]), s "384"), (obj (List.zip ["x"] [v "absentOptional"]), .null)]⟩,
  -- Ordinary absent auth creates no links; ignoring rules links the three session entries.
  ⟨"Agents.CodexIsolatedResume", "planIsolation", ``NokoSpec.Agents.CodexIsolatedResume.planIsolation, planIsolationHandler,
   [(obj (List.zip ["flags", "authPresent"] [arr [], b false]), plan false false "absentOptional" []), (obj (List.zip ["flags", "authPresent"] [arr [v "ignoreRules"], b true]), plan true false "privateFileCopy" [v "sessions", v "sessionIndex", v "threadWriterLocks"])]⟩,
  -- The shared digest stays 1; the private digest becomes 3 or remains 2.
  ⟨"Agents.CodexIsolatedResume", "applyChildWrite", ``NokoSpec.Agents.CodexIsolatedResume.applyChildWrite, applyChildWriteHandler,
   [(obj (List.zip ["shared", "privateDigest", "newDigest", "_kind"] [s "1", s "2", s "3", v "atomicRename"]), arr [s "1", s "3"]), (obj (List.zip ["shared", "privateDigest", "newDigest", "_kind"] [s "1", s "2", s "2", v "inPlaceRewrite"]), arr [s "1", s "2"])]⟩,
  -- A coordinated durable write publishes digest 2; unavailable coordination preserves digest 1.
  ⟨"Agents.CodexIsolatedResume", "cleanup", ``NokoSpec.Agents.CodexIsolatedResume.cleanup, cleanupHandler,
   [(obj (List.zip ["baseline", "candidate", "stage", "coord", "shared", "wb", "sync"] [s "1", s "2", v "changedPrivateRegular", v "verified", shared "1" true, v "durable", v "ok"]), arr [shared "2" true, v "writeAndRemove"]), (obj (List.zip ["baseline", "candidate", "stage", "coord", "shared", "wb", "sync"] [s "1", s "2", v "changedPrivateRegular", v "unavailable", shared "1" true, v "durable", v "ok"]), arr [shared "1" true, v "keepHomeWithError"])]⟩,
  -- Teardown always removes the container, after unlinking each supplied link.
  ⟨"Agents.CodexIsolatedResume", "teardownPlan", ``NokoSpec.Agents.CodexIsolatedResume.teardownPlan, teardownPlanHandler,
   [(obj (List.zip ["links"] [arr []]), arr [v "removePrivateContainer"]), (obj (List.zip ["links"] [arr [v "sessions"]]), arr [obj [("kind", s "unlinkSymlink"), ("fields", obj [("e", v "sessions")])], v "removePrivateContainer"])]⟩,
  -- Teardown leaves the user home untouched, including the zero boundary.
  ⟨"Agents.CodexIsolatedResume", "applyTeardown", ``NokoSpec.Agents.CodexIsolatedResume.applyTeardown, applyTeardownHandler,
   [(obj (List.zip ["userHome", "_op"] [s "1", v "removePrivateContainer"]), s "1"), (obj (List.zip ["userHome", "_op"] [s "0", v "removePrivateContainer"]), s "0")]⟩,
  -- Persistent sessions crash and can resume; ephemeral sessions become dead.
  ⟨"Agents.CodexIsolatedResume", "onCrash", ``NokoSpec.Agents.CodexIsolatedResume.onCrash, onCrashHandler,
   [(obj (List.zip ["ephemeral"] [b false]), v "crashed"), (obj (List.zip ["ephemeral"] [b true]), v "dead")]⟩,
  -- Open permits a turn; closed forbids one.
  ⟨"Agents.CodexIsolatedResume", "canStartTurn", ``NokoSpec.Agents.CodexIsolatedResume.canStartTurn, canStartTurnHandler,
   [(obj (List.zip ["x"] [v "open_"]), b true), (obj (List.zip ["x"] [v "closed"]), b false)]⟩,
  -- Approval accepts; cancellation refuses.
  ⟨"Agents.CodexIsolatedResume", "mapApproval", ``NokoSpec.Agents.CodexIsolatedResume.mapApproval, mapApprovalHandler,
   [(obj (List.zip ["x"] [v "approved"]), v "accept"), (obj (List.zip ["x"] [v "cancelled"]), v "refuseOrCancel")]⟩
]
end Oracle.Groups.AgentsProtocol.CodexIsolatedResume
