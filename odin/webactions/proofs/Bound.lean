-- Version bound of the loopback instance writes
-- (docs/migration/noko-web-instance-actions.md, "Checked invariant").
--
-- Scope is this arithmetic only. `version_fits` in
-- odin/webactions/transition.odin subtracts before it adds, as `versionFits`
-- does here. The `#guard` rows are run against the production procedure by
-- tests/web_actions/check.py.

namespace WebActions

def maxVersion : Nat := 18446744073709551615

def versionFits (generation change : Nat) : Bool :=
  decide (change ≤ maxVersion - generation)

/-- The guarded subtraction admits exactly the safe additions. -/
theorem version_fits_iff (generation change : Nat) (bound : generation ≤ maxVersion) :
    versionFits generation change = true ↔ generation + change ≤ maxVersion := by
  unfold versionFits
  unfold maxVersion at bound ⊢
  constructor
  · intro fits
    have room := of_decide_eq_true fits
    omega
  · intro room
    apply decide_eq_true
    omega

/-- The successor of a version under one decided change bit. -/
def advance (generation change : Nat) : Nat :=
  if versionFits generation change then generation + change else generation

/-- An accepted change strictly increases the version. -/
theorem accepted_change_increases (generation : Nat) (room : versionFits generation 1 = true) :
    generation < advance generation 1 := by
  unfold advance
  split
  · omega
  · contradiction

/-- A step without a change preserves the version. -/
theorem unchanged_preserves (generation : Nat) : advance generation 0 = generation := by
  unfold advance
  split <;> omega

/-- A refused step preserves the version. -/
theorem refused_preserves (generation change : Nat) (full : versionFits generation change = false) :
    advance generation change = generation := by
  unfold advance
  split
  · rename_i accepted
    rw [full] at accepted
    contradiction
  · rfl

#guard versionFits 0 0 == true
#guard versionFits 0 1 == true
#guard versionFits 18446744073709551614 1 == true
#guard versionFits 18446744073709551615 0 == true
#guard versionFits 18446744073709551615 1 == false

end WebActions
