-- Baseline for the Lean negative control. These statements pass with the
-- inclusive comparator and must fail by `decide` in Control.lean.
namespace Control

def speech (level cut : Nat) : Bool := decide (cut ≤ level)

theorem at_cut : speech 185 185 = true := by decide
theorem below_cut : speech 184 185 = false := by decide

end Control
