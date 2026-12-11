import Std

namespace NokoSpec.Services.PluginSystem

abbrev PluginId := String
abbrev HostScope := String
structure SemVer where
  major : Nat
  minor : Nat
  patch : Nat
  deriving DecidableEq

def semVerGe (a b : SemVer) : Bool :=
  a.major > b.major || (a.major == b.major &&
    (a.minor > b.minor || (a.minor == b.minor && a.patch >= b.patch)))
inductive Platform where | darwinArm64 | darwinX64 | linuxArm64 | linuxX64 deriving DecidableEq, BEq
inductive SandboxMode where | auto | seatbelt | bubblewrap | container deriving DecidableEq, BEq
inductive ManifestSandboxField where | mode (value : SandboxMode) | noneRejected deriving DecidableEq, BEq
inductive WorkflowIdKind where | excluded | allowed deriving DecidableEq, BEq

def isExcludedWorkflowId (s : String) : Bool :=
  ["kaiba/", "noko/apple-", "riela/apple-", "riela/calendar-", "riela/event-",
    "vemna/apple-", "vemna/calendar-", "vemna/event-"].any (·.isPrefixOf s)

def validPluginId (id : String) : Bool :=
  !id.isEmpty && id.length ≤ 63 && id.toList.all (fun c => c.isDigit || ('a' ≤ c && c ≤ 'z') || c == '-') &&
  !(id.startsWith "-") && !["apple", "kaiba", "monja"].any (·.isPrefixOf id) &&
  !["noko", "all", "local"].contains id

def validSlug (s : String) : Bool :=
  !s.isEmpty && s.length ≤ 63 && !s.startsWith "-" &&
    s.toList.all (fun c => c.isDigit || ('a' ≤ c && c ≤ 'z') || c == '-')

def validWorkflowId (s : String) : Bool :=
  !isExcludedWorkflowId s && (match s.splitOn "/" with
  | [ns, slug] => ["noko", "riela"].contains ns && validSlug slug &&
      !slug.startsWith "apple-" &&
      (ns != "riela" || !(slug.startsWith "calendar-" || slug.startsWith "event-"))
  | _ => false)

example : validWorkflowId "foo/apple-x" = false := by native_decide
example : validWorkflowId "other/run" = false := by native_decide
example : validWorkflowId "noko/run" = true := by native_decide
example : validWorkflowId "riela/report" = true := by native_decide

def validExecutable (s : String) : Bool :=
  !s.isEmpty && !s.startsWith "/" && (s.splitOn "..").length == 1 &&
    (s.splitOn "/").all (fun part => !part.isEmpty && part != ".") &&
    s.toList.all (fun c => c.isDigit || ('a' ≤ c && c ≤ 'z') ||
      ('A' ≤ c && c ≤ 'Z') || c == '-' || c == '_' || c == '.' || c == '/')

def isExcludedCommandName (s : String) : Bool :=
  ["apple", "kaiba", "monja"].any (·.isPrefixOf s) ||
  ["noko", "all", "local"].contains s

structure ActionSpec where
  name : String
  workflowIds : List String
  pinnedExecutable : String
  declaredHostScopes : List HostScope
  deriving DecidableEq
structure CommandSpec where
  name : String
  pinnedExecutable : String
  declaredHostScopes : List HostScope
  fixedArgs : List String := []
  timeoutSeconds : Nat := 120
  deriving DecidableEq
structure PluginManifest where
  id : PluginId
  actions : List ActionSpec
  commands : List CommandSpec := []
  sandbox : ManifestSandboxField
  platforms : List Platform
  minNokoVersion : SemVer
  deriving DecidableEq

def supportsCmd (m : PluginManifest) : Bool := !m.commands.isEmpty

def manifestValid (platform : Platform) (version : SemVer) (m : PluginManifest) : Bool :=
  validPluginId m.id &&
  m.actions.all (fun a => validSlug a.name && validExecutable a.pinnedExecutable && a.workflowIds.all validWorkflowId) &&
  (m.actions.map (·.name)).Nodup &&
  m.commands.all (fun c => validSlug c.name && !isExcludedCommandName c.name &&
    validExecutable c.pinnedExecutable && 1 ≤ c.timeoutSeconds && c.timeoutSeconds ≤ 3600) &&
  (m.commands.map (·.name)).Nodup &&
  m.sandbox != .noneRejected &&
  m.platforms.contains platform && semVerGe version m.minNokoVersion

def validateManifest (hostPlatform : Platform) (hostVer : SemVer) (m : PluginManifest) : Except String PluginManifest :=
  if manifestValid hostPlatform hostVer m then .ok m else .error "invalid manifest"

theorem validateManifest_sound {p v m result} (h : validateManifest p v m = .ok result) :
    result = m ∧ validPluginId m.id = true ∧
    m.actions.all (fun a => validSlug a.name && validExecutable a.pinnedExecutable && a.workflowIds.all validWorkflowId) = true ∧
    (m.actions.map (·.name)).Nodup ∧
    m.commands.all (fun c => validSlug c.name && !isExcludedCommandName c.name &&
      validExecutable c.pinnedExecutable && 1 ≤ c.timeoutSeconds && c.timeoutSeconds ≤ 3600) = true ∧
    (m.commands.map (·.name)).Nodup ∧
    (m.sandbox != .noneRejected) = true ∧
    m.platforms.contains p = true ∧ semVerGe v m.minNokoVersion = true := by
  unfold validateManifest at h
  split at h
  · rename_i valid
    cases h
    simp only [manifestValid, Bool.and_eq_true] at valid
    exact ⟨rfl, valid.1.1.1.1.1.1.1, valid.1.1.1.1.1.1.2, of_decide_eq_true valid.1.1.1.1.1.2,
      valid.1.1.1.1.2, of_decide_eq_true valid.1.1.1.2, valid.1.1.2, valid.1.2, valid.2⟩
  · contradiction

