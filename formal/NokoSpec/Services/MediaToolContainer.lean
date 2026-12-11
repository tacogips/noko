import NokoSpec.Services.ContainerSelection

namespace NokoSpec.Services.MediaToolContainer

open NokoSpec.Services.ContainerSelection (Runtime)

inductive HostOs where
  | linux | macos
  deriving DecidableEq, Repr

structure ImageRef where
  imageId : String
  tagged : Bool
  deriving DecidableEq, Repr

structure InputMount where
  hostSource : String
  guestDest : String
  deriving DecidableEq, Repr

structure ToolProfile where
  runtime : Runtime
  runner : String
  image : ImageRef
  runnerTrusted : Bool
  program : String
  inputMounts : List InputMount
  deriving DecidableEq, Repr

structure Observation where
  inspectedId : String
  probe : Bool
  engineLimits : Bool
  appleAdmitted : Bool
  deriving DecidableEq, Repr

structure AdmissionKey where
  runtime : Runtime
  runner : String
  digest : String
  deriving DecidableEq, Repr

inductive Network where
  | none | bridge
  deriving DecidableEq, Repr

inductive Access where
  | readOnly | readWrite
  deriving DecidableEq, Repr

/-- The only admitted execution target is a container identified by its key. -/
structure Admitted where
  key : AdmissionKey
  network : Network := .none
  rootfs : Access := .readOnly
  inputs : Access := .readOnly
  deriving DecidableEq, Repr

def profileKey (profile : ToolProfile) : AdmissionKey :=
  ⟨profile.runtime, profile.runner, profile.image.imageId⟩

/-- A pinned image ID consists of the sha256 prefix and exactly 64 hexadecimal digits. -/
def WellFormedDigest (digest : String) : Prop :=
  digest.toList.take 7 = "sha256:".toList ∧
    (digest.toList.drop 7).length = 64 ∧
    ∀ c ∈ digest.toList.drop 7, ('0' ≤ c ∧ c ≤ '9') ∨
      ('a' ≤ c ∧ c ≤ 'f')

instance (digest : String) : Decidable (WellFormedDigest digest) := by
  unfold WellFormedDigest
  infer_instance

/-- Input destinations are distinct guest paths below /input and cannot replace the program. -/
def ValidInputs (profile : ToolProfile) : Prop :=
  (∀ mount ∈ profile.inputMounts, "/input/".toList = mount.guestDest.toList.take 7 ∧
    mount.guestDest ≠ profile.program) ∧
  (profile.inputMounts.map InputMount.guestDest).Nodup

instance (profile : ToolProfile) : Decidable (ValidInputs profile) := by
  unfold ValidInputs
  infer_instance

def admitTool (host : HostOs) (profile : ToolProfile) (observation : Observation) : Option Admitted :=
  if (host = .linux ∨ (profile.runtime = .appleContainer ∧ observation.appleAdmitted = true)) ∧
      (profile.runtime ≠ .appleContainer ∨ observation.appleAdmitted = true) ∧
      profile.runnerTrusted = true ∧ profile.image.tagged = false ∧
      WellFormedDigest profile.image.imageId ∧
      observation.inspectedId = profile.image.imageId ∧ observation.probe = true ∧
      observation.engineLimits = true ∧ ValidInputs profile then
    some ⟨profileKey profile, .none, .readOnly, .readOnly⟩
  else none

theorem admit_succeeds_when_checks_pass (host : HostOs) (profile : ToolProfile)
    (observation : Observation)
    (hostAllowed : host = .linux ∨ (profile.runtime = .appleContainer ∧ observation.appleAdmitted = true))
    (apple : profile.runtime ≠ .appleContainer ∨ observation.appleAdmitted = true)
    (trusted : profile.runnerTrusted = true) (untagged : profile.image.tagged = false)
    (digest : WellFormedDigest profile.image.imageId)
    (inspected : observation.inspectedId = profile.image.imageId)
    (probe : observation.probe = true) (limits : observation.engineLimits = true)
    (inputs : ValidInputs profile) :
    admitTool host profile observation = some ⟨profileKey profile, .none, .readOnly, .readOnly⟩ := by
  simp [admitTool, hostAllowed, apple, trusted, untagged, digest, inspected, probe, limits, inputs]

example : WellFormedDigest
    "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" := by
  decide

