import Std

namespace NokoSpec.Services.ContainerSelection

inductive Runtime where
  | appleContainer | docker | podman
  deriving DecidableEq, Repr

structure Target where
  runtime : Runtime
  image : String
  runnerPath : Option String
  deriving DecidableEq, Repr

structure Overrides where
  image : Option String := none
  runnerPath : Option String := none
  deriving DecidableEq, Repr

def Target.apply (target : Target) (overrides : Overrides) : Target :=
  { target with
    image := overrides.image.getD target.image
    runnerPath := overrides.runnerPath.or target.runnerPath }

inductive Selection where
  | default
  | concrete (target : Target)
  | profile (name : String) (overrides : Overrides)
  deriving DecidableEq, Repr

inductive RegisteredDefault where
  | target (value : Target)
  | profile (name : String)
  deriving DecidableEq, Repr

structure Registry where
  registeredDefault : Option RegisteredDefault
  profiles : String → Option Target

def Registry.defaultTarget (registry : Registry) : Option Target :=
  registry.registeredDefault.bind fun
    | .target target => some target
    | .profile name => registry.profiles name

/-- Overrides from the admitted [sandbox.default_container] configuration. -/
structure ConfigOverrides where
  profile : Option String := none
  runtime : Option Runtime := none
  image : Option String := none
  deriving DecidableEq, Repr

def selectDefault (registry : Registry) (env : ConfigOverrides) : Option Target := do
  match env.profile with
  | some name =>
    let profile ← registry.profiles name
    if env.runtime.isSome && env.runtime != some profile.runtime then
      none
    else
      some (profile.apply { image := env.image })
  | none =>
    let stored := registry.defaultTarget
    let runtime ← env.runtime.or (stored.map (·.runtime))
    let sameRuntime := stored.bind fun target => if target.runtime = runtime then some target else none
    let image ← env.image.or (sameRuntime.map (·.image))
    some ⟨runtime, image, sameRuntime.bind (·.runnerPath)⟩

-- `none` represents rejected configuration syntax. Concrete selections never inspect it.
def selectTarget (registry : Registry) (env : Option ConfigOverrides) :
    Selection → Option Target
  | .concrete target => some target
  | .profile name overrides => (registry.profiles name).map (·.apply overrides)
  | .default => env.bind (selectDefault registry)

def resolve (registry : Registry) (env : Option ConfigOverrides)
    (available : Target → Bool) (selection : Selection) : Option Target :=
  (selectTarget registry env selection).filter available

-- Container mode is already selected. An omitted selector is the registered default.
def resolveContainerMode (registry : Registry) (env : Option ConfigOverrides)
    (available : Target → Bool) (selection : Option Selection) : Option Target :=
  resolve registry env available (selection.getD .default)

theorem implicit_default_matches_explicit_default (registry : Registry)
    (env : Option ConfigOverrides) (available : Target → Bool) :
    resolveContainerMode registry env available none =
      resolveContainerMode registry env available (some .default) := by rfl

theorem concrete_ignores_defaults (first second : Registry)
    (env₁ env₂ : Option ConfigOverrides) (available : Target → Bool) (target : Target) :
    resolve first env₁ available (.concrete target) =
      resolve second env₂ available (.concrete target) := by rfl

theorem profile_ignores_environment_default (registry : Registry)
    (env₁ env₂ : Option ConfigOverrides) (available : Target → Bool)
    (name : String) (overrides : Overrides) :
    resolve registry env₁ available (.profile name overrides) =
      resolve registry env₂ available (.profile name overrides) := by rfl

theorem unknown_environment_profile_denied (registry : Registry) (available : Target → Bool)
    (name : String) (runtime : Option Runtime) (image : Option String)
    (missing : registry.profiles name = none) :
    resolve registry (some ⟨some name, runtime, image⟩) available .default = none := by
  simp [resolve, selectTarget, selectDefault, missing]

theorem conflicting_environment_profile_denied (registry : Registry) (available : Target → Bool)
    (name : String) (runtime : Runtime) (target : Target) (image : Option String)
    (profile : registry.profiles name = some target) (conflict : runtime ≠ target.runtime) :
    resolve registry (some ⟨some name, some runtime, image⟩) available .default = none := by
  simp [resolve, selectTarget, selectDefault, profile, conflict]

theorem invalid_environment_default_denied (registry : Registry) (available : Target → Bool) :
    resolve registry none available .default = none := by rfl

theorem missing_registered_default_denied (registry : Registry) (available : Target → Bool)
    (missing : registry.defaultTarget = none) :
    resolve registry (some {}) available .default = none := by
  simp [resolve, selectTarget, selectDefault, missing]

