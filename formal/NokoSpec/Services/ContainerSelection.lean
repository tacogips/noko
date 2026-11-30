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

structure EnvironmentOverrides where
  profile : Option String := none
  runtime : Option Runtime := none
  image : Option String := none
  deriving DecidableEq, Repr

def selectDefault (registry : Registry) (env : EnvironmentOverrides) : Option Target := do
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

-- `none` represents rejected environment syntax. Concrete selections never inspect it.
def selectTarget (registry : Registry) (env : Option EnvironmentOverrides) :
    Selection → Option Target
  | .concrete target => some target
  | .profile name overrides => (registry.profiles name).map (·.apply overrides)
  | .default => env.bind (selectDefault registry)

def resolve (registry : Registry) (env : Option EnvironmentOverrides)
    (available : Target → Bool) (selection : Selection) : Option Target :=
  (selectTarget registry env selection).filter available

-- Container mode is already selected. An omitted selector is the registered default.
def resolveContainerMode (registry : Registry) (env : Option EnvironmentOverrides)
    (available : Target → Bool) (selection : Option Selection) : Option Target :=
  resolve registry env available (selection.getD .default)

theorem implicit_default_matches_explicit_default (registry : Registry)
    (env : Option EnvironmentOverrides) (available : Target → Bool) :
    resolveContainerMode registry env available none =
      resolveContainerMode registry env available (some .default) := by rfl

theorem concrete_ignores_defaults (first second : Registry)
    (env₁ env₂ : Option EnvironmentOverrides) (available : Target → Bool) (target : Target) :
    resolve first env₁ available (.concrete target) =
      resolve second env₂ available (.concrete target) := by rfl

theorem profile_ignores_environment_default (registry : Registry)
    (env₁ env₂ : Option EnvironmentOverrides) (available : Target → Bool)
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

theorem unavailable_target_denied (registry : Registry) (env : Option EnvironmentOverrides)
    (available : Target → Bool) (selection : Selection) (target : Target)
    (selected : selectTarget registry env selection = some target)
    (unavailable : available target = false) :
    resolve registry env available selection = none := by
  simp [resolve, selected, unavailable]

end NokoSpec.Services.ContainerSelection
