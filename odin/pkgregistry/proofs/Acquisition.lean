namespace RegistryAcquisition

def current (ticket active : Nat) (unchanged cancelled : Bool) : Bool :=
  ticket != 0 && ticket == active && unchanged && !cancelled

def publish (old fresh : Nat) (ticket active : Nat)
    (unchanged cancelled validated staged : Bool) : Nat :=
  if current ticket active unchanged cancelled && validated && staged then fresh else old

theorem stale_preserves_old (old fresh ticket active : Nat)
    (unchanged cancelled validated staged : Bool) (different : ticket ≠ active) :
    publish old fresh ticket active unchanged cancelled validated staged = old := by
  simp [publish, current, different]

theorem cancelled_preserves_old (old fresh ticket active : Nat)
    (unchanged validated staged : Bool) :
    publish old fresh ticket active unchanged true validated staged = old := by
  simp [publish, current]

theorem validated_staged_current_publishes (old fresh ticket : Nat)
    (granted : ticket ≠ 0) :
    publish old fresh ticket ticket true false true true = fresh := by
  simp [publish, current, granted]

def replay (expectedWire observedWire expectedTree observedTree : Nat) : Bool :=
  expectedWire == observedWire && expectedTree == observedTree

theorem same_tree_cannot_replace_wire (expectedWire observedWire tree : Nat)
    (different : expectedWire ≠ observedWire) :
    replay expectedWire observedWire tree tree = false := by
  simp [replay, different]

end RegistryAcquisition
