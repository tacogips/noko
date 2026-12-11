import Oracle.Coverage

namespace Oracle.CoverageTest
@[simp] def simpFunction (n : Nat) : Nat := n + 1
partial def partialFunction (n : Nat) : Nat := partialFunction n
abbrev abbrevFunction (n : Nat) : Nat := n + 1
def proposition (n : Nat) : Prop := n = 0
def typeValue : Type := Nat
def typeFamily (_ : Nat) : Type := Nat
instance fixtureInstance : Inhabited (Nat × Bool) := ⟨(0, false)⟩
def fixtureInstance.helper (n : Nat) : Nat := n
private def privateFunction (n : Nat) : Nat := n
inductive DerivedFixture where
  | first | second
  deriving DecidableEq, Repr
inductive UserEnum where
  | a | b
def UserEnum.ofNat (_ : Nat) : UserEnum := .a
structure StructureFixture where
  value : Nat

mutual
  def evenFunction : Nat → Bool
    | 0 => true
    | n + 1 => oddFunction n
  def oddFunction : Nat → Bool
    | 0 => false
    | n + 1 => evenFunction n
end

#guard Oracle.Coverage.groupOf "NokoSpec.Common.WriteRetry" == some "Common"
#guard Oracle.Coverage.groupOf "NokoSpec.CoreX" == none

run_cmd Lean.Elab.Command.liftTermElabM do
  let env ← Lean.getEnv
  for (name, expected) in [(``simpFunction, true), (``partialFunction, false),
      (``abbrevFunction, true), (``proposition, false), (``typeValue, false),
      (``typeFamily, false), (``UserEnum.ofNat, true), (``StructureFixture.value, false),
      (``privateFunction, false), (``fixtureInstance, false), (``fixtureInstance.helper, false), (``evenFunction, true), (``oddFunction, true)] do
    let some info := env.find? name | Lean.throwError "missing classification fixture {name}"
    let actual ← Oracle.Coverage.eligible name info
    if actual != expected then Lean.throwError "classification mismatch {name}: {actual}"
run_cmd Lean.Elab.Command.liftTermElabM do
  let env ← Lean.getEnv
  for name in [``DerivedFixture.noConfusion, ``DerivedFixture.ctorIdx,
      ``StructureFixture.noConfusion, ``StructureFixture.ctorIdx,
      `Oracle.CoverageTest.instDecidableEqDerivedFixture._proof_1,
      `Oracle.CoverageTest.instReprDerivedFixture.repr,
      `Oracle.CoverageTest.instReprDerivedFixture.repr.match_1] do
    let some info := env.find? name | Lean.throwError s!"missing generated fixture {name}"
    if ← Oracle.Coverage.eligible name info then
      Lean.throwError "generated fixture was eligible: {name}"
  let stale : Oracle.Coverage.Exclusion := ⟨`NokoSpec.DoesNotExist, true, "test", "plan O1 fixture"⟩
  let rejected ← try
    Oracle.Coverage.validateExclusions [stale]
    pure false
  catch _ => pure true
  unless rejected do Lean.throwError "stale exclusion was accepted"
-- Exercise a complete, assigned group as well as individual classifications.
run_cmd Lean.Elab.Command.liftTermElabM (Oracle.Coverage.check "Common")
end Oracle.CoverageTest
