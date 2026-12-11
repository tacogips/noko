import Oracle.Entry

namespace Oracle.Groups.ServicesPlatform.ContainerSelection
open Lean Oracle NokoSpec.Services.ContainerSelection

def bindingCodec : Codec.ObjectCodec BrokerBinding :=
  Codec.struct [⟨"engineGeneration", fun x => toJson x.engineGeneration⟩,
    ⟨"containerId", fun x => toJson x.containerId⟩, ⟨"stageLease", fun x => toJson x.stageLease⟩] fun j => do
      return ⟨← j.getObjValAs? String "engineGeneration", ← j.getObjValAs? String "containerId",
        ← j.getObjValAs? String "stageLease"⟩

def authorityCodec : Codec.ObjectCodec AppleRemovalAuthority :=
  Codec.struct [⟨"leaseHeld", fun x => toJson x.leaseHeld⟩,
    ⟨"registeredByHolder", fun x => toJson x.registeredByHolder⟩,
    ⟨"trustedNamespace", fun x => toJson x.trustedNamespace⟩] fun j => do
      return ⟨← j.getObjValAs? Bool "leaseHeld", ← j.getObjValAs? Bool "registeredByHolder",
        ← j.getObjValAs? Bool "trustedNamespace"⟩

def admissionCodec : Codec.ObjectCodec AppleAdmission :=
  Codec.struct [
    ⟨"nonRoot", fun x => toJson x.nonRoot⟩,
    ⟨"admittedMountsBound", fun x => toJson x.admittedMountsBound⟩,
    ⟨"isolatedCredentials", fun x => toJson x.isolatedCredentials⟩,
    ⟨"writableMountsConfined", fun x => toJson x.writableMountsConfined⟩,
    ⟨"networkDenied", fun x => toJson x.networkDenied⟩,
    ⟨"ipcVerifiedOrDenied", fun x => toJson x.ipcVerifiedOrDenied⟩,
    ⟨"capsDropped", fun x => toJson x.capsDropped⟩,
    ⟨"rootReadOnly", fun x => toJson x.rootReadOnly⟩,
    ⟨"resourcesBounded", fun x => toJson x.resourcesBounded⟩] fun j => do
      return ⟨← j.getObjValAs? Bool "nonRoot",
        ← j.getObjValAs? Bool "admittedMountsBound",
        ← j.getObjValAs? Bool "isolatedCredentials",
        ← j.getObjValAs? Bool "writableMountsConfined",
        ← j.getObjValAs? Bool "networkDenied",
        ← j.getObjValAs? Bool "ipcVerifiedOrDenied",
        ← j.getObjValAs? Bool "capsDropped",
        ← j.getObjValAs? Bool "rootReadOnly",
        ← j.getObjValAs? Bool "resourcesBounded"⟩

def shutdownCodec : Codec.ObjectCodec BrokerShutdownEvidence :=
  Codec.struct [⟨"binding", fun x => bindingCodec.encode x.binding⟩,
    ⟨"removalAcknowledged", fun x => toJson x.removalAcknowledged⟩,
    ⟨"exactAbsenceObserved", fun x => toJson x.exactAbsenceObserved⟩,
    ⟨"stagesRetired", fun x => toJson x.stagesRetired⟩] fun j => do
      return ⟨← bindingCodec.decode (← j.getObjVal? "binding"),
        ← j.getObjValAs? Bool "removalAcknowledged", ← j.getObjValAs? Bool "exactAbsenceObserved",
        ← j.getObjValAs? Bool "stagesRetired"⟩

def rootCodec : Codec.ObjectCodec PodmanRootEvidence :=
  Codec.variant (fun x => match x with
    | .mounted exact => ("mounted", Json.mkObj [("exactRoot", toJson exact)])
    | .unmounted exited conflict digest root => ("unmounted", Json.mkObj [("bothExited", toJson exited), ("noMountConflict", toJson conflict), ("digestMatches", toJson digest), ("rootMatches", toJson root)])) [
    ⟨"mounted", ["exactRoot"], fun j => do return .mounted (← j.getObjValAs? Bool "exactRoot")⟩,
    ⟨"unmounted", ["bothExited", "noMountConflict", "digestMatches", "rootMatches"], fun j => do
      return .unmounted (← j.getObjValAs? Bool "bothExited") (← j.getObjValAs? Bool "noMountConflict")
        (← j.getObjValAs? Bool "digestMatches") (← j.getObjValAs? Bool "rootMatches")⟩]

