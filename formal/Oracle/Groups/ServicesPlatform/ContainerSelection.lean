import Oracle.Groups.ServicesPlatform.Codecs.ContainerSelection

namespace Oracle.Groups.ServicesPlatform.ContainerSelection
open Lean Oracle NokoSpec.Services.ContainerSelection
private def obj := Json.mkObj
private def s := Json.str
private def bind := obj [("engineGeneration", s "g"), ("containerId", s "c"), ("stageLease", s "l")]
private def authority (lease : Bool) := obj [("leaseHeld", toJson lease),
  ("registeredByHolder", toJson true), ("trustedNamespace", toJson true)]
private def unregister (j : Json) : Except String Json := do
  Codec.object ["authority"] j
  return toJson (mayUnregisterApple (← authorityCodec.decode (← j.getObjVal? "authority")))
private def adopt (j : Json) : Except String Json := do
  Codec.object ["recordedId", "candidateId", "requestMatches", "uniqueCandidate", "freshCreated"] j
  let recorded ← Codec.optional (fun v => fromJson? v) (← j.getObjVal? "recordedId")
  return toJson (mayAdoptLostPodmanCreate recorded (← j.getObjValAs? String "candidateId")
    (← j.getObjValAs? Bool "requestMatches") (← j.getObjValAs? Bool "uniqueCandidate")
    (← j.getObjValAs? Bool "freshCreated"))
private def adoptInput (recorded : Json) := obj [("recordedId", recorded), ("candidateId", s "c"),
  ("requestMatches", toJson true), ("uniqueCandidate", toJson true), ("freshCreated", toJson true)]
private def retire (j : Json) : Except String Json := do
  Codec.object ["expected", "observed", "engineAbsent", "sameMountContext", "exactStage"] j
  return toJson (mayRetireOrphanStage (← bindingCodec.decode (← j.getObjVal? "expected"))
    (← bindingCodec.decode (← j.getObjVal? "observed")) (← j.getObjValAs? Bool "engineAbsent")
    (← j.getObjValAs? Bool "sameMountContext") (← j.getObjValAs? Bool "exactStage"))
private def retireInput (absent : Bool) := obj [("expected", bind), ("observed", bind),
  ("engineAbsent", toJson absent), ("sameMountContext", toJson true), ("exactStage", toJson true)]
private def absence (j : Json) : Except String Json := do
  Codec.object ["expected", "observed", "nativeAbsent", "compatibilityAbsent", "mountedAbsent", "storageAbsent"] j
  return toJson (provesReopenedPodmanAbsence (← bindingCodec.decode (← j.getObjVal? "expected"))
    (← bindingCodec.decode (← j.getObjVal? "observed")) (← j.getObjValAs? Bool "nativeAbsent")
    (← j.getObjValAs? Bool "compatibilityAbsent") (← j.getObjValAs? Bool "mountedAbsent")
    (← j.getObjValAs? Bool "storageAbsent"))
private def absenceInput (storage : Bool) := obj [("expected", bind), ("observed", bind),
  ("nativeAbsent", toJson true), ("compatibilityAbsent", toJson true),
  ("mountedAbsent", toJson true), ("storageAbsent", toJson storage)]


private def admission (j : Json) : Except String Json := do
  Codec.object ["a"] j
  return toJson (admitsApple (← admissionCodec.decode (← j.getObjVal? "a")))
private def admissionInput (network : Bool) := obj [("a", obj [
  ("nonRoot", toJson true),
  ("admittedMountsBound", toJson true),
  ("isolatedCredentials", toJson true),
  ("writableMountsConfined", toJson true),
  ("networkDenied", toJson network),
  ("ipcVerifiedOrDenied", toJson true),
  ("capsDropped", toJson true),
  ("rootReadOnly", toJson true),
  ("resourcesBounded", toJson true)])]
private def shutdown (j : Json) : Except String Json := do
  Codec.object ["admitted", "evidence"] j
  return toJson (confirmsBrokerShutdown (← bindingCodec.decode (← j.getObjVal? "admitted"))
    (← shutdownCodec.decode (← j.getObjVal? "evidence")))
