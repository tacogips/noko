import Oracle.Groups.ServicesPlatform.Codecs.PluginSystemCatalog

namespace Oracle.Groups.ServicesPlatform.PluginSystem
open Lean Oracle NokoSpec.Services.PluginSystem
private def obj := Json.mkObj
private def s := Json.str
private def unary (key : String) (f : String → Bool) (j : Json) : Except String Json := do
  Codec.object [key] j
  return toJson (f (← j.getObjValAs? String key))
private def pathHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  let a ← j.getObjValAs? String "a"
  let b ← j.getObjValAs? String "b"
  return toJson (pathContains a b)
private def semVerHandler (j : Json) : Except String Json := do
  Codec.object ["a", "b"] j
  let a ← semVerCodec.decode (← j.getObjVal? "a")
  let b ← semVerCodec.decode (← j.getObjVal? "b")
  return toJson (semVerGe a b)
private def version (major minor patch : String) :=
  obj [("major", s major), ("minor", s minor), ("patch", s patch)]
private def scopesHandler (j : Json) : Except String Json := do
  Codec.object ["declared", "ceiling"] j
  let declared ← j.getObjValAs? (List String) "declared"
  let ceiling ← j.getObjValAs? (List String) "ceiling"
  return toJson (effectiveScopes declared ceiling)
private def publishHandler (j : Json) : Except String Json := do
  Codec.object ["destinationApproved", "branchAllowed", "tracking", "allowCreate", "exactBranch", "remote"] j
  let destinationApproved ← j.getObjValAs? Bool "destinationApproved"
  let branchAllowed ← j.getObjValAs? Bool "branchAllowed"
  let tracking ← j.getObjValAs? Bool "tracking"
  let allowCreate ← j.getObjValAs? Bool "allowCreate"
  let exactBranch ← j.getObjValAs? Bool "exactBranch"
  let remote ← publishRemoteCodec.decode (← j.getObjVal? "remote")
  return publishPlanCodec.encode (selectPublishPlan destinationApproved branchAllowed tracking allowCreate exactBranch remote)
private def publishInput (approved exact : Bool) := obj [
  ("destinationApproved", toJson approved), ("branchAllowed", toJson true),
  ("tracking", toJson false), ("allowCreate", toJson true), ("exactBranch", toJson exact),
  ("remote", obj [("kind", s "absent"), ("fields", obj [])])]
private def eventHookHandler (j : Json) : Except String Json := do
  Codec.object ["h"] j
  return toJson (eventHookValid (← eventHookCodec.decode (← j.getObjVal? "h")))
private def eventHookInput (timeout : String) := obj [("h", obj [
  ("name", s "relay"), ("on", toJson (["source.stream"] : List String)),
  ("mode", obj [("kind", s "stream"), ("fields", obj [])]),
  ("network", obj [("kind", s "egress"), ("fields", obj [])]),
  ("envGrant", toJson ([] : List String)), ("declaredHostScopes", toJson ([] : List String)),
  ("timeoutSeconds", s timeout)])]
private def nextStepHandler (j : Json) : Except String Json := do
  Codec.object ["outcome", "productive", "backoff"] j
  let outcome ← streamOutcomeCodec.decode (← j.getObjVal? "outcome")
  let productive ← j.getObjValAs? Bool "productive"
  let backoff ← Codec.u64 (← j.getObjVal? "backoff")
  return nextStepCodec.encode (nextStep outcome productive backoff)
private def variant (kind : String) (fields : Json := obj []) := obj [("kind", s kind), ("fields", fields)]
private def backoffHandler (j : Json) : Except String Json := do
  Codec.object ["b", "productive"] j
  let b ← Codec.u64 (← j.getObjVal? "b")
  let productive ← j.getObjValAs? Bool "productive"
  return Codec.encodeU64 (nextBackoff b productive)
private def overlapHandler (j : Json) : Except String Json := do
  Codec.object ["hp", "p"] j
  let hp ← hostPathsCodec.decode (← j.getObjVal? "hp")
  let p ← j.getObjValAs? String "p"
  return toJson (overlapsReservedOwnerPath hp p)
private def hostPathsExample := obj [
  ("appRoot", s "/app"), ("controlSocketPath", s "/control/socket"),
  ("operatorDir", s "/operator"), ("operatorSecretPath", s "/operator/secret"),
  ("apiAuthDir", s "/api"), ("webAuthDir", s "/web"),
  ("pluginSocketPath", s "/plugin/socket")]
private def launchHandler (j : Json) : Except String Json := do
  Codec.object ["hp", "state"] j
  let hp ← hostPathsCodec.decode (← j.getObjVal? "hp")
  let state ← confinementStateCodec.decode (← j.getObjVal? "state")
  return match launchPlugin hp state with
    | .ok x => obj [("ok", launchedPluginCodec.encode x)]
    | .error e => obj [("error", s e)]
private def launchInput (available : Bool) := obj [("hp", hostPathsExample),
  ("state", obj [("available", toJson available), ("ipcProfile", variant "pluginIpc"),
    ("mountedPaths", toJson ([] : List String))])]
