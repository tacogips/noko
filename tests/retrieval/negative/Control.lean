-- Targeted negative control: the verdict forgets the grant and the
-- interruption flag. The statements below, identical to Baseline.lean, must
-- therefore fail by `decide` evaluating to false.
namespace Control

structure Gen where
  inc : Nat
  ver : Nat
  epoch : Nat
  perms : List Nat
  deriving DecidableEq

def verdict (attempt current : Nat) (_interrupted : Bool) (built fresh : Gen) : Bool :=
  attempt == current && built.inc == fresh.inc && built.ver == fresh.ver

def g : Gen := { inc := 1, ver := 5, epoch := 1, perms := [1] }

example : verdict 1 1 false g { g with epoch := 2 } = false := by decide
example : verdict 1 1 false g { g with perms := [] } = false := by decide
example : verdict 1 1 true g g = false := by decide
example : verdict 1 1 false g g = true := by decide

end Control
