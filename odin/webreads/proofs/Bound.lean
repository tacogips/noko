/- The guard of odin/webreads `fits`, over the natural interpretations of its
u64 operands. The division guard holds exactly when the appended rows fit, and
a success means the product and the sum are representable. This covers the
arithmetic only, not encoding or IO. -/

def fits (used count width cap : Nat) : Bool :=
  decide (used ≤ cap ∧ (width = 0 ∨ count ≤ (cap - used) / width))

theorem fits_iff (used count width cap : Nat) :
    fits used count width cap = true ↔ used + count * width ≤ cap := by
  unfold fits
  rw [decide_eq_true_iff]
  by_cases hw : width = 0
  · subst hw
    constructor
    · intro h
      have hu := h.1
      omega
    · intro h
      exact ⟨by omega, Or.inl rfl⟩
  · have hpos : 0 < width := Nat.pos_of_ne_zero hw
    rw [Nat.le_div_iff_mul_le hpos]
    constructor
    · intro h
      have hu := h.1
      cases h.2 with
      | inl zero => exact absurd zero hw
      | inr room => omega
    · intro h
      exact ⟨by omega, Or.inr (by omega)⟩

theorem fits_representable (used count width cap : Nat) (hcap : cap < 18446744073709551616)
    (h : fits used count width cap = true) :
    count * width < 18446744073709551616 ∧ used + count * width < 18446744073709551616 := by
  have total := (fits_iff used count width cap).mp h
  constructor
  · omega
  · omega

#guard fits 0 0 0 0 == true
#guard fits 512 1 15872 16384 == true
#guard fits 512 1 15873 16384 == false
#guard fits 16384 0 128 16384 == true
#guard fits 16385 0 0 16384 == false
#guard fits 0 16 288 15872 == true
#guard fits 0 18446744073709551615 1 18446744073709551615 == true
#guard fits 1 18446744073709551615 1 18446744073709551615 == false
#guard fits 0 18446744073709551615 18446744073709551615 18446744073709551615 == false
