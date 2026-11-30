import Std

namespace NokoSpec.Services.ExecutionAdmission

structure OverrideMarker where
  input : Option Nat
  trusted : Nat
  deriving DecidableEq

structure Admission where
  marker : OverrideMarker
  effective : Nat
  maxSteps : Option Nat
  deriving DecidableEq

def canonical (marker : OverrideMarker) (maxSteps : Option Nat) : Admission :=
  ⟨marker, marker.input.getD marker.trusted, maxSteps⟩

def validInput : Option Nat → Bool
  | none => true
  | some value => decide (0 < value ∧ value ≤ 2147483647)

/-- Models the version-one shape after parsing. The stored record is supplied by
the owner-checked SQLite read. The marker and witness are mutable snapshot data. -/
def recover (trusted : Nat) (maxSteps : Option Nat) (witnessEffective : Nat)
    (marker witness : Option OverrideMarker) (stored : Option Admission) : Option Nat :=
  match marker, witness, stored with
  | none, none, none => if witnessEffective = trusted then some trusted else none
  | some top, some config, some record =>
      if top = config ∧ config.trusted = trusted ∧ validInput config.input = true ∧
          record = canonical config maxSteps ∧ witnessEffective = record.effective then
        some record.effective
      else none
  | _, _, _ => none

theorem removing_both_markers_does_not_restore_legacy (trusted effective : Nat)
    (steps : Option Nat) (stored : Admission) :
    recover trusted steps effective none none (some stored) = none := rfl

theorem recovered_admission_agrees_with_store (trusted effective admitted : Nat)
    (steps : Option Nat) (marker witness : Option OverrideMarker) (stored : Admission)
    (accepted : recover trusted steps effective marker witness (some stored) = some admitted) :
    stored.maxSteps = steps ∧ stored.effective = admitted ∧ stored.marker.trusted = trusted := by
  cases marker with
  | none => simp [recover] at accepted
  | some top =>
    cases witness with
    | none => simp [recover] at accepted
    | some config =>
      simp only [recover] at accepted
      split at accepted
      · rename_i coherent
        have equal : stored.effective = admitted := Option.some.inj accepted
        rw [coherent.2.2.2.1]
        exact ⟨rfl, by simpa only [coherent.2.2.2.1] using equal, coherent.2.1⟩
      · simp at accepted

theorem genuine_legacy_uses_trusted_default (trusted : Nat) (steps : Option Nat) :
    recover trusted steps trusted none none none = some trusted := by
  simp [recover]

def totalStepLimit (explicit : Option Nat) (nodeCount recoveredLoopAllowance : Nat) : Nat :=
  explicit.getD (nodeCount + recoveredLoopAllowance)

theorem explicit_step_limit_takes_precedence (steps nodes allowance : Nat) :
    totalStepLimit (some steps) nodes allowance = steps := rfl

end NokoSpec.Services.ExecutionAdmission