theorem validateManifest_excludes_workflows {p v m result} (h : validateManifest p v m = .ok result)
    (a : ActionSpec) (ha : a ∈ m.actions) (wf : String) (hw : wf ∈ a.workflowIds) :
    isExcludedWorkflowId wf = false := by
  have valid := (validateManifest_sound h).2.2.1
  have action := (List.all_eq_true.mp valid) a ha
  simp only [Bool.and_eq_true] at action
  have item := (List.all_eq_true.mp action.2) wf hw
  simp only [validWorkflowId, Bool.and_eq_true, Bool.not_eq_true'] at item
  exact item.1

inductive InstallKind where | installed | linked deriving DecidableEq, BEq
structure PluginRecord where
  id : PluginId
  installKind : InstallKind
  enabled : Bool
  sourceDirDeleted : Bool
  manifest : PluginManifest
  deriving DecidableEq
inductive LifecycleOp where | install | uninstall | update | link | unlink | enable | disable deriving DecidableEq

def applyLifecycle (op : LifecycleOp) (r : PluginRecord) : Except String PluginRecord :=
  match op with
  | .update => if r.installKind = .linked then .error "linked" else .ok r
  | .unlink => if r.installKind = .linked then .ok { r with sourceDirDeleted := false, enabled := false } else .error "not linked"
  | .disable => .ok { r with enabled := false }
  | .enable => .ok { r with enabled := true }
  | .uninstall => if r.installKind = .installed then .ok { r with sourceDirDeleted := true, enabled := false } else .error "linked"
  | .install | .link => .error "already present"

theorem unlink_preserves_linked_source {r out} (h : applyLifecycle .unlink r = .ok out) : out.sourceDirDeleted = false := by
  simp only [applyLifecycle] at h
  split at h
  · cases h; simp_all
  · contradiction

theorem update_rejects_linked (r : PluginRecord) (h : r.installKind = .linked) :
    applyLifecycle .update r = .error "linked" := by simp [applyLifecycle, h]

inductive ResolveError where | excluded | notFound | disabled | ambiguous deriving DecidableEq, Repr
abbrev Binding := String × String × String × List HostScope

def actionBindings (r : PluginRecord) (wf : String) : List Binding :=
  (r.manifest.actions.filter (fun a => a.workflowIds.contains wf)).map
    (fun a => (r.id, a.name, a.pinnedExecutable, a.declaredHostScopes))
def enabledBindings (reg : List PluginRecord) (wf : String) : List Binding :=
  (reg.filter (·.enabled)).flatMap (fun r => actionBindings r wf)
def resolveWorkflowId (reg : List PluginRecord) (wf : String) (_callerArgs : List String) : Except ResolveError Binding :=
  if isExcludedWorkflowId wf then .error .excluded else
  match enabledBindings reg wf with
  | [] => if (reg.flatMap (fun r => actionBindings r wf)).isEmpty then .error .notFound else .error .disabled
  | [b] => .ok b
  | _ :: _ :: _ => .error .ambiguous

theorem disable_blocks_resolution (r : PluginRecord) (reg : List PluginRecord) (wf : String) :
    enabledBindings ({ r with enabled := false } :: reg) wf = enabledBindings reg wf := by
  simp [enabledBindings]
theorem resolveWorkflowId_rejects_excluded (reg : List PluginRecord) (wf : String) (args : List String)
    (h : isExcludedWorkflowId wf = true) : resolveWorkflowId reg wf args = .error .excluded := by
  simp [resolveWorkflowId, h]
theorem resolveWorkflowId_fails_closed_on_ambiguous (reg : List PluginRecord) (wf : String) (args : List String)
    (h : isExcludedWorkflowId wf = false) (a b : Binding) (rest : List Binding)
    (hm : enabledBindings reg wf = a :: b :: rest) : resolveWorkflowId reg wf args = .error .ambiguous := by
  simp [resolveWorkflowId, h, hm]
theorem resolveWorkflowId_invariant_to_caller_args (reg : List PluginRecord) (wf : String) (a b : List String) :
    resolveWorkflowId reg wf a = resolveWorkflowId reg wf b := rfl

structure HostPaths where
  appRoot : String
  controlSocketPath : String
  operatorDir : String
  operatorSecretPath : String
  apiAuthDir : String
  webAuthDir : String
  pluginSocketPath : String
  deriving DecidableEq
inductive SandboxIpcProfile where | generalCommand | pluginIpc deriving DecidableEq, BEq
structure ConfinementState where
  available : Bool
  ipcProfile : SandboxIpcProfile
  mountedPaths : List String
  deriving DecidableEq

def pathContains (a b : String) : Bool := a == b || (a ++ "/").isPrefixOf b || a == "/"
def overlapsReservedOwnerPath (hp : HostPaths) (p : String) : Bool :=
  [hp.controlSocketPath, hp.operatorDir, hp.operatorSecretPath, hp.apiAuthDir, hp.webAuthDir].any
    (fun reserved => pathContains p reserved || pathContains reserved p)
structure LaunchedPlugin where
  injectedSocketPath : String
  ipcProfile : SandboxIpcProfile
  confinementEstablished : Bool
  deriving DecidableEq

def canonicalPath (p : String) : Bool :=
  p.startsWith "/" && (p.splitOn "//").length == 1 && !(p.splitOn "/").contains "." && !(p.splitOn "/").contains ".." &&
    !(p != "/" && p.endsWith "/")

def launchPlugin (hp : HostPaths) (state : ConfinementState) : Except String LaunchedPlugin :=
  if state.available && state.ipcProfile == .pluginIpc &&
      !(state.mountedPaths.any (overlapsReservedOwnerPath hp)) &&
      state.mountedPaths.all canonicalPath && canonicalPath hp.pluginSocketPath &&
      [hp.controlSocketPath, hp.operatorDir, hp.operatorSecretPath, hp.apiAuthDir, hp.webAuthDir].all canonicalPath &&
      pathContains hp.operatorDir hp.operatorSecretPath &&
      !overlapsReservedOwnerPath hp hp.pluginSocketPath && hp.pluginSocketPath != hp.controlSocketPath then
    .ok ⟨hp.pluginSocketPath, .pluginIpc, true⟩ else .error "policy blocked"

theorem launchPlugin_fails_closed_without_confinement (hp : HostPaths) (s : ConfinementState)
    (h : s.available = false ∨ s.mountedPaths.any (overlapsReservedOwnerPath hp) = true) :
    launchPlugin hp s = .error "policy blocked" := by
  rcases h with h | h <;> simp [launchPlugin, h]
theorem launchPlugin_socket_path_matches_bound (hp : HostPaths) (s : ConfinementState) (out : LaunchedPlugin)
    (h : launchPlugin hp s = .ok out) : out.injectedSocketPath = hp.pluginSocketPath ∧
      out.injectedSocketPath ≠ hp.controlSocketPath ∧ out.ipcProfile = .pluginIpc ∧ out.confinementEstablished = true := by
  unfold launchPlugin at h
  split at h
  · rename_i condition
    cases h
    simp_all
  · contradiction

structure LaunchedCommand where
  ipcProfile : SandboxIpcProfile
  injectedSocketPath : Option String
  bearerIssued : Bool
  confinementEstablished : Bool
  deriving DecidableEq

def launchPluginCommand (hp : HostPaths) (state : ConfinementState) (cmd : CommandSpec) : Except String LaunchedCommand :=
  if state.available && state.ipcProfile == .generalCommand && cmd.declaredHostScopes.isEmpty &&
      !(state.mountedPaths.any (overlapsReservedOwnerPath hp)) &&
      !(state.mountedPaths.any (fun p => pathContains p hp.pluginSocketPath || pathContains hp.pluginSocketPath p)) &&
      state.mountedPaths.all canonicalPath then
    .ok ⟨.generalCommand, none, false, true⟩ else .error "policy blocked"

theorem launchPluginCommand_fails_closed_without_confinement (hp : HostPaths) (s : ConfinementState) (cmd : CommandSpec)
    (h : s.available = false ∨ s.mountedPaths.any (overlapsReservedOwnerPath hp) = true) :
    launchPluginCommand hp s cmd = .error "policy blocked" := by
  rcases h with h | h <;> simp [launchPluginCommand, h]

theorem launchPluginCommand_rejects_host_scopes (hp : HostPaths) (s : ConfinementState) (cmd : CommandSpec)
    (h : cmd.declaredHostScopes ≠ []) : launchPluginCommand hp s cmd = .error "policy blocked" := by
  simp [launchPluginCommand, h]

theorem launchPluginCommand_no_socket_no_bearer (hp : HostPaths) (s : ConfinementState) (cmd : CommandSpec) (out : LaunchedCommand)
    (h : launchPluginCommand hp s cmd = .ok out) : out.injectedSocketPath = none ∧ out.bearerIssued = false ∧
      out.confinementEstablished = true ∧ out.ipcProfile = .generalCommand := by
  unfold launchPluginCommand at h
  split at h
  · cases h; simp
  · contradiction

structure PluginInvocationContext where
  pluginId : String
  effectiveScopes : List HostScope
  active : Bool
  confinementEstablished : Bool
  deriving DecidableEq

def effectiveScopes (declared ceiling : List HostScope) : List HostScope := declared.filter (ceiling.contains ·)
theorem effectiveScopes_subset_and_empty_default (declared ceiling : List HostScope) :
    (∀ s, s ∈ effectiveScopes declared ceiling → s ∈ declared ∧ s ∈ ceiling) ∧ effectiveScopes [] ceiling = [] := by
  simp [effectiveScopes]
inductive BearerTokenKind where | pluginToken (digest : String) | clientKey (digest : String) | missing deriving DecidableEq
inductive HttpAuthPrincipal where | plugin (ctx : PluginInvocationContext) | clientKey | denied401 deriving DecidableEq
abbrev PluginInvocationRegistry := List (String × PluginInvocationContext)
def dispatchHttpBearer (registry : PluginInvocationRegistry) (clientKeys : List String) (token : BearerTokenKind) : HttpAuthPrincipal :=
  match token with
  | .pluginToken digest => match registry.lookup digest with
    | some ctx => if ctx.active then .plugin ctx else .denied401
    | none => .denied401
  | .clientKey digest => if clientKeys.contains digest then .clientKey else .denied401
  | .missing => .denied401

theorem dispatchHttpBearer_plugin_token_no_fallthrough (registry : PluginInvocationRegistry) (keys : List String) (digest : String) :
    (registry.lookup digest = none → dispatchHttpBearer registry keys (.pluginToken digest) = .denied401) ∧
    (∀ ctx, registry.lookup digest = some ctx → ctx.active = false → dispatchHttpBearer registry keys (.pluginToken digest) = .denied401) ∧
    (∀ ctx, registry.lookup digest = some ctx → ctx.active = true → dispatchHttpBearer registry keys (.pluginToken digest) = .plugin ctx) := by
  constructor
  · intro h; simp only [dispatchHttpBearer, h]
  constructor
  · intro ctx h active; simp only [dispatchHttpBearer, h, active, Bool.false_eq_true, ↓reduceIte]
  · intro ctx h active; simp only [dispatchHttpBearer, h, active, ↓reduceIte]

inductive HostTransport where | pluginSocket | apiHttp deriving DecidableEq
inductive HostOperation where | scoped (targetPlugin : Option String) (reqScope : HostScope) | ownerControl deriving DecidableEq

def authorizeHostCall (_transport : HostTransport) (ctx : PluginInvocationContext) (op : HostOperation) : Bool :=
  match op with
  | .ownerControl => false
  | .scoped target scope => ctx.active && ctx.confinementEstablished && ctx.effectiveScopes.contains scope &&
      (match target with | none => true | some id => id == ctx.pluginId)

theorem authorizeHostCall_revoked_denies_all (t : HostTransport) (ctx : PluginInvocationContext) (op : HostOperation)
    (h : ctx.active = false) : authorizeHostCall t ctx op = false := by cases op <;> simp [authorizeHostCall, h]
theorem authorizeHostCall_owner_control_always_denied (t : HostTransport) (ctx : PluginInvocationContext) :
    authorizeHostCall t ctx .ownerControl = false := rfl
theorem authorizeHostCall_scoped_iff (t : HostTransport) (ctx : PluginInvocationContext) (target : Option String) (scope : HostScope) :
    authorizeHostCall t ctx (.scoped target scope) = true ↔ ctx.active = true ∧ ctx.confinementEstablished = true ∧
      scope ∈ ctx.effectiveScopes ∧ (target = none ∨ target = some ctx.pluginId) := by
  cases target with
  | none => simp [authorizeHostCall, and_assoc]
  | some id => simp [authorizeHostCall, and_assoc]

inductive CatalogOrigin where
  | defaultCatalog
  | customRegistry (name : String)
  | localSource
  deriving DecidableEq, BEq

inductive InstallScope where
  | user
  | project
  deriving DecidableEq, BEq

structure ReleaseId where
  origin : CatalogOrigin
  pluginId : PluginId
  version : SemVer
  target : Platform
  sha256 : String
  deriving DecidableEq, BEq

inductive PackageInstallState where
  | available (autoInstallSuppressed : Bool)
  | installed (enabled : Bool) (generation : Nat)
  | linked (enabled : Bool)
  deriving DecidableEq, BEq

structure CatalogPackage where
  id : PluginId
  scope : InstallScope
  release : ReleaseId
  state : PackageInstallState
  manifest : PluginManifest
  deriving DecidableEq

inductive DownloadError where
  | alreadyInstalledOrLinked
  | manifestIdMismatch
  | trustAnchorInvalid
  | checksumMismatch
  | platformUnsupported
  deriving DecidableEq

def downloadCatalogPackage
    (hostPlatform : Platform) (hostVer : SemVer)
    (trustVerified digestVerified : Bool) (pkg : CatalogPackage) :
    Except DownloadError CatalogPackage :=
  match pkg.state with
  | .available _ =>
    if pkg.id != pkg.manifest.id || pkg.release.pluginId != pkg.id then .error .manifestIdMismatch
    else if !manifestValid hostPlatform hostVer pkg.manifest then .error .platformUnsupported
    else if !trustVerified then .error .trustAnchorInvalid
    else if !digestVerified then .error .checksumMismatch
    else .ok { pkg with state := .installed true 1 }
  | .installed _ _ | .linked _ => .error .alreadyInstalledOrLinked

def uninstallCatalogPackage (pkg : CatalogPackage) : Except String CatalogPackage :=
  match pkg.state with
  | .installed _ _ => .ok { pkg with state := .available true }
  | .linked _ => .error "linked"
  | .available _ => .error "not installed"

def matchesCatalogFilter (cmdOnly installedOnly availableOnly : Bool) (pkg : CatalogPackage) : Bool :=
  (!cmdOnly || supportsCmd pkg.manifest) &&
  (!installedOnly || (match pkg.state with | .installed _ _ | .linked _ => true | .available _ => false)) &&
  (!availableOnly || (match pkg.state with | .available _ => true | _ => false))

def searchCatalog (catalog : List CatalogPackage) (cmdOnly installedOnly availableOnly : Bool) : List CatalogPackage :=
  catalog.filter (matchesCatalogFilter cmdOnly installedOnly availableOnly)

theorem downloadCatalogPackage_requires_id_match
    (p : Platform) (v : SemVer) (t d : Bool) (pkg : CatalogPackage) (sup : Bool)
    (ha : pkg.state = .available sup) (hm : pkg.id ≠ pkg.manifest.id) :
    downloadCatalogPackage p v t d pkg = .error .manifestIdMismatch := by
  have hne : (pkg.id != pkg.manifest.id) = true := bne_iff_ne.mpr hm
  simp [downloadCatalogPackage, ha, hne]

theorem downloadCatalogPackage_requires_trust_and_digest
    (p : Platform) (v : SemVer) (pkg : CatalogPackage) (sup : Bool)
    (ha : pkg.state = .available sup)
    (hid : pkg.id = pkg.manifest.id) (hrid : pkg.release.pluginId = pkg.id)
    (hv : manifestValid p v pkg.manifest = true) :
    downloadCatalogPackage p v false true pkg = .error .trustAnchorInvalid ∧
    downloadCatalogPackage p v true false pkg = .error .checksumMismatch := by
  constructor <;> simp [downloadCatalogPackage, ha, hid, hrid, hv]

theorem uninstallCatalogPackage_suppresses_auto_install
    (pkg : CatalogPackage) (en : Bool) (gen : Nat) (hs : pkg.state = .installed en gen) :
    uninstallCatalogPackage pkg = .ok { pkg with state := .available true } := by
  simp [uninstallCatalogPackage, hs]

abbrev CommandPath := List String

/-- Host-owned canonical subcommand extraction over final child argv, skipping known
    value-taking global flags (e.g. `--timeout-ms 5000 digest` -> `["digest"]`). -/
def extractCanonicalSubcommands (valueFlags : List String) : List String → List String
  | [] => []
  | tok :: rest =>
    if tok == "--" then rest
    else if valueFlags.contains tok then
      match rest with
      | [] => []
      | _ :: tail => extractCanonicalSubcommands valueFlags tail
    else if tok.toList.head? == some '-' then
      extractCanonicalSubcommands valueFlags rest
    else
      tok :: extractCanonicalSubcommands valueFlags rest

structure PluginExecConfig where
  deniedCommands : List CommandPath
  sandbox : Bool := true
  unsandboxedReleases : List ReleaseId := []
  autoInstall : Bool := true
  deriving DecidableEq

def effectiveExecConfig (userCfg projectCfg : PluginExecConfig) (offlineFlag : Bool) : PluginExecConfig :=
  { deniedCommands := projectCfg.deniedCommands.foldl
      (fun rules rule => if rule ∈ rules then rules else rules ++ [rule]) userCfg.deniedCommands
    sandbox := userCfg.sandbox
    unsandboxedReleases := userCfg.unsandboxedReleases
    autoInstall := userCfg.autoInstall && projectCfg.autoInstall && !offlineFlag }

def isTokenPrefix : List String → List String → Bool
  | [], _ => true
  | _ :: _, [] => false
  | p :: ps, t :: ts => p == t && isTokenPrefix ps ts

def isDeniedCommand
    (cfg : PluginExecConfig) (valueFlags : List String)
    (cmdName : String) (finalChildArgv : List String) : Bool :=
  let invoked := cmdName :: extractCanonicalSubcommands valueFlags finalChildArgv
  cfg.deniedCommands.any (fun rule => !rule.isEmpty && isTokenPrefix rule invoked)

theorem effectiveExecConfig_project_cannot_relax_denials
    (userCfg projectCfg : PluginExecConfig) (offline : Bool)
    (vf : List String) (cmdName : String) (argv : List String)
    (h : isDeniedCommand userCfg vf cmdName argv = true) :
    isDeniedCommand (effectiveExecConfig userCfg projectCfg offline) vf cmdName argv = true := by
  simp only [isDeniedCommand, effectiveExecConfig] at *
  generalize userCfg.deniedCommands = rules at *
  induction projectCfg.deniedCommands generalizing rules with
  | nil => simpa using h
  | cons rule rest ih =>
    simp only [List.foldl_cons]
    apply ih
    split
    · exact h
    · simp only [List.any_append, Bool.or_eq_true]
      exact Or.inl h

theorem effectiveExecConfig_project_cannot_disable_sandbox
    (userCfg projectCfg : PluginExecConfig) (offline : Bool) :
    (effectiveExecConfig userCfg projectCfg offline).sandbox = userCfg.sandbox ∧
    (effectiveExecConfig userCfg projectCfg offline).unsandboxedReleases = userCfg.unsandboxedReleases :=
  ⟨rfl, rfl⟩

theorem isDeniedCommand_blocks_whole_command
    (cfg : PluginExecConfig) (vf : List String) (cmdName : String) (argv : List String)
    (h : [cmdName] ∈ cfg.deniedCommands) :
    isDeniedCommand cfg vf cmdName argv = true := by
  simp only [isDeniedCommand, List.any_eq_true]
  exact ⟨[cmdName], h, by simp [isTokenPrefix]⟩

theorem isDeniedCommand_blocks_subcommand_after_global_flag
    (cfg : PluginExecConfig) (vf : List String) (cmdName flag val sub : String) (rest : List String)
    (hflag : flag ≠ "--") (hf : flag ∈ vf)
    (hsub : sub ≠ "--") (hvf : sub ∉ vf) (hs : sub.toList.head? ≠ some '-')
    (hd : [cmdName, sub] ∈ cfg.deniedCommands) :
    isDeniedCommand cfg vf cmdName (flag :: val :: sub :: rest) = true := by
  simp only [isDeniedCommand, List.any_eq_true]
  refine ⟨[cmdName, sub], hd, ?_⟩
  simp only [List.isEmpty_cons, Bool.not_false, Bool.true_and, isTokenPrefix, beq_self_eq_true, Bool.true_and]
  unfold extractCanonicalSubcommands
  simp only [hflag, hf, ↓reduceIte, beq_iff_eq, List.elem_eq_mem, decide_eq_true_eq]
  unfold extractCanonicalSubcommands
  simp [hsub, hvf, hs, isTokenPrefix]

structure ResolvedExecTarget where
  pkg : CatalogPackage
  cmd : CommandSpec
  deriving DecidableEq

def packageCommandMatches (pkg : CatalogPackage) (cmdName : String) : List ResolvedExecTarget :=
  if pkg.id == pkg.manifest.id && pkg.release.pluginId == pkg.id then
    (pkg.manifest.commands.filter (fun c => c.name == cmdName)).map (fun c => ⟨pkg, c⟩)
  else []

def isPackageActiveForExec (pkg : CatalogPackage) : Bool :=
  match pkg.state with
  | .installed true _ => true
  | .linked true => true
  | .available false => true
  | .installed false _ | .linked false | .available true => false

def resolveExecTarget (catalog : List CatalogPackage) (cmdName : String) : Except ResolveError ResolvedExecTarget :=
  if isExcludedCommandName cmdName then .error .excluded
  else
    let active := (catalog.filter isPackageActiveForExec).flatMap (fun p => packageCommandMatches p cmdName)
    match active with
    | [] =>
      if (catalog.flatMap (fun p => packageCommandMatches p cmdName)).isEmpty then .error .notFound
      else .error .disabled
    | [t] => .ok t
    | _ :: _ :: _ => .error .ambiguous

theorem packageCommandMatches_empty_when_no_commands (pkg : CatalogPackage) (cmdName : String)
    (h : supportsCmd pkg.manifest = false) : packageCommandMatches pkg cmdName = [] := by
  simp only [supportsCmd, Bool.not_eq_false', List.isEmpty_iff] at h
  simp [packageCommandMatches, h]

inductive ExecPlanError where
  | deniedByConfig
  | resolution (err : ResolveError)
  | ipcHostUnavailable
  | installBlocked
  | trustAnchorInvalid
  | checksumMismatch
  | sandboxRequiredButUnavailable
  deriving DecidableEq

structure ExecPlan where
  release : ReleaseId
  pinnedExecutable : String
  finalArgv : List String
  useSandbox : Bool
  issuePluginToken : Bool
  downloaded : Bool
  hookFreeInstall : Bool
  deriving DecidableEq

def canRunUnconfined (cfg : PluginExecConfig) (pkg : CatalogPackage) : Bool :=
  match pkg.state with
  | .installed true _ =>
    pkg.scope == .user && !cfg.sandbox && cfg.unsandboxedReleases.contains pkg.release
  | _ => false

def planPluginExec
    (catalog : List CatalogPackage) (hostPlatform : Platform) (hostVer : SemVer)
    (userCfg projectCfg : PluginExecConfig) (offline : Bool)
    (valueFlags : List String) (cmdName : String) (callerArgs : List String)
    (trustVerified digestVerified : ReleaseId → Bool) (sandboxAvailable ipcHostAvailable : Bool) :
    Except ExecPlanError ExecPlan :=
  let cfg := effectiveExecConfig userCfg projectCfg offline
  match resolveExecTarget catalog cmdName with
  | .error e => .error (.resolution e)
  | .ok target =>
    let finalArgv := target.cmd.fixedArgs ++ callerArgs
    if isDeniedCommand cfg valueFlags cmdName finalArgv then .error .deniedByConfig
    else if !target.cmd.declaredHostScopes.isEmpty && !ipcHostAvailable then .error .ipcHostUnavailable
    else
      match target.pkg.state with
      | .installed true _ | .linked true =>
        let useSandbox := !canRunUnconfined cfg target.pkg
        if useSandbox && !sandboxAvailable then .error .sandboxRequiredButUnavailable
        else .ok ⟨target.pkg.release, target.cmd.pinnedExecutable, finalArgv, useSandbox, useSandbox && !target.cmd.declaredHostScopes.isEmpty && ipcHostAvailable, false, false⟩
      | .available false =>
        if !cfg.autoInstall then .error .installBlocked
        else if !manifestValid hostPlatform hostVer target.pkg.manifest then .error .installBlocked
        else if !trustVerified target.pkg.release then .error .trustAnchorInvalid
        else if !digestVerified target.pkg.release then .error .checksumMismatch
        else if !sandboxAvailable then .error .sandboxRequiredButUnavailable
        else .ok ⟨target.pkg.release, target.cmd.pinnedExecutable, finalArgv, true, true && !target.cmd.declaredHostScopes.isEmpty && ipcHostAvailable, true, true⟩
      | _ => .error (.resolution .disabled)

theorem planPluginExec_unconfined_never_issues_plugin_token
    (catalog : List CatalogPackage) (hp : Platform) (hv : SemVer)
    (uCfg pCfg : PluginExecConfig) (offline : Bool) (vf : List String)
    (cmdName : String) (args : List String) (tv dv : ReleaseId → Bool) (sb ipc : Bool) (plan : ExecPlan)
    (h : planPluginExec catalog hp hv uCfg pCfg offline vf cmdName args tv dv sb ipc = .ok plan) :
    plan.issuePluginToken = true → plan.useSandbox = true := by
  unfold planPluginExec at h
  cases hr : resolveExecTarget catalog cmdName with
  | error e => simp [hr] at h
  | ok target =>
    simp only [hr] at h
    split at h
    · contradiction
    · split at h
      · contradiction
      · cases hs : target.pkg.state with
        | installed en gen =>
          cases en with
          | false => simp [hs] at h
          | true =>
            simp only [hs] at h
            split at h <;> (try contradiction)
            cases h; simp_all
        | linked en =>
          cases en with
          | false => simp [hs] at h
          | true =>
            simp only [hs] at h
            split at h <;> (try contradiction)
            cases h; simp_all
        | available sup =>
          cases sup with
          | true => simp [hs] at h
          | false =>
            simp only [hs] at h
            repeat (split at h <;> try contradiction)
            cases h; simp_all

theorem planPluginExec_empty_scopes_never_issues_token
    (catalog : List CatalogPackage) (hp : Platform) (hv : SemVer)
    (uCfg pCfg : PluginExecConfig) (offline : Bool) (vf : List String)
    (cmdName : String) (args : List String) (tv dv : ReleaseId → Bool) (sb ipc : Bool)
    (target : ResolvedExecTarget) (plan : ExecPlan)
    (hr : resolveExecTarget catalog cmdName = .ok target) (he : target.cmd.declaredHostScopes = [])
    (h : planPluginExec catalog hp hv uCfg pCfg offline vf cmdName args tv dv sb ipc = .ok plan) :
    plan.issuePluginToken = false := by
  unfold planPluginExec at h
  simp only [hr] at h
  split at h <;> try contradiction
  split at h <;> try contradiction
  cases hs : target.pkg.state with
  | installed en gen =>
    cases en <;> simp only [hs] at h
    · contradiction
    · split at h <;> try contradiction
      cases h; simp [he]
  | linked en =>
    cases en <;> simp only [hs] at h
    · contradiction
    · split at h <;> try contradiction
      cases h; simp [he]
  | available sup =>
    cases sup <;> simp only [hs] at h
    · repeat (split at h <;> try contradiction)
      cases h; simp [he]
    · contradiction

theorem planPluginExec_scoped_without_ipc_fails_closed
    (catalog : List CatalogPackage) (hp : Platform) (hv : SemVer)
    (uCfg pCfg : PluginExecConfig) (offline : Bool) (vf : List String)
    (cmdName : String) (args : List String) (tv dv : ReleaseId → Bool) (sb : Bool)
    (target : ResolvedExecTarget) (hr : resolveExecTarget catalog cmdName = .ok target)
    (hs : target.cmd.declaredHostScopes ≠ [])
    (hd : isDeniedCommand (effectiveExecConfig uCfg pCfg offline) vf cmdName (target.cmd.fixedArgs ++ args) = false) :
    planPluginExec catalog hp hv uCfg pCfg offline vf cmdName args tv dv sb false = .error .ipcHostUnavailable := by
  simp [planPluginExec, hr, hd, hs]

theorem planPluginExec_newly_downloaded_always_sandboxed_and_hook_free
    (catalog : List CatalogPackage) (hp : Platform) (hv : SemVer)
    (uCfg pCfg : PluginExecConfig) (offline : Bool) (vf : List String)
    (cmdName : String) (args : List String) (tv dv : ReleaseId → Bool) (sb ipc : Bool) (plan : ExecPlan)
    (h : planPluginExec catalog hp hv uCfg pCfg offline vf cmdName args tv dv sb ipc = .ok plan)
    (hd : plan.downloaded = true) :
    plan.useSandbox = true ∧ plan.hookFreeInstall = true ∧ tv plan.release = true ∧ dv plan.release = true := by
  unfold planPluginExec at h
  cases hr : resolveExecTarget catalog cmdName with
  | error e => simp [hr] at h
  | ok target =>
    simp only [hr] at h
    split at h
    · contradiction
    · split at h
      · contradiction
      · cases hs : target.pkg.state with
        | installed en gen =>
          cases en with
          | false => simp [hs] at h
          | true =>
            simp only [hs] at h
            split at h <;> (try contradiction)
            cases h; simp at hd
        | linked en =>
          cases en with
          | false => simp [hs] at h
          | true =>
            simp only [hs] at h
            split at h <;> (try contradiction)
            cases h; simp at hd
        | available sup =>
          cases sup with
          | true => simp [hs] at h
          | false =>
            simp only [hs] at h
            split at h; · contradiction
            split at h; · contradiction
            split at h; · contradiction
            split at h; · contradiction
            split at h; · contradiction
            cases h
            simp_all

example : effectiveScopes ["read", "write"] ["read"] = ["read"] := by decide
example : authorizeHostCall .apiHttp ⟨"p", ["read"], true, true⟩ (.scoped (some "p") "read") = true := by decide
example : authorizeHostCall .pluginSocket ⟨"p", ["read"], true, true⟩ .ownerControl = false := by decide
example : isDeniedCommand ⟨[["x-writer"], ["x-reader", "digest"]], true, [], true⟩ ["--timeout-ms"] "x-reader" ["--timeout-ms", "5000", "digest"] = true := by decide
example : isDeniedCommand ⟨[["x-writer"], ["x-reader", "digest"]], true, [], true⟩ ["--timeout-ms"] "x-reader" ["--timeout-ms", "5000", "health"] = false := by decide

section GitPublishBranch

inductive PublishRemoteObservation where
  | absent | current | different | unknown
  deriving DecidableEq, Repr

inductive PublishPlan where
  | createWithAbsentLease | alreadyCurrent | checkExistingAncestor | refuse
  deriving DecidableEq, Repr

/-- The host has already checked the repository binding and local divergence. -/
def selectPublishPlan (destinationApproved branchAllowed tracking allowCreate exactBranch : Bool)
    (remote : PublishRemoteObservation) : PublishPlan :=
  if destinationApproved && branchAllowed && (tracking || (allowCreate && exactBranch)) then
    match remote with
    | .absent => if allowCreate && exactBranch then .createWithAbsentLease else .refuse
    | .current => .alreadyCurrent
    | .different => if tracking then .checkExistingAncestor else .refuse
    | .unknown => .refuse
  else .refuse

theorem publish_creation_requires_exact_branch (destinationApproved branchAllowed tracking allowCreate : Bool)
    (remote : PublishRemoteObservation) :
    selectPublishPlan destinationApproved branchAllowed tracking allowCreate false remote ≠ .createWithAbsentLease := by
  cases destinationApproved <;> cases branchAllowed <;> cases tracking <;>
    cases allowCreate <;> cases remote <;> decide

theorem unknown_observation_never_authorizes_publish
    (destinationApproved branchAllowed tracking allowCreate exactBranch : Bool) :
    selectPublishPlan destinationApproved branchAllowed tracking allowCreate exactBranch .unknown = .refuse := by
  simp [selectPublishPlan]

theorem untracked_publish_never_updates_existing_remote
    (destinationApproved branchAllowed allowCreate exactBranch : Bool) :
    selectPublishPlan destinationApproved branchAllowed false allowCreate exactBranch .different = .refuse := by
  simp [selectPublishPlan]

theorem exact_creation_grant_can_publish_missing_branch (tracking : Bool) :
    selectPublishPlan true true tracking true true .absent = .createWithAbsentLease := by
  simp [selectPublishPlan]

end GitPublishBranch

inductive EventMode where | oneshot | stream deriving DecidableEq, BEq
inductive NetworkGrant where | none | egress deriving DecidableEq, BEq
structure EventHookSpec where
  name : String
  on : List String
  mode : EventMode
  network : NetworkGrant
  envGrant : List String
  declaredHostScopes : List HostScope
  timeoutSeconds : Nat

def reservedEnvName (n : String) : Bool :=
  ["PATH", "HOME", "TMPDIR", "TMP", "TEMP"].contains n ||
    ["NOKO_", "LD_", "DYLD_", "RIELA_", "VEMNA_"].any (·.isPrefixOf n)

def eventHookValid (h : EventHookSpec) : Bool :=
  (match h.mode with
   | .stream => h.on == ["source.stream"] && 1 ≤ h.timeoutSeconds && h.timeoutSeconds ≤ 86400
   | .oneshot => !h.on.contains "source.stream" && 1 ≤ h.timeoutSeconds && h.timeoutSeconds ≤ 3600) &&
  h.envGrant.Nodup && h.envGrant.all (fun n => !reservedEnvName n) && h.envGrant.length ≤ 32

structure StreamRequest where
  wantEgress : Bool
  envNames : List String
structure LaunchedEventStream where
  injectedSocketPath : String
  ipcProfile : SandboxIpcProfile
  bearerIssued : Bool
  networkEgress : Bool
  injectedEnv : List String
  confinementEstablished : Bool

def launchEventStream (hp : HostPaths) (st : ConfinementState) (h : EventHookSpec)
    (req : StreamRequest) (digestMatches : Bool) : Except String LaunchedEventStream :=
  if digestMatches && h.mode == .stream && (!req.wantEgress || h.network == .egress) &&
      req.envNames.all (h.envGrant.contains ·) && req.envNames.all (fun n => !reservedEnvName n) &&
      req.envNames.Nodup && (launchPlugin hp st).isOk then
    .ok ⟨hp.pluginSocketPath, .pluginIpc, true, req.wantEgress, req.envNames, true⟩
  else .error "policy blocked"

theorem launchEventStream_fails_closed_without_confinement (hp : HostPaths) (st : ConfinementState)
    (h : EventHookSpec) (req : StreamRequest) (d : Bool)
    (bad : st.available = false ∨ st.mountedPaths.any (overlapsReservedOwnerPath hp) = true) :
    launchEventStream hp st h req d = .error "policy blocked" := by
  simp [launchEventStream, launchPlugin_fails_closed_without_confinement hp st bad, Except.isOk, Except.toBool]

theorem launchEventStream_digest_bound (hp : HostPaths) (st : ConfinementState)
    (h : EventHookSpec) (req : StreamRequest) :
    launchEventStream hp st h req false = .error "policy blocked" := by simp [launchEventStream]

theorem launchEventStream_conditions {hp st h req d out}
    (ok : launchEventStream hp st h req d = .ok out) :
    (!req.wantEgress || h.network == .egress) = true ∧
    req.envNames.all (h.envGrant.contains ·) = true ∧
    req.envNames.all (fun n => !reservedEnvName n) = true ∧
    out = ⟨hp.pluginSocketPath, .pluginIpc, true, req.wantEgress, req.envNames, true⟩ := by
  unfold launchEventStream at ok
  split at ok
  · rename_i valid
    simp only [Bool.and_eq_true] at valid
    cases ok
    exact ⟨valid.1.1.1.1.2, valid.1.1.1.2, valid.1.1.2, rfl⟩
  · contradiction

theorem launchEventStream_network_requires_grant {hp st h req d out}
    (ok : launchEventStream hp st h req d = .ok out) (net : out.networkEgress = true) :
    h.network = .egress := by
  obtain ⟨grant, _, _, rfl⟩ := launchEventStream_conditions ok
  simp at net
  cases hn : h.network with
  | none =>
    simp only [net, Bool.not_true, Bool.false_or] at grant
    rw [hn] at grant
    change false = true at grant
    contradiction
  | egress => rfl

theorem launchEventStream_default_deny_network {hp st h req d out}
    (none : h.network = .none) (ok : launchEventStream hp st h req d = .ok out) :
    out.networkEgress = false := by
  cases e : out.networkEgress
  · rfl
  · have grant := launchEventStream_network_requires_grant ok e
    simp [none] at grant

theorem launchEventStream_env_subset_grant {hp st h req d out}
    (ok : launchEventStream hp st h req d = .ok out) :
    ∀ n ∈ out.injectedEnv, n ∈ h.envGrant ∧ reservedEnvName n = false := by
  obtain ⟨_, subset, safe, rfl⟩ := launchEventStream_conditions ok
  intro n hn
  have a := List.all_eq_true.mp subset n hn
  have b := List.all_eq_true.mp safe n hn
  simpa using And.intro a b

theorem launchEventStream_no_env_without_grant {hp st h req d out}
    (empty : h.envGrant = []) (ok : launchEventStream hp st h req d = .ok out) :
    out.injectedEnv = [] := by
  cases e : out.injectedEnv with
  | nil => rfl
  | cons n ns =>
    have mem : n ∈ out.injectedEnv := by simp [e]
    have := (launchEventStream_env_subset_grant ok n mem).1
    simp [empty] at this

theorem launchEventStream_socket_and_bearer {hp st h req d out}
    (ok : launchEventStream hp st h req d = .ok out) :
    out.injectedSocketPath = hp.pluginSocketPath ∧ out.bearerIssued = true ∧ out.ipcProfile = .pluginIpc := by
  obtain ⟨_, _, _, rfl⟩ := launchEventStream_conditions ok
  simp

inductive StreamOutcome where
  | cancelled | deadline | exited (code : Nat) (signaled : Bool) | grantDenied | transientFailure
inductive NextStep where | stop | restartNow | restartAfter (secs : Nat) | failClosed deriving DecidableEq

def nextBackoff (b : Nat) (productive : Bool) : Nat := if productive then 1 else min (2*b) 60

def nextStep (outcome : StreamOutcome) (productive : Bool) (backoff : Nat) : NextStep :=
  match outcome with
  | .cancelled => .stop
  | .deadline => .restartNow
  | .grantDenied => .failClosed
  | .exited 0 false => .restartNow
  | .exited 2 false | .exited 4 false => .failClosed
  | _ => .restartAfter (if productive then 1 else backoff)

theorem nextStep_cancel_stops (p : Bool) (b : Nat) : nextStep .cancelled p b = .stop := rfl
theorem nextStep_exit4_fail_closed (p : Bool) (b : Nat) : nextStep (.exited 4 false) p b = .failClosed := rfl
theorem nextStep_exit2_fail_closed (p : Bool) (b : Nat) : nextStep (.exited 2 false) p b = .failClosed := rfl
theorem nextStep_grant_denied_fail_closed (p : Bool) (b : Nat) : nextStep .grantDenied p b = .failClosed := rfl
theorem nextStep_never_restarts_after_cancel (p : Bool) (b n : Nat) :
    nextStep .cancelled p b ≠ .restartNow ∧ nextStep .cancelled p b ≠ .restartAfter n := by simp [nextStep]
theorem nextBackoff_bounded (b : Nat) (p : Bool) (lo : 1 ≤ b) (_hi : b ≤ 60) :
    1 ≤ nextBackoff b p ∧ nextBackoff b p ≤ 60 := by
  cases p <;> simp [nextBackoff, Nat.le_min, Nat.min_le_right] <;> omega

example : eventHookValid ⟨"relay", ["source.stream"], .stream, .egress,
    ["WEBHOOKY_BASE_URL", "WEBHOOKY_API_KEY", "WEBHOOKY_API_SECRET"], [], 3600⟩ = true := by native_decide
example : eventHookValid ⟨"relay", ["source.stream"], .stream, .egress,
    ["NOKO_PLUGIN_ID"], [], 3600⟩ = false := by native_decide

end NokoSpec.Services.PluginSystem
