/-
Admission safety of legacy plugin launch and acquisition. The two decisions
mirror `decide_launch` and `decide_acquire` in odin/pluginexec/decide.odin in
the same order. Tiers are numbers: 0 read, 1 write, 2 emit.
-/

namespace Pluginexec

structure LaunchFacts where
  denied : Bool
  disabled : Bool
  ambiguous : Bool
  manifestDigestOk : Bool
  manifestIdOk : Bool
  binaryOk : Bool
  tiered : Bool
  tier : Nat
  required : Nat

inductive Launch where
  | allow
  | denied
  | disabled
  | ambiguous
  | manifestDrift
  | identityDrift
  | binaryDrift
  | untiered
  | underTier
deriving DecidableEq

def decideLaunch (f : LaunchFacts) : Launch :=
  if f.denied then .denied
  else if f.disabled then .disabled
  else if f.ambiguous then .ambiguous
  else if !f.manifestDigestOk then .manifestDrift
  else if !f.manifestIdOk then .identityDrift
  else if !f.binaryOk then .binaryDrift
  else if !f.tiered then .untiered
  else if f.tier < f.required then .underTier
  else .allow

/-- An admitted launch satisfies every precondition at once. -/
theorem allow_requires (f : LaunchFacts) (h : decideLaunch f = .allow) :
    f.denied = false ∧ f.disabled = false ∧ f.ambiguous = false ∧
    f.manifestDigestOk = true ∧ f.manifestIdOk = true ∧ f.binaryOk = true ∧
    f.tiered = true ∧ f.required ≤ f.tier := by
  obtain ⟨d, off, amb, md, mi, bin, tiered, tier, required⟩ := f
  cases d <;> cases off <;> cases amb <;> cases md <;> cases mi <;> cases bin <;>
    cases tiered <;> simp [decideLaunch] at h ⊢
  exact h

theorem denial_safety (f : LaunchFacts) (h : f.denied = true) :
    decideLaunch f ≠ .allow := by
  intro allowed
  have := (allow_requires f allowed).1
  simp [h] at this

theorem drift_safety (f : LaunchFacts)
    (h : f.manifestDigestOk = false ∨ f.manifestIdOk = false ∨ f.binaryOk = false) :
    decideLaunch f ≠ .allow := by
  intro allowed
  obtain ⟨_, _, _, digest, identity, binary, _, _⟩ := allow_requires f allowed
  cases h with
  | inl bad => simp [bad] at digest
  | inr rest =>
    cases rest with
    | inl bad => simp [bad] at identity
    | inr bad => simp [bad] at binary

theorem trust_safety (f : LaunchFacts)
    (h : f.disabled = true ∨ f.tiered = false ∨ f.tier < f.required) :
    decideLaunch f ≠ .allow := by
  intro allowed
  obtain ⟨_, enabled, _, _, _, _, tiered, enough⟩ := allow_requires f allowed
  cases h with
  | inl bad => simp [bad] at enabled
  | inr rest =>
    cases rest with
    | inl bad => simp [bad] at tiered
    | inr under => omega

structure AcquireFacts where
  installed : Bool
  buildHooks : Bool
  signatureOk : Bool
  serial : Nat
  storedSerial : Nat

inductive Acquire where
  | allow
  | installed
  | signature
  | serialRollback
  | buildHooks
deriving DecidableEq

def decideAcquire (f : AcquireFacts) : Acquire :=
  if f.installed then .installed
  else if !f.signatureOk then .signature
  else if f.serial < f.storedSerial then .serialRollback
  else if f.buildHooks then .buildHooks
  else .allow

theorem acquisition_safety (f : AcquireFacts) (h : decideAcquire f = .allow) :
    f.installed = false ∧ f.signatureOk = true ∧ f.storedSerial ≤ f.serial ∧
    f.buildHooks = false := by
  obtain ⟨installed, hooks, signed, serial, stored⟩ := f
  by_cases rollback : serial < stored
  · cases installed <;> cases signed <;> cases hooks <;> simp [decideAcquire, rollback] at h
  · cases installed <;> cases signed <;> cases hooks <;> simp [decideAcquire, rollback] at h ⊢
    all_goals omega

/-- The watermark after one decision never falls. -/
def watermark (f : AcquireFacts) : Nat :=
  if decideAcquire f = .allow then f.serial else f.storedSerial

theorem watermark_monotone (f : AcquireFacts) : f.storedSerial ≤ watermark f := by
  unfold watermark
  by_cases allowed : decideAcquire f = .allow
  · simp [allowed]
    exact (acquisition_safety f allowed).2.2.1
  · simp [allowed]

end Pluginexec