def coldCodec : Codec.ObjectCodec PodmanColdState :=
  Codec.variant (fun x => match x with
    | .created storage => ("created", Json.mkObj [("storageMatches", toJson storage)])
    | .initialized init storage root => ("initialized", Json.mkObj [("initSubmitted", toJson init), ("storageMatches", toJson storage), ("rootMatches", toJson root)])
    | .other => ("other", Json.mkObj [])) [
    ⟨"created", ["storageMatches"], fun j => do return .created (← j.getObjValAs? Bool "storageMatches")⟩,
    ⟨"initialized", ["initSubmitted", "storageMatches", "rootMatches"], fun j => do
      return .initialized (← j.getObjValAs? Bool "initSubmitted") (← j.getObjValAs? Bool "storageMatches") (← j.getObjValAs? Bool "rootMatches")⟩,
    ⟨"other", [], fun _ => pure .other⟩]


def observationCodec : Codec.ObjectCodec AppleServiceObservation :=
  Codec.variant (fun x => match x with
    | .absent service => ("absent", Json.mkObj [("service", toJson service)])
    | .present => ("present", Json.mkObj [])
    | .queryFailed => ("queryFailed", Json.mkObj [])) [
    ⟨"absent", ["service"], fun j => do return .absent (← j.getObjValAs? String "service")⟩,
    ⟨"present", [], fun _ => pure .present⟩, ⟨"queryFailed", [], fun _ => pure .queryFailed⟩]


def runtimeCodec : Codec.ObjectCodec Runtime :=
  Codec.variant (fun x => (match x with | .appleContainer => "appleContainer" | .docker => "docker" | .podman => "podman", Json.mkObj [])) [
    ⟨"appleContainer", [], fun _ => pure .appleContainer⟩, ⟨"docker", [], fun _ => pure .docker⟩,
    ⟨"podman", [], fun _ => pure .podman⟩]

def targetCodec : Codec.ObjectCodec Target :=
  Codec.struct [⟨"runtime", fun x => runtimeCodec.encode x.runtime⟩, ⟨"image", fun x => toJson x.image⟩,
    ⟨"runnerPath", fun x => toJson x.runnerPath⟩] fun j => do
      return ⟨← runtimeCodec.decode (← j.getObjVal? "runtime"), ← j.getObjValAs? String "image",
        ← Codec.optional (fun v => fromJson? v) (← j.getObjVal? "runnerPath")⟩

def overridesCodec : Codec.ObjectCodec Overrides :=
  Codec.struct [⟨"image", fun x => toJson x.image⟩, ⟨"runnerPath", fun x => toJson x.runnerPath⟩] fun j => do
    return ⟨← Codec.optional (fun v => fromJson? v) (← j.getObjVal? "image"),
      ← Codec.optional (fun v => fromJson? v) (← j.getObjVal? "runnerPath")⟩

def registeredDefaultCodec : Codec.ObjectCodec RegisteredDefault :=
  Codec.variant (fun x => match x with
    | .target t => ("target", Json.mkObj [("target", targetCodec.encode t)])
    | .profile n => ("profile", Json.mkObj [("name", toJson n)])) [
    ⟨"target", ["target"], fun j => do return .target (← targetCodec.decode (← j.getObjVal? "target"))⟩,
    ⟨"profile", ["name"], fun j => do return .profile (← j.getObjValAs? String "name")⟩]

def selectionCodec : Codec.ObjectCodec Selection :=
  Codec.variant (fun x => match x with
    | .default => ("default", Json.mkObj [])
    | .concrete t => ("concrete", Json.mkObj [("target", targetCodec.encode t)])
    | .profile n o => ("profile", Json.mkObj [("name", toJson n), ("overrides", overridesCodec.encode o)])) [
    ⟨"default", [], fun _ => pure .default⟩,
    ⟨"concrete", ["target"], fun j => do return .concrete (← targetCodec.decode (← j.getObjVal? "target"))⟩,
    ⟨"profile", ["name", "overrides"], fun j => do return .profile (← j.getObjValAs? String "name") (← overridesCodec.decode (← j.getObjVal? "overrides"))⟩]

def envCodec : Codec.ObjectCodec EnvironmentOverrides :=
  Codec.struct [⟨"profile", fun x => toJson x.profile⟩,
    ⟨"runtime", fun x => x.runtime.elim Json.null runtimeCodec.encode⟩,
    ⟨"image", fun x => toJson x.image⟩] fun j => do
    return ⟨← Codec.optional fromJson? (← j.getObjVal? "profile"),
      ← Codec.optional runtimeCodec.decode (← j.getObjVal? "runtime"),
      ← Codec.optional fromJson? (← j.getObjVal? "image")⟩

def decodeRegistry (j : Json) : Except String Registry := do
  Codec.object ["registeredDefault", "profiles"] j
  let default ← Codec.optional registeredDefaultCodec.decode (← j.getObjVal? "registeredDefault")
  let profiles ← Codec.list (fun row => do
    Codec.object ["name", "target"] row
    return (← row.getObjValAs? String "name", ← targetCodec.decode (← row.getObjVal? "target"))) (← j.getObjVal? "profiles")
  return ⟨default, fun n => profiles.lookup n⟩

end Oracle.Groups.ServicesPlatform.ContainerSelection
