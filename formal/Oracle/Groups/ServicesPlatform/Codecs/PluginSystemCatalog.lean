import Oracle.Groups.ServicesPlatform.Codecs.PluginSystem

namespace Oracle.Groups.ServicesPlatform.PluginSystem
open Lean Oracle NokoSpec.Services.PluginSystem

def platformCodec : Codec.ObjectCodec Platform :=
  Codec.variant (fun x => (match x with
    | .darwinArm64 => "darwinArm64" | .darwinX64 => "darwinX64"
    | .linuxArm64 => "linuxArm64" | .linuxX64 => "linuxX64", Json.mkObj [])) [
    ⟨"darwinArm64", [], fun _ => pure .darwinArm64⟩, ⟨"darwinX64", [], fun _ => pure .darwinX64⟩,
    ⟨"linuxArm64", [], fun _ => pure .linuxArm64⟩, ⟨"linuxX64", [], fun _ => pure .linuxX64⟩]
def catalogOriginCodec : Codec.ObjectCodec CatalogOrigin :=
  Codec.variant (fun x => match x with
    | .defaultCatalog => ("defaultCatalog", Json.mkObj [])
    | .localSource => ("localSource", Json.mkObj [])
    | .customRegistry name => ("customRegistry", Json.mkObj [("name", toJson name)])) [
    ⟨"defaultCatalog", [], fun _ => pure .defaultCatalog⟩,
    ⟨"localSource", [], fun _ => pure .localSource⟩,
    ⟨"customRegistry", ["name"], fun j => do return .customRegistry (← j.getObjValAs? String "name")⟩]
def releaseIdCodec : Codec.ObjectCodec ReleaseId :=
  Codec.struct [⟨"origin", fun x => catalogOriginCodec.encode x.origin⟩,
    ⟨"pluginId", fun x => toJson x.pluginId⟩, ⟨"version", fun x => semVerCodec.encode x.version⟩,
    ⟨"target", fun x => platformCodec.encode x.target⟩, ⟨"sha256", fun x => toJson x.sha256⟩] fun j => do
      return ⟨← catalogOriginCodec.decode (← j.getObjVal? "origin"), ← j.getObjValAs? String "pluginId",
        ← semVerCodec.decode (← j.getObjVal? "version"), ← platformCodec.decode (← j.getObjVal? "target"),
        ← j.getObjValAs? String "sha256"⟩
def pluginExecConfigCodec : Codec.ObjectCodec PluginExecConfig :=
  Codec.struct [⟨"deniedCommands", fun x => toJson x.deniedCommands⟩,
    ⟨"sandbox", fun x => toJson x.sandbox⟩,
    ⟨"unsandboxedReleases", fun x => toJson (x.unsandboxedReleases.map releaseIdCodec.encode)⟩,
    ⟨"autoInstall", fun x => toJson x.autoInstall⟩] fun j => do
      let releases ← (← j.getObjVal? "unsandboxedReleases").getArr?
      return ⟨← j.getObjValAs? (List (List String)) "deniedCommands", ← j.getObjValAs? Bool "sandbox",
        ← releases.toList.mapM releaseIdCodec.decode, ← j.getObjValAs? Bool "autoInstall"⟩
def sandboxModeCodec : Codec.ObjectCodec SandboxMode :=
  Codec.variant (fun x => (match x with
    | .auto => "auto" | .seatbelt => "seatbelt" | .bubblewrap => "bubblewrap" | .container => "container", Json.mkObj [])) [
    ⟨"auto", [], fun _ => pure .auto⟩, ⟨"seatbelt", [], fun _ => pure .seatbelt⟩,
    ⟨"bubblewrap", [], fun _ => pure .bubblewrap⟩, ⟨"container", [], fun _ => pure .container⟩]
def manifestSandboxCodec : Codec.ObjectCodec ManifestSandboxField :=
  Codec.variant (fun x => match x with
    | .mode value => ("mode", Json.mkObj [("value", sandboxModeCodec.encode value)])
    | .noneRejected => ("noneRejected", Json.mkObj [])) [
    ⟨"mode", ["value"], fun j => do return .mode (← sandboxModeCodec.decode (← j.getObjVal? "value"))⟩,
    ⟨"noneRejected", [], fun _ => pure .noneRejected⟩]
