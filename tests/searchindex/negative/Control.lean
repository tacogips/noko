-- Targeted negative control: one finished mode is enough to swap the head and
-- the verified flag is ignored. The statements below, identical to
-- Baseline.lean, must therefore fail by `decide` evaluating to false.
namespace Control

structure Check where
  literalDone : Bool
  wordDone : Bool
  verified : Bool
  pinsSame : Bool

def publishes (c : Check) : Bool :=
  (c.literalDone || c.wordDone) && c.pinsSame

def fine : Check := { literalDone := true, wordDone := true, verified := true, pinsSame := true }

example : publishes { fine with literalDone := false } = false := by decide
example : publishes { fine with wordDone := false } = false := by decide
example : publishes { fine with verified := false } = false := by decide
example : publishes { fine with pinsSame := false } = false := by decide
example : publishes fine = true := by decide

end Control
