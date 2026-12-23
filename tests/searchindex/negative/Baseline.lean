-- Baseline for the Lean negative control. The same statements are checked
-- against the full publication verdict (pass here) and against a verdict that
-- lets one finished mode swap the head (fail in Control.lean by `decide`).
namespace Control

structure Check where
  literalDone : Bool
  wordDone : Bool
  verified : Bool
  pinsSame : Bool

def publishes (c : Check) : Bool :=
  c.literalDone && c.wordDone && c.verified && c.pinsSame

def fine : Check := { literalDone := true, wordDone := true, verified := true, pinsSame := true }

example : publishes { fine with literalDone := false } = false := by decide
example : publishes { fine with wordDone := false } = false := by decide
example : publishes { fine with verified := false } = false := by decide
example : publishes { fine with pinsSame := false } = false := by decide
example : publishes fine = true := by decide

end Control
