-- Targeted negative control: an exclusive comparator. The statements are
-- identical to Baseline.lean and the first must fail by `decide`.
namespace Control

def speech (level cut : Nat) : Bool := decide (cut < level)

example : speech 185 185 = true := by decide
example : speech 184 185 = false := by decide

end Control
