-- The spawn reservation guard of odin/webworkers/transition.odin `reserve`
-- (docs/migration/noko-worker-settings.md, "Acceptance plan").
--
-- Natural numbers model the two u8 inputs. This covers the arithmetic decision
-- only, not thread scheduling or I/O.

namespace Bound

def admits (owned target : Nat) : Bool :=
  decide (owned < target ∧ 1 ≤ target ∧ target ≤ 4)

def reserve (owned target : Nat) : Nat × Bool :=
  if admits owned target then (owned + 1, true) else (owned, false)

theorem admits_iff (n k : Nat) : admits n k = true ↔ n < k ∧ 1 ≤ k ∧ k ≤ 4 := by
  simp only [admits, decide_eq_true_eq]

theorem reserve_yes (n k : Nat) (h : admits n k = true) : reserve n k = (n + 1, true) := by
  simp [reserve, h]

theorem reserve_no (n k : Nat) (h : admits n k = false) : reserve n k = (n, false) := by
  simp [reserve, h]

theorem succeeds_iff (n k : Nat) :
    (reserve n k).2 = true ↔ n < k ∧ 1 ≤ k ∧ k ≤ 4 := by
  cases h : admits n k
  · rw [reserve_no n k h]
    constructor
    · intro bad
      exact absurd bad Bool.false_ne_true
    · intro facts
      rw [(admits_iff n k).mpr facts] at h
      exact Bool.noConfusion h
  · rw [reserve_yes n k h]
    exact ⟨fun _ => (admits_iff n k).mp h, fun _ => rfl⟩

theorem success_bounded (n k : Nat) (ok : (reserve n k).2 = true) :
    (reserve n k).1 = n + 1 ∧ (reserve n k).1 ≤ k ∧ k ≤ 4 ∧ (reserve n k).1 < 256 := by
  have facts := (succeeds_iff n k).mp ok
  rw [reserve_yes n k ((admits_iff n k).mpr facts)]
  show n + 1 = n + 1 ∧ n + 1 ≤ k ∧ k ≤ 4 ∧ n + 1 < 256
  omega

theorem refusal_unchanged (n k : Nat) (refused : (reserve n k).2 = false) :
    (reserve n k).1 = n := by
  cases h : admits n k
  · rw [reserve_no n k h]
  · rw [reserve_yes n k h] at refused
    exact Bool.noConfusion refused

#guard reserve 0 0 == (0, false)
#guard reserve 0 1 == (1, true)
#guard reserve 3 4 == (4, true)
#guard reserve 4 4 == (4, false)
#guard reserve 0 5 == (0, false)
#guard reserve 255 255 == (255, false)

end Bound
