import Std

namespace NokoSpec.Services.ServerAuthSandbox

inductive ApiScope where
  | read | operate | admin
  deriving DecidableEq, Repr

def scopeRank : ApiScope → Nat
  | .read => 0 | .operate => 1 | .admin => 2

def scopeAllows (granted required : ApiScope) : Bool := scopeRank required ≤ scopeRank granted

inductive RootKind where
  | query | mutation
  deriving DecidableEq, Repr

def readQueries : List String := [
  "workflows", "workflow", "workflowExecution", "workflowDefinitionHistory",
  "workflowDefinition", "workflowDefinitionDiff", "routines", "routine", "taskHandover",
  "tasksAwaitingHandover", "consoleInstances", "consoleInstance", "opsOverview", "configuration",
  "modelCatalog", "providers", "provider", "plugins", "plugin"]

def adminMutations : List String := [
  "saveProviderInstance", "removeProviderInstance",
  "updateAssistantConfiguration", "updateAppearanceConfiguration", "updateHTTPServerConfiguration",
  "createProfileConfiguration", "removeProfileConfiguration", "switchProfileConfiguration",
  "addWorkflowDirectoryConfiguration", "updateWorkflowStorageConfiguration",
  "updateWorkflowInstanceConfiguration", "registerEventSourceConfiguration", "enablePlugin", "disablePlugin"]

def operateMutations : List String := [
  "registerMutableWorkflow", "updateMutableWorkflow", "deleteMutableWorkflow", "activateWorkflow",
  "deactivateWorkflow", "consolidateWorkflows", "executeWorkflow", "rerunSession", "resumeSession",
  "stopSession", "continueSession", "updateWorkflowDefinition", "updateWorkflowDefinitionPrompt",
  "restoreWorkflowDefinition", "undoWorkflowDefinition", "redoWorkflowDefinition", "importWorkflowDefinition",
  "exportWorkflowDefinition", "createRoutine", "completeRoutine", "setRoutineStatus", "setRoutineOverlapPolicy",
  "deleteRoutine", "requestTaskHandover", "answerTask", "takeoverTask", "heartbeatAttempt", "reportAttempt",
  "refreshProviders", "runPluginAction"]

def requiredScope (root : RootKind) (field : String) : Option ApiScope :=
  if field ∈ ["__schema", "__type", "__typename"] then some .read
  else match root with
    | .query => if field ∈ readQueries then some .read else none
    | .mutation => if field ∈ adminMutations then some .admin
                   else if field ∈ operateMutations then some .operate else none

def authorizeField (granted : ApiScope) (root : RootKind) (field : String) : Bool :=
  match requiredScope root field with
  | none => false
  | some required => scopeAllows granted required

def authorizeDocument (granted : ApiScope) (ops : List (RootKind × List String)) : Bool :=
  ops.all fun op => op.2.all (authorizeField granted op.1)

theorem scope_reflexive (s : ApiScope) : scopeAllows s s = true := by cases s <;> decide

theorem scope_transitive (a b c : ApiScope) (h₁ : scopeAllows a b = true)
    (h₂ : scopeAllows b c = true) : scopeAllows a c = true := by
  cases a <;> cases b <;> cases c <;> simp_all [scopeAllows, scopeRank]

theorem scope_antisymmetric (a b : ApiScope) (h₁ : scopeAllows a b = true)
    (h₂ : scopeAllows b a = true) : a = b := by
  cases a <;> cases b <;> simp_all [scopeAllows, scopeRank]

theorem unknown_field_denied (s : ApiScope) (r : RootKind) (f : String)
    (h : requiredScope r f = none) : authorizeField s r f = false := by simp [authorizeField, h]

-- D25 retired roots have no scope, even for an administrative caller.
theorem retired_roots_denied (scope : ApiScope) :
    (["bots", "bot", "botActivity", "botMemory", "botMemoryHistory", "botMemoryDiff",
      "botJobHistory", "botSuggestions", "askConversations", "askConversation", "askActivity",
      "pairingGrants", "remotes"].all (fun f => authorizeField scope .query f == false)) = true ∧
    (["removeBot", "mintPairingCode", "revokePairingGrant", "addRemote", "removeRemote", "useRemote",
      "createBot", "updateBot", "setBotPaused", "setBotListState", "answerBotRequest", "updateBotMemory",
      "undoBotMemoryChange", "captureBotFeedback", "runBotJob", "decideBotSuggestion", "startAsk",
      "sendAskMessage", "cancelAsk", "confirmAskAction", "dismissAskAction", "removeAskConversation"].all
      (fun f => authorizeField scope .mutation f == false)) = true := by
  cases scope <;> decide

