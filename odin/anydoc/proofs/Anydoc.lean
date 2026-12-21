-- Proofs for the pure decisions of `odin/anydoc` (see contract.md):
--   1. A checked debit never exceeds its cap, never changes anything when refused,
--      and chaining accepted debits stays within the cap and adds exactly.
--   2. Read admission returning Ok implies every modeled authority condition:
--      regular file, owner is the effective uid, owner-only permissions, one link,
--      same device, a non-negative size within the item cap and the remaining batch
--      input allowance.
--   3. The output allowance is no larger than the item cap or the remaining batch
--      output allowance, so a result range never leaves the batch cap.
--   4. The same boundary vectors as odin/anydoc/proofs/vectors.txt, checked by
--      `decide` against the Lean model of the Odin predicates.
-- Bit tests on st_mode are modeled by Bool fields here; Odin's bit arithmetic is held
-- to the same vectors by the package test and by an independent Python evaluation.
-- Out of scope: Odin compilation, file I/O and format parsers. No holes, no axioms.

namespace Anydoc

/-! ## 1. Checked debits -/

theorem ite_t {α : Type} {c : Prop} [Decidable c] {a b : α} (h : c) : (if c then a else b) = a := by
  simp [h]

theorem ite_f {α : Type} {c : Prop} [Decidable c] {a b : α} (h : ¬ c) : (if c then a else b) = b := by
  simp [h]

def charge (cap used n : Nat) : Option Nat :=
  if used ≤ cap ∧ n ≤ cap - used then some (used + n) else none

theorem charge_some (cap used n u : Nat) (h : charge cap used n = some u) :
    used ≤ cap ∧ n ≤ cap - used ∧ u = used + n := by
  unfold charge at h
  by_cases hc : used ≤ cap ∧ n ≤ cap - used
  · rw [ite_t hc] at h
    injection h with h
    omega
  · rw [ite_f hc] at h
    cases h

theorem charge_bounded (cap used n u : Nat) (h : charge cap used n = some u) : u ≤ cap := by
  have := charge_some cap used n u h
  omega

theorem charge_refused_is_none (cap used n : Nat) (h : ¬ (used ≤ cap ∧ n ≤ cap - used)) :
    charge cap used n = none := by
  unfold charge
  rw [ite_f h]

theorem charge_exact_fit (cap used n : Nat) (h1 : used ≤ cap) (h2 : n ≤ cap - used) :
    charge cap used n = some (used + n) := by
  unfold charge
  rw [ite_t (And.intro h1 h2)]

theorem charge_twice (cap used n m u1 u2 : Nat) (h1 : charge cap used n = some u1)
    (h2 : charge cap u1 m = some u2) : u2 ≤ cap ∧ u2 = used + n + m := by
  have a := charge_some cap used n u1 h1
  have b := charge_some cap u1 m u2 h2
  omega

-- No 64-bit wrap: with a cap below 2^64 every accepted total stays below 2^64.
theorem charge_no_wrap (cap used n u : Nat) (hcap : cap < 2 ^ 64) (h : charge cap used n = some u) :
    u < 2 ^ 64 :=
  Nat.lt_of_le_of_lt (charge_bounded cap used n u h) hcap

/-! ## 2. Read admission -/

inductive Verdict where
  | ok | notRegular | wrongOwner | notPrivate | linked | otherDevice | badSize | tooLarge | batchInput
  deriving DecidableEq

structure Facts where
  regular : Bool
  ownerOk : Bool
  privateOk : Bool
  links : Nat
  sameDev : Bool
  negative : Bool
  size : Nat

def admitRead (f : Facts) (itemCap batchCap used : Nat) : Verdict :=
  if f.regular = false then Verdict.notRegular
  else if f.ownerOk = false then Verdict.wrongOwner
  else if f.privateOk = false then Verdict.notPrivate
  else if f.links ≠ 1 then Verdict.linked
  else if f.sameDev = false then Verdict.otherDevice
  else if f.negative = true then Verdict.badSize
  else if itemCap < f.size then Verdict.tooLarge
  else if batchCap < used ∨ batchCap - used < f.size then Verdict.batchInput
  else Verdict.ok