theorem registered_target_used_when_environment_absent (registry : Registry)
    (available : Target → Bool) (target : Target)
    (configured : registry.defaultTarget = some target) (ready : available target = true) :
    resolve registry (some {}) available .default = some target := by
  cases target
  simp [resolve, selectTarget, selectDefault, configured, ready]

theorem different_runtime_requires_its_own_image (registry : Registry) (available : Target → Bool)
    (runtime : Runtime) (target : Target) (stored : registry.defaultTarget = some target)
    (different : target.runtime ≠ runtime) :
    resolve registry (some { runtime := some runtime }) available .default = none := by
  simp [resolve, selectTarget, selectDefault, stored, different]

theorem different_runtime_discards_stored_runner (registry : Registry) (runtime : Runtime)
    (target : Target) (image : String) (stored : registry.defaultTarget = some target)
    (different : target.runtime ≠ runtime) :
    selectDefault registry { runtime := some runtime, image := some image } =
      some ⟨runtime, image, none⟩ := by
  simp [selectDefault, stored, different]

theorem unavailable_target_denied (registry : Registry) (env : Option ConfigOverrides)
    (available : Target → Bool) (selection : Selection) (target : Target)
    (selected : selectTarget registry env selection = some target)
    (unavailable : available target = false) :
    resolve registry env available selection = none := by
  simp [resolve, selected, unavailable]

/-- Identifies the engine, attempt, and protected staged resources in a shutdown report. -/
structure BrokerBinding where
  engineGeneration : String
  containerId : String
  stageLease : String
  deriving DecidableEq

structure BrokerShutdownEvidence where
  binding : BrokerBinding
  removalAcknowledged : Bool
  exactAbsenceObserved : Bool
  stagesRetired : Bool

def confirmsBrokerShutdown (admitted : BrokerBinding) (evidence : BrokerShutdownEvidence) : Bool :=
  decide (evidence.binding = admitted) &&
  evidence.removalAcknowledged && evidence.exactAbsenceObserved && evidence.stagesRetired

theorem confirmed_shutdown_requires_exact_retirement (admitted : BrokerBinding)
    (evidence : BrokerShutdownEvidence)
    (confirmed : confirmsBrokerShutdown admitted evidence = true) :
    evidence.binding = admitted ∧ evidence.removalAcknowledged = true ∧
      evidence.exactAbsenceObserved = true ∧ evidence.stagesRetired = true := by
  simp only [confirmsBrokerShutdown, Bool.and_eq_true, decide_eq_true_eq] at confirmed
  exact ⟨confirmed.1.1.1, confirmed.1.1.2, confirmed.1.2, confirmed.2⟩

theorem unobserved_removal_cannot_release_custody (admitted : BrokerBinding)
    (evidence : BrokerShutdownEvidence) (unknown : evidence.exactAbsenceObserved = false) :
    confirmsBrokerShutdown admitted evidence = false := by
  simp [confirmsBrokerShutdown, unknown]

/-- The proof used when reconciling a Podman container still present after reopen. -/
inductive PodmanRootEvidence where
  | mounted (exactRoot : Bool)
  | unmounted (bothExited noMountConflict digestMatches rootMatches : Bool)

def provesPodmanRoot (root : PodmanRootEvidence) : Bool :=
  match root with
  | .mounted exactRoot => exactRoot
  | .unmounted bothExited noMountConflict digestMatches rootMatches =>
      bothExited && noMountConflict && digestMatches && rootMatches

def mayRemoveReopenedPodman (expected observed : BrokerBinding)
    (exactInspects protectedIdentities : Bool) (root : PodmanRootEvidence) : Bool :=
  decide (expected = observed) && exactInspects && protectedIdentities && provesPodmanRoot root

theorem reopened_unmounted_removal_requires_matching_digest (expected observed : BrokerBinding)
    (exactInspects protectedIdentities bothExited noMountConflict rootMatches : Bool) :
    mayRemoveReopenedPodman expected observed exactInspects protectedIdentities
      (.unmounted bothExited noMountConflict false rootMatches) = false := by
  simp [mayRemoveReopenedPodman, provesPodmanRoot]

/-- Recovery without an initialized witness is confined to states before start. -/
inductive PodmanColdState where
  | created (storageMatches : Bool)
  | initialized (initSubmitted storageMatches rootMatches : Bool)
  | other

def mayRemoveColdPodman (expected observed : BrokerBinding) (startRecorded : Bool)
    (state : PodmanColdState) : Bool :=
  decide (expected = observed) && !startRecorded &&
    match state with
    | .created storageMatches => storageMatches
    | .initialized initSubmitted storageMatches rootMatches =>
        initSubmitted && storageMatches && rootMatches
    | .other => false