theorem restricted_queries : authorizeField .read .query "pairingGrants" = false ∧
    authorizeField .read .query "remotes" = false := by decide

structure SelectedOp where
  selectedRoot : RootKind
  selectedFields : List String
  hasUnselectedReportAttempt : Bool
  deriving Repr

def checkEnvelopeLimit (sel : SelectedOp) (rawBodyBytes : Nat) (decodedReportBytes : Option Nat) : Bool :=
  if sel.selectedRoot == .mutation && sel.selectedFields == ["reportAttempt"] then
    rawBodyBytes ≤ 5242880 && decodedReportBytes.all (· ≤ 4194304)
  else rawBodyBytes ≤ 2097152

theorem envelope_other_strict (sel : SelectedOp) (raw : Nat) (decoded : Option Nat)
    (h : ¬ (sel.selectedRoot = .mutation ∧ sel.selectedFields = ["reportAttempt"]))
    (large : raw > 2097152) : checkEnvelopeLimit sel raw decoded = false := by
  simp [checkEnvelopeLimit, h, Nat.not_le.mpr large]

theorem envelope_report_valid (u : Bool) (raw decoded : Nat) (hr : raw ≤ 5242880)
    (hd : decoded ≤ 4194304) :
    checkEnvelopeLimit ⟨.mutation, ["reportAttempt"], u⟩ raw (some decoded) = true := by
  simp [checkEnvelopeLimit, hr, hd]

inductive BearerToken where
  | pluginToken (id : String) | clientKey (id : String) | none
  deriving DecidableEq, Repr
inductive Principal where
  | plugin | client | anonymous | denied401
  deriving DecidableEq, Repr

def dispatchBearer (plugins clients : List String) : BearerToken → Principal
  | .pluginToken id => if id ∈ plugins then .plugin else .denied401
  | .clientKey id => if id ∈ clients then .client else .denied401
  | .none => .anonymous

theorem bearer_dispatch_no_plugin_fallthrough (plugins clients : List String) (id : String)
    (h : id ∉ plugins) : dispatchBearer plugins clients (.pluginToken id) = .denied401 := by
  simp [dispatchBearer, h]

structure Session where
  id : String
  user : String
  credential : String
  deriving DecidableEq, Repr
structure PasskeyState where
  ceremonies : List String
  deviceCodes : List String
  sessions : List Session
  revokedUsers : List String
  revokedCreds : List String
  deriving Repr

def beginCeremony (s : PasskeyState) (id : String) : Option PasskeyState :=
  if s.ceremonies.length < 256 ∧ id ∉ s.ceremonies then some {s with ceremonies := id :: s.ceremonies} else none

def finishCeremony (s : PasskeyState) (id : String) : Option PasskeyState :=
  if id ∈ s.ceremonies then some {s with ceremonies := s.ceremonies.filter (· != id)} else none

def beginDevice (s : PasskeyState) (id : String) : Option PasskeyState :=
  if s.deviceCodes.length < 256 then some {s with deviceCodes := id :: s.deviceCodes} else none

def revokeUser (s : PasskeyState) (user : String) : PasskeyState :=
  {s with revokedUsers := user :: s.revokedUsers}
def revokeCredential (s : PasskeyState) (cred : String) : PasskeyState :=
  {s with revokedCreds := cred :: s.revokedCreds}
def isSessionValid (s : PasskeyState) (session : Session) : Bool :=
  session ∈ s.sessions && session.user ∉ s.revokedUsers && session.credential ∉ s.revokedCreds

theorem revoke_user_invalid (s : PasskeyState) (session : Session) :
    isSessionValid (revokeUser s session.user) session = false := by
  simp [isSessionValid, revokeUser]
theorem revoke_credential_invalid (s : PasskeyState) (session : Session) :
    isSessionValid (revokeCredential s session.credential) session = false := by
  simp [isSessionValid, revokeCredential]

