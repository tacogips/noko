-- Strict exact clock selection of the fixture driver
-- (docs/migration/noko-clock-and-answer-controls.md, Clock contract).
--
-- Mirrors the "exact" branch of driver_now_ms in
-- odin/runhost/driver_darwin.odin under a strict request. `none` input stands
-- for an absent or rejected binding. A `none` result stands for the refusing
-- exit. Decoder validity is assumed here. The binary cases of fault_check.py
-- test that link.

namespace StrictClock

-- The largest representable instant, max(u64).
def limit : Nat := 18446744073709551615

structure Binding where
  start : Nat
  duration : Nat

def exactSample (decoded : Option Binding) : Option Nat :=
  match decoded with
  | none => none
  | some b => if b.start + b.duration ≤ limit then some (b.start + b.duration) else none

-- Success implies a valid input and representable equality.
theorem exact_sound (decoded : Option Binding) (value : Nat) (h : exactSample decoded = some value) :
    ∃ b, decoded = some b ∧ value = b.start + b.duration ∧ value ≤ limit := by
  cases decoded with
  | none => simp [exactSample] at h
  | some b =>
    by_cases fits : b.start + b.duration ≤ limit
    · simp [exactSample, fits] at h
      exact ⟨b, rfl, by omega, by omega⟩
    · simp [exactSample, fits] at h

-- An absent or rejected binding never succeeds.
theorem absent_refused : exactSample none = none := rfl

-- An overflowing sum never succeeds.
theorem overflow_refused (b : Binding) (h : limit < b.start + b.duration) : exactSample (some b) = none := by
  have no : ¬ b.start + b.duration ≤ limit := by omega
  simp [exactSample, no]

-- The converse for representable sums.
theorem valid_succeeds (b : Binding) (h : b.start + b.duration ≤ limit) :
    exactSample (some b) = some (b.start + b.duration) := by
  simp [exactSample, h]

end StrictClock
