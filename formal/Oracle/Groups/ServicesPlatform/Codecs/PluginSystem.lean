import Oracle.Entry

namespace Oracle.Groups.ServicesPlatform.PluginSystem
open Lean Oracle

def semVerCodec : Codec.ObjectCodec NokoSpec.Services.PluginSystem.SemVer :=
  Codec.struct [
    ⟨"major", fun x => Codec.encodeU64 x.major⟩,
    ⟨"minor", fun x => Codec.encodeU64 x.minor⟩,
    ⟨"patch", fun x => Codec.encodeU64 x.patch⟩] fun j => do
      return ⟨← Codec.u64 (← j.getObjVal? "major"),
        ← Codec.u64 (← j.getObjVal? "minor"), ← Codec.u64 (← j.getObjVal? "patch")⟩

open NokoSpec.Services.PluginSystem

def streamOutcomeCodec : Codec.ObjectCodec StreamOutcome :=
  Codec.variant (fun x => match x with
    | .cancelled => ("cancelled", Json.mkObj [])
    | .deadline => ("deadline", Json.mkObj [])
    | .grantDenied => ("grantDenied", Json.mkObj [])
    | .transientFailure => ("transientFailure", Json.mkObj [])
    | .exited code signaled => ("exited", Json.mkObj [("code", Codec.encodeU64 code), ("signaled", toJson signaled)])) [
    ⟨"cancelled", [], fun _ => pure .cancelled⟩,
    ⟨"deadline", [], fun _ => pure .deadline⟩,
    ⟨"grantDenied", [], fun _ => pure .grantDenied⟩,
    ⟨"transientFailure", [], fun _ => pure .transientFailure⟩,
    ⟨"exited", ["code", "signaled"], fun j => do
      return .exited (← Codec.u64 (← j.getObjVal? "code")) (← j.getObjValAs? Bool "signaled")⟩]

def nextStepCodec : Codec.ObjectCodec NextStep :=
  Codec.variant (fun x => match x with
    | .stop => ("stop", Json.mkObj [])
    | .restartNow => ("restartNow", Json.mkObj [])
    | .failClosed => ("failClosed", Json.mkObj [])
    | .restartAfter secs => ("restartAfter", Json.mkObj [("secs", Codec.encodeU64 secs)])) [
    ⟨"stop", [], fun _ => pure .stop⟩,
    ⟨"restartNow", [], fun _ => pure .restartNow⟩,
    ⟨"failClosed", [], fun _ => pure .failClosed⟩,
    ⟨"restartAfter", ["secs"], fun j => do return .restartAfter (← Codec.u64 (← j.getObjVal? "secs"))⟩]

def publishRemoteCodec : Codec.ObjectCodec PublishRemoteObservation :=
  Codec.variant (fun x => (match x with
    | .absent => "absent" | .current => "current" | .different => "different" | .unknown => "unknown", Json.mkObj [])) [
    ⟨"absent", [], fun _ => pure .absent⟩, ⟨"current", [], fun _ => pure .current⟩,
    ⟨"different", [], fun _ => pure .different⟩, ⟨"unknown", [], fun _ => pure .unknown⟩]

def publishPlanCodec : Codec.ObjectCodec PublishPlan :=
  Codec.variant (fun x => (match x with
    | .createWithAbsentLease => "createWithAbsentLease" | .alreadyCurrent => "alreadyCurrent"
    | .checkExistingAncestor => "checkExistingAncestor" | .refuse => "refuse", Json.mkObj [])) [
    ⟨"createWithAbsentLease", [], fun _ => pure .createWithAbsentLease⟩,
    ⟨"alreadyCurrent", [], fun _ => pure .alreadyCurrent⟩,
    ⟨"checkExistingAncestor", [], fun _ => pure .checkExistingAncestor⟩,
    ⟨"refuse", [], fun _ => pure .refuse⟩]

