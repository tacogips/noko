-- Size admission of the loopback web host
-- (docs/migration/noko-local-web-and-health.md, "Acceptance after approval").
--
-- Scope is the two unsigned comparisons only. `size_admit` and `append_fits`
-- in odin/localweb/admission.odin are these definitions. The `#guard` rows are
-- read by odin/localweb/check.py and run against the production procedures.
-- No `sorry`, no admits, no added axioms.

namespace LocalWeb

def sizeAdmit (announced accumulated cap : UInt64) : Bool :=
  decide (announced ≤ cap) && decide (accumulated ≤ cap)

def appendFits (accumulated incoming cap : UInt64) : Bool :=
  decide (accumulated ≤ cap) && decide (incoming ≤ cap - accumulated)

/-- Admission succeeds exactly when both counts are within the route cap. -/
theorem size_admit_iff (announced accumulated cap : UInt64) :
    sizeAdmit announced accumulated cap = true ↔ announced ≤ cap ∧ accumulated ≤ cap := by
  simp only [sizeAdmit, Bool.and_eq_true, decide_eq_true_eq]

/-- Within the cap, the guarded comparison is exactly a safe addition. -/
theorem append_fits_iff (accumulated incoming cap : UInt64) (within : accumulated ≤ cap) :
    appendFits accumulated incoming cap = true ↔
      accumulated.toNat + incoming.toNat ≤ cap.toNat := by
  have bound : accumulated.toNat ≤ cap.toNat := UInt64.le_iff_toNat_le.mp within
  have room : (cap - accumulated).toNat = cap.toNat - accumulated.toNat :=
    UInt64.toNat_sub_of_le cap accumulated within
  simp only [appendFits, Bool.and_eq_true, decide_eq_true_eq, UInt64.le_iff_toNat_le, room]
  constructor
  · intro fits
    omega
  · intro sum
    exact ⟨by omega, by omega⟩

#guard sizeAdmit 0 0 0 == true
#guard sizeAdmit 10 10 10 == true
#guard sizeAdmit 11 0 10 == false
#guard sizeAdmit 0 11 10 == false
#guard sizeAdmit 18446744073709551615 0 10 == false
#guard appendFits 0 0 0 == true
#guard appendFits 4 6 10 == true
#guard appendFits 4 7 10 == false
#guard appendFits 1 18446744073709551615 18446744073709551615 == false
#guard appendFits 0 18446744073709551615 18446744073709551615 == true
#guard appendFits 11 0 10 == false

end LocalWeb
