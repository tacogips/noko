import Oracle.Entry

namespace Oracle.Groups.ServicesAdmission.ServerAuthSandbox
open Lean Oracle NokoSpec.Services.ServerAuthSandbox

def scopeCodec : Codec.ObjectCodec ApiScope := Codec.variant
  (fun x => (match x with | .read => "read" | .operate => "operate" | .admin => "admin", Json.mkObj []))
  [{kind := "read", keys := [], decode := fun _ => pure .read},
   {kind := "operate", keys := [], decode := fun _ => pure .operate},
   {kind := "admin", keys := [], decode := fun _ => pure .admin}]

def rootCodec : Codec.ObjectCodec RootKind := Codec.variant
  (fun x => (match x with | .query => "query" | .mutation => "mutation", Json.mkObj []))
  [{kind := "query", keys := [], decode := fun _ => pure .query},
   {kind := "mutation", keys := [], decode := fun _ => pure .mutation}]

def tierCodec : Codec.ObjectCodec PluginTier := Codec.variant
  (fun x => (match x with | .read => "read" | .write => "write" | .admin => "admin", Json.mkObj []))
  [{kind := "read", keys := [], decode := fun _ => pure .read},
   {kind := "write", keys := [], decode := fun _ => pure .write},
   {kind := "admin", keys := [], decode := fun _ => pure .admin}]

def networkCodec : Codec.ObjectCodec AppleNetwork := Codec.variant
  (fun x => (match x with | .denied => "denied" | .egress => "egress", Json.mkObj []))
  [{kind := "denied", keys := [], decode := fun _ => pure .denied},
   {kind := "egress", keys := [], decode := fun _ => pure .egress}]

def settlementCodec : Codec.ObjectCodec AppleSettlement := Codec.variant
  (fun x => (match x with | .removed => "removed" | .retained => "retained", Json.mkObj []))
  [{kind := "removed", keys := [], decode := fun _ => pure .removed},
   {kind := "retained", keys := [], decode := fun _ => pure .retained}]

def backendCodec : Codec.ObjectCodec SandboxBackend := Codec.variant
  (fun x => (match x with | .auto => "auto" | .seatbelt => "seatbelt" | .bubblewrap => "bubblewrap" | .container => "container", Json.mkObj []))
  [{kind := "auto", keys := [], decode := fun _ => pure .auto},
   {kind := "seatbelt", keys := [], decode := fun _ => pure .seatbelt},
   {kind := "bubblewrap", keys := [], decode := fun _ => pure .bubblewrap},
   {kind := "container", keys := [], decode := fun _ => pure .container}]

def osCodec : Codec.ObjectCodec HostOs := Codec.variant
  (fun x => (match x with | .macos => "macos" | .linux => "linux" | .other => "other", Json.mkObj []))
  [{kind := "macos", keys := [], decode := fun _ => pure .macos},
   {kind := "linux", keys := [], decode := fun _ => pure .linux},
   {kind := "other", keys := [], decode := fun _ => pure .other}]

def runtimeCodec : Codec.ObjectCodec ContainerRuntime := Codec.variant
  (fun x => (match x with | .docker => "docker" | .podman => "podman" | .appleContainer => "appleContainer", Json.mkObj []))
  [{kind := "docker", keys := [], decode := fun _ => pure .docker},
   {kind := "podman", keys := [], decode := fun _ => pure .podman},
   {kind := "appleContainer", keys := [], decode := fun _ => pure .appleContainer}]

def profileCodec : Codec.ObjectCodec SandboxIpcProfile := Codec.variant
  (fun x => (match x with | .generalCommand => "generalCommand" | .pluginIpc => "pluginIpc" | .browser => "browser", Json.mkObj []))
  [{kind := "generalCommand", keys := [], decode := fun _ => pure .generalCommand},
   {kind := "pluginIpc", keys := [], decode := fun _ => pure .pluginIpc},
   {kind := "browser", keys := [], decode := fun _ => pure .browser}]

def sessionCodec : Codec.ObjectCodec Session := Codec.struct
  [{name := "id", encode := fun x => toJson x.id},
   {name := "user", encode := fun x => toJson x.user},
   {name := "credential", encode := fun x => toJson x.credential}]
  (fun j => do return ⟨← j.getObjValAs? String "id", ← j.getObjValAs? String "user", ← j.getObjValAs? String "credential"⟩)