def eventModeCodec : Codec.ObjectCodec EventMode :=
  Codec.variant (fun x => (match x with | .oneshot => "oneshot" | .stream => "stream", Json.mkObj [])) [
    ⟨"oneshot", [], fun _ => pure .oneshot⟩, ⟨"stream", [], fun _ => pure .stream⟩]
def networkGrantCodec : Codec.ObjectCodec NetworkGrant :=
  Codec.variant (fun x => (match x with | .none => "none" | .egress => "egress", Json.mkObj [])) [
    ⟨"none", [], fun _ => pure .none⟩, ⟨"egress", [], fun _ => pure .egress⟩]
def eventHookCodec : Codec.ObjectCodec EventHookSpec :=
  Codec.struct [
    ⟨"name", fun x => toJson x.name⟩, ⟨"on", fun x => toJson x.on⟩,
    ⟨"mode", fun x => eventModeCodec.encode x.mode⟩, ⟨"network", fun x => networkGrantCodec.encode x.network⟩,
    ⟨"envGrant", fun x => toJson x.envGrant⟩, ⟨"declaredHostScopes", fun x => toJson x.declaredHostScopes⟩,
    ⟨"timeoutSeconds", fun x => Codec.encodeU64 x.timeoutSeconds⟩] fun j => do
      return ⟨← j.getObjValAs? String "name", ← j.getObjValAs? (List String) "on",
        ← eventModeCodec.decode (← j.getObjVal? "mode"), ← networkGrantCodec.decode (← j.getObjVal? "network"),
        ← j.getObjValAs? (List String) "envGrant", ← j.getObjValAs? (List String) "declaredHostScopes",
        ← Codec.u64 (← j.getObjVal? "timeoutSeconds")⟩

def hostPathsCodec : Codec.ObjectCodec HostPaths :=
  Codec.struct [
    ⟨"appRoot", fun x => toJson x.appRoot⟩,
    ⟨"controlSocketPath", fun x => toJson x.controlSocketPath⟩,
    ⟨"operatorDir", fun x => toJson x.operatorDir⟩,
    ⟨"operatorSecretPath", fun x => toJson x.operatorSecretPath⟩,
    ⟨"apiAuthDir", fun x => toJson x.apiAuthDir⟩,
    ⟨"webAuthDir", fun x => toJson x.webAuthDir⟩,
    ⟨"pluginSocketPath", fun x => toJson x.pluginSocketPath⟩] fun j => do
      return ⟨← j.getObjValAs? String "appRoot", ← j.getObjValAs? String "controlSocketPath",
        ← j.getObjValAs? String "operatorDir", ← j.getObjValAs? String "operatorSecretPath",
        ← j.getObjValAs? String "apiAuthDir", ← j.getObjValAs? String "webAuthDir",
        ← j.getObjValAs? String "pluginSocketPath"⟩

def invocationCodec : Codec.ObjectCodec PluginInvocationContext :=
  Codec.struct [⟨"pluginId", fun x => toJson x.pluginId⟩,
    ⟨"effectiveScopes", fun x => toJson x.effectiveScopes⟩,
    ⟨"active", fun x => toJson x.active⟩,
    ⟨"confinementEstablished", fun x => toJson x.confinementEstablished⟩] fun j => do
      return ⟨← j.getObjValAs? String "pluginId", ← j.getObjValAs? (List String) "effectiveScopes",
        ← j.getObjValAs? Bool "active", ← j.getObjValAs? Bool "confinementEstablished"⟩
def hostTransportCodec : Codec.ObjectCodec HostTransport :=
  Codec.variant (fun x => (match x with | .pluginSocket => "pluginSocket" | .apiHttp => "apiHttp", Json.mkObj [])) [
    ⟨"pluginSocket", [], fun _ => pure .pluginSocket⟩, ⟨"apiHttp", [], fun _ => pure .apiHttp⟩]
