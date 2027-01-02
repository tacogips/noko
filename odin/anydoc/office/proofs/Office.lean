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

-- `entry_size` in ole.odin: a version 4 size is its two words, high above low.
def streamSize (high low : Nat) : Nat := high * 2 ^ 32 + low

theorem streamSize_fits (high low : Nat) (hh : high < 2 ^ 32) (hl : low < 2 ^ 32) :
    streamSize high low < 2 ^ 64 := by
  unfold streamSize
  omega

-- A set high word is beyond the stream cap, whatever the low word says.
theorem streamSize_high (high low : Nat) (h : 0 < high) : 32000000 < streamSize high low := by
  unfold streamSize
  omega

example : streamSize 0 4096 = 4096 := by decide
example : streamSize 1 4096 = 4294971392 := by decide

-- `put_tabs` in sheet.odin: `n` tabs into `room` free bytes.
def tabsFit (n room : Nat) : Nat := min n room
def tabsDebit (n room : Nat) : Nat := min n (room + 1)

theorem tabs_bounds (n room : Nat) :
    tabsFit n room ≤ room ∧ tabsDebit n room ≤ n ∧ tabsDebit n room ≤ room + 1 := by
  unfold tabsFit tabsDebit
  omega

-- The debit is the tabs written, plus one for the first that does not fit.
theorem tabs_debit (n room : Nat) :
    tabsDebit n room = tabsFit n room + (if tabsFit n room < n then 1 else 0) := by
  unfold tabsFit tabsDebit
  split <;> omega

end Office