private def authorizeHandler (j : Json) : Except String Json := do
  Codec.object ["_transport", "ctx", "op"] j
  let transport ← hostTransportCodec.decode (← j.getObjVal? "_transport")
  let ctx ← invocationCodec.decode (← j.getObjVal? "ctx")
  let op ← hostOperationCodec.decode (← j.getObjVal? "op")
  return toJson (authorizeHostCall transport ctx op)
private def authContext := obj [("pluginId", s "example"),
  ("effectiveScopes", toJson (["read"] : List String)), ("active", toJson true),
  ("confinementEstablished", toJson true)]
private def authInput (op : Json) := obj [("_transport", variant "pluginSocket"),
  ("ctx", authContext), ("op", op)]
private def dispatchHandler (j : Json) : Except String Json := do
  Codec.object ["registry", "clientKeys", "token"] j
  let items ← (← j.getObjVal? "registry").getArr?
  let registry ← items.toList.mapM registryItemCodec.decode
  let keys ← j.getObjValAs? (List String) "clientKeys"
  let token ← bearerCodec.decode (← j.getObjVal? "token")
  return principalCodec.encode (dispatchHttpBearer registry keys token)
private def extractHandler (j : Json) : Except String Json := do
  Codec.object ["valueFlags", "argv"] j
  let flags ← j.getObjValAs? (List String) "valueFlags"
  let argv ← j.getObjValAs? (List String) "argv"
  return toJson (extractCanonicalSubcommands flags argv)
private def prefixHandler (j : Json) : Except String Json := do
  Codec.object ["prefix", "tokens"] j
  let pre ← j.getObjValAs? (List String) "prefix"
  let tokens ← j.getObjValAs? (List String) "tokens"
  return toJson (isTokenPrefix pre tokens)
private def deniedHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "valueFlags", "cmdName", "finalChildArgv"] j
  let cfg ← pluginExecConfigCodec.decode (← j.getObjVal? "cfg")
  let flags ← j.getObjValAs? (List String) "valueFlags"
  let cmd ← j.getObjValAs? String "cmdName"
  let argv ← j.getObjValAs? (List String) "finalChildArgv"
  return toJson (isDeniedCommand cfg flags cmd argv)
private def configExample (rules : List (List String)) := obj [
  ("deniedCommands", toJson rules), ("sandbox", toJson true),
  ("unsandboxedReleases", toJson ([] : List Json)), ("autoInstall", toJson true)]
private def deniedInput (rules : List (List String)) := obj [
  ("cfg", configExample rules), ("valueFlags", toJson (["--timeout-ms"] : List String)),
  ("cmdName", s "cmd"), ("finalChildArgv", toJson (["--timeout-ms", "5000", "digest"] : List String))]
private def execConfigHandler (j : Json) : Except String Json := do
  Codec.object ["userCfg", "projectCfg", "offlineFlag"] j
  let user ← pluginExecConfigCodec.decode (← j.getObjVal? "userCfg")
  let project ← pluginExecConfigCodec.decode (← j.getObjVal? "projectCfg")
  let offline ← j.getObjValAs? Bool "offlineFlag"
  return pluginExecConfigCodec.encode (effectiveExecConfig user project offline)
private def configInput (offline : Bool) := obj [("userCfg", configExample [["cmd"]]),
  ("projectCfg", configExample []), ("offlineFlag", toJson offline)]
private def manifestExample (id : String) (commands : List Json := []) := obj [
  ("id", s id), ("actions", toJson ([] : List Json)), ("commands", toJson commands),
  ("sandbox", variant "mode" (obj [("value", variant "auto")])),
  ("platforms", toJson ([variant "linuxX64"] : List Json)), ("minNokoVersion", version "1" "0" "0")]
private def commandExample := obj [("name", s "run"), ("pinnedExecutable", s "run"),
  ("declaredHostScopes", toJson ([] : List String)), ("fixedArgs", toJson ([] : List String)), ("timeoutSeconds", s "120")]
private def actionRecord := obj [("id", s "sample"), ("installKind", variant "installed"),
  ("enabled", toJson true), ("sourceDirDeleted", toJson false),
  ("manifest", obj [("id", s "sample"), ("actions", toJson ([obj [("name", s "act"),
    ("workflowIds", toJson (["noko/a"] : List String)), ("pinnedExecutable", s "bin/act"),
    ("declaredHostScopes", toJson (["read"] : List String))]] : List Json)),
    ("commands", toJson ([] : List Json)), ("sandbox", variant "mode" (obj [("value", variant "auto")])),
    ("platforms", toJson ([variant "linuxX64"] : List Json)), ("minNokoVersion", version "1" "0" "0")])]
private def bindingExample := obj [("pluginId", s "sample"), ("action", s "act"),
  ("executable", s "bin/act"), ("scopes", toJson (["read"] : List String))]
private def supportsHandler (j : Json) : Except String Json := do
  Codec.object ["m"] j
  return toJson (supportsCmd (← pluginManifestCodec.decode (← j.getObjVal? "m")))
private def manifestHandler (j : Json) : Except String Json := do
  Codec.object ["platform", "version", "m"] j
  let p ← platformCodec.decode (← j.getObjVal? "platform")
  let v ← semVerCodec.decode (← j.getObjVal? "version")
  let m ← pluginManifestCodec.decode (← j.getObjVal? "m")
  return toJson (manifestValid p v m)
