-- Proof for `runprogress.replacement_allowed` (odin/runprogress/replace.odin).
-- The definition mirrors the production procedure condition by condition.
-- It proves the predicate only. IO and evidence provenance need tests.

namespace Replacement

structure Facts where
  stopConfirmed : Bool
  effectsSafe : Bool
  cancelled : Bool
  expired : Bool
  latched : Bool
  nextEligible : Bool
  oldAttempt : Nat
  attemptBound : Nat
  allowanceUsed : Nat
  maxReplacements : Nat
  rootUsed : Nat
  rootLimit : Nat

-- True exactly when the production predicate returns Deny.None.
def allowed (f : Facts) : Bool :=
  !f.cancelled && !f.expired && !f.latched && f.stopConfirmed && f.effectsSafe &&
  f.nextEligible && decide (f.oldAttempt < f.attemptBound) &&
  decide (f.allowanceUsed < f.maxReplacements) && decide (f.rootUsed < f.rootLimit)

theorem allowed_needs_confirmed_safe_stop (f : Facts) (h : allowed f = true) :
    f.stopConfirmed = true ∧ f.effectsSafe = true := by
  obtain ⟨sc, es, ca, ex, la, ne, oa, ab, au, mr, ru, rl⟩ := f
  cases sc <;> cases es <;> cases ca <;> cases ex <;> simp_all [allowed]

theorem allowed_needs_no_cancel_or_expiry (f : Facts) (h : allowed f = true) :
    f.cancelled = false ∧ f.expired = false := by
  obtain ⟨sc, es, ca, ex, la, ne, oa, ab, au, mr, ru, rl⟩ := f
  cases sc <;> cases es <;> cases ca <;> cases ex <;> simp_all [allowed]

theorem allowed_has_fresh_attempt (f : Facts) (h : allowed f = true) :
    f.oldAttempt + 1 ≤ f.attemptBound := by
  simp [allowed] at h
  omega

theorem allowed_post_charge_within_bounds (f : Facts) (h : allowed f = true) :
    f.allowanceUsed + 1 ≤ f.maxReplacements ∧ f.rootUsed + 1 ≤ f.rootLimit := by
  simp [allowed] at h
  omega

-- Cancellation dominates every other fact.
theorem cancel_blocks (f : Facts) (h : f.cancelled = true) : allowed f = false := by
  unfold allowed
  simp [h]

end Replacement
