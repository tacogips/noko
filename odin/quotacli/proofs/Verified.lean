-- Publication decision and reset classification of odin/quotacli.
--
-- Scope: the pure guards of `publish_allowed` and `reset_state` in
-- odin/quotacli/cli.odin. Reader freshness is taken as given. Both Fresh and
-- Stale permit publication when the other guards hold. The model proves the
-- Boolean decision equals the stated guard conjunction for every input, that
-- an absent reset stays unknown, and that a present reset expires exactly at
-- or before receipt over UInt64. Native tests and the Quint replay tie these
-- definitions to production. Clock, Reader, bytes and ownership are covered
-- by native tests only. No `sorry`, no admits, no added axioms.

namespace Verified

inductive Fresh where
  | invalid
  | fresh
  | stale
  deriving DecidableEq

structure Pub where
  ticketOk : Bool
  agree : Bool
  codeOk : Bool
  cleanupClear : Bool
  keyOk : Bool
  fresh : Fresh
  windows : Nat
  creditsPresent : Bool

/-- The Boolean decision, written like `publish_allowed`. -/
def allowed (p : Pub) : Bool :=
  p.ticketOk && p.agree && p.codeOk && p.cleanupClear && p.keyOk &&
    (p.fresh == Fresh.fresh || p.fresh == Fresh.stale) &&
    decide (p.windows ≤ 2) && (decide (0 < p.windows) || p.creditsPresent)

/-- The reviewed guards, stated independently. -/
def spec (p : Pub) : Prop :=
  p.ticketOk = true ∧ p.agree = true ∧ p.codeOk = true ∧ p.cleanupClear = true ∧
    p.keyOk = true ∧ (p.fresh = Fresh.fresh ∨ p.fresh = Fresh.stale) ∧
    p.windows ≤ 2 ∧ (0 < p.windows ∨ p.creditsPresent = true)

theorem allowed_iff (p : Pub) : allowed p = true ↔ spec p := by
  simp [allowed, spec, Bool.and_eq_true, Bool.or_eq_true, and_assoc]

/-- Each guard is necessary. -/
theorem denial_ticket (p : Pub) (h : p.ticketOk = false) : allowed p = false := by
  simp [allowed, h]

theorem denial_key (p : Pub) (h : p.keyOk = false) : allowed p = false := by
  simp [allowed, h]

theorem denial_invalid (p : Pub) (h : p.fresh = Fresh.invalid) : allowed p = false := by
  simp [allowed, h]

theorem denial_three_windows (p : Pub) (h : 2 < p.windows) : allowed p = false := by
  have : ¬ p.windows ≤ 2 := by omega
  simp [allowed, this]

/-- Fresh and Stale both publish when every other guard holds. -/
theorem stale_publishes (p : Pub) (h : spec p) (_s : p.fresh = Fresh.stale) : allowed p = true :=
  (allowed_iff p).2 h

/-- Reset classification: unknown without a reset, else expired iff at or before receipt. -/
def expired (present : Bool) (reset received : UInt64) : Option Bool :=
  if present then some (decide (reset ≤ received)) else none

theorem absent_stays_unknown (reset received : UInt64) : expired false reset received = none := by
  simp [expired]

theorem present_exact (reset received : UInt64) :
    expired true reset received = some true ↔ reset ≤ received := by
  simp [expired]

theorem present_pending (reset received : UInt64) :
    expired true reset received = some false ↔ received < reset := by
  simp [expired, UInt64.not_le]

theorem equality_expires (c : UInt64) : expired true c c = some true := by
  simp [expired]

-- Concrete oracle over zero, equality, adjacent and maximum times.
example : expired true 0 0 = some true := by decide
example : expired true 0 100 = some true := by decide
example : expired true 99 100 = some true := by decide
example : expired true 100 100 = some true := by decide
example : expired true 101 100 = some false := by decide
example : expired true 18446744073709551615 18446744073709551615 = some true := by decide
example : expired true 18446744073709551615 18446744073709551614 = some false := by decide
example : expired true 0 18446744073709551615 = some true := by decide
example : expired false 5 100 = none := by decide

-- Boolean combinations at the boundary window counts.
example : allowed ⟨true, true, true, true, true, .fresh, 0, true⟩ = true := by decide
example : allowed ⟨true, true, true, true, true, .stale, 2, false⟩ = true := by decide
example : allowed ⟨true, true, true, true, true, .stale, 0, false⟩ = false := by decide
example : allowed ⟨true, true, true, true, true, .fresh, 3, true⟩ = false := by decide
example : allowed ⟨true, true, true, true, true, .invalid, 1, true⟩ = false := by decide
example : allowed ⟨false, true, true, true, true, .fresh, 1, true⟩ = false := by decide
example : allowed ⟨true, false, true, true, true, .fresh, 1, true⟩ = false := by decide
example : allowed ⟨true, true, false, true, true, .fresh, 1, true⟩ = false := by decide
example : allowed ⟨true, true, true, false, true, .fresh, 1, true⟩ = false := by decide
example : allowed ⟨true, true, true, true, false, .fresh, 1, true⟩ = false := by decide

#print axioms allowed_iff
#print axioms present_exact
#print axioms present_pending

end Verified