private def validateHandler (j : Json) : Except String Json := do
  Codec.object ["hostPlatform", "hostVer", "m"] j
  let p ← platformCodec.decode (← j.getObjVal? "hostPlatform")
  let v ← semVerCodec.decode (← j.getObjVal? "hostVer")
  let m ← pluginManifestCodec.decode (← j.getObjVal? "m")
  return match validateManifest p v m with
    | .ok x => obj [("ok", pluginManifestCodec.encode x)]
    | .error e => obj [("error", s e)]
private def manifestInput (id : String) := obj [("platform", variant "linuxX64"),
  ("version", version "1" "0" "0"), ("m", manifestExample id)]
private def validateInput (id : String) := obj [("hostPlatform", variant "linuxX64"),
  ("hostVer", version "1" "0" "0"), ("m", manifestExample id)]
private def recordExample (kind : String) := obj [("id", s "sample"), ("installKind", variant kind),
  ("enabled", toJson true), ("sourceDirDeleted", toJson false), ("manifest", manifestExample "sample")]
private def lifecycleHandler (j : Json) : Except String Json := do
  Codec.object ["op", "r"] j
  let op ← lifecycleOpCodec.decode (← j.getObjVal? "op")
  let r ← pluginRecordCodec.decode (← j.getObjVal? "r")
  return match applyLifecycle op r with
    | .ok x => obj [("ok", pluginRecordCodec.encode x)]
    | .error e => obj [("error", s e)]
private def workflowHandler (j : Json) : Except String Json := do
  Codec.object ["reg", "wf", "callerArgs"] j
  let reg ← (← j.getObjVal? "reg").getArr?
  let records ← reg.toList.mapM pluginRecordCodec.decode
  let wf ← j.getObjValAs? String "wf"
  let args ← j.getObjValAs? (List String) "callerArgs"
  return match resolveWorkflowId records wf args with
    | .ok b => obj [("ok", bindingCodec.encode b)]
    | .error e => obj [("error", resolveErrorCodec.encode e)]
private def bindingHandler (j : Json) : Except String Json := do
  Codec.object ["r", "wf"] j
  let r ← pluginRecordCodec.decode (← j.getObjVal? "r")
  let wf ← j.getObjValAs? String "wf"
  return toJson ((actionBindings r wf).map bindingCodec.encode)
private def enabledHandler (j : Json) : Except String Json := do
  Codec.object ["reg", "wf"] j
  let reg ← (← j.getObjVal? "reg").getArr?
  let records ← reg.toList.mapM pluginRecordCodec.decode
  let wf ← j.getObjValAs? String "wf"
  return toJson ((enabledBindings records wf).map bindingCodec.encode)
private def workflowInput (wf : String) := obj [("reg", toJson ([] : List Json)),
  ("wf", s wf), ("callerArgs", toJson ([] : List String))]
private def releaseExample := obj [("origin", variant "defaultCatalog"), ("pluginId", s "sample"),
  ("version", version "1" "0" "0"), ("target", variant "linuxX64"), ("sha256", s "abc")]
private def packageExample (state : Json) (manifestId : String := "sample") := obj [
  ("id", s "sample"), ("scope", variant "user"),
  ("release", obj [("origin", variant "defaultCatalog"), ("pluginId", s "sample"),
    ("version", version "1" "0" "0"), ("target", variant "linuxX64"), ("sha256", s "abc")]),
  ("state", state), ("manifest", manifestExample manifestId)]
private def availableState (suppressed : Bool) := variant "available" (obj [("autoInstallSuppressed", toJson suppressed)])
private def installedState := variant "installed" (obj [("enabled", toJson true), ("generation", s "1")])
private def uninstallHandler (j : Json) : Except String Json := do
  Codec.object ["pkg"] j
  let pkg ← catalogPackageCodec.decode (← j.getObjVal? "pkg")
  return match uninstallCatalogPackage pkg with
    | .ok x => obj [("ok", catalogPackageCodec.encode x)]
    | .error e => obj [("error", s e)]
private def downloadHandler (j : Json) : Except String Json := do
  Codec.object ["hostPlatform", "hostVer", "trustVerified", "digestVerified", "pkg"] j
  let p ← platformCodec.decode (← j.getObjVal? "hostPlatform")
  let v ← semVerCodec.decode (← j.getObjVal? "hostVer")
  let t ← j.getObjValAs? Bool "trustVerified"
  let d ← j.getObjValAs? Bool "digestVerified"
  let pkg ← catalogPackageCodec.decode (← j.getObjVal? "pkg")
  return match downloadCatalogPackage p v t d pkg with
    | .ok x => obj [("ok", catalogPackageCodec.encode x)]
    | .error e => obj [("error", downloadErrorCodec.encode e)]
private def downloadInput (pkg : Json) := obj [("hostPlatform", variant "linuxX64"),
  ("hostVer", version "1" "0" "0"), ("trustVerified", toJson true),
  ("digestVerified", toJson true), ("pkg", pkg)]
