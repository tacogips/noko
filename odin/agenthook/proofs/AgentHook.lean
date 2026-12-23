/-!
Journal admission of local hook receipts
(docs/migration/noko-agent-hook-events.md).

`admits` is the unsigned guard of `odin/agenthook.admits`. It equals a positive
bounded line whose mathematical sum with the old size stays within capacity.
The proof covers arithmetic only. It does not cover the parser, the filesystem,
locking or durability.
-/

namespace AgentHook

def admits (line old : UInt64) : Bool :=
  decide (0 < line) && decide (line ≤ 4096) && decide (old ≤ 16777216 - line)

theorem admits_iff (line old : UInt64) :
    admits line old = true ↔
      0 < line.toNat ∧ line.toNat ≤ 4096 ∧ old.toNat + line.toNat ≤ 16777216 := by
  have hzero : (0 : UInt64).toNat = 0 := rfl
  have hline : (4096 : UInt64).toNat = 4096 := rfl
  have htotal : (16777216 : UInt64).toNat = 16777216 := rfl
  unfold admits
  simp only [Bool.and_eq_true, decide_eq_true_eq]
  constructor
  · intro h
    obtain ⟨⟨h0, h1⟩, h2⟩ := h
    have p0 := UInt64.lt_iff_toNat_lt.mp h0
    have p1 := UInt64.le_iff_toNat_le.mp h1
    rw [hzero] at p0
    rw [hline] at p1
    have hle : line ≤ 16777216 := UInt64.le_iff_toNat_le.mpr (by rw [htotal]; omega)
    have hsub := UInt64.toNat_sub_of_le 16777216 line hle
    rw [htotal] at hsub
    have p2 := UInt64.le_iff_toNat_le.mp h2
    rw [hsub] at p2
    exact ⟨p0, p1, by omega⟩
  · intro h
    obtain ⟨h0, h1, h2⟩ := h
    have hle : line ≤ 16777216 := UInt64.le_iff_toNat_le.mpr (by rw [htotal]; omega)
    have hsub := UInt64.toNat_sub_of_le 16777216 line hle
    rw [htotal] at hsub
    refine ⟨⟨?_, ?_⟩, ?_⟩
    · exact UInt64.lt_iff_toNat_lt.mpr (by rw [hzero]; exact h0)
    · exact UInt64.le_iff_toNat_le.mpr (by rw [hline]; exact h1)
    · exact UInt64.le_iff_toNat_le.mpr (by rw [hsub]; omega)

/-- An accepted append cannot wrap the unsigned end offset. -/
theorem accepted_sum_fits (line old : UInt64) (h : admits line old = true) :
    (old + line).toNat = old.toNat + line.toNat := by
  have bounds := (admits_iff line old).mp h
  have width : (2 : Nat) ^ 64 = 18446744073709551616 := rfl
  rw [UInt64.toNat_add]
  exact Nat.mod_eq_of_lt (by omega)

-- The same points as the Odin vector test.
example : admits 0 0 = false := by decide
example : admits 1 0 = true := by decide
example : admits 4096 0 = true := by decide
example : admits 4097 0 = false := by decide
example : admits 1 16777215 = true := by decide
example : admits 1 16777216 = false := by decide
example : admits 4096 16773120 = true := by decide
example : admits 4096 16773121 = false := by decide
example : admits 18446744073709551615 0 = false := by decide
example : admits 1 18446744073709551615 = false := by decide

end AgentHook
