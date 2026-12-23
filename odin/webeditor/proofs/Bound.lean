-- The bounded-append guard of the local workflow editor
-- (docs/migration/noko-web-editor.md, "Acceptance plan").
--
-- `fits` in odin/webeditor/types.odin is this definition. The `#guard` rows are
-- read by tests/web_editor/check.py and run against the production procedure.
-- The claim is arithmetic only: not IO, authorization or compiler correctness.

namespace WebEditor

def fits (used incoming cap : UInt64) : Bool :=
  decide (used ≤ cap) && decide (incoming ≤ cap - used)

/-- The guard holds exactly when the natural sum is within the cap. -/
theorem fits_iff (used incoming cap : UInt64) :
    fits used incoming cap = true ↔ used.toNat + incoming.toNat ≤ cap.toNat := by
  simp only [fits, Bool.and_eq_true, decide_eq_true_eq]
  constructor
  · intro ⟨within, room⟩
    have bound : used.toNat ≤ cap.toNat := UInt64.le_iff_toNat_le.mp within
    have difference : (cap - used).toNat = cap.toNat - used.toNat :=
      UInt64.toNat_sub_of_le cap used within
    have inside : incoming.toNat ≤ (cap - used).toNat := UInt64.le_iff_toNat_le.mp room
    omega
  · intro sum
    have within : used ≤ cap := UInt64.le_iff_toNat_le.mpr (by omega)
    have difference : (cap - used).toNat = cap.toNat - used.toNat :=
      UInt64.toNat_sub_of_le cap used within
    exact ⟨within, UInt64.le_iff_toNat_le.mpr (by omega)⟩

/-- An accepted addition is the natural sum, without wrap. -/
theorem fits_sum (used incoming cap : UInt64) (accepted : fits used incoming cap = true) :
    (used + incoming).toNat = used.toNat + incoming.toNat := by
  have bound := (fits_iff used incoming cap).mp accepted
  have top : cap.toNat < 2 ^ 64 := cap.toNat_lt
  rw [UInt64.toNat_add]
  exact Nat.mod_eq_of_lt (by omega)

#guard fits 0 0 0 == true
#guard fits 10 0 10 == true
#guard fits 9 1 10 == true
#guard fits 10 1 10 == false
#guard fits 11 0 10 == false
#guard fits 18446744073709551614 1 18446744073709551615 == true
#guard fits 18446744073709551615 1 18446744073709551615 == false
#guard fits 1 18446744073709551615 18446744073709551615 == false

end WebEditor