def actionSpecCodec : Codec.ObjectCodec ActionSpec :=
  Codec.struct [⟨"name", fun x => toJson x.name⟩, ⟨"workflowIds", fun x => toJson x.workflowIds⟩,
    ⟨"pinnedExecutable", fun x => toJson x.pinnedExecutable⟩, ⟨"declaredHostScopes", fun x => toJson x.declaredHostScopes⟩] fun j => do
      return ⟨← j.getObjValAs? String "name", ← j.getObjValAs? (List String) "workflowIds",
        ← j.getObjValAs? String "pinnedExecutable", ← j.getObjValAs? (List String) "declaredHostScopes"⟩
def commandSpecCodec : Codec.ObjectCodec CommandSpec :=
  Codec.struct [⟨"name", fun x => toJson x.name⟩, ⟨"pinnedExecutable", fun x => toJson x.pinnedExecutable⟩,
    ⟨"declaredHostScopes", fun x => toJson x.declaredHostScopes⟩, ⟨"fixedArgs", fun x => toJson x.fixedArgs⟩,
    ⟨"timeoutSeconds", fun x => Codec.encodeU64 x.timeoutSeconds⟩] fun j => do
      return ⟨← j.getObjValAs? String "name", ← j.getObjValAs? String "pinnedExecutable",
        ← j.getObjValAs? (List String) "declaredHostScopes", ← j.getObjValAs? (List String) "fixedArgs",
        ← Codec.u64 (← j.getObjVal? "timeoutSeconds")⟩
def pluginManifestCodec : Codec.ObjectCodec PluginManifest :=
  Codec.struct [⟨"id", fun x => toJson x.id⟩, ⟨"actions", fun x => toJson (x.actions.map actionSpecCodec.encode)⟩,
    ⟨"commands", fun x => toJson (x.commands.map commandSpecCodec.encode)⟩,
    ⟨"sandbox", fun x => manifestSandboxCodec.encode x.sandbox⟩,
    ⟨"platforms", fun x => toJson (x.platforms.map platformCodec.encode)⟩,
    ⟨"minNokoVersion", fun x => semVerCodec.encode x.minNokoVersion⟩] fun j => do
      let actions ← (← j.getObjVal? "actions").getArr?
      let commands ← (← j.getObjVal? "commands").getArr?
      let platforms ← (← j.getObjVal? "platforms").getArr?
      return ⟨← j.getObjValAs? String "id", ← actions.toList.mapM actionSpecCodec.decode,
        ← commands.toList.mapM commandSpecCodec.decode, ← manifestSandboxCodec.decode (← j.getObjVal? "sandbox"),
        ← platforms.toList.mapM platformCodec.decode, ← semVerCodec.decode (← j.getObjVal? "minNokoVersion")⟩
def installKindCodec : Codec.ObjectCodec InstallKind :=
  Codec.variant (fun x => (match x with | .installed => "installed" | .linked => "linked", Json.mkObj [])) [
    ⟨"installed", [], fun _ => pure .installed⟩, ⟨"linked", [], fun _ => pure .linked⟩]
def lifecycleOpCodec : Codec.ObjectCodec LifecycleOp :=
  Codec.variant (fun x => (match x with | .install => "install" | .uninstall => "uninstall" | .update => "update" | .link => "link" | .unlink => "unlink" | .enable => "enable" | .disable => "disable", Json.mkObj [])) [
    ⟨"install", [], fun _ => pure .install⟩, ⟨"uninstall", [], fun _ => pure .uninstall⟩,
    ⟨"update", [], fun _ => pure .update⟩, ⟨"link", [], fun _ => pure .link⟩,
    ⟨"unlink", [], fun _ => pure .unlink⟩, ⟨"enable", [], fun _ => pure .enable⟩,
    ⟨"disable", [], fun _ => pure .disable⟩]
def pluginRecordCodec : Codec.ObjectCodec PluginRecord :=
  Codec.struct [⟨"id", fun x => toJson x.id⟩, ⟨"installKind", fun x => installKindCodec.encode x.installKind⟩,
    ⟨"enabled", fun x => toJson x.enabled⟩, ⟨"sourceDirDeleted", fun x => toJson x.sourceDirDeleted⟩,
    ⟨"manifest", fun x => pluginManifestCodec.encode x.manifest⟩] fun j => do
      return ⟨← j.getObjValAs? String "id", ← installKindCodec.decode (← j.getObjVal? "installKind"),
        ← j.getObjValAs? Bool "enabled", ← j.getObjValAs? Bool "sourceDirDeleted",
        ← pluginManifestCodec.decode (← j.getObjVal? "manifest")⟩