def stateCodec : Codec.ObjectCodec PasskeyState := Codec.struct
  [{name := "ceremonies", encode := fun x => toJson x.ceremonies},
   {name := "deviceCodes", encode := fun x => toJson x.deviceCodes},
   {name := "sessions", encode := fun x => Codec.encodeList sessionCodec.encode x.sessions},
   {name := "revokedUsers", encode := fun x => toJson x.revokedUsers},
   {name := "revokedCreds", encode := fun x => toJson x.revokedCreds}]
  (fun j => do return ⟨← j.getObjValAs? (List String) "ceremonies", ← j.getObjValAs? (List String) "deviceCodes",
    ← Codec.list sessionCodec.decode (← j.getObjVal? "sessions"), ← j.getObjValAs? (List String) "revokedUsers",
    ← j.getObjValAs? (List String) "revokedCreds"⟩)

def pluginPolicyCodec : Codec.ObjectCodec SandboxPluginBinaryPolicy := Codec.struct
  [{name := "allowedExecutables", encode := fun x => Codec.encodeOptional (fun xs => toJson xs) x.allowedExecutables},
   {name := "deniedExecutables", encode := fun x => toJson x.deniedExecutables},
   {name := "maxTier", encode := fun x => Codec.encodeOptional tierCodec.encode x.maxTier}]
  (fun j => do return ⟨← Codec.optional (fromJson? (α := List String)) (← j.getObjVal? "allowedExecutables"),
    ← j.getObjValAs? (List String) "deniedExecutables", ← Codec.optional tierCodec.decode (← j.getObjVal? "maxTier")⟩)

def enforcementCodec : Codec.ObjectCodec SandboxBinaryEnforcement := Codec.struct
  [{name := "backend", encode := fun x => backendCodec.encode x.backend},
   {name := "envPolicy", encode := fun x => pluginPolicyCodec.encode x.envPolicy},
   {name := "nodePolicy", encode := fun x => pluginPolicyCodec.encode x.nodePolicy},
   {name := "writableNoExec", encode := fun x => toJson x.writableNoExec},
   {name := "autoInstallEnabled", encode := fun x => toJson x.autoInstallEnabled}]
  (fun j => do return ⟨← backendCodec.decode (← j.getObjVal? "backend"),
    ← pluginPolicyCodec.decode (← j.getObjVal? "envPolicy"), ← pluginPolicyCodec.decode (← j.getObjVal? "nodePolicy"),
    ← j.getObjValAs? Bool "writableNoExec", ← j.getObjValAs? Bool "autoInstallEnabled"⟩)

def cliCodec : Codec.ObjectCodec AppleCliFacts := Codec.struct
  [{name := "absolute", encode := fun x => toJson x.absolute}, {name := "machO", encode := fun x => toJson x.machO},
   {name := "ownerTrusted", encode := fun x => toJson x.ownerTrusted}, {name := "fileWritableByOthers", encode := fun x => toJson x.fileWritableByOthers},
   {name := "ancestorWritableByOthers", encode := fun x => toJson x.ancestorWritableByOthers}, {name := "versionAllowed", encode := fun x => toJson x.versionAllowed}]
  (fun j => do return ⟨← j.getObjValAs? Bool "absolute", ← j.getObjValAs? Bool "machO", ← j.getObjValAs? Bool "ownerTrusted",
    ← j.getObjValAs? Bool "fileWritableByOthers", ← j.getObjValAs? Bool "ancestorWritableByOthers", ← j.getObjValAs? Bool "versionAllowed"⟩)
def admissionCodec : Codec.ObjectCodec AppleAdmission := Codec.struct
  [{name := "cli", encode := fun x => cliCodec.encode x.cli}, {name := "identity", encode := fun x => Codec.encodeU64 x.identity},
   {name := "custodyHeld", encode := fun x => toJson x.custodyHeld}]
  (fun j => do return ⟨← cliCodec.decode (← j.getObjVal? "cli"), ← Codec.u64 (← j.getObjVal? "identity"), ← j.getObjValAs? Bool "custodyHeld"⟩)
def outcomeCodec : Codec.ObjectCodec DispatchOutcome := Codec.variant
  (fun x => match x with
    | .launched rt => ("launched", Json.mkObj [("rt", runtimeCodec.encode rt)])
    | .guardFailure code => ("guardFailure", Json.mkObj [("code", Codec.encodeU64 code)]))
  [{kind := "launched", keys := ["rt"], decode := fun j => do return .launched (← runtimeCodec.decode (← j.getObjVal? "rt"))},
   {kind := "guardFailure", keys := ["code"], decode := fun j => do return .guardFailure (← Codec.u64 (← j.getObjVal? "code"))}]