def hostOperationCodec : Codec.ObjectCodec HostOperation :=
  Codec.variant (fun x => match x with
    | .ownerControl => ("ownerControl", Json.mkObj [])
    | .scoped target scope => ("scoped", Json.mkObj [("targetPlugin", toJson target), ("reqScope", toJson scope)])) [
    ⟨"ownerControl", [], fun _ => pure .ownerControl⟩,
    ⟨"scoped", ["targetPlugin", "reqScope"], fun j => do
      return .scoped (← j.getObjValAs? (Option String) "targetPlugin") (← j.getObjValAs? String "reqScope")⟩]

def bearerCodec : Codec.ObjectCodec BearerTokenKind :=
  Codec.variant (fun x => match x with
    | .missing => ("missing", Json.mkObj [])
    | .pluginToken digest => ("pluginToken", Json.mkObj [("digest", toJson digest)])
    | .clientKey digest => ("clientKey", Json.mkObj [("digest", toJson digest)])) [
    ⟨"missing", [], fun _ => pure .missing⟩,
    ⟨"pluginToken", ["digest"], fun j => do return .pluginToken (← j.getObjValAs? String "digest")⟩,
    ⟨"clientKey", ["digest"], fun j => do return .clientKey (← j.getObjValAs? String "digest")⟩]
def principalCodec : Codec.ObjectCodec HttpAuthPrincipal :=
  Codec.variant (fun x => match x with
    | .plugin ctx => ("plugin", Json.mkObj [("ctx", invocationCodec.encode ctx)])
    | .clientKey => ("clientKey", Json.mkObj [])
    | .denied401 => ("denied401", Json.mkObj [])) [
    ⟨"plugin", ["ctx"], fun j => do return .plugin (← invocationCodec.decode (← j.getObjVal? "ctx"))⟩,
    ⟨"clientKey", [], fun _ => pure .clientKey⟩, ⟨"denied401", [], fun _ => pure .denied401⟩]
def registryItemCodec : Codec.ObjectCodec (String × PluginInvocationContext) :=
  Codec.struct [⟨"digest", fun x => toJson x.1⟩, ⟨"ctx", fun x => invocationCodec.encode x.2⟩] fun j => do
    return (← j.getObjValAs? String "digest", ← invocationCodec.decode (← j.getObjVal? "ctx"))


def sandboxIpcProfileCodec : Codec.ObjectCodec SandboxIpcProfile :=
  Codec.variant (fun x => (match x with | .generalCommand => "generalCommand" | .pluginIpc => "pluginIpc", Json.mkObj [])) [
    ⟨"generalCommand", [], fun _ => pure .generalCommand⟩,
    ⟨"pluginIpc", [], fun _ => pure .pluginIpc⟩]
def confinementStateCodec : Codec.ObjectCodec ConfinementState :=
  Codec.struct [⟨"available", fun x => toJson x.available⟩,
    ⟨"ipcProfile", fun x => sandboxIpcProfileCodec.encode x.ipcProfile⟩,
    ⟨"mountedPaths", fun x => toJson x.mountedPaths⟩] fun j => do
      return ⟨← j.getObjValAs? Bool "available", ← sandboxIpcProfileCodec.decode (← j.getObjVal? "ipcProfile"),
        ← j.getObjValAs? (List String) "mountedPaths"⟩
def launchedPluginCodec : Codec.ObjectCodec LaunchedPlugin :=
  Codec.struct [⟨"injectedSocketPath", fun x => toJson x.injectedSocketPath⟩,
    ⟨"ipcProfile", fun x => sandboxIpcProfileCodec.encode x.ipcProfile⟩,
    ⟨"confinementEstablished", fun x => toJson x.confinementEstablished⟩] fun j => do
      return ⟨← j.getObjValAs? String "injectedSocketPath", ← sandboxIpcProfileCodec.decode (← j.getObjVal? "ipcProfile"),
        ← j.getObjValAs? Bool "confinementEstablished"⟩

end Oracle.Groups.ServicesPlatform.PluginSystem
