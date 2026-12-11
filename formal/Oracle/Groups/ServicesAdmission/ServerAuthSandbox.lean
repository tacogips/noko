import Oracle.Groups.ServicesAdmission.Codecs.ServerAuthSandbox

namespace Oracle.Groups.ServicesAdmission.ServerAuthSandbox
open Lean Oracle NokoSpec.Services.ServerAuthSandbox
private def obj := Json.mkObj
private def s := Json.str
private def variant (k : String) := obj [("kind", s k), ("fields", obj [])]
private def rankHandler (j : Json) : Except String Json := do
  Codec.object ["scope"] j
  return Codec.encodeU64 (scopeRank (← scopeCodec.decode (← j.getObjVal? "scope")))
private def allowsHandler (j : Json) : Except String Json := do
  Codec.object ["granted", "required"] j
  return toJson (scopeAllows (← scopeCodec.decode (← j.getObjVal? "granted")) (← scopeCodec.decode (← j.getObjVal? "required")))
private def requiredHandler (j : Json) : Except String Json := do
  Codec.object ["root", "field"] j
  let v := requiredScope (← rootCodec.decode (← j.getObjVal? "root")) (← j.getObjValAs? String "field")
  return match v with | none => .null | some x => scopeCodec.encode x
private def authorizeHandler (j : Json) : Except String Json := do
  Codec.object ["granted", "root", "field"] j
  return toJson (authorizeField (← scopeCodec.decode (← j.getObjVal? "granted")) (← rootCodec.decode (← j.getObjVal? "root")) (← j.getObjValAs? String "field"))
private def unary (key : String) (f : String → Bool) (j : Json) : Except String Json := do
  Codec.object [key] j
  return toJson (f (← j.getObjValAs? String key))
private def overlapHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  return toJson (overlaps (← j.getObjValAs? (List String) "a") (← j.getObjValAs? (List String) "b"))


private def mountsHandler (j : Json) : Except String Json := do
  Codec.object ["mounts", "pluginRoots"] j
  return toJson (appleMountsAdmitted (← j.getObjValAs? (List (List String)) "mounts") (← j.getObjValAs? (List (List String)) "pluginRoots"))
private def documentHandler (j : Json) : Except String Json := do
  Codec.object ["granted", "ops"] j
  let granted ← scopeCodec.decode (← j.getObjVal? "granted")
  let ops ← Codec.list (fun v => do
    let a ← v.getArr?
    if a.size != 2 then throw "expected pair"
    return (← rootCodec.decode a[0]!, ← fromJson? a[1]!)) (← j.getObjVal? "ops")
  return toJson (authorizeDocument granted ops)

private def tierHandler (j : Json) : Except String Json := do
  Codec.object ["tier"] j
  return Codec.encodeU64 (tierRank (← tierCodec.decode (← j.getObjVal? "tier")))