private def activeHandler (j : Json) : Except String Json := do
  Codec.object ["pkg"] j
  return toJson (isPackageActiveForExec (← catalogPackageCodec.decode (← j.getObjVal? "pkg")))
private def execPackage (state : Json) := obj [
  ("id", s "sample"), ("scope", variant "user"),
  ("release", obj [("origin", variant "defaultCatalog"), ("pluginId", s "sample"),
    ("version", version "1" "0" "0"), ("target", variant "linuxX64"), ("sha256", s "abc")]),
  ("state", state), ("manifest", manifestExample "sample" [commandExample])]
private def decodePackages (j : Json) : Except String (List CatalogPackage) := do
  let xs ← j.getArr?
  xs.toList.mapM catalogPackageCodec.decode
private def resolveExecHandler (j : Json) : Except String Json := do
  Codec.object ["catalog", "cmdName"] j
  let catalog ← decodePackages (← j.getObjVal? "catalog")
  let cmd ← j.getObjValAs? String "cmdName"
  return match resolveExecTarget catalog cmd with
    | .ok x => obj [("ok", resolvedExecTargetCodec.encode x)]
    | .error e => obj [("error", resolveErrorCodec.encode e)]
private def matchCommandHandler (j : Json) : Except String Json := do
  Codec.object ["pkg", "cmdName"] j
  let pkg ← catalogPackageCodec.decode (← j.getObjVal? "pkg")
  let cmd ← j.getObjValAs? String "cmdName"
  return toJson ((packageCommandMatches pkg cmd).map resolvedExecTargetCodec.encode)
private def unconfinedHandler (j : Json) : Except String Json := do
  Codec.object ["cfg", "pkg"] j
  let cfg ← pluginExecConfigCodec.decode (← j.getObjVal? "cfg")
  let pkg ← catalogPackageCodec.decode (← j.getObjVal? "pkg")
  return toJson (canRunUnconfined cfg pkg)
private def planHandler (j : Json) : Except String Json := do
  Codec.object ["catalog", "hostPlatform", "hostVer", "userCfg", "projectCfg", "offline", "valueFlags", "cmdName", "callerArgs", "trustedReleases", "digestVerifiedReleases", "sandboxAvailable", "ipcHostAvailable"] j
  let catalog ← decodePackages (← j.getObjVal? "catalog")
  let hp ← platformCodec.decode (← j.getObjVal? "hostPlatform")
  let hv ← semVerCodec.decode (← j.getObjVal? "hostVer")
  let u ← pluginExecConfigCodec.decode (← j.getObjVal? "userCfg")
  let p ← pluginExecConfigCodec.decode (← j.getObjVal? "projectCfg")
  let offline ← j.getObjValAs? Bool "offline"
  let vf ← j.getObjValAs? (List String) "valueFlags"
  let cmd ← j.getObjValAs? String "cmdName"
  let args ← j.getObjValAs? (List String) "callerArgs"
  let trusted ← (← j.getObjVal? "trustedReleases").getArr?
  let trustedReleases ← trusted.toList.mapM releaseIdCodec.decode
  let verified ← (← j.getObjVal? "digestVerifiedReleases").getArr?
  let digestVerifiedReleases ← verified.toList.mapM releaseIdCodec.decode
  let sb ← j.getObjValAs? Bool "sandboxAvailable"
  let ipc ← j.getObjValAs? Bool "ipcHostAvailable"
  return match planPluginExec catalog hp hv u p offline vf cmd args (fun r => trustedReleases.contains r) (fun r => digestVerifiedReleases.contains r) sb ipc with
    | .ok x => obj [("ok", execPlanCodec.encode x)]
    | .error e => obj [("error", execPlanErrorCodec.encode e)]
private def planInput (state : Json) := obj [("catalog", toJson ([execPackage state] : List Json)),
  ("hostPlatform", variant "linuxX64"), ("hostVer", version "1" "0" "0"),
  ("userCfg", configExample []), ("projectCfg", configExample []), ("offline", toJson false),
  ("valueFlags", toJson ([] : List String)), ("cmdName", s "run"), ("callerArgs", toJson ([] : List String)),
  ("trustedReleases", toJson ([] : List Json)), ("digestVerifiedReleases", toJson ([] : List Json)),
  ("sandboxAvailable", toJson false), ("ipcHostAvailable", toJson true)]
private def successfulPlanInput := obj [("catalog", toJson ([execPackage (availableState false)] : List Json)),
  ("hostPlatform", variant "linuxX64"), ("hostVer", version "1" "0" "0"),
  ("userCfg", configExample []), ("projectCfg", configExample []), ("offline", toJson false),
  ("valueFlags", toJson ([] : List String)), ("cmdName", s "run"), ("callerArgs", toJson ([] : List String)),
  ("trustedReleases", toJson ([releaseExample] : List Json)), ("digestVerifiedReleases", toJson ([releaseExample] : List Json)),
  ("sandboxAvailable", toJson true), ("ipcHostAvailable", toJson true)]
