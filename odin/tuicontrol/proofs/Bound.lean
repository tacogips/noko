/-
The recovery bound of odin/tuicontrol. A cycle schedules an attempt only while
fewer than three were made and its wait plus request budget fits what is left
of 3700 ms. These statements are arithmetic about that rule. They exclude
operating system scheduling, teardown and the Odin binary.
-/
namespace Bound

def attemptLimit : Nat := 3
def requestBudget : Nat := 1000
def cycleBound : Nat := 3700

def delay (index : Nat) : Nat :=
  if index = 0 then 100 else if index = 1 then 200 else 400

structure Cycle where
  attempts : Nat
  spent : Nat

def schedule (c : Cycle) : Cycle :=
  if c.attempts < attemptLimit ∧ delay c.attempts + requestBudget ≤ cycleBound - c.spent then
    { attempts := c.attempts + 1, spent := c.spent + (delay c.attempts + requestBudget) }
  else c

def run : Nat → Cycle
  | 0 => { attempts := 0, spent := 0 }
  | n + 1 => schedule (run n)

theorem schedule_bounded (c : Cycle) (count : c.attempts ≤ attemptLimit)
    (time : c.spent ≤ cycleBound) :
    (schedule c).attempts ≤ attemptLimit ∧ (schedule c).spent ≤ cycleBound := by
  unfold schedule
  split
  · rename_i guard
    obtain ⟨_, _⟩ := guard
    refine ⟨?_, ?_⟩
    · show c.attempts + 1 ≤ attemptLimit
      omega
    · show c.spent + (delay c.attempts + requestBudget) ≤ cycleBound
      omega
  · exact ⟨count, time⟩

/-- Every prefix of one cycle stays within three attempts and 3700 ms. -/
theorem prefix_bounded (n : Nat) :
    (run n).attempts ≤ attemptLimit ∧ (run n).spent ≤ cycleBound := by
  induction n with
  | zero => exact ⟨Nat.zero_le _, Nat.zero_le _⟩
  | succ n ih => exact schedule_bounded (run n) ih.1 ih.2

/-- The subtraction guard is exact for the native 64 bit width. -/
theorem fits_exact (spent cost limit : UInt64) (bounded : spent ≤ limit) :
    cost ≤ limit - spent ↔ spent.toNat + cost.toNat ≤ limit.toNat := by
  have order : spent.toNat ≤ limit.toNat := UInt64.le_iff_toNat_le.mp bounded
  rw [UInt64.le_iff_toNat_le, UInt64.toNat_sub_of_le limit spent bounded]
  omega

-- The bound is reached, so no smaller bound holds. Native tests mirror these.
example : (run 3).attempts = 3 := by decide
example : (run 3).spent = 3700 := by decide
example : (run 4).spent = 3700 := by decide
example : delay 0 = 100 := by decide
example : delay 1 = 200 := by decide
example : delay 2 = 400 := by decide

end Bound