theorem device_isolated (s s' : PasskeyState) (id : String)
    (h : beginDevice s id = some s') : s'.ceremonies = s.ceremonies := by
  unfold beginDevice at h
  split at h
  · cases h; rfl
  · simp_all

inductive HttpMethod where | get | head | other deriving DecidableEq
structure RequestGate where
  method : HttpMethod
  browser : Bool
  hostValid : Bool
  originValid : Bool
  csrfValid : Bool
  jsonContentType : Bool
  decodedComponents : List String

def safeComponent (s : String) : Bool :=
  s != "." && s != ".." && !(s.toList.contains '\x00') && !(s.toList.contains '\\')
def checkRequestGate (g : RequestGate) : Bool :=
  g.hostValid && g.decodedComponents.all safeComponent &&
    (if g.browser && g.method == .other then g.originValid && g.csrfValid && g.jsonContentType else true)

theorem gate_requires_host (g : RequestGate) (h : g.hostValid = false) : checkRequestGate g = false := by
  simp [checkRequestGate, h]

inductive SandboxBackend where | auto | seatbelt | bubblewrap | container deriving DecidableEq, Repr
inductive HostOs where | macos | linux | other deriving DecidableEq, Repr
inductive ContainerRuntime where | docker | podman | appleContainer deriving DecidableEq, Repr

def containerRuntimeAdmitted (rt : ContainerRuntime) (os : HostOs) (appleAdmitted : Bool) : Bool :=
  match rt, os with
  | .appleContainer, .macos => appleAdmitted
  | .appleContainer, _ => false
  | .docker, .linux | .podman, .linux => true
  | _, _ => false

/-- The mountless route (D-P11-CONTAINER-FIELDS-ACCEPT, D-P11-LINUX-MOUNTLESS): Docker on
macOS Docker Desktop, and Docker or Podman on Linux without a host mount broker. It shares
no host path with the container (zero host bind mounts) and refuses a plugin IPC socket.
Apple Container is never on this route, and Podman is not admitted on macOS. -/
def mountlessAdmitted (rt : ContainerRuntime) (os : HostOs) (hostBinds : Nat)
    (pluginIpc : Bool) : Bool :=
  (match rt, os with
   | .docker, .macos => true
   | .docker, .linux => true
   | .podman, .linux => true
   | _, _ => false) && hostBinds == 0 && !pluginIpc

theorem mountless_requires_zero_host_binds (rt : ContainerRuntime) (os : HostOs) (n : Nat)
    (p : Bool) (h : mountlessAdmitted rt os n p = true) : n = 0 := by
  unfold mountlessAdmitted at h
  cases rt <;> cases os <;> simp_all

theorem mountless_rejects_plugin_ipc (rt : ContainerRuntime) (os : HostOs) (n : Nat) :
    mountlessAdmitted rt os n true = false := by
  simp [mountlessAdmitted]

theorem mountless_never_apple (os : HostOs) (n : Nat) (p : Bool) :
    mountlessAdmitted .appleContainer os n p = false := by
  simp [mountlessAdmitted]

theorem mountless_podman_not_on_macos (n : Nat) (p : Bool) :
    mountlessAdmitted .podman .macos n p = false := by
  simp [mountlessAdmitted]

theorem mountless_docker_macos_admitted :
    mountlessAdmitted .docker .macos 0 false = true := by decide

theorem mountless_unbrokered_linux_admitted (rt : ContainerRuntime) (h : rt ≠ .appleContainer) :
    mountlessAdmitted rt .linux 0 false = true := by
  cases rt <;> simp_all [mountlessAdmitted]

structure AppleCliFacts where
  absolute : Bool
  machO : Bool
  ownerTrusted : Bool
  fileWritableByOthers : Bool
  ancestorWritableByOthers : Bool
  versionAllowed : Bool

def appleCliVerified (cli : AppleCliFacts) : Bool :=
  cli.absolute && cli.machO && cli.ownerTrusted && !cli.fileWritableByOthers &&
    !cli.ancestorWritableByOthers && cli.versionAllowed

structure AppleAdmission where
  cli : AppleCliFacts
  identity : Nat
  custodyHeld : Bool

def appleLaunchAllowed (os : HostOs) (adm : Option AppleAdmission) (current : Nat) : Bool :=
  match adm with
  | none => false
  | some a => os == .macos && appleCliVerified a.cli && a.custodyHeld && a.identity == current

inductive DispatchOutcome where
  | launched (rt : ContainerRuntime)
  | guardFailure (code : Nat)
  deriving DecidableEq, Repr

def dispatchContainer (rt : ContainerRuntime) (os : HostOs) (adm : Option AppleAdmission)
    (current : Nat) : DispatchOutcome :=
  if containerRuntimeAdmitted rt os (appleLaunchAllowed os adm current) then .launched rt
  else .guardFailure 125

inductive AppleNetwork where | denied | egress deriving DecidableEq, Repr

def appleNetworkFlag : AppleNetwork → String
  | .denied => "none"
  | .egress => "default"

inductive AppleSettlement where | removed | retained deriving DecidableEq, Repr

def settleApple (deleteVerified : Bool) : AppleSettlement :=
  if deleteVerified then .removed else .retained

theorem apple_launch_none_denied (os : HostOs) (current : Nat) :
    appleLaunchAllowed os none current = false := by rfl

theorem apple_launch_requires_identity_binding (os : HostOs) (a : AppleAdmission) (current : Nat)
    (h : appleLaunchAllowed os (some a) current = true) : a.identity = current := by
  simp [appleLaunchAllowed] at h
  exact h.2

theorem apple_launch_requires_verified_cli (os : HostOs) (a : AppleAdmission) (current : Nat)
    (h : appleLaunchAllowed os (some a) current = true) : appleCliVerified a.cli = true := by
  simp [appleLaunchAllowed] at h
  exact h.1.1.2

theorem apple_launch_requires_custody (os : HostOs) (a : AppleAdmission) (current : Nat)
    (h : appleLaunchAllowed os (some a) current = true) : a.custodyHeld = true := by
  simp [appleLaunchAllowed] at h
  exact h.1.2

theorem apple_dispatch_no_fallback (os : HostOs) (adm : Option AppleAdmission) (c : Nat)
    (r : ContainerRuntime) (h : dispatchContainer .appleContainer os adm c = .launched r) :
    r = .appleContainer := by
  unfold dispatchContainer at h
  split at h <;> simp_all

theorem apple_unadmitted_exit_125 (os : HostOs) (adm : Option AppleAdmission) (c : Nat)
    (h : appleLaunchAllowed os adm c = false) :
    dispatchContainer .appleContainer os adm c = .guardFailure 125 := by
  cases os <;> simp [dispatchContainer, containerRuntimeAdmitted, h]

theorem apple_never_launched_on_linux (adm : Option AppleAdmission) (c : Nat) :
    dispatchContainer .appleContainer .linux adm c = .guardFailure 125 := by rfl

theorem apple_denied_network_none : appleNetworkFlag .denied = "none" := by rfl

theorem apple_settle_never_drops (b : Bool) (h : settleApple b = .removed) : b = true := by
  cases b <;> simp_all [settleApple]

theorem apple_requires_admission (os : HostOs) (admitted : Bool)
    (h : containerRuntimeAdmitted .appleContainer os admitted = true) : admitted = true := by
  cases os <;> simp_all [containerRuntimeAdmitted]

theorem apple_never_admitted_on_linux (admitted : Bool) :
    containerRuntimeAdmitted .appleContainer .linux admitted = false := by
  rfl

def selectBackend (backend : SandboxBackend) (os : HostOs) (available : Bool) : Option SandboxBackend :=
  if !available then none else match backend, os with
  | .auto, .macos => some .seatbelt | .auto, .linux => some .bubblewrap
  | .auto, .other => none | .seatbelt, .macos => some .seatbelt
  | .bubblewrap, .linux => some .bubblewrap | .container, _ => some .container
  | _, _ => none

inductive SandboxIpcProfile where | generalCommand | pluginIpc | browser deriving DecidableEq
structure SandboxPolicy where
  readPaths : List (List String)
  writePaths : List (List String)
  credentialPaths : List (List String)
  workingDir : List String
  reservedPaths : List (List String)
  controlSocket : List String
  operatorPath : List String
  apiAuthPath : List String
  webAuthPath : List String
  environment : List String

def overlaps (a b : List String) : Bool := a.isPrefixOf b || b.isPrefixOf a
def appleMountsAdmitted (mounts pluginRoots : List (List String)) : Bool :=
  mounts.all (fun m => pluginRoots.all (fun r => !overlaps m r))

theorem apple_mounts_exclude_plugin_roots (mounts roots : List (List String))
    (ok : appleMountsAdmitted mounts roots = true) (m r : List String)
    (hm : m ∈ mounts) (hr : r ∈ roots) : overlaps m r = false := by
  simp only [appleMountsAdmitted, List.all_eq_true] at ok
  simpa using ok m hm r hr

def safeEnvironment (key : String) : Bool := !(key.startsWith "LD_") && !(key.startsWith "DYLD_")
def validateSandboxPolicy (p : SandboxPolicy) : Bool :=
  let paths := p.workingDir :: p.readPaths ++ p.writePaths ++ p.credentialPaths
  let owners := [p.controlSocket, p.operatorPath, p.apiAuthPath, p.webAuthPath]
  owners.all (fun path => !path.isEmpty) &&
  paths.all (fun path => !path.isEmpty) &&
  p.credentialPaths.all (fun c => p.writePaths.all (fun w => !overlaps c w)) &&
  paths.all (fun path => (owners ++ p.reservedPaths).all (fun r => !overlaps path r)) &&
  p.environment.all safeEnvironment

def seccompAllowSyscall (profile : SandboxIpcProfile) (number domain socketType : Nat) : Bool :=
  if number == 425 || number == 426 || number == 427 then false
  else if number == 41 then
    if domain == 1 then profile == .pluginIpc && socketType == 1
    else domain == 2 || domain == 10
  else if number == 53 then
    domain == 1 && (socketType == 1 || (profile == .browser && socketType == 5))
  else true

theorem seccomp_io_uring (p : SandboxIpcProfile) (d t : Nat) :
    seccompAllowSyscall p 425 d t = false ∧ seccompAllowSyscall p 426 d t = false ∧
    seccompAllowSyscall p 427 d t = false := by simp [seccompAllowSyscall]
theorem seccomp_unix_profiles :
    seccompAllowSyscall .generalCommand 41 1 1 = false ∧
    seccompAllowSyscall .pluginIpc 41 1 1 = true := by decide
theorem seccomp_browser_local_ipc :
    seccompAllowSyscall .browser 53 1 5 = true ∧
    seccompAllowSyscall .browser 53 1 1 = true ∧
    seccompAllowSyscall .browser 53 2 5 = false ∧
    seccompAllowSyscall .browser 53 1 2 = false ∧
    seccompAllowSyscall .browser 41 1 5 = false ∧
    seccompAllowSyscall .generalCommand 53 1 5 = false ∧
    seccompAllowSyscall .pluginIpc 53 1 5 = false := by decide

def beginSession (s : PasskeyState) (session : Session) : Option PasskeyState :=
  if s.sessions.length < 1024 then some {s with sessions := session :: s.sessions} else none

theorem ceremony_consumed (s s' : PasskeyState) (id : String)
    (h : finishCeremony s id = some s') : id ∉ s'.ceremonies := by
  unfold finishCeremony at h
  split at h
  · cases h
    simp
  · simp_all

theorem ceremony_single_use (s s' : PasskeyState) (id : String)
    (h : finishCeremony s id = some s') : finishCeremony s' id = none := by
  simp [finishCeremony, ceremony_consumed s s' id h]

theorem begin_session_bounded (s s' : PasskeyState) (session : Session)
    (h : beginSession s session = some s') : s'.sessions.length ≤ 1024 := by
  unfold beginSession at h
  split at h
  · rename_i bound
    cases h
    simp only [List.length_cons]
    omega
  · simp_all

theorem begin_device_bounded (s s' : PasskeyState) (id : String)
    (h : beginDevice s id = some s') : s'.deviceCodes.length ≤ 256 := by
  unfold beginDevice at h
  split at h
  · rename_i bound
    cases h
    simp only [List.length_cons]
    omega
  · simp_all

theorem begin_ceremony_bounded (s s' : PasskeyState) (id : String)
    (h : beginCeremony s id = some s') : s'.ceremonies.length ≤ 256 := by
  unfold beginCeremony at h
  split at h
  · rename_i bound
    cases h
    simp only [List.length_cons]
    omega
  · simp_all

theorem gate_browser_requirements (g : RequestGate)
    (browser : g.browser = true) (method : g.method = .other)
    (ok : checkRequestGate g = true) :
    g.hostValid = true ∧ g.originValid = true ∧ g.csrfValid = true ∧
    g.jsonContentType = true := by
  simp [checkRequestGate, browser, method] at ok
  exact ⟨ok.1.1, ok.2.1.1, ok.2.1.2, ok.2.2⟩

theorem selectBackend_no_auto (b : SandboxBackend) (os : HostOs) (available : Bool)
    (selected : SandboxBackend) (h : selectBackend b os available = some selected) :
    selected ≠ .auto := by
  cases b <;> cases os <;> cases available <;> cases selected <;> simp_all [selectBackend]

theorem authorizeField_monotone (high low : ApiScope) (root : RootKind) (field : String)
    (ordering : scopeAllows high low = true) (allowed : authorizeField low root field = true) :
    authorizeField high root field = true := by
  unfold authorizeField at *
  cases h : requiredScope root field with
  | none => simp [h] at allowed
  | some required =>
    simp only [h] at allowed ⊢
    exact scope_transitive high low required ordering allowed

theorem authorizeDocument_monotone (high low : ApiScope) (ops : List (RootKind × List String))
    (ordering : scopeAllows high low = true) (allowed : authorizeDocument low ops = true) :
    authorizeDocument high ops = true := by
  simp only [authorizeDocument, List.all_eq_true] at allowed ⊢
  intro op member
  have fields := allowed op member
  intro field fieldMember
  exact authorizeField_monotone high low op.1 field ordering (fields field fieldMember)

theorem report_too_large (u : Bool) (raw decoded : Nat) (h : decoded > 4194304) :
    checkEnvelopeLimit ⟨.mutation, ["reportAttempt"], u⟩ raw (some decoded) = false := by
  simp [checkEnvelopeLimit, Nat.not_le.mpr h]

theorem report_envelope_too_large (u : Bool) (raw decoded : Nat) (h : raw > 5242880) :
    checkEnvelopeLimit ⟨.mutation, ["reportAttempt"], u⟩ raw (some decoded) = false := by
  simp [checkEnvelopeLimit, Nat.not_le.mpr h]

theorem sandbox_nonempty_paths (p : SandboxPolicy) (ok : validateSandboxPolicy p = true)
    (path : List String) (member : path ∈ p.workingDir :: p.readPaths ++ p.writePaths ++ p.credentialPaths) :
    path ≠ [] := by
  simp only [validateSandboxPolicy, Bool.and_eq_true, List.all_eq_true] at ok
  have h := ok.1.1.1.2 path member
  simpa using h

theorem sandbox_no_reserved_overlap (p : SandboxPolicy) (ok : validateSandboxPolicy p = true)
    (path : List String) (member : path ∈ p.workingDir :: p.readPaths ++ p.writePaths ++ p.credentialPaths)
    (reserved : List String) (rmember : reserved ∈ p.reservedPaths) : overlaps path reserved = false := by
  simp only [validateSandboxPolicy, Bool.and_eq_true, List.all_eq_true] at ok
  have h := ok.1.2 path member reserved (List.mem_append.mpr (Or.inr rmember))
  simpa using h

theorem document_unknown_denied (scope : ApiScope) (ops : List (RootKind × List String))
    (root : RootKind) (fields : List String) (field : String)
    (opMember : (root, fields) ∈ ops) (fieldMember : field ∈ fields)
    (unknown : requiredScope root field = none) : authorizeDocument scope ops = false := by
  cases h : authorizeDocument scope ops with
  | false => rfl
  | true =>
    simp only [authorizeDocument, List.all_eq_true] at h
    have allowed := h (root, fields) opMember field fieldMember
    simp [authorizeField, unknown] at allowed

theorem sandbox_credentials_disjoint (p : SandboxPolicy) (ok : validateSandboxPolicy p = true)
    (cred write : List String) (hc : cred ∈ p.credentialPaths) (hw : write ∈ p.writePaths) :
    overlaps cred write = false := by
  simp only [validateSandboxPolicy, Bool.and_eq_true, List.all_eq_true] at ok
  have h := ok.1.1.2 cred hc write hw
  simpa using h

theorem sandbox_env_safe (p : SandboxPolicy) (ok : validateSandboxPolicy p = true)
    (key : String) (member : key ∈ p.environment) : safeEnvironment key = true := by
  simp only [validateSandboxPolicy, Bool.and_eq_true, List.all_eq_true] at ok
  exact ok.2 key member

theorem scope_table_counts : readQueries.length = 19 ∧ operateMutations.length = 30 ∧
    adminMutations.length = 14 := by decide

theorem scope_table_unique : readQueries.Nodup ∧ operateMutations.Nodup ∧
    adminMutations.Nodup := by decide

theorem read_denies_operate (root : RootKind) (field : String)
    (h : requiredScope root field = some .operate) : authorizeField .read root field = false := by
  simp [authorizeField, h, scopeAllows, scopeRank]

theorem non_admin_denies_admin (scope : ApiScope) (root : RootKind) (field : String)
    (h : requiredScope root field = some .admin) (nonAdmin : scope ≠ .admin) :
    authorizeField scope root field = false := by
  cases scope <;> simp_all [authorizeField, scopeAllows, scopeRank]

theorem gate_bad_component (g : RequestGate) (component : String)
    (member : component ∈ g.decodedComponents) (bad : safeComponent component = false) :
    checkRequestGate g = false := by
  cases h : checkRequestGate g with
  | false => rfl
  | true =>
    simp only [checkRequestGate, Bool.and_eq_true, List.all_eq_true] at h
    have valid := h.1.2 component member
    simp [bad] at valid

theorem unsafe_dot : safeComponent "." = false ∧ safeComponent ".." = false := by decide

theorem unsafe_nul (component : String) (h : component.toList.contains '\x00' = true) :
    safeComponent component = false := by
  have member := List.contains_iff_mem.mp h
  simp [safeComponent, member]

theorem unsafe_backslash (component : String) (h : component.toList.contains '\\' = true) :
    safeComponent component = false := by
  have member := List.contains_iff_mem.mp h
  simp [safeComponent, member]

theorem admin_table_complete (field : String) (h : field ∈ adminMutations) :
    requiredScope .mutation field = some .admin := by
  simp [adminMutations] at h
  rcases h with h | h | h | h | h | h | h | h | h | h | h | h | h | h <;>
    subst field <;> decide

theorem operate_table_complete (field : String) (h : field ∈ operateMutations) :
    requiredScope .mutation field = some .operate := by
  simp [operateMutations] at h
  rcases h with h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h <;>
    subst field <;> decide

theorem read_table_complete (field : String) (h : field ∈ readQueries) :
    requiredScope .query field = some .read := by
  simp [readQueries] at h
  rcases h with h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h | h <;>
    subst field <;> decide

theorem operate_denies_admin_mutations (field : String) (h : field ∈ adminMutations) :
    authorizeField .operate .mutation field = false :=
  non_admin_denies_admin .operate .mutation field (admin_table_complete field h) (by decide)

theorem read_denies_operate_mutations (field : String) (h : field ∈ operateMutations) :
    authorizeField .read .mutation field = false :=
  read_denies_operate .mutation field (operate_table_complete field h)

theorem sandbox_no_owner_overlap (p : SandboxPolicy) (ok : validateSandboxPolicy p = true)
    (path : List String) (member : path ∈ p.workingDir :: p.readPaths ++ p.writePaths ++ p.credentialPaths)
    (owner : List String) (ownerMember : owner ∈ [p.controlSocket, p.operatorPath, p.apiAuthPath, p.webAuthPath]) :
    overlaps path owner = false := by
  simp only [validateSandboxPolicy, Bool.and_eq_true, List.all_eq_true] at ok
  have h := ok.1.2 path member owner (List.mem_append.mpr (Or.inl ownerMember))
  simpa using h

theorem sandbox_owner_paths_nonempty (p : SandboxPolicy) (ok : validateSandboxPolicy p = true)
    (owner : List String) (member : owner ∈ [p.controlSocket, p.operatorPath, p.apiAuthPath, p.webAuthPath]) :
    owner ≠ [] := by
  simp only [validateSandboxPolicy, Bool.and_eq_true, List.all_eq_true] at ok
  have h := ok.1.1.1.1 owner member
  simpa using h

theorem seccomp_general_socketpair : seccompAllowSyscall .generalCommand 53 1 1 = true := by decide

inductive PluginTier where | read | write | admin deriving DecidableEq, Repr

def tierRank : PluginTier → Nat
  | .read => 0 | .write => 1 | .admin => 2

structure SandboxPluginBinaryPolicy where
  allowedExecutables : Option (List String)
  deniedExecutables : List String
  maxTier : Option PluginTier
  deriving DecidableEq, Repr

def policyAllowsPluginBinary (pol : SandboxPluginBinaryPolicy) (exe : String) (tier : PluginTier) : Bool :=
  !(pol.deniedExecutables.contains exe) &&
  (match pol.allowedExecutables with | none => true | some allowed => allowed.contains exe) &&
  (match pol.maxTier with | none => true | some ceiling => tierRank tier ≤ tierRank ceiling)

def mergeSandboxPluginPolicy (envPol nodePol : SandboxPluginBinaryPolicy) (exe : String) (tier : PluginTier) : Bool :=
  policyAllowsPluginBinary envPol exe tier && policyAllowsPluginBinary nodePol exe tier

/-- Binary-level enforcement in sandboxed execution (D24):
    - On Bubblewrap / Container: only policy-allowed binaries are bind-mounted read-only (denied binaries absent);
      writable directories are mounted `noexec`.
    - On macOS Seatbelt: SBPL denies `process-exec` on plugin roots and non-allowed `noko-*` binaries
      and allows `process-exec` only for literal policy-allowed canonical paths; writable staging dirs deny exec.
    - Inside any sandbox, on-demand `autoInstall` is unconditionally disabled (`false`). -/
structure SandboxBinaryEnforcement where
  backend : SandboxBackend
  envPolicy : SandboxPluginBinaryPolicy
  nodePolicy : SandboxPluginBinaryPolicy
  writableNoExec : Bool
  autoInstallEnabled : Bool
  deriving DecidableEq

def sandboxEnforcementValid (e : SandboxBinaryEnforcement) : Bool :=
  e.writableNoExec && !e.autoInstallEnabled

def sandboxCanExecPluginBinary
    (e : SandboxBinaryEnforcement) (exe : String) (tier : PluginTier) (fromWritableDir : Bool) : Bool :=
  if fromWritableDir && e.writableNoExec then false
  else mergeSandboxPluginPolicy e.envPolicy e.nodePolicy exe tier

theorem sandbox_plugin_deny_wins
    (pol : SandboxPluginBinaryPolicy) (exe : String) (tier : PluginTier)
    (hd : exe ∈ pol.deniedExecutables) :
    policyAllowsPluginBinary pol exe tier = false := by
  simp [policyAllowsPluginBinary, hd]

theorem sandbox_plugin_read_only_blocks_writer
    (pol : SandboxPluginBinaryPolicy) (exe : String)
    (hr : pol.maxTier = some .read) :
    policyAllowsPluginBinary pol exe .write = false ∧
    policyAllowsPluginBinary pol exe .admin = false := by
  simp [policyAllowsPluginBinary, hr, tierRank]

theorem sandbox_plugin_node_cannot_widen_env
    (envPol nodePol : SandboxPluginBinaryPolicy) (exe : String) (tier : PluginTier)
    (h : policyAllowsPluginBinary envPol exe tier = false) :
    mergeSandboxPluginPolicy envPol nodePol exe tier = false := by
  simp [mergeSandboxPluginPolicy, h]

theorem sandbox_binary_enforcement_blocks_denied_and_writable_exec
    (e : SandboxBinaryEnforcement) (exe : String) (tier : PluginTier) (fromWritable : Bool)
    (hv : sandboxEnforcementValid e = true)
    (h : mergeSandboxPluginPolicy e.envPolicy e.nodePolicy exe tier = false ∨ fromWritable = true) :
    sandboxCanExecPluginBinary e exe tier fromWritable = false := by
  simp only [sandboxEnforcementValid, Bool.and_eq_true] at hv
  rcases h with hdenied | hw
  · simp [sandboxCanExecPluginBinary, hdenied]
  · simp [sandboxCanExecPluginBinary, hw, hv.1]

example :
    let envPol : SandboxPluginBinaryPolicy := ⟨some ["noko-x-reader"], ["noko-x-writer"], some .read⟩
    let nodePol : SandboxPluginBinaryPolicy := ⟨none, [], some .admin⟩
    mergeSandboxPluginPolicy envPol nodePol "noko-x-reader" .read = true ∧
    mergeSandboxPluginPolicy envPol nodePol "noko-x-writer" .write = false := by decide

end NokoSpec.Services.ServerAuthSandbox