private def filterHandler (j : Json) : Except String Json := do
  Codec.object ["cmdOnly", "installedOnly", "availableOnly", "pkg"] j
  let c ← j.getObjValAs? Bool "cmdOnly"
  let i ← j.getObjValAs? Bool "installedOnly"
  let a ← j.getObjValAs? Bool "availableOnly"
  let pkg ← catalogPackageCodec.decode (← j.getObjVal? "pkg")
  return toJson (matchesCatalogFilter c i a pkg)
private def searchHandler (j : Json) : Except String Json := do
  Codec.object ["catalog", "cmdOnly", "installedOnly", "availableOnly"] j
  let catalog ← decodePackages (← j.getObjVal? "catalog")
  let c ← j.getObjValAs? Bool "cmdOnly"
  let i ← j.getObjValAs? Bool "installedOnly"
  let a ← j.getObjValAs? Bool "availableOnly"
  return toJson ((searchCatalog catalog c i a).map catalogPackageCodec.encode)
private def filterInput (state : Json) := obj [("cmdOnly", toJson false), ("installedOnly", toJson true),
  ("availableOnly", toJson false), ("pkg", packageExample state)]
private def searchInput (state : Json) := obj [("cmdOnly", toJson false), ("installedOnly", toJson true),
  ("availableOnly", toJson false), ("catalog", toJson ([packageExample state] : List Json))]
private def commandLaunchHandler (j : Json) : Except String Json := do
  Codec.object ["hp", "state", "cmd"] j
  let hp ← hostPathsCodec.decode (← j.getObjVal? "hp")
  let state ← confinementStateCodec.decode (← j.getObjVal? "state")
  let cmd ← commandSpecCodec.decode (← j.getObjVal? "cmd")
  return match launchPluginCommand hp state cmd with
    | .ok x => obj [("ok", launchedCommandCodec.encode x)]
    | .error e => obj [("error", s e)]
private def commandLaunchInput (available : Bool) := obj [("hp", hostPathsExample),
  ("state", obj [("available", toJson available), ("ipcProfile", variant "generalCommand"), ("mountedPaths", toJson ([] : List String))]),
  ("cmd", commandExample)]
private def eventLaunchHandler (j : Json) : Except String Json := do
  Codec.object ["hp", "st", "h", "req", "digestMatches"] j
  let hp ← hostPathsCodec.decode (← j.getObjVal? "hp")
  let st ← confinementStateCodec.decode (← j.getObjVal? "st")
  let h ← eventHookCodec.decode (← j.getObjVal? "h")
  let req ← streamRequestCodec.decode (← j.getObjVal? "req")
  let digest ← j.getObjValAs? Bool "digestMatches"
  return match launchEventStream hp st h req digest with
    | .ok x => obj [("ok", launchedEventStreamCodec.encode x)]
    | .error e => obj [("error", s e)]
private def streamInput (digest : Bool) := obj [("hp", hostPathsExample),
  ("st", obj [("available", toJson true), ("ipcProfile", variant "pluginIpc"), ("mountedPaths", toJson ([] : List String))]),
  ("h", obj [("name", s "relay"), ("on", toJson (["source.stream"] : List String)),
    ("mode", variant "stream"), ("network", variant "egress"), ("envGrant", toJson ([] : List String)),
    ("declaredHostScopes", toJson ([] : List String)), ("timeoutSeconds", s "3600")]),
  ("req", obj [("wantEgress", toJson false), ("envNames", toJson ([] : List String))]), ("digestMatches", toJson digest)]