def resolveErrorCodec : Codec.ObjectCodec ResolveError :=
  Codec.variant (fun x => (match x with | .excluded => "excluded" | .notFound => "notFound" | .disabled => "disabled" | .ambiguous => "ambiguous", Json.mkObj [])) [
    ⟨"excluded", [], fun _ => pure .excluded⟩, ⟨"notFound", [], fun _ => pure .notFound⟩,
    ⟨"disabled", [], fun _ => pure .disabled⟩, ⟨"ambiguous", [], fun _ => pure .ambiguous⟩]
def bindingCodec : Codec.ObjectCodec Binding :=
  Codec.struct [⟨"pluginId", fun x => toJson x.1⟩, ⟨"action", fun x => toJson x.2.1⟩,
    ⟨"executable", fun x => toJson x.2.2.1⟩, ⟨"scopes", fun x => toJson x.2.2.2⟩] fun j => do
      return (← j.getObjValAs? String "pluginId", ← j.getObjValAs? String "action",
        ← j.getObjValAs? String "executable", ← j.getObjValAs? (List String) "scopes")
def installScopeCodec : Codec.ObjectCodec InstallScope :=
  Codec.variant (fun x => (match x with | .user => "user" | .project => "project", Json.mkObj [])) [
    ⟨"user", [], fun _ => pure .user⟩, ⟨"project", [], fun _ => pure .project⟩]
def packageStateCodec : Codec.ObjectCodec PackageInstallState :=
  Codec.variant (fun x => match x with
    | .available suppressed => ("available", Json.mkObj [("autoInstallSuppressed", toJson suppressed)])
    | .installed enabled generation => ("installed", Json.mkObj [("enabled", toJson enabled), ("generation", Codec.encodeU64 generation)])
    | .linked enabled => ("linked", Json.mkObj [("enabled", toJson enabled)])) [
    ⟨"available", ["autoInstallSuppressed"], fun j => do return .available (← j.getObjValAs? Bool "autoInstallSuppressed")⟩,
    ⟨"installed", ["enabled", "generation"], fun j => do return .installed (← j.getObjValAs? Bool "enabled") (← Codec.u64 (← j.getObjVal? "generation"))⟩,
    ⟨"linked", ["enabled"], fun j => do return .linked (← j.getObjValAs? Bool "enabled")⟩]
def catalogPackageCodec : Codec.ObjectCodec CatalogPackage :=
  Codec.struct [⟨"id", fun x => toJson x.id⟩, ⟨"scope", fun x => installScopeCodec.encode x.scope⟩,
    ⟨"release", fun x => releaseIdCodec.encode x.release⟩, ⟨"state", fun x => packageStateCodec.encode x.state⟩,
    ⟨"manifest", fun x => pluginManifestCodec.encode x.manifest⟩] fun j => do
      return ⟨← j.getObjValAs? String "id", ← installScopeCodec.decode (← j.getObjVal? "scope"),
        ← releaseIdCodec.decode (← j.getObjVal? "release"), ← packageStateCodec.decode (← j.getObjVal? "state"),
        ← pluginManifestCodec.decode (← j.getObjVal? "manifest")⟩
def downloadErrorCodec : Codec.ObjectCodec DownloadError :=
  Codec.variant (fun x => (match x with
    | .alreadyInstalledOrLinked => "alreadyInstalledOrLinked" | .manifestIdMismatch => "manifestIdMismatch"
    | .trustAnchorInvalid => "trustAnchorInvalid" | .checksumMismatch => "checksumMismatch"
    | .platformUnsupported => "platformUnsupported", Json.mkObj [])) [
    ⟨"alreadyInstalledOrLinked", [], fun _ => pure .alreadyInstalledOrLinked⟩,
    ⟨"manifestIdMismatch", [], fun _ => pure .manifestIdMismatch⟩,
    ⟨"trustAnchorInvalid", [], fun _ => pure .trustAnchorInvalid⟩,
    ⟨"checksumMismatch", [], fun _ => pure .checksumMismatch⟩,
    ⟨"platformUnsupported", [], fun _ => pure .platformUnsupported⟩]
def resolvedExecTargetCodec : Codec.ObjectCodec ResolvedExecTarget :=
  Codec.struct [⟨"pkg", fun x => catalogPackageCodec.encode x.pkg⟩, ⟨"cmd", fun x => commandSpecCodec.encode x.cmd⟩] fun j => do
    return ⟨← catalogPackageCodec.decode (← j.getObjVal? "pkg"), ← commandSpecCodec.decode (← j.getObjVal? "cmd")⟩