theorem cold_removal_denied_after_start (expected observed : BrokerBinding)
    (state : PodmanColdState) : mayRemoveColdPodman expected observed true state = false := by
  simp [mayRemoveColdPodman]

theorem initialized_cold_removal_requires_init_submission (expected observed : BrokerBinding)
    (startRecorded storageMatches rootMatches : Bool) :
    mayRemoveColdPodman expected observed startRecorded
      (.initialized false storageMatches rootMatches) = false := by
  simp [mayRemoveColdPodman]

/-- A lost create can adopt only the unique candidate in its durable request scope. -/
def mayAdoptLostPodmanCreate (recordedId : Option String) (candidateId : String)
    (requestMatches uniqueCandidate freshCreated : Bool) : Bool :=
  (recordedId.isNone || decide (recordedId = some candidateId)) &&
    requestMatches && uniqueCandidate && freshCreated

theorem lost_podman_create_cannot_replace_recorded_identity (recordedId candidateId : String)
    (different : recordedId ≠ candidateId) (requestMatches uniqueCandidate freshCreated : Bool) :
    mayAdoptLostPodmanCreate (some recordedId) candidateId requestMatches uniqueCandidate
      freshCreated = false := by
  simp [mayAdoptLostPodmanCreate, different]

/-- Replay proves absence independently in both engine views and in pinned storage. -/
def provesReopenedPodmanAbsence (expected observed : BrokerBinding)
    (nativeAbsent compatibilityAbsent mountedAbsent storageAbsent : Bool) : Bool :=
  decide (expected = observed) && nativeAbsent && compatibilityAbsent && mountedAbsent &&
    storageAbsent

theorem residual_podman_storage_prevents_absence (expected observed : BrokerBinding)
    (nativeAbsent compatibilityAbsent mountedAbsent : Bool) :
    provesReopenedPodmanAbsence expected observed nativeAbsent compatibilityAbsent mountedAbsent
      false = false := by
  simp [provesReopenedPodmanAbsence]

/-- A surviving stage may be retired only within its original mount context. -/
def mayRetireOrphanStage (expected observed : BrokerBinding)
    (engineAbsent sameMountContext exactStage : Bool) : Bool :=
  decide (expected = observed) && engineAbsent && sameMountContext && exactStage

theorem orphan_stage_requires_engine_absence (expected observed : BrokerBinding)
    (sameMountContext exactStage : Bool) :
    mayRetireOrphanStage expected observed false sameMountContext exactStage = false := by
  simp [mayRetireOrphanStage]

theorem orphan_stage_requires_original_mount_context (expected observed : BrokerBinding)
    (engineAbsent exactStage : Bool) :
    mayRetireOrphanStage expected observed engineAbsent false exactStage = false := by
  simp [mayRetireOrphanStage]

/-- The Apple artifact gate consumes a resolved runner and an exact local image commitment.
    Provisioning and descriptor verification are supplied by the host. -/
def selectAppleArtifacts {Artifact : Type} (target : Target)
    (registry : String → String → Option Artifact)
    (pinned : String → Bool) (verified : Artifact → Bool) : Option Artifact :=
  if target.runtime = .appleContainer ∧ pinned target.image = true then
    target.runnerPath.bind fun runner => (registry runner target.image).filter verified
  else
    none

theorem apple_artifact_gate_rejects_unpinned_image {Artifact : Type} (target : Target)
    (registry : String → String → Option Artifact)
    (pinned : String → Bool) (verified : Artifact → Bool)
    (unpinned : pinned target.image = false) :
    selectAppleArtifacts target registry pinned verified = none := by
  simp [selectAppleArtifacts, unpinned]

theorem apple_artifact_gate_requires_exact_runner_and_image {Artifact : Type}
    (runner image : String) (registry : String → String → Option Artifact)
    (pinned : String → Bool) (verified : Artifact → Bool)
    (missing : registry runner image = none) :
    selectAppleArtifacts ⟨.appleContainer, image, some runner⟩ registry pinned verified = none := by
  simp [selectAppleArtifacts, missing]

theorem apple_artifact_gate_requires_verified_set {Artifact : Type}
    (runner image : String) (artifact : Artifact) (registry : String → String → Option Artifact)
    (pinned : String → Bool) (verified : Artifact → Bool)
    (registered : registry runner image = some artifact) (unverified : verified artifact = false) :
    selectAppleArtifacts ⟨.appleContainer, image, some runner⟩ registry pinned verified = none := by
  simp [selectAppleArtifacts, registered, unverified]