def entries : List OracleEntry := [
  -- Installed-only includes an installed package and excludes an available package.
  ⟨"Services.PluginSystem", "matchesCatalogFilter", ``matchesCatalogFilter, filterHandler,
    [(filterInput installedState, toJson true), (filterInput (availableState false), toJson false)]⟩,
  -- Search retains the installed item and drops the available item under that filter.
  ⟨"Services.PluginSystem", "searchCatalog", ``searchCatalog, searchHandler,
    [(searchInput installedState, toJson ([packageExample installedState] : List Json)),
     (searchInput (availableState false), toJson ([] : List Json))]⟩,
  -- A confined general command succeeds without a bearer; unavailable confinement is blocked.
  ⟨"Services.PluginSystem", "launchPluginCommand", ``launchPluginCommand, commandLaunchHandler,
    [(commandLaunchInput false, obj [("error", s "policy blocked")]),
     (commandLaunchInput true, obj [("ok", obj [("ipcProfile", variant "generalCommand"), ("injectedSocketPath", toJson (none : Option String)),
       ("bearerIssued", toJson false), ("confinementEstablished", toJson true)])])]⟩,
  -- A matching digest allows the confined stream; a mismatch blocks it.
  ⟨"Services.PluginSystem", "launchEventStream", ``launchEventStream, eventLaunchHandler,
    [(streamInput false, obj [("error", s "policy blocked")]),
     (streamInput true, obj [("ok", obj [("injectedSocketPath", s "/plugin/socket"), ("ipcProfile", variant "pluginIpc"),
       ("bearerIssued", toJson true), ("networkEgress", toJson false), ("injectedEnv", toJson ([] : List String)),
       ("confinementEstablished", toJson true)])])]⟩,

  -- Matching package IDs and command names yield the target; an unknown name has no match.
  ⟨"Services.PluginSystem", "packageCommandMatches", ``packageCommandMatches, matchCommandHandler,
    [(obj [("pkg", execPackage installedState), ("cmdName", s "run")], toJson ([obj [("pkg", execPackage installedState), ("cmd", commandExample)]] : List Json)),
     (obj [("pkg", execPackage installedState), ("cmdName", s "other")], toJson ([] : List Json))]⟩,
  -- Two active matching packages are ambiguous; an empty catalog yields notFound.
  ⟨"Services.PluginSystem", "resolveExecTarget", ``resolveExecTarget, resolveExecHandler,
    [(obj [("catalog", toJson ([execPackage installedState, execPackage installedState] : List Json)), ("cmdName", s "run")], obj [("error", variant "ambiguous")]),
     (obj [("catalog", toJson ([] : List Json)), ("cmdName", s "run")], obj [("error", variant "notFound")])]⟩,
  -- The installed user package fails with sandbox enabled; disabling it and listing its release satisfies all three conditions.
  ⟨"Services.PluginSystem", "canRunUnconfined", ``canRunUnconfined, unconfinedHandler,
    [(obj [("cfg", configExample []), ("pkg", execPackage installedState)], toJson false),
     (obj [("cfg", obj [("deniedCommands", toJson ([] : List (List String))), ("sandbox", toJson false),
       ("unsandboxedReleases", toJson ([releaseExample] : List Json)), ("autoInstall", toJson true)]),
       ("pkg", execPackage installedState)], toJson true)]⟩,
  -- An installed target without a sandbox fails; an available target without trust fails.
  -- With matching trust and digest entries, valid manifest and sandbox, auto-install yields
  -- the release and executable with empty argv, sandbox on, no token, and both install flags true.
  -- oracle-recursion: INST; predicates instantiated as finite allowlists (p7-decisions: higher-order args use instantiated entries)
  ⟨"Services.PluginSystem", "planPluginExec", ``planPluginExec, planHandler,
    [(planInput installedState, obj [("error", variant "sandboxRequiredButUnavailable")]),
     (planInput (availableState false), obj [("error", variant "trustAnchorInvalid")]),
     (successfulPlanInput, obj [("ok", obj [("release", releaseExample), ("pinnedExecutable", s "run"),
       ("finalArgv", toJson ([] : List String)), ("useSandbox", toJson true), ("issuePluginToken", toJson false),
       ("downloaded", toJson true), ("hookFreeInstall", toJson true)])])]⟩,

  -- Installed packages become available with auto-install suppressed; available packages cannot be uninstalled.
  ⟨"Services.PluginSystem", "uninstallCatalogPackage", ``uninstallCatalogPackage, uninstallHandler,
    [(obj [("pkg", packageExample installedState)], obj [("ok", packageExample (availableState true))]),
     (obj [("pkg", packageExample (availableState false))], obj [("error", s "not installed")])]⟩,
  -- An ID mismatch fails and an installed package is rejected. Matching IDs, a valid manifest,
  -- and successful trust and digest checks change available to installed enabled at generation 1.
  ⟨"Services.PluginSystem", "downloadCatalogPackage", ``downloadCatalogPackage, downloadHandler,
    [(downloadInput (packageExample (availableState false) "other"), obj [("error", variant "manifestIdMismatch")]),
     (downloadInput (packageExample installedState), obj [("error", variant "alreadyInstalledOrLinked")]),
     (downloadInput (packageExample (availableState false)), obj [("ok", packageExample installedState)])]⟩,
  -- Enabled installed packages are active; suppressed available packages are not.
  ⟨"Services.PluginSystem", "isPackageActiveForExec", ``isPackageActiveForExec, activeHandler,
    [(obj [("pkg", packageExample installedState)], toJson true),
     (obj [("pkg", packageExample (availableState true))], toJson false)]⟩,

  -- Updating a linked record fails; updating an installed record preserves it.
  ⟨"Services.PluginSystem", "applyLifecycle", ``applyLifecycle, lifecycleHandler,
    [(obj [("op", variant "update"), ("r", recordExample "linked")], obj [("error", s "linked")]),
     (obj [("op", variant "update"), ("r", recordExample "installed")], obj [("ok", recordExample "installed")])]⟩,
  -- No actions yields []; filtering for noko/a retains act and maps its record ID, executable and scopes to the binding.
  ⟨"Services.PluginSystem", "actionBindings", ``actionBindings, bindingHandler,
    [(obj [("r", recordExample "linked"), ("wf", s "noko/a")], toJson ([] : List Json)),
     (obj [("r", actionRecord), ("wf", s "noko/a")], toJson ([bindingExample] : List Json))]⟩,
  -- An empty registry yields []; filtering the enabled sample record and flattening its matching action yields that binding.
  ⟨"Services.PluginSystem", "enabledBindings", ``enabledBindings, enabledHandler,
    [(obj [("reg", toJson ([] : List Json)), ("wf", s "noko/a")], toJson ([] : List Json)),
     (obj [("reg", toJson ([actionRecord] : List Json)), ("wf", s "noko/a")], toJson ([bindingExample] : List Json))]⟩,
  -- Excluded workflows are rejected first; an empty registry yields notFound otherwise.
  ⟨"Services.PluginSystem", "resolveWorkflowId", ``resolveWorkflowId, workflowHandler,
    [(workflowInput "kaiba/run", obj [("error", variant "excluded")]),
     (workflowInput "noko/run", obj [("error", variant "notFound")])]⟩,

  -- A nonempty command list is supported; an empty one is not.
  ⟨"Services.PluginSystem", "supportsCmd", ``supportsCmd, supportsHandler,
    [(obj [("m", manifestExample "sample" [commandExample])], toJson true),
     (obj [("m", manifestExample "sample")], toJson false)]⟩,
  -- The valid identifier and matching host pass; an empty identifier fails.
  ⟨"Services.PluginSystem", "manifestValid", ``manifestValid, manifestHandler,
    [(manifestInput "sample", toJson true), (manifestInput "", toJson false)]⟩,
  -- Validation returns the valid manifest and rejects an empty identifier.
  ⟨"Services.PluginSystem", "validateManifest", ``validateManifest, validateHandler,
    [(validateInput "sample", obj [("ok", manifestExample "sample")]),
     (validateInput "", obj [("error", s "invalid manifest")])]⟩,

  -- The timeout flag and its value are skipped, exposing digest; an empty rule list denies nothing.
  ⟨"Services.PluginSystem", "isDeniedCommand", ``isDeniedCommand, deniedHandler,
    [(deniedInput [["cmd", "digest"]], toJson true), (deniedInput [], toJson false)]⟩,
  -- Online preserves auto-install; offline disables it while retaining the user's denial.
  ⟨"Services.PluginSystem", "effectiveExecConfig", ``effectiveExecConfig, execConfigHandler,
    [(configInput false, configExample [["cmd"]]),
     (configInput true, obj [("deniedCommands", toJson ([["cmd"]] : List (List String))),
       ("sandbox", toJson true), ("unsandboxedReleases", toJson ([] : List Json)), ("autoInstall", toJson false)])]⟩,

  -- Unavailable confinement is blocked; an available isolated socket succeeds.
  ⟨"Services.PluginSystem", "launchPlugin", ``launchPlugin, launchHandler,
    [(launchInput false, obj [("error", s "policy blocked")]),
     (launchInput true, obj [("ok", obj [("injectedSocketPath", s "/plugin/socket"),
       ("ipcProfile", variant "pluginIpc"), ("confinementEstablished", toJson true)])])]⟩,

  -- A separator returns the remaining arguments; a value flag skips its value.
  -- oracle-recursion: STRUCT; bound: argv length; proof: structural
  ⟨"Services.PluginSystem", "extractCanonicalSubcommands", ``extractCanonicalSubcommands, extractHandler,
    [(obj [("valueFlags", toJson ([] : List String)), ("argv", toJson (["--", "x"] : List String))], toJson (["x"] : List String)),
     (obj [("valueFlags", toJson (["--timeout-ms"] : List String)), ("argv", toJson (["--timeout-ms", "5000", "digest"] : List String))], toJson (["digest"] : List String))]⟩,
  -- An empty prefix always matches; a nonempty prefix cannot match no tokens.
  -- oracle-recursion: STRUCT; bound: argv length; proof: structural
  ⟨"Services.PluginSystem", "isTokenPrefix", ``isTokenPrefix, prefixHandler,
    [(obj [("prefix", toJson ([] : List String)), ("tokens", toJson ([] : List String))], toJson true),
     (obj [("prefix", toJson (["a"] : List String)), ("tokens", toJson ([] : List String))], toJson false)]⟩,

  -- An active registry entry authenticates its plugin token; missing tokens always receive 401.
  ⟨"Services.PluginSystem", "dispatchHttpBearer", ``dispatchHttpBearer, dispatchHandler,
    [(obj [("registry", toJson ([obj [("digest", s "d"), ("ctx", authContext)]] : List Json)),
      ("clientKeys", toJson ([] : List String)), ("token", variant "pluginToken" (obj [("digest", s "d")]))],
      variant "plugin" (obj [("ctx", authContext)])),
     (obj [("registry", toJson ([] : List Json)), ("clientKeys", toJson ([] : List String)),
      ("token", variant "missing")], variant "denied401")]⟩,
  -- A confined active plugin with the read grant can access itself; owner control is always denied.
  ⟨"Services.PluginSystem", "authorizeHostCall", ``authorizeHostCall, authorizeHandler,
    [(authInput (variant "scoped" (obj [("targetPlugin", toJson (some "example")), ("reqScope", s "read")])), toJson true),
     (authInput (variant "ownerControl"), toJson false)]⟩,
  -- The operator directory contains its secret; /plugin is disjoint from every reserved path.
  ⟨"Services.PluginSystem", "overlapsReservedOwnerPath", ``overlapsReservedOwnerPath, overlapHandler,
    [(obj [("hp", hostPathsExample), ("p", s "/operator/secret")], toJson true),
     (obj [("hp", hostPathsExample), ("p", s "/plugin")], toJson false)]⟩,
  -- Major components take precedence; equal major and minor compare patch.
  ⟨"Services.PluginSystem", "semVerGe", ``semVerGe, semVerHandler,
    [(obj [("a", version "2" "0" "0"), ("b", version "1" "9" "9")], toJson true),
     (obj [("a", version "1" "2" "2"), ("b", version "1" "2" "3")], toJson false)]⟩,
  -- The kaiba prefix is reserved; the noko prefix is not.
  ⟨"Services.PluginSystem", "isExcludedWorkflowId", ``isExcludedWorkflowId, unary "s" isExcludedWorkflowId,
    [(obj [("s", s "kaiba/run")], toJson true), (obj [("s", s "noko/run")], toJson false)]⟩,
  -- A lowercase identifier is valid; the empty identifier is rejected.
  ⟨"Services.PluginSystem", "validPluginId", ``validPluginId, unary "id" validPluginId,
    [(obj [("id", s "example")], toJson true), (obj [("id", s "")], toJson false)]⟩,
  -- A lowercase slug is valid; a leading dash is rejected.
  ⟨"Services.PluginSystem", "validSlug", ``validSlug, unary "s" validSlug,
    [(obj [("s", s "run-1")], toJson true), (obj [("s", s "-run")], toJson false)]⟩,
  -- The noko namespace is allowed; the kaiba namespace is excluded.
  ⟨"Services.PluginSystem", "validWorkflowId", ``validWorkflowId, unary "s" validWorkflowId,
    [(obj [("s", s "noko/run")], toJson true), (obj [("s", s "kaiba/run")], toJson false)]⟩,
  -- A relative executable is allowed; parent traversal is rejected.
  ⟨"Services.PluginSystem", "validExecutable", ``validExecutable, unary "s" validExecutable,
    [(obj [("s", s "bin/run")], toJson true), (obj [("s", s "../run")], toJson false)]⟩,
  -- The reserved prefixes include apple, kaiba, and monja; run matches none of them.
  ⟨"Services.PluginSystem", "isExcludedCommandName", ``isExcludedCommandName, unary "s" isExcludedCommandName,
    [(obj [("s", s "apple")], toJson true), (obj [("s", s "run")], toJson false)]⟩,
  -- An absolute path is canonical; a parent component is rejected.
  ⟨"Services.PluginSystem", "canonicalPath", ``canonicalPath, unary "p" canonicalPath,
    [(obj [("p", s "/a")], toJson true), (obj [("p", s "/a/../b")], toJson false)]⟩,
  -- A slash-delimited child is contained; a similarly prefixed sibling is not.
  ⟨"Services.PluginSystem", "pathContains", ``pathContains, pathHandler,
    [(obj [("a", s "/a"), ("b", s "/a/b")], toJson true),
     (obj [("a", s "/a"), ("b", s "/ab")], toJson false)]⟩,
  -- Intersection preserves declared order; an empty ceiling grants nothing.
  ⟨"Services.PluginSystem", "effectiveScopes", ``effectiveScopes, scopesHandler,
    [(obj [("declared", toJson (["read", "write"] : List String)), ("ceiling", toJson (["read"] : List String))], toJson (["read"] : List String)),
     (obj [("declared", toJson (["read"] : List String)), ("ceiling", toJson ([] : List String))], toJson ([] : List String))]⟩,
  -- Unproductive backoff doubles and caps at 60; productive resets it to 1.
  ⟨"Services.PluginSystem", "nextBackoff", ``nextBackoff, backoffHandler,
    [(obj [("b", s "5"), ("productive", toJson false)], s "10"),
     (obj [("b", s "18446744073709551615"), ("productive", toJson false)], s "60"),
     (obj [("b", s "60"), ("productive", toJson true)], s "1")]⟩,
  -- Stream hooks require source.stream and a timeout between 1 and 86400 seconds.
  ⟨"Services.PluginSystem", "eventHookValid", ``eventHookValid, eventHookHandler,
    [(eventHookInput "3600", toJson true), (eventHookInput "0", toJson false)]⟩,
  -- An approved exact creation gets an absent lease; a non-exact branch is refused.
  ⟨"Services.PluginSystem", "selectPublishPlan", ``selectPublishPlan, publishHandler,
    [(publishInput true true, variant "createWithAbsentLease"),
     (publishInput true false, variant "refuse")]⟩,
  -- Cancellation stops immediately; a transient productive run restarts after one second.
  ⟨"Services.PluginSystem", "nextStep", ``nextStep, nextStepHandler,
    [(obj [("outcome", variant "cancelled"), ("productive", toJson false), ("backoff", s "10")], variant "stop"),
     (obj [("outcome", variant "transientFailure"), ("productive", toJson true), ("backoff", s "10")], variant "restartAfter" (obj [("secs", s "1")]))]⟩,
  -- The plugin identity variable is reserved; an unrelated custom name is allowed.
  ⟨"Services.PluginSystem", "reservedEnvName", ``reservedEnvName, unary "n" reservedEnvName,
    [(obj [("n", s "NOKO_PLUGIN_ID")], toJson true), (obj [("n", s "CUSTOM")], toJson false)]⟩]
end Oracle.Groups.ServicesPlatform.PluginSystem
