-- Proof for `runprogress.admit_repair` (odin/runprogress/admission.odin).
-- The definition mirrors the production acceptance conditions.
-- It proves the decision only. IO and evidence provenance need tests.

namespace PromptAdmission

structure Facts where
  finalLimit : Nat
  defaultLimit : Nat
  parentSafe : Bool
  repaired : Bool
  cancelled : Bool
  expired : Bool
  ownerOk : Bool
  revoked : Bool
  consent : Bool
  grantPresent : Bool
  grantMatches : Bool
  inputDistinct : Bool
  oldFrame : Nat
  newFrame : Nat
  schedulerStopped : Bool
  allowanceUsed : Nat
  maxReplacements : Nat
  attempt : Nat
  maxAttempts : Nat
  revisionRoom : Bool
  used : Nat
  stepLimit : Nat
  stepCeiling : Nat
  renewed : Nat

def chargeAllowed (f : Facts) : Bool :=
  decide (0 < f.stepLimit) && decide (f.stepLimit ≤ f.stepCeiling) &&
  (if f.used < f.stepLimit then decide (f.renewed = 0)
   else decide (f.stepLimit < f.renewed) && decide (f.renewed ≤ f.stepCeiling) &&
        decide (f.used < f.renewed))

def effectiveLimit (f : Facts) : Nat :=
  if f.used < f.stepLimit then f.stepLimit else f.renewed

def allowed (f : Facts) : Bool :=
  decide (0 < f.finalLimit) && decide (f.finalLimit ≤ f.defaultLimit) &&
  f.parentSafe && !f.repaired && !f.cancelled && !f.expired && f.ownerOk &&
  !f.revoked && f.consent && f.grantPresent && f.grantMatches && f.inputDistinct &&
  decide (0 < f.newFrame) && decide (f.newFrame < f.oldFrame) &&
  decide (f.newFrame ≤ f.finalLimit) && !f.schedulerStopped &&
  decide (f.allowanceUsed < f.maxReplacements) && decide (f.attempt < f.maxAttempts) &&
  f.revisionRoom && chargeAllowed f

theorem accepted_frame_is_strictly_smaller_and_fits (f : Facts) (h : allowed f = true) :
    f.newFrame < f.oldFrame ∧ f.newFrame ≤ f.finalLimit := by
  simp only [allowed, Bool.and_eq_true, decide_eq_true_eq] at h
  omega

theorem accepted_has_fresh_matching_authority (f : Facts) (h : allowed f = true) :
    f.consent = true ∧ f.grantMatches = true ∧ f.revoked = false ∧ f.cancelled = false := by
  simp only [allowed, Bool.and_eq_true, Bool.not_eq_true'] at h
  simp [h]

theorem accepted_parent_is_safe_and_unconsumed (f : Facts) (h : allowed f = true) :
    f.parentSafe = true ∧ f.repaired = false := by
  simp only [allowed, Bool.and_eq_true, Bool.not_eq_true'] at h
  simp [h]

theorem consumption_excludes_a_second_acceptance (f : Facts) (h : f.repaired = true) :
    allowed f = false := by
  simp [allowed, h]

theorem accepted_charge_is_bounded (f : Facts) (h : allowed f = true) :
    f.used + 1 ≤ effectiveLimit f ∧ effectiveLimit f ≤ f.stepCeiling ∧
    f.allowanceUsed + 1 ≤ f.maxReplacements := by
  simp only [allowed, chargeAllowed, Bool.and_eq_true, decide_eq_true_eq] at h
  unfold effectiveLimit
  by_cases hu : f.used < f.stepLimit
  · simp only [hu, ite_true, decide_eq_true_eq] at h ⊢
    omega
  · simp only [hu, ite_false, Bool.and_eq_true, decide_eq_true_eq] at h ⊢
    omega

theorem depletion_needs_a_strict_renewal (f : Facts) (h : allowed f = true)
    (d : f.stepLimit ≤ f.used) : f.stepLimit < f.renewed := by
  have hu : ¬ f.used < f.stepLimit := by omega
  simp only [allowed, chargeAllowed, hu, ite_false, Bool.and_eq_true, decide_eq_true_eq] at h
  omega

-- Boundary vectors shared with repair_boundary_vectors_match_the_lean_definition
-- in admission_test.odin.

def vector (newFrame finalLimit used renewed : Nat) : Facts :=
  { finalLimit := finalLimit, defaultLimit := 262144, parentSafe := true, repaired := false,
    cancelled := false, expired := false, ownerOk := true, revoked := false,
    consent := true, grantPresent := true, grantMatches := true, inputDistinct := true,
    oldFrame := 200, newFrame := newFrame, schedulerStopped := false, allowanceUsed := 0,
    maxReplacements := 1, attempt := 1, maxAttempts := 2, revisionRoom := true,
    used := used, stepLimit := 4, stepCeiling := 6, renewed := renewed }

example : allowed (vector 150 160 1 0) = true := by decide
example : allowed (vector 160 160 1 0) = true := by decide
example : allowed (vector 161 160 1 0) = false := by decide
example : allowed (vector 199 200 1 0) = true := by decide
example : allowed (vector 200 200 1 0) = false := by decide
example : allowed (vector 150 160 1 5) = false := by decide
example : allowed (vector 150 160 4 0) = false := by decide
example : allowed (vector 150 160 4 4) = false := by decide
example : allowed (vector 150 160 4 5) = true := by decide
example : allowed (vector 150 160 4 6) = true := by decide
example : allowed (vector 150 160 4 7) = false := by decide
example : allowed (vector 150 160 5 5) = false := by decide

end PromptAdmission
