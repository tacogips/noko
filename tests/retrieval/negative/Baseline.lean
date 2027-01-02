-- Baseline for the Lean negative control. The same statement is checked
-- against the grant-aware verdict (passes here) and against a verdict that
-- ignores the grant (fails in Control.lean by `decide`, never by setup).
namespace Control

structure Gen where
  inc : Nat
  ver : Nat
  epoch : Nat
  perms : List Nat
  deriving DecidableEq

def verdict (attempt current : Nat) (interrupted : Bool) (built fresh : Gen) : Bool :=
  !interrupted && attempt == current && decide (built = fresh)

def g : Gen := { inc := 1, ver := 5, epoch := 1, perms := [1] }

-- A grant change between build and publication must refuse publication.
example : verdict 1 1 false g { g with epoch := 2 } = false := by decide
example : verdict 1 1 false g { g with perms := [] } = false := by decide
-- An interrupted build never publishes.
example : verdict 1 1 true g g = false := by decide
-- The unchanged generation publishes.
example : verdict 1 1 false g g = true := by decide

end Control