def execPlanErrorCodec : Codec.ObjectCodec ExecPlanError :=
  Codec.variant (fun x => match x with
    | .deniedByConfig => ("deniedByConfig", Json.mkObj [])
    | .resolution err => ("resolution", Json.mkObj [("err", resolveErrorCodec.encode err)])
    | .ipcHostUnavailable => ("ipcHostUnavailable", Json.mkObj [])
    | .installBlocked => ("installBlocked", Json.mkObj [])
    | .trustAnchorInvalid => ("trustAnchorInvalid", Json.mkObj [])
    | .checksumMismatch => ("checksumMismatch", Json.mkObj [])
    | .sandboxRequiredButUnavailable => ("sandboxRequiredButUnavailable", Json.mkObj [])) [
    ⟨"deniedByConfig", [], fun _ => pure .deniedByConfig⟩,
    ⟨"resolution", ["err"], fun j => do return .resolution (← resolveErrorCodec.decode (← j.getObjVal? "err"))⟩,
    ⟨"ipcHostUnavailable", [], fun _ => pure .ipcHostUnavailable⟩,
    ⟨"installBlocked", [], fun _ => pure .installBlocked⟩,
    ⟨"trustAnchorInvalid", [], fun _ => pure .trustAnchorInvalid⟩,
    ⟨"checksumMismatch", [], fun _ => pure .checksumMismatch⟩,
    ⟨"sandboxRequiredButUnavailable", [], fun _ => pure .sandboxRequiredButUnavailable⟩]
def execPlanCodec : Codec.ObjectCodec ExecPlan :=
  Codec.struct [⟨"release", fun x => releaseIdCodec.encode x.release⟩,
    ⟨"pinnedExecutable", fun x => toJson x.pinnedExecutable⟩, ⟨"finalArgv", fun x => toJson x.finalArgv⟩,
    ⟨"useSandbox", fun x => toJson x.useSandbox⟩, ⟨"issuePluginToken", fun x => toJson x.issuePluginToken⟩,
    ⟨"downloaded", fun x => toJson x.downloaded⟩, ⟨"hookFreeInstall", fun x => toJson x.hookFreeInstall⟩] fun j => do
      return ⟨← releaseIdCodec.decode (← j.getObjVal? "release"), ← j.getObjValAs? String "pinnedExecutable",
        ← j.getObjValAs? (List String) "finalArgv", ← j.getObjValAs? Bool "useSandbox",
        ← j.getObjValAs? Bool "issuePluginToken", ← j.getObjValAs? Bool "downloaded", ← j.getObjValAs? Bool "hookFreeInstall"⟩
def launchedCommandCodec : Codec.ObjectCodec LaunchedCommand :=
  Codec.struct [⟨"ipcProfile", fun x => sandboxIpcProfileCodec.encode x.ipcProfile⟩,
    ⟨"injectedSocketPath", fun x => toJson x.injectedSocketPath⟩, ⟨"bearerIssued", fun x => toJson x.bearerIssued⟩,
    ⟨"confinementEstablished", fun x => toJson x.confinementEstablished⟩] fun j => do
      return ⟨← sandboxIpcProfileCodec.decode (← j.getObjVal? "ipcProfile"), ← j.getObjValAs? (Option String) "injectedSocketPath",
        ← j.getObjValAs? Bool "bearerIssued", ← j.getObjValAs? Bool "confinementEstablished"⟩
def streamRequestCodec : Codec.ObjectCodec StreamRequest :=
  Codec.struct [⟨"wantEgress", fun x => toJson x.wantEgress⟩, ⟨"envNames", fun x => toJson x.envNames⟩] fun j => do
    return ⟨← j.getObjValAs? Bool "wantEgress", ← j.getObjValAs? (List String) "envNames"⟩
def launchedEventStreamCodec : Codec.ObjectCodec LaunchedEventStream :=
  Codec.struct [⟨"injectedSocketPath", fun x => toJson x.injectedSocketPath⟩, ⟨"ipcProfile", fun x => sandboxIpcProfileCodec.encode x.ipcProfile⟩,
    ⟨"bearerIssued", fun x => toJson x.bearerIssued⟩, ⟨"networkEgress", fun x => toJson x.networkEgress⟩,
    ⟨"injectedEnv", fun x => toJson x.injectedEnv⟩, ⟨"confinementEstablished", fun x => toJson x.confinementEstablished⟩] fun j => do
      return ⟨← j.getObjValAs? String "injectedSocketPath", ← sandboxIpcProfileCodec.decode (← j.getObjVal? "ipcProfile"),
        ← j.getObjValAs? Bool "bearerIssued", ← j.getObjValAs? Bool "networkEgress",
        ← j.getObjValAs? (List String) "injectedEnv", ← j.getObjValAs? Bool "confinementEstablished"⟩
end Oracle.Groups.ServicesPlatform.PluginSystem