theorem apple_artifact_gate_selects_verified_registered_set {Artifact : Type}
    (runner image : String) (artifact : Artifact) (registry : String → String → Option Artifact)
    (pinned : String → Bool) (verified : Artifact → Bool)
    (registered : registry runner image = some artifact)
    (pinnedImage : pinned image = true) (verifiedArtifact : verified artifact = true) :
    selectAppleArtifacts ⟨.appleContainer, image, some runner⟩ registry pinned verified =
      some artifact := by
  simp [selectAppleArtifacts, registered, pinnedImage, verifiedArtifact]

/-- The launchd namespace is protected by a cooperative, per-label lease.
    This is a host trust assumption: same-user bypasses and administrators do
    not replace a job while the lease is held. launchctl itself does not offer
    an atomic compare-and-remove operation. -/
structure AppleRemovalAuthority where
  leaseHeld : Bool
  registeredByHolder : Bool
  trustedNamespace : Bool

/-- An observation is not an authority: inspecting a present service cannot
    establish ownership across a later bootout without the lease assumption. -/
def mayUnregisterApple (authority : AppleRemovalAuthority) : Bool :=
  authority.leaseHeld && authority.registeredByHolder && authority.trustedNamespace

theorem apple_unregister_requires_lease (registered trusted : Bool) :
    mayUnregisterApple ⟨false, registered, trusted⟩ = false := by rfl

theorem apple_unregister_requires_registration (leased trusted : Bool) :
    mayUnregisterApple ⟨leased, false, trusted⟩ = false := by
  simp [mayUnregisterApple]

theorem apple_unregister_requires_trusted_namespace (leased registered : Bool) :
    mayUnregisterApple ⟨leased, registered, false⟩ = false := by
  simp [mayUnregisterApple]

inductive AppleServiceObservation where
  | absent (service : String)
  | present
  | queryFailed
  deriving DecidableEq, Repr

/-- Custody release requires exact absence; an uncertain query or a still
    present service cannot establish that the helper has stopped. Cleanup is
    required after successful bootstrap or whenever bootstrap may have reached
    the helper, even if starting the workload was never attempted. -/
def mayReleaseAppleCustody (service : String) (registrationAttempted cleanupRequired
    stopConfirmed shutdownConfirmed : Bool) (observation : AppleServiceObservation) : Bool :=
  !registrationAttempted ||
    (decide (observation = .absent service) &&
      (!cleanupRequired || (stopConfirmed && shutdownConfirmed)))

theorem apple_custody_retained_on_failed_service_query (service : String)
    (cleanup stopped shutdown : Bool) :
    mayReleaseAppleCustody service true cleanup stopped shutdown .queryFailed = false := by
  simp [mayReleaseAppleCustody]

theorem apple_custody_rejects_other_service_absence (service other : String)
    (different : other ≠ service) (cleanup stopped shutdown : Bool) :
    mayReleaseAppleCustody service true cleanup stopped shutdown (.absent other) = false := by
  simp [mayReleaseAppleCustody, different]

theorem apple_custody_retained_on_present_service (service : String)
    (cleanup stopped shutdown : Bool) :
    mayReleaseAppleCustody service true cleanup stopped shutdown .present = false := by
  simp [mayReleaseAppleCustody]

theorem apple_custody_releases_after_exact_absence (service : String) :
    mayReleaseAppleCustody service true true true true (.absent service) = true := by
  simp [mayReleaseAppleCustody]

theorem apple_custody_requires_shutdown_when_cleanup_required (service : String) :
    mayReleaseAppleCustody service true true true false (.absent service) = false := by
  simp [mayReleaseAppleCustody]

theorem apple_custody_allows_unsent_bootstrap_absence (service : String) :
    mayReleaseAppleCustody service true false false false (.absent service) = true := by
  simp [mayReleaseAppleCustody]

/-- Admission includes implicit writable working and state roots. Writable
    mounts must be confined to the admitted sources; they are not forbidden. -/
structure AppleAdmission where
  nonRoot : Bool
  admittedMountsBound : Bool
  isolatedCredentials : Bool
  writableMountsConfined : Bool
  networkDenied : Bool
  ipcVerifiedOrDenied : Bool
  capsDropped : Bool
  rootReadOnly : Bool
  resourcesBounded : Bool

def admitsApple (a : AppleAdmission) : Bool :=
  a.nonRoot && a.admittedMountsBound && a.isolatedCredentials && a.writableMountsConfined &&
    a.networkDenied && a.ipcVerifiedOrDenied && a.capsDropped && a.rootReadOnly &&
    a.resourcesBounded

theorem apple_admission_requires_network_denial (a : AppleAdmission)
    (egress : a.networkDenied = false) : admitsApple a = false := by
  simp [admitsApple, egress]

theorem apple_admission_requires_bounded_resources (a : AppleAdmission)
    (unbounded : a.resourcesBounded = false) : admitsApple a = false := by
  simp [admitsApple, unbounded]

end NokoSpec.Services.ContainerSelection
