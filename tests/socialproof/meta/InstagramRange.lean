namespace InstagramRange

/-- Upload keeps the native 4 GiB file ceiling and uses a nonempty suffix. -/
def fileLimit : Nat := 4294967296

def region (length offset : Nat) : Option Nat :=
  if length ≤ fileLimit ∧ offset < length then some (length - offset) else none

def tail (length start acknowledged requested : Nat) : Option Nat :=
  if start < acknowledged ∧ acknowledged = requested then region length requested else none

theorem region_exact (length offset remaining : Nat)
    (h : region length offset = some remaining) :
    offset ≤ length ∧ 0 < remaining ∧ remaining + offset = length ∧
      length ≤ fileLimit ∧ length < 2 ^ 63 := by
  unfold region at h
  split at h
  · rename_i bounds
    have size := Option.some.inj h
    have limit := bounds.1
    have beforeEnd := bounds.2
    have fits : fileLimit < 2 ^ 63 := by decide
    omega
  · cases h

theorem tail_exact (length start acknowledged requested remaining : Nat)
    (h : tail length start acknowledged requested = some remaining) :
    start < requested ∧ requested = acknowledged ∧ requested < length ∧
      0 < remaining ∧ remaining + requested = length ∧ length ≤ fileLimit := by
  unfold tail at h
  split at h
  · rename_i advance
    have step := advance.1
    have matchOffset := advance.2
    have ⟨_, positive, sum, limit, _⟩ := region_exact length requested remaining h
    omega
  · cases h

theorem tail_accepts_all_valid (length start acknowledged : Nat)
    (advance : start < acknowledged) (beforeEnd : acknowledged < length)
    (bound : length ≤ fileLimit) :
    tail length start acknowledged acknowledged = some (length - acknowledged) := by
  simp [tail, region, advance, beforeEnd, bound]

theorem boundaries :
    tail 8 0 3 3 = some 5 ∧ tail 8 0 0 0 = none ∧
    tail 8 0 3 4 = none ∧ tail 8 0 8 8 = none ∧ tail 8 0 9 9 = none ∧
    region 65536 3 = some 65533 ∧ region 65537 3 = some 65534 ∧
    tail fileLimit 0 (fileLimit - 1) (fileLimit - 1) = some 1 ∧
    region (fileLimit + 1) 0 = none := by decide

end InstagramRange