theorem admitted_inputs_under_input_and_not_program (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (admitted : Admitted)
    (success : admitTool host profile observation = some admitted) :
    ∀ mount ∈ profile.inputMounts, "/input/".toList = mount.guestDest.toList.take 7 ∧
      mount.guestDest ≠ profile.program := by
  simp only [admitTool] at success
  split at success
  · rename_i checks
    exact checks.2.2.2.2.2.2.2.2.1
  · contradiction

theorem admitted_input_destinations_unique (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (admitted : Admitted)
    (success : admitTool host profile observation = some admitted) :
    (profile.inputMounts.map InputMount.guestDest).Nodup := by
  simp only [admitTool] at success
  split at success
  · rename_i checks
    exact checks.2.2.2.2.2.2.2.2.2
  · contradiction

/-- Entries are indexed by the complete runtime, runner, and image digest. -/
abbrev AdmissionCache := List (AdmissionKey × Admitted)

def cacheAdmission (cache : AdmissionCache) (result : Option Admitted) : AdmissionCache :=
  match result with
  | none => cache
  | some admitted => (admitted.key, admitted) :: cache

def cacheLookup (cache : AdmissionCache) (key : AdmissionKey) : Option Admitted :=
  (cache.find? fun entry => entry.1 == key).map Prod.snd

theorem non_linux_requires_admitted_apple_container (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (admitted : Admitted) (notLinux : host ≠ .linux)
    (success : admitTool host profile observation = some admitted) :
    profile.runtime = .appleContainer ∧ observation.appleAdmitted = true := by
  simp only [admitTool] at success
  split at success
  · rename_i checks
    exact checks.1.resolve_left notLinux
  · contradiction

theorem apple_container_denied_until_admitted (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (apple : profile.runtime = .appleContainer)
    (notAdmitted : observation.appleAdmitted = false) :
    admitTool host profile observation = none := by
  simp [admitTool, apple, notAdmitted]

theorem untrusted_runner_denied (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (untrusted : profile.runnerTrusted = false) :
    admitTool host profile observation = none := by
  simp [admitTool, untrusted]

theorem missing_engine_limits_denied (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (missing : observation.engineLimits = false) :
    admitTool host profile observation = none := by
  simp [admitTool, missing]

theorem malformed_digest_denied (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (malformed : ¬ WellFormedDigest profile.image.imageId) :
    admitTool host profile observation = none := by
  simp [admitTool, malformed]

theorem tagged_image_denied (host : HostOs) (profile : ToolProfile) (observation : Observation)
    (tagged : profile.image.tagged = true) : admitTool host profile observation = none := by
  simp [admitTool, tagged]

theorem inspected_id_mismatch_denied (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (mismatch : observation.inspectedId ≠ profile.image.imageId) :
    admitTool host profile observation = none := by
  simp [admitTool, mismatch]

theorem failed_probe_denied_and_not_cached (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (cache : AdmissionCache) (failed : observation.probe = false) :
    admitTool host profile observation = none ∧
      cacheAdmission cache (admitTool host profile observation) = cache := by
  simp [admitTool, failed, cacheAdmission]

theorem admitted_has_no_network_and_readonly_mounts (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (admitted : Admitted)
    (success : admitTool host profile observation = some admitted) :
    admitted.network = .none ∧ admitted.rootfs = .readOnly ∧ admitted.inputs = .readOnly := by
  simp only [admitTool] at success
  split at success
  · cases success
    simp
  · contradiction

theorem cacheAdmission_preserves_consistent (cache : AdmissionCache) (result : Option Admitted)
    (consistent : ∀ entry ∈ cache, entry.1 = entry.2.key) :
    ∀ entry ∈ cacheAdmission cache result, entry.1 = entry.2.key := by
  cases result with
  | none => simpa [cacheAdmission] using consistent
  | some value =>
    intro entry member
    simp only [cacheAdmission, List.mem_cons] at member
    rcases member with rfl | member
    · rfl
    · exact consistent entry member

theorem cache_hit_requires_same_digest (cache : AdmissionCache) (key : AdmissionKey)
    (admitted : Admitted) (consistent : ∀ entry ∈ cache, entry.1 = entry.2.key)
    (hit : cacheLookup cache key = some admitted) : key.digest = admitted.key.digest := by
  simp only [cacheLookup, Option.map_eq_some_iff] at hit
  obtain ⟨entry, found, value⟩ := hit
  have member := List.mem_of_find?_eq_some found
  have keyEq : entry.1 = key := by
    have predicate := List.find?_some found
    simpa using predicate
  rw [← keyEq, consistent entry member, value]

theorem cache_hit_profile_digest (cache : AdmissionCache) (profile : ToolProfile)
    (admitted : Admitted) (consistent : ∀ entry ∈ cache, entry.1 = entry.2.key)
    (hit : cacheLookup cache (profileKey profile) = some admitted) :
    admitted.key.digest = profile.image.imageId := by
  exact (cache_hit_requires_same_digest cache (profileKey profile) admitted consistent hit).symm

/-- Every successful admission is constructed from its container key and restrictions. -/
theorem admission_has_no_host_binary_constructor (host : HostOs) (profile : ToolProfile)
    (observation : Observation) (admitted : Admitted)
    (success : admitTool host profile observation = some admitted) :
    ∃ key, admitted = ⟨key, .none, .readOnly, .readOnly⟩ := by
  simp only [admitTool] at success
  split at success
  · cases success
    simp
  · contradiction

end NokoSpec.Services.MediaToolContainer