def selectedCodec : Codec.ObjectCodec SelectedOp := Codec.struct
  [{name := "selectedRoot", encode := fun x => rootCodec.encode x.selectedRoot}, {name := "selectedFields", encode := fun x => toJson x.selectedFields},
   {name := "hasUnselectedReportAttempt", encode := fun x => toJson x.hasUnselectedReportAttempt}]
  (fun j => do return ⟨← rootCodec.decode (← j.getObjVal? "selectedRoot"), ← j.getObjValAs? (List String) "selectedFields", ← j.getObjValAs? Bool "hasUnselectedReportAttempt"⟩)

def methodCodec : Codec.ObjectCodec HttpMethod := Codec.variant
  (fun x => (match x with | .get => "get" | .head => "head" | .other => "other", Json.mkObj []))
  [{kind := "get", keys := [], decode := fun _ => pure .get}, {kind := "head", keys := [], decode := fun _ => pure .head},
   {kind := "other", keys := [], decode := fun _ => pure .other}]
def gateCodec : Codec.ObjectCodec RequestGate := Codec.struct
  [{name := "method", encode := fun x => methodCodec.encode x.method}, {name := "browser", encode := fun x => toJson x.browser},
   {name := "hostValid", encode := fun x => toJson x.hostValid}, {name := "originValid", encode := fun x => toJson x.originValid},
   {name := "csrfValid", encode := fun x => toJson x.csrfValid}, {name := "jsonContentType", encode := fun x => toJson x.jsonContentType},
   {name := "decodedComponents", encode := fun x => toJson x.decodedComponents}]
  (fun j => do return ⟨← methodCodec.decode (← j.getObjVal? "method"), ← j.getObjValAs? Bool "browser",
    ← j.getObjValAs? Bool "hostValid", ← j.getObjValAs? Bool "originValid", ← j.getObjValAs? Bool "csrfValid",
    ← j.getObjValAs? Bool "jsonContentType", ← j.getObjValAs? (List String) "decodedComponents"⟩)
def bearerCodec : Codec.ObjectCodec BearerToken := Codec.variant
  (fun x => match x with
    | .pluginToken id => ("pluginToken", Json.mkObj [("id", toJson id)])
    | .clientKey id => ("clientKey", Json.mkObj [("id", toJson id)])
    | .none => ("none", Json.mkObj []))
  [{kind := "pluginToken", keys := ["id"], decode := fun j => do return .pluginToken (← j.getObjValAs? String "id")},
   {kind := "clientKey", keys := ["id"], decode := fun j => do return .clientKey (← j.getObjValAs? String "id")},
   {kind := "none", keys := [], decode := fun _ => pure .none}]
def principalCodec : Codec.ObjectCodec Principal := Codec.variant
  (fun x => (match x with | .plugin => "plugin" | .client => "client" | .anonymous => "anonymous" | .denied401 => "denied401", Json.mkObj []))
  [{kind := "plugin", keys := [], decode := fun _ => pure .plugin}, {kind := "client", keys := [], decode := fun _ => pure .client},
   {kind := "anonymous", keys := [], decode := fun _ => pure .anonymous}, {kind := "denied401", keys := [], decode := fun _ => pure .denied401}]
def sandboxPolicyCodec : Codec.ObjectCodec SandboxPolicy := Codec.struct
  [{name := "readPaths", encode := fun x => toJson x.readPaths}, {name := "writePaths", encode := fun x => toJson x.writePaths},
   {name := "credentialPaths", encode := fun x => toJson x.credentialPaths}, {name := "workingDir", encode := fun x => toJson x.workingDir},
   {name := "reservedPaths", encode := fun x => toJson x.reservedPaths}, {name := "controlSocket", encode := fun x => toJson x.controlSocket},
   {name := "operatorPath", encode := fun x => toJson x.operatorPath}, {name := "apiAuthPath", encode := fun x => toJson x.apiAuthPath},
   {name := "webAuthPath", encode := fun x => toJson x.webAuthPath}, {name := "environment", encode := fun x => toJson x.environment}]
  (fun j => do return ⟨← j.getObjValAs? (List (List String)) "readPaths", ← j.getObjValAs? (List (List String)) "writePaths",
    ← j.getObjValAs? (List (List String)) "credentialPaths", ← j.getObjValAs? (List String) "workingDir",
    ← j.getObjValAs? (List (List String)) "reservedPaths", ← j.getObjValAs? (List String) "controlSocket",
    ← j.getObjValAs? (List String) "operatorPath", ← j.getObjValAs? (List String) "apiAuthPath",
    ← j.getObjValAs? (List String) "webAuthPath", ← j.getObjValAs? (List String) "environment"⟩)

end Oracle.Groups.ServicesAdmission.ServerAuthSandbox