private def shutdownInput (absent : Bool) := obj [("admitted", bind), ("evidence", obj [
  ("binding", bind), ("removalAcknowledged", toJson true),
  ("exactAbsenceObserved", toJson absent), ("stagesRetired", toJson true)])]


private def variant (kind : String) (fields : Json) := obj [("kind", s kind), ("fields", fields)]
private def root (exact : Bool) := variant "mounted" (obj [("exactRoot", toJson exact)])
private def provesRoot (j : Json) : Except String Json := do
  Codec.object ["root"] j
  return toJson (provesPodmanRoot (← rootCodec.decode (← j.getObjVal? "root")))
private def reopened (j : Json) : Except String Json := do
  Codec.object ["expected", "observed", "exactInspects", "protectedIdentities", "root"] j
  return toJson (mayRemoveReopenedPodman (← bindingCodec.decode (← j.getObjVal? "expected"))
    (← bindingCodec.decode (← j.getObjVal? "observed")) (← j.getObjValAs? Bool "exactInspects")
    (← j.getObjValAs? Bool "protectedIdentities") (← rootCodec.decode (← j.getObjVal? "root")))
private def reopenedInput (exact : Bool) := obj [("expected", bind), ("observed", bind),
  ("exactInspects", toJson true), ("protectedIdentities", toJson true), ("root", root exact)]
private def cold (j : Json) : Except String Json := do
  Codec.object ["expected", "observed", "startRecorded", "state"] j
  return toJson (mayRemoveColdPodman (← bindingCodec.decode (← j.getObjVal? "expected"))
    (← bindingCodec.decode (← j.getObjVal? "observed")) (← j.getObjValAs? Bool "startRecorded")
    (← coldCodec.decode (← j.getObjVal? "state")))
private def coldInput (started : Bool) := obj [("expected", bind), ("observed", bind),
  ("startRecorded", toJson started), ("state", variant "created" (obj [("storageMatches", toJson true)]))]


private def custody (j : Json) : Except String Json := do
  Codec.object ["service", "registrationAttempted", "cleanupRequired", "stopConfirmed", "shutdownConfirmed", "observation"] j
  return toJson (mayReleaseAppleCustody (← j.getObjValAs? String "service")
    (← j.getObjValAs? Bool "registrationAttempted") (← j.getObjValAs? Bool "cleanupRequired")
    (← j.getObjValAs? Bool "stopConfirmed") (← j.getObjValAs? Bool "shutdownConfirmed")
    (← observationCodec.decode (← j.getObjVal? "observation")))
private def custodyInput (observedService : String) := obj [("service", s "svc"), ("registrationAttempted", toJson true),
  ("cleanupRequired", toJson true), ("stopConfirmed", toJson true), ("shutdownConfirmed", toJson true),
  ("observation", variant "absent" (obj [("service", s observedService)]))]


private def target (image : String) := obj [("runtime", variant "docker" (obj [])), ("image", s image), ("runnerPath", .null)]
private def applyTarget (j : Json) : Except String Json := do
  Codec.object ["target", "overrides"] j
  return targetCodec.encode ((← targetCodec.decode (← j.getObjVal? "target")).apply
    (← overridesCodec.decode (← j.getObjVal? "overrides")))
private def applyInput (image : Json) := obj [("target", target "base"),
  ("overrides", obj [("image", image), ("runnerPath", .null)])]

private def encodeTarget (t : Option Target) : Json := t.elim .null targetCodec.encode
private def getRegistry (j : Json) := do decodeRegistry (← j.getObjVal? "registry")
private def getEnv (j : Json) := do Codec.optional envCodec.decode (← j.getObjVal? "env")
private def getSelection (j : Json) := do selectionCodec.decode (← j.getObjVal? "selection")
private def defaultTargetEntry (j : Json) : Except String Json := do
  Codec.object ["registry"] j
  return encodeTarget (← getRegistry j).defaultTarget
private def selectDefaultEntry (j : Json) : Except String Json := do
  Codec.object ["registry", "env"] j
  return encodeTarget (selectDefault (← getRegistry j) (← envCodec.decode (← j.getObjVal? "env")))
