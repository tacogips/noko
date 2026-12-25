-- Arithmetic of odin/anydoc/office: the range test of every checked read, the sector
-- offset, the column bound and the charge sums. It covers the arithmetic only, not the
-- Odin code; the package tests hold the Odin procedures to the same values.
namespace Office

-- `fits` in office.odin.
def fits (off n total : Nat) : Prop := off ≤ total ∧ n ≤ total - off

theorem fits_sound (off n total : Nat) (h : fits off n total) : off + n ≤ total := by
  unfold fits at h
  omega

theorem fits_complete (off n total : Nat) (h : off + n ≤ total) : fits off n total := by
  unfold fits
  omega

-- `sector_data` in ole.odin: the offset and the end of a sector stay inside u64.
theorem sector_no_wrap (id ss : Nat) (hid : id < 2 ^ 32) (hss : ss ≤ 4096) :
    (id + 1) * ss + ss < 2 ^ 64 := by
  have h : (id + 1) * ss ≤ 2 ^ 32 * 4096 := Nat.mul_le_mul (by omega) hss
  omega

-- Three letters of a cell reference, A = 1.
def column (a b c : Nat) : Nat := (a * 26 + b) * 26 + c

theorem column_bound (a b c : Nat) (ha : a ≤ 26) (hb : b ≤ 26) (hc : c ≤ 26) :
    column a b c ≤ 18278 := by
  unfold column
  omega

example : column 0 0 1 = 1 := by decide
example : column 0 0 26 = 26 := by decide
example : column 0 1 1 = 27 := by decide
example : column 0 26 26 = 702 := by decide
example : column 24 6 4 = 16384 := by decide
example : column 24 6 5 = 16385 := by decide

-- OPEN_PASSES * len(input) + compressed + PART_PASSES * inflated.
theorem prices_no_wrap (s c u : Nat) (hs : s ≤ 256000000) (hc : c ≤ 256000000)
    (hu : u ≤ 32000000) : 2 * s + (c + 5 * u) < 2 ^ 64 := by
  omega

end Office
