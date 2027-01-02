-- Targeted negative control: the verdict forgets the committed image identity
-- and the grant. The statements below, identical to Baseline.lean, must
-- therefore fail by `decide` evaluating to false.
namespace Control

structure Check where
  complete : Bool
  active : Bool
  imageSame : Bool
  grantSame : Bool

def verdict (r0 r1 : Bool) (c0 c1 : Check) (cancelled : Bool) : Bool :=
  let good := fun (r : Bool) (c : Check) => !r || (c.complete && c.active)
  !cancelled && good r0 c0 && good r1 c1

def fine : Check := { complete := true, active := true, imageSame := true, grantSame := true }

example : verdict true true fine { fine with imageSame := false } false = false := by decide
example : verdict true true fine { fine with grantSame := false } false = false := by decide
example : verdict true true fine { fine with active := false } false = false := by decide
example : verdict true true fine fine true = false := by decide
example : verdict true true fine fine false = true := by decide

end Control