private def selectTargetEntry (j : Json) : Except String Json := do
  Codec.object ["registry", "env", "selection"] j
  return encodeTarget (selectTarget (← getRegistry j) (← getEnv j) (← getSelection j))
private def resolveEntry (j : Json) : Except String Json := do
  Codec.object ["registry", "env", "selection", "available"] j
  let available ← Codec.list targetCodec.decode (← j.getObjVal? "available")
  return encodeTarget (resolve (← getRegistry j) (← getEnv j) (fun t => available.contains t) (← getSelection j))
private def containerEntry (j : Json) : Except String Json := do
  Codec.object ["registry", "env", "selection", "available"] j
  let available ← Codec.list targetCodec.decode (← j.getObjVal? "available")
  let selection ← Codec.optional selectionCodec.decode (← j.getObjVal? "selection")
  return encodeTarget (resolveContainerMode (← getRegistry j) (← getEnv j) (fun t => available.contains t) selection)
private def appleEntry (j : Json) : Except String Json := do
  Codec.object ["target", "registry", "pinned", "verified"] j
  let rows ← Codec.list (fun row => do
    Codec.object ["runner", "image", "artifact"] row
    return ((← row.getObjValAs? String "runner", ← row.getObjValAs? String "image"), ← row.getObjValAs? String "artifact")) (← j.getObjVal? "registry")
  let pinned ← j.getObjValAs? (List String) "pinned"
  let verified ← j.getObjValAs? (List String) "verified"
  let result := selectAppleArtifacts (← targetCodec.decode (← j.getObjVal? "target"))
    (fun r i => rows.lookup (r, i)) pinned.contains verified.contains
  return toJson result
private def arr (xs : List Json) := Json.arr xs.toArray
private def stored := obj [("runtime", variant "docker" (obj [])), ("image", s "base"), ("runnerPath", s "run")]
private def reg (name : String) := obj [("registeredDefault", variant "profile" (obj [("name", s name)])),
  ("profiles", arr [obj [("name", s "p"), ("target", stored)]])]
private def env (profile runtime image : Json) := obj [("profile", profile), ("runtime", runtime), ("image", image)]
private def defaultSel := variant "default" (obj [])
private def selInput (environment selection : Json) := obj [("registry", reg "p"), ("env", environment), ("selection", selection)]
private def resolveInput (selection : Json) (available : List Json) := obj [("registry", reg "p"),
  ("env", env .null .null .null), ("selection", selection), ("available", arr available)]
private def appleInput (pins : List String) := obj [("target", obj [("runtime", variant "appleContainer" (obj [])),
  ("image", s "img"), ("runnerPath", s "run")]), ("registry", arr [obj [("runner", s "run"),
  ("image", s "img"), ("artifact", s "artifact")]]), ("pinned", toJson pins), ("verified", toJson (["artifact"] : List String))]