private def networkHandler (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return toJson (appleNetworkFlag (← networkCodec.decode (← j.getObjVal? "a")))
private def settlementHandler (j : Json) : Except String Json := do
  Codec.object ["deleteVerified"] j
  return settlementCodec.encode (settleApple (← j.getObjValAs? Bool "deleteVerified"))
private def backendHandler (j : Json) : Except String Json := do
  Codec.object ["backend", "os", "available"] j
  let result := selectBackend (← backendCodec.decode (← j.getObjVal? "backend")) (← osCodec.decode (← j.getObjVal? "os")) (← j.getObjValAs? Bool "available")
  return match result with | none => .null | some b => backendCodec.encode b
private def runtimeHandler (j : Json) : Except String Json := do
  Codec.object ["rt", "os", "appleAdmitted"] j
  return toJson (containerRuntimeAdmitted (← runtimeCodec.decode (← j.getObjVal? "rt")) (← osCodec.decode (← j.getObjVal? "os")) (← j.getObjValAs? Bool "appleAdmitted"))
private def mountlessHandler (j : Json) : Except String Json := do
  Codec.object ["rt", "os", "hostBinds", "pluginIpc"] j
  return toJson (mountlessAdmitted (← runtimeCodec.decode (← j.getObjVal? "rt")) (← osCodec.decode (← j.getObjVal? "os")) (← Codec.u64 (← j.getObjVal? "hostBinds")) (← j.getObjValAs? Bool "pluginIpc"))
private def seccompHandler (j : Json) : Except String Json := do
  Codec.object ["profile", "number", "domain", "socketType"] j
  return toJson (seccompAllowSyscall (← profileCodec.decode (← j.getObjVal? "profile")) (← Codec.u64 (← j.getObjVal? "number")) (← Codec.u64 (← j.getObjVal? "domain")) (← Codec.u64 (← j.getObjVal? "socketType")))

private def optState (x : Option PasskeyState) : Json := match x with
  | none => .null | some st => stateCodec.encode st
private def stateIdHandler (f : PasskeyState → String → Option PasskeyState) (key : String) (j : Json) : Except String Json := do
  Codec.object ["s", key] j
  return optState (f (← stateCodec.decode (← j.getObjVal? "s")) (← j.getObjValAs? String key))
private def revokeHandler (f : PasskeyState → String → PasskeyState) (key : String) (j : Json) : Except String Json := do
  Codec.object ["s", key] j
  return stateCodec.encode (f (← stateCodec.decode (← j.getObjVal? "s")) (← j.getObjValAs? String key))
private def beginSessionHandler (j : Json) : Except String Json := do
  Codec.object ["s", "session"] j
  return optState (beginSession (← stateCodec.decode (← j.getObjVal? "s")) (← sessionCodec.decode (← j.getObjVal? "session")))
private def validSessionHandler (j : Json) : Except String Json := do
  Codec.object ["s", "session"] j
  return toJson (isSessionValid (← stateCodec.decode (← j.getObjVal? "s")) (← sessionCodec.decode (← j.getObjVal? "session")))
private def emptyState : PasskeyState := ⟨[], [], [], [], []⟩
private def sampleSession : Session := ⟨"id", "user", "cred"⟩

private def policyHandler (j : Json) : Except String Json := do
  Codec.object ["pol", "exe", "tier"] j
  return toJson (policyAllowsPluginBinary (← pluginPolicyCodec.decode (← j.getObjVal? "pol")) (← j.getObjValAs? String "exe") (← tierCodec.decode (← j.getObjVal? "tier")))
private def mergeHandler (j : Json) : Except String Json := do
  Codec.object ["envPol", "nodePol", "exe", "tier"] j
  return toJson (mergeSandboxPluginPolicy (← pluginPolicyCodec.decode (← j.getObjVal? "envPol")) (← pluginPolicyCodec.decode (← j.getObjVal? "nodePol")) (← j.getObjValAs? String "exe") (← tierCodec.decode (← j.getObjVal? "tier")))
private def enforcementHandler (j : Json) : Except String Json := do
  Codec.object ["e"] j
  return toJson (sandboxEnforcementValid (← enforcementCodec.decode (← j.getObjVal? "e")))
private def canExecHandler (j : Json) : Except String Json := do
  Codec.object ["e", "exe", "tier", "fromWritableDir"] j
  return toJson (sandboxCanExecPluginBinary (← enforcementCodec.decode (← j.getObjVal? "e")) (← j.getObjValAs? String "exe") (← tierCodec.decode (← j.getObjVal? "tier")) (← j.getObjValAs? Bool "fromWritableDir"))
private def allowPolicy : SandboxPluginBinaryPolicy := ⟨none, [], none⟩
private def denyPolicy : SandboxPluginBinaryPolicy := ⟨none, ["x"], none⟩
private def enforcement : SandboxBinaryEnforcement := ⟨.container, allowPolicy, allowPolicy, true, false⟩

private def cliHandler (j : Json) : Except String Json := do
  Codec.object ["cli"] j
  return toJson (appleCliVerified (← cliCodec.decode (← j.getObjVal? "cli")))
private def launchHandler (j : Json) : Except String Json := do
  Codec.object ["os", "adm", "current"] j
  return toJson (appleLaunchAllowed (← osCodec.decode (← j.getObjVal? "os")) (← Codec.optional admissionCodec.decode (← j.getObjVal? "adm")) (← Codec.u64 (← j.getObjVal? "current")))
private def dispatchHandler (j : Json) : Except String Json := do
  Codec.object ["rt", "os", "adm", "current"] j
  return outcomeCodec.encode (dispatchContainer (← runtimeCodec.decode (← j.getObjVal? "rt")) (← osCodec.decode (← j.getObjVal? "os")) (← Codec.optional admissionCodec.decode (← j.getObjVal? "adm")) (← Codec.u64 (← j.getObjVal? "current")))
private def envelopeHandler (j : Json) : Except String Json := do
  Codec.object ["sel", "rawBodyBytes", "decodedReportBytes"] j
  return toJson (checkEnvelopeLimit (← selectedCodec.decode (← j.getObjVal? "sel")) (← Codec.u64 (← j.getObjVal? "rawBodyBytes")) (← Codec.optional Codec.u64 (← j.getObjVal? "decodedReportBytes")))
private def goodCli : AppleCliFacts := ⟨true, true, true, false, false, true⟩
private def goodAdmission : AppleAdmission := ⟨goodCli, 7, true⟩

private def gateHandler (j : Json) : Except String Json := do
  Codec.object ["g"] j
  return toJson (checkRequestGate (← gateCodec.decode (← j.getObjVal? "g")))
private def bearerHandler (j : Json) : Except String Json := do
  Codec.object ["plugins", "clients", "a"] j
  return principalCodec.encode (dispatchBearer (← j.getObjValAs? (List String) "plugins") (← j.getObjValAs? (List String) "clients") (← bearerCodec.decode (← j.getObjVal? "a")))
private def sandboxPolicyHandler (j : Json) : Except String Json := do
  Codec.object ["p"] j
  return toJson (validateSandboxPolicy (← sandboxPolicyCodec.decode (← j.getObjVal? "p")))
private def goodGate : RequestGate := ⟨.get, true, true, false, false, false, ["path"]⟩
private def goodSandbox : SandboxPolicy := ⟨[], [], [], ["work"], [], ["socket"], ["operator"], ["api"], ["web"], []⟩

private def tableHandler (values : List String) (j : Json) : Except String Json := do
  Codec.object [] j
  return toJson values
private def expectedRead : List String := ["workflows", "workflow", "workflowExecution", "workflowDefinitionHistory", "workflowDefinition", "workflowDefinitionDiff", "routines", "routine", "taskHandover", "tasksAwaitingHandover", "consoleInstances", "consoleInstance", "opsOverview", "configuration", "modelCatalog", "providers", "provider", "plugins", "plugin"]
private def expectedAdmin : List String := ["saveProviderInstance", "removeProviderInstance", "updateAssistantConfiguration", "updateAppearanceConfiguration", "updateHTTPServerConfiguration", "createProfileConfiguration", "removeProfileConfiguration", "switchProfileConfiguration", "addWorkflowDirectoryConfiguration", "updateWorkflowStorageConfiguration", "updateWorkflowInstanceConfiguration", "registerEventSourceConfiguration", "enablePlugin", "disablePlugin"]
private def expectedOperate : List String := ["registerMutableWorkflow", "updateMutableWorkflow", "deleteMutableWorkflow", "activateWorkflow", "deactivateWorkflow", "consolidateWorkflows", "executeWorkflow", "rerunSession", "resumeSession", "stopSession", "continueSession", "updateWorkflowDefinition", "updateWorkflowDefinitionPrompt", "restoreWorkflowDefinition", "undoWorkflowDefinition", "redoWorkflowDefinition", "importWorkflowDefinition", "exportWorkflowDefinition", "createRoutine", "completeRoutine", "setRoutineStatus", "setRoutineOverlapPolicy", "deleteRoutine", "requestTaskHandover", "answerTask", "takeoverTask", "heartbeatAttempt", "reportAttempt", "refreshProviders", "runPluginAction"]

def entries : List OracleEntry := [
  -- The fixed read table has 19 ordered names; no input varies for a constant.
  ⟨"Services.ServerAuthSandbox", "readQueries", ``readQueries, tableHandler readQueries,
    [(obj [], toJson expectedRead), (obj [], toJson expectedRead)]⟩,
  -- The fixed admin table has 14 ordered names; no input varies for a constant.
  ⟨"Services.ServerAuthSandbox", "adminMutations", ``adminMutations, tableHandler adminMutations,
    [(obj [], toJson expectedAdmin), (obj [], toJson expectedAdmin)]⟩,
  -- The fixed operate table has 30 ordered names; no input varies for a constant.
  ⟨"Services.ServerAuthSandbox", "operateMutations", ``operateMutations, tableHandler operateMutations,
    [(obj [], toJson expectedOperate), (obj [], toJson expectedOperate)]⟩,
  -- A safe GET with a valid host passes; a parent path component fails.
  ⟨"Services.ServerAuthSandbox", "checkRequestGate", ``checkRequestGate, gateHandler,
    [(obj [("g", gateCodec.encode goodGate)], toJson true), (obj [("g", gateCodec.encode {goodGate with decodedComponents := [".."]})], toJson false)]⟩,
  -- An installed plugin token identifies a plugin; an unknown plugin never falls through to clients.
  ⟨"Services.ServerAuthSandbox", "dispatchBearer", ``dispatchBearer, bearerHandler,
    [(obj [("plugins", toJson (["x"] : List String)), ("clients", toJson ([] : List String)), ("a", bearerCodec.encode (.pluginToken "x"))], variant "plugin"),
     (obj [("plugins", toJson ([] : List String)), ("clients", toJson (["x"] : List String)), ("a", bearerCodec.encode (.pluginToken "x"))], variant "denied401")]⟩,
  -- Distinct nonempty owner and working paths pass; a loader variable is forbidden.
  ⟨"Services.ServerAuthSandbox", "validateSandboxPolicy", ``validateSandboxPolicy, sandboxPolicyHandler,
    [(obj [("p", sandboxPolicyCodec.encode goodSandbox)], toJson true),
     (obj [("p", sandboxPolicyCodec.encode {goodSandbox with environment := ["LD_PRELOAD"]})], toJson false)]⟩,
  -- All CLI checks pass; writable files fail the custody check.
  ⟨"Services.ServerAuthSandbox", "appleCliVerified", ``appleCliVerified, cliHandler,
    [(obj [("cli", cliCodec.encode goodCli)], toJson true), (obj [("cli", cliCodec.encode {goodCli with fileWritableByOthers := true})], toJson false)]⟩,
  -- Matching identity with verified CLI and custody permits macOS launch; a mismatch denies it.
  ⟨"Services.ServerAuthSandbox", "appleLaunchAllowed", ``appleLaunchAllowed, launchHandler,
    [(obj [("os", variant "macos"), ("adm", admissionCodec.encode goodAdmission), ("current", s "7")], toJson true),
     (obj [("os", variant "macos"), ("adm", admissionCodec.encode goodAdmission), ("current", s "8")], toJson false)]⟩,
  -- Docker launches on Linux; an Apple container on Linux fails with 125.
  ⟨"Services.ServerAuthSandbox", "dispatchContainer", ``dispatchContainer, dispatchHandler,
    [(obj [("rt", variant "docker"), ("os", variant "linux"), ("adm", .null), ("current", s "0")], outcomeCodec.encode (.launched .docker)),
     (obj [("rt", variant "appleContainer"), ("os", variant "linux"), ("adm", .null), ("current", s "0")], outcomeCodec.encode (.guardFailure 125))]⟩,
  -- A report at both limits is admitted; a decoded report one byte over is rejected.
  ⟨"Services.ServerAuthSandbox", "checkEnvelopeLimit", ``checkEnvelopeLimit, envelopeHandler,
    [(obj [("sel", selectedCodec.encode ⟨.mutation, ["reportAttempt"], false⟩), ("rawBodyBytes", s "5242880"), ("decodedReportBytes", s "4194304")], toJson true),
     (obj [("sel", selectedCodec.encode ⟨.mutation, ["reportAttempt"], false⟩), ("rawBodyBytes", s "0"), ("decodedReportBytes", s "4194305")], toJson false)]⟩,
  -- An unrestricted policy permits x; a deny list containing x blocks it.
  ⟨"Services.ServerAuthSandbox", "policyAllowsPluginBinary", ``policyAllowsPluginBinary, policyHandler,
    [(obj [("pol", pluginPolicyCodec.encode allowPolicy), ("exe", s "x"), ("tier", variant "read")], toJson true),
     (obj [("pol", pluginPolicyCodec.encode denyPolicy), ("exe", s "x"), ("tier", variant "read")], toJson false)]⟩,
  -- Both policies must permit the binary, so a node deny overrides the environment allowance.
  ⟨"Services.ServerAuthSandbox", "mergeSandboxPluginPolicy", ``mergeSandboxPluginPolicy, mergeHandler,
    [(obj [("envPol", pluginPolicyCodec.encode allowPolicy), ("nodePol", pluginPolicyCodec.encode allowPolicy), ("exe", s "x"), ("tier", variant "read")], toJson true),
     (obj [("envPol", pluginPolicyCodec.encode allowPolicy), ("nodePol", pluginPolicyCodec.encode denyPolicy), ("exe", s "x"), ("tier", variant "read")], toJson false)]⟩,
  -- No-exec and disabled auto-install satisfy enforcement; enabling auto-install fails it.
  ⟨"Services.ServerAuthSandbox", "sandboxEnforcementValid", ``sandboxEnforcementValid, enforcementHandler,
    [(obj [("e", enforcementCodec.encode enforcement)], toJson true),
     (obj [("e", enforcementCodec.encode {enforcement with autoInstallEnabled := true})], toJson false)]⟩,
  -- An allowed binary runs from a normal path but not from a writable no-exec directory.
  ⟨"Services.ServerAuthSandbox", "sandboxCanExecPluginBinary", ``sandboxCanExecPluginBinary, canExecHandler,
    [(obj [("e", enforcementCodec.encode enforcement), ("exe", s "x"), ("tier", variant "read"), ("fromWritableDir", toJson false)], toJson true),
     (obj [("e", enforcementCodec.encode enforcement), ("exe", s "x"), ("tier", variant "read"), ("fromWritableDir", toJson true)], toJson false)]⟩,
  -- A fresh ceremony is inserted; a duplicate is refused.
  ⟨"Services.ServerAuthSandbox", "beginCeremony", ``beginCeremony, stateIdHandler beginCeremony "id",
    [(obj [("s", stateCodec.encode emptyState), ("id", s "x")], stateCodec.encode {emptyState with ceremonies := ["x"]}),
     (obj [("s", stateCodec.encode {emptyState with ceremonies := ["x"]}), ("id", s "x")], .null)]⟩,
  -- An existing ceremony is consumed; an absent one fails.
  ⟨"Services.ServerAuthSandbox", "finishCeremony", ``finishCeremony, stateIdHandler finishCeremony "id",
    [(obj [("s", stateCodec.encode {emptyState with ceremonies := ["x"]}), ("id", s "x")], stateCodec.encode emptyState),
     (obj [("s", stateCodec.encode emptyState), ("id", s "x")], .null)]⟩,
  -- A device code is prepended below capacity; 256 existing codes reject another.
  ⟨"Services.ServerAuthSandbox", "beginDevice", ``beginDevice, stateIdHandler beginDevice "id",
    [(obj [("s", stateCodec.encode emptyState), ("id", s "x")], stateCodec.encode {emptyState with deviceCodes := ["x"]}),
     (obj [("s", stateCodec.encode {emptyState with deviceCodes := List.replicate 256 "x"}), ("id", s "x")], .null)]⟩,
  -- Revocation prepends the supplied user even if it was already revoked.
  ⟨"Services.ServerAuthSandbox", "revokeUser", ``revokeUser, revokeHandler revokeUser "user",
    [(obj [("s", stateCodec.encode emptyState), ("user", s "u")], stateCodec.encode {emptyState with revokedUsers := ["u"]}),
     (obj [("s", stateCodec.encode {emptyState with revokedUsers := ["u"]}), ("user", s "u")], stateCodec.encode {emptyState with revokedUsers := ["u", "u"]})]⟩,
  -- Credential revocation also prepends without deduplication.
  ⟨"Services.ServerAuthSandbox", "revokeCredential", ``revokeCredential, revokeHandler revokeCredential "cred",
    [(obj [("s", stateCodec.encode emptyState), ("cred", s "c")], stateCodec.encode {emptyState with revokedCreds := ["c"]}),
     (obj [("s", stateCodec.encode {emptyState with revokedCreds := ["c"]}), ("cred", s "c")], stateCodec.encode {emptyState with revokedCreds := ["c", "c"]})]⟩,
  -- A new session is inserted; at the capacity boundary insertion fails.
  ⟨"Services.ServerAuthSandbox", "beginSession", ``beginSession, beginSessionHandler,
    [(obj [("s", stateCodec.encode emptyState), ("session", sessionCodec.encode sampleSession)], stateCodec.encode {emptyState with sessions := [sampleSession]}),
     (obj [("s", stateCodec.encode {emptyState with sessions := List.replicate 1024 sampleSession}), ("session", sessionCodec.encode sampleSession)], .null)]⟩,
  -- A present, unrevoked session is valid; revoking its user invalidates it.
  ⟨"Services.ServerAuthSandbox", "isSessionValid", ``isSessionValid, validSessionHandler,
    [(obj [("s", stateCodec.encode {emptyState with sessions := [sampleSession]}), ("session", sessionCodec.encode sampleSession)], toJson true),
     (obj [("s", stateCodec.encode {emptyState with sessions := [sampleSession], revokedUsers := ["user"]}), ("session", sessionCodec.encode sampleSession)], toJson false)]⟩,
  -- Read has rank zero and admin rank two.
  ⟨"Services.ServerAuthSandbox", "tierRank", ``tierRank, tierHandler,
    [(obj [("tier", variant "read")], s "0"), (obj [("tier", variant "admin")], s "2")]⟩,
  -- Denied networking selects none; egress selects default.
  ⟨"Services.ServerAuthSandbox", "appleNetworkFlag", ``appleNetworkFlag, networkHandler,
    [(obj [("a", variant "denied")], s "none"), (obj [("a", variant "egress")], s "default")]⟩,
  -- Verified deletion removes the container; otherwise it is retained.
  ⟨"Services.ServerAuthSandbox", "settleApple", ``settleApple, settlementHandler,
    [(obj [("deleteVerified", toJson true)], variant "removed"), (obj [("deleteVerified", toJson false)], variant "retained")]⟩,
  -- Automatic Linux selection is bubblewrap; unavailable backends yield none.
  ⟨"Services.ServerAuthSandbox", "selectBackend", ``selectBackend, backendHandler,
    [(obj [("backend", variant "auto"), ("os", variant "linux"), ("available", toJson true)], variant "bubblewrap"),
     (obj [("backend", variant "auto"), ("os", variant "linux"), ("available", toJson false)], .null)]⟩,
  -- Docker is admitted on Linux; Apple containers are denied there.
  ⟨"Services.ServerAuthSandbox", "containerRuntimeAdmitted", ``containerRuntimeAdmitted, runtimeHandler,
    [(obj [("rt", variant "docker"), ("os", variant "linux"), ("appleAdmitted", toJson false)], toJson true),
     (obj [("rt", variant "appleContainer"), ("os", variant "linux"), ("appleAdmitted", toJson true)], toJson false)]⟩,
  -- The mountless route admits Docker on macOS, refuses host mounts and plugin IPC.
  ⟨"Services.ServerAuthSandbox", "mountlessAdmitted", ``mountlessAdmitted, mountlessHandler,
    [(obj [("rt", variant "docker"), ("os", variant "macos"), ("hostBinds", s "0"), ("pluginIpc", toJson false)], toJson true),
     (obj [("rt", variant "docker"), ("os", variant "macos"), ("hostBinds", s "1"), ("pluginIpc", toJson false)], toJson false),
     (obj [("rt", variant "podman"), ("os", variant "macos"), ("hostBinds", s "0"), ("pluginIpc", toJson false)], toJson false),
     (obj [("rt", variant "podman"), ("os", variant "linux"), ("hostBinds", s "0"), ("pluginIpc", toJson true)], toJson false)]⟩,
  -- Plugin IPC allows a Unix stream socket, while io_uring setup is denied.
  ⟨"Services.ServerAuthSandbox", "seccompAllowSyscall", ``seccompAllowSyscall, seccompHandler,
    [(obj [("profile", variant "pluginIpc"), ("number", s "41"), ("domain", s "1"), ("socketType", s "1")], toJson true),
     (obj [("profile", variant "pluginIpc"), ("number", s "425"), ("domain", s "1"), ("socketType", s "1")], toJson false)]⟩,
  -- No mounts can overlap; a mount equal to a plugin root is denied.
  ⟨"Services.ServerAuthSandbox", "appleMountsAdmitted", ``appleMountsAdmitted, mountsHandler,
    [(obj [("mounts", toJson ([] : List (List String))), ("pluginRoots", toJson ([["p"]] : List (List String)))], toJson true),
     (obj [("mounts", toJson ([["p"]] : List (List String))), ("pluginRoots", toJson ([["p"]] : List (List String)))], toJson false)]⟩,
  -- An empty document is allowed; a query with an unknown field is denied.
  ⟨"Services.ServerAuthSandbox", "authorizeDocument", ``authorizeDocument, documentHandler,
    [(obj [("granted", variant "read"), ("ops", toJson ([] : List Json))], toJson true),
     (obj [("granted", variant "admin"), ("ops", toJson [toJson [variant "query", toJson (["missing"] : List String)]])], toJson false),
     (obj [("granted", variant "read"), ("ops", toJson [toJson [variant "mutation", toJson (["enablePlugin"] : List String)]])], toJson false)]⟩,
  -- Read has rank zero and admin has rank two.
  ⟨"Services.ServerAuthSandbox", "scopeRank", ``scopeRank, rankHandler,
    [(obj [("scope", variant "read")], s "0"), (obj [("scope", variant "admin")], s "2")]⟩,
  -- An admin grant covers read; read does not cover admin.
  ⟨"Services.ServerAuthSandbox", "scopeAllows", ``scopeAllows, allowsHandler,
    [(obj [("granted", variant "admin"), ("required", variant "read")], toJson true),
     (obj [("granted", variant "read"), ("required", variant "admin")], toJson false)]⟩,
  -- The workflows query is readable; an unknown query has no scope.
  ⟨"Services.ServerAuthSandbox", "requiredScope", ``requiredScope, requiredHandler,
    [(obj [("root", variant "query"), ("field", s "workflows")], variant "read"),
     (obj [("root", variant "query"), ("field", s "missing")], .null)]⟩,
  -- Read permits workflows, while an unknown field is denied even to admin.
  ⟨"Services.ServerAuthSandbox", "authorizeField", ``authorizeField, authorizeHandler,
    [(obj [("granted", variant "read"), ("root", variant "query"), ("field", s "workflows")], toJson true),
     (obj [("granted", variant "admin"), ("root", variant "query"), ("field", s "missing")], toJson false)]⟩,
  -- A normal component is safe; the parent component is rejected.
  ⟨"Services.ServerAuthSandbox", "safeComponent", ``safeComponent, unary "s" safeComponent,
    [(obj [("s", s "file")], toJson true), (obj [("s", s "..")], toJson false)]⟩,
  -- Dynamic loader variables are blocked; ordinary keys are allowed.
  ⟨"Services.ServerAuthSandbox", "safeEnvironment", ``safeEnvironment, unary "key" safeEnvironment,
    [(obj [("key", s "PATH")], toJson true), (obj [("key", s "LD_PRELOAD")], toJson false)]⟩,
  -- A prefix overlaps its descendant; distinct first components do not.
  ⟨"Services.ServerAuthSandbox", "overlaps", ``overlaps, overlapHandler,
    [(obj [("a", toJson (["a"] : List String)), ("b", toJson (["a", "b"] : List String))], toJson true),
     (obj [("a", toJson (["a"] : List String)), ("b", toJson (["b"] : List String))], toJson false)]⟩]
end Oracle.Groups.ServicesAdmission.ServerAuthSandbox
