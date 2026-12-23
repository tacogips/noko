-- Contract obligations for the counters of `noko pdf` inspection
-- (docs/migration/noko-pdf-inspection.md, Proof and integration gates).
--
-- Scope: the admission decision `used <= cap && charge <= cap - used` that
-- every counter in odin/pdfinspect/limits.odin uses, over unsigned 64-bit
-- values written as natural numbers below 2^64. The theorems show that the
-- decision holds exactly when the natural sum fits the cap, that an admitted
-- addition is exact and cannot wrap, that a refusal leaves the usage as it
-- was, and that the subtraction `cap - used` never wraps once `used <= cap`
-- was checked. The boundary examples below use zero and the maximum and are
-- checked by `decide`. The same vectors are checked against the production
-- procedure in odin/pdfinspect/inspect_test.odin (test_admit_vectors).
-- Nothing here speaks for Odin compilation, parsing, decoding, file system
-- effects or memory safety. No `sorry`, no admits, no added axioms.

namespace PdfInspection

/-- 2^64, the number of unsigned 64-bit values. -/
abbrev U64 : Nat := 18446744073709551616

/-- The production decision. -/
def admit (used charge cap : Nat) : Bool :=
  decide (used ≤ cap) && decide (charge ≤ cap - used)

/-- The production counter step: add on admission, keep the usage otherwise. -/
def spend (used charge cap : Nat) : Nat :=
  if admit used charge cap = true then used + charge else used

/-- The decision is exactly "the natural sum fits the cap". -/
theorem admit_iff {used charge cap : Nat} :
    admit used charge cap = true ↔ used + charge ≤ cap := by
  unfold admit
  simp only [Bool.and_eq_true, decide_eq_true_eq]
  constructor
  · intro h
    omega
  · intro h
    omega

/-- A refused charge is a charge whose natural sum is over the cap. -/
theorem admit_false_iff {used charge cap : Nat} :
    admit used charge cap = false ↔ cap < used + charge := by
  have h := @admit_iff used charge cap
  constructor
  · intro hf
    by_cases hle : used + charge ≤ cap
    · have ht := h.mpr hle
      rw [hf] at ht
      cases ht
    · omega
  · intro hlt
    cases hb : admit used charge cap
    · rfl
    · have hle := h.mp hb
      omega

/-- An admitted addition is exact. -/
theorem spend_exact {used charge cap : Nat} (h : admit used charge cap = true) :
    spend used charge cap = used + charge ∧ used + charge ≤ cap := by
  refine ⟨?_, admit_iff.mp h⟩
  simp [spend, h]

/-- An admitted addition cannot wrap when the cap is an unsigned 64-bit value. -/
theorem spend_no_wrap {used charge cap : Nat} (hcap : cap < U64)
    (h : admit used charge cap = true) :
    spend used charge cap < U64 ∧ spend used charge cap % U64 = spend used charge cap := by
  obtain ⟨hs, hle⟩ := spend_exact h
  rw [hs]
  have hlt : used + charge < U64 := by omega
  exact ⟨hlt, Nat.mod_eq_of_lt hlt⟩

/-- A refusal keeps the usage. -/
theorem spend_refused {used charge cap : Nat} (h : admit used charge cap = false) :
    spend used charge cap = used := by
  simp [spend, h]

/-- Usage never exceeds the cap once it starts within it. -/
theorem spend_within_cap {used charge cap : Nat} (hu : used ≤ cap) :
    spend used charge cap ≤ cap := by
  unfold spend
  split
  · rename_i h
    exact admit_iff.mp h
  · exact hu

/-- The subtraction is exact after the first test, so it never wraps. -/
theorem sub_exact {used cap : Nat} (h : used ≤ cap) : cap - used + used = cap := by
  omega

/-- A check that adds first and then wraps accepts a charge that must be refused. -/
example : (5 + 18446744073709551615) % U64 ≤ 10 := by decide
example : admit 5 18446744073709551615 10 = false := by decide

-- Boundary examples with zero and the maximum.
example : admit 0 0 0 = true := by decide
example : admit 0 5 5 = true := by decide
example : admit 0 6 5 = false := by decide
example : admit 5 0 5 = true := by decide
example : admit 6 0 5 = false := by decide
example : admit 18446744073709551615 0 18446744073709551615 = true := by decide
example : admit 18446744073709551615 1 18446744073709551615 = false := by decide
example : admit 0 18446744073709551615 18446744073709551615 = true := by decide
example : admit 1 18446744073709551615 18446744073709551615 = false := by decide
example : admit 2 18446744073709551614 18446744073709551613 = false := by decide
example : admit 18446744073709551615 18446744073709551615 18446744073709551615 = false := by decide
example : spend 7 3 10 = 10 := by decide
example : spend 10 1 10 = 10 := by decide

#eval admit 0 0 0
#eval admit 18446744073709551615 1 18446744073709551615
#eval spend 7 3 10
#print axioms admit_iff
#print axioms spend_no_wrap

end PdfInspection