def entries : List OracleEntry := [
  -- The profile lookup finds p; an unknown profile has no target.
  ⟨"Services.ContainerSelection", "Registry.defaultTarget", ``Registry.defaultTarget, defaultTargetEntry,
    [(obj [("registry", reg "p")], stored), (obj [("registry", reg "missing")], .null)]⟩,
  -- With no overrides the stored runtime, image and runner survive; a conflicting profile runtime fails.
  ⟨"Services.ContainerSelection", "selectDefault", ``selectDefault, selectDefaultEntry,
    [(obj [("registry", reg "p"), ("env", env .null .null .null)], stored),
     (obj [("registry", reg "p"), ("env", env (s "p") (variant "podman" (obj [])) .null)], .null)]⟩,
  -- Concrete bypasses the rejected environment; default binds the absent environment to none.
  ⟨"Services.ContainerSelection", "selectTarget", ``selectTarget, selectTargetEntry,
    [(selInput .null (variant "concrete" (obj [("target", stored)])), stored), (selInput .null defaultSel, .null)]⟩,
  -- Filtering retains the selected target only when it belongs to the available list.
  ⟨"Services.ContainerSelection", "resolve", ``resolve, resolveEntry,
    [(resolveInput defaultSel [stored], stored), (resolveInput defaultSel [], .null)]⟩,
  -- An omitted selection becomes default, as does an explicit default; unavailable targets are rejected.
  ⟨"Services.ContainerSelection", "resolveContainerMode", ``resolveContainerMode, containerEntry,
    [(resolveInput .null [stored], stored), (resolveInput defaultSel [stored], stored), (resolveInput .null [], .null)]⟩,
  -- Apple plus a pinned image reaches the runner/image lookup and verified artifact; no pin fails the gate.
  ⟨"Services.ContainerSelection", "selectAppleArtifacts", ``selectAppleArtifacts, appleEntry,
    [(appleInput ["img"], s "artifact"), (appleInput [], .null)]⟩,
  -- An image override replaces the stored image; null leaves it unchanged.
  ⟨"Services.ContainerSelection", "Target.apply", ``Target.apply, applyTarget,
    [(applyInput (s "new"), target "new"), (applyInput .null, target "base")]⟩,

  -- Registration and cleanup are true, so matching absence and both confirmations yield true; another service makes equality false.
  ⟨"Services.ContainerSelection", "mayReleaseAppleCustody", ``mayReleaseAppleCustody, custody,
    [(custodyInput "svc", toJson true), (custodyInput "other", toJson false)]⟩,

  -- The mounted branch returns exactRoot directly, yielding true and false respectively.
  ⟨"Services.ContainerSelection", "provesPodmanRoot", ``provesPodmanRoot, provesRoot,
    [(obj [("root", root true)], toJson true), (obj [("root", root false)], toJson false)]⟩,
  -- Equal bindings and both protections are true; the mounted root contributes exactRoot to the conjunction.
  ⟨"Services.ContainerSelection", "mayRemoveReopenedPodman", ``mayRemoveReopenedPodman, reopened,
    [(reopenedInput true, toJson true), (reopenedInput false, toJson false)]⟩,
  -- Equal bindings and matching storage hold; negating startRecorded yields true before start and false afterward.
  ⟨"Services.ContainerSelection", "mayRemoveColdPodman", ``mayRemoveColdPodman, cold,
    [(coldInput false, toJson true), (coldInput true, toJson false)]⟩,

  -- The other eight admission terms are true; networkDenied=false makes the nine-way conjunction false.
  ⟨"Services.ContainerSelection", "admitsApple", ``admitsApple, admission,
    [(admissionInput true, toJson true), (admissionInput false, toJson false)]⟩,
  -- Bindings match and acknowledgment and retirement are true; exactAbsenceObserved determines the conjunction.
  ⟨"Services.ContainerSelection", "confirmsBrokerShutdown", ``confirmsBrokerShutdown, shutdown,
    [(shutdownInput true, toJson true), (shutdownInput false, toJson false)]⟩,
  -- Registration and namespace are true; leaseHeld=false makes the three-way conjunction false.
  ⟨"Services.ContainerSelection", "mayUnregisterApple", ``mayUnregisterApple, unregister,
    [(obj [("authority", authority true)], toJson true), (obj [("authority", authority false)], toJson false)]⟩,
  -- The three candidate checks are true; no recorded ID passes, while a different ID fails both alternatives.
  ⟨"Services.ContainerSelection", "mayAdoptLostPodmanCreate", ``mayAdoptLostPodmanCreate, adopt,
    [(adoptInput .null, toJson true), (adoptInput (s "other"), toJson false)]⟩,
  -- Bindings and the other evidence match; engineAbsent=false makes the retirement conjunction false.
  ⟨"Services.ContainerSelection", "mayRetireOrphanStage", ``mayRetireOrphanStage, retire,
    [(retireInput true, toJson true), (retireInput false, toJson false)]⟩,
  -- Bindings and the other absence checks match; storageAbsent=false makes the conjunction false.
  ⟨"Services.ContainerSelection", "provesReopenedPodmanAbsence", ``provesReopenedPodmanAbsence, absence,
    [(absenceInput true, toJson true), (absenceInput false, toJson false)]⟩]
end Oracle.Groups.ServicesPlatform.ContainerSelection