theorem admit_sound (f : Facts) (c b u : Nat) (h : admitRead f c b u = Verdict.ok) :
    f.regular = true ∧ f.ownerOk = true ∧ f.privateOk = true ∧ f.links = 1 ∧
    f.sameDev = true ∧ f.negative = false ∧ f.size ≤ c ∧ u ≤ b ∧ f.size ≤ b - u := by
  unfold admitRead at h
  by_cases c1 : f.regular = false
  · rw [ite_t c1] at h
    cases h
  rw [ite_f c1] at h
  by_cases c2 : f.ownerOk = false
  · rw [ite_t c2] at h
    cases h
  rw [ite_f c2] at h
  by_cases c3 : f.privateOk = false
  · rw [ite_t c3] at h
    cases h
  rw [ite_f c3] at h
  by_cases c4 : f.links ≠ 1
  · rw [ite_t c4] at h
    cases h
  rw [ite_f c4] at h
  by_cases c5 : f.sameDev = false
  · rw [ite_t c5] at h
    cases h
  rw [ite_f c5] at h
  by_cases c6 : f.negative = true
  · rw [ite_t c6] at h
    cases h
  rw [ite_f c6] at h
  by_cases c7 : c < f.size
  · rw [ite_t c7] at h
    cases h
  rw [ite_f c7] at h
  by_cases c8 : b < u ∨ b - u < f.size
  · rw [ite_t c8] at h
    cases h
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩
  · simpa using c1
  · simpa using c2
  · simpa using c3
  · simpa using c4
  · simpa using c5
  · simpa using c6
  · omega
  · omega
  · omega

-- A refused read never reports Ok, whichever authority condition fails.
theorem foreign_owner_refused (f : Facts) (c b u : Nat) (h : f.regular = true) (h2 : f.ownerOk = false) :
    admitRead f c b u = Verdict.wrongOwner := by
  have n1 : ¬ (f.regular = false) := by simp [h]
  unfold admitRead
  rw [ite_f n1, ite_t h2]

theorem public_mode_refused (f : Facts) (c b u : Nat) (h : f.regular = true) (h2 : f.ownerOk = true)
    (h3 : f.privateOk = false) : admitRead f c b u = Verdict.notPrivate := by
  have n1 : ¬ (f.regular = false) := by simp [h]
  have n2 : ¬ (f.ownerOk = false) := by simp [h2]
  unfold admitRead
  rw [ite_f n1, ite_f n2, ite_t h3]

/-! ## 3. Output allowance -/

def allowance (item batch used : Nat) : Nat := min item (batch - used)

theorem allowance_le_item (item batch used : Nat) : allowance item batch used ≤ item := by
  unfold allowance
  omega

theorem allowance_fits_batch (item batch used : Nat) (h : used ≤ batch) :
    used + allowance item batch used ≤ batch := by
  unfold allowance
  omega

theorem allowance_zero_when_exhausted (item batch used : Nat) (h : batch ≤ used) :
    allowance item batch used = 0 := by
  unfold allowance
  omega

/-! ## 4. Shared boundary vectors (odin/anydoc/proofs/vectors.txt) -/

example : charge 10 0 10 = some 10 := by decide
example : charge 10 0 11 = none := by decide
example : charge 10 4 6 = some 10 := by decide
example : charge 10 4 7 = none := by decide
example : charge 10 10 0 = some 10 := by decide
example : charge 10 10 1 = none := by decide
example : charge 0 0 0 = some 0 := by decide
example : charge 0 0 1 = none := by decide
example : charge 5 6 0 = none := by decide
example : charge 18446744073709551615 18446744073709551615 0 = some 18446744073709551615 := by decide
example : charge 18446744073709551615 1 18446744073709551615 = none := by decide
example : charge 18446744073709551615 0 18446744073709551615 = some 18446744073709551615 := by decide

def good : Facts :=
  { regular := true, ownerOk := true, privateOk := true, links := 1, sameDev := true,
    negative := false, size := 100 }

example : admitRead good 1000 5000 0 = Verdict.ok := by decide
example : admitRead { good with privateOk := false } 1000 5000 0 = Verdict.notPrivate := by decide
example : admitRead { good with regular := false } 1000 5000 0 = Verdict.notRegular := by decide
example : admitRead { good with ownerOk := false } 1000 5000 0 = Verdict.wrongOwner := by decide
example : admitRead { good with links := 2 } 1000 5000 0 = Verdict.linked := by decide
example : admitRead { good with links := 0 } 1000 5000 0 = Verdict.linked := by decide
example : admitRead { good with sameDev := false } 1000 5000 0 = Verdict.otherDevice := by decide
example : admitRead { good with negative := true } 1000 5000 0 = Verdict.badSize := by decide
example : admitRead { good with size := 0 } 1000 5000 0 = Verdict.ok := by decide
example : admitRead { good with size := 1000 } 1000 5000 0 = Verdict.ok := by decide
example : admitRead { good with size := 1001 } 1000 5000 0 = Verdict.tooLarge := by decide
example : admitRead good 1000 5000 4900 = Verdict.ok := by decide
example : admitRead good 1000 5000 4901 = Verdict.batchInput := by decide
example : admitRead good 1000 5000 5000 = Verdict.batchInput := by decide
example : admitRead { good with size := 0 } 1000 5000 5000 = Verdict.ok := by decide

end Anydoc
