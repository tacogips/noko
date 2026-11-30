import Std

namespace NokoSpec.Core.MemorySearch

structure RecordKey where
  entry : Nat
  workflow : String
  node : Option String
  registeredAt : String
  deriving DecidableEq

structure QueryScope where
  workflow : String
  node : Option String

def inScope (scope : QueryScope) (lookup : RecordKey) : Prop :=
  lookup.workflow = scope.workflow ∧
    (scope.node = none ∨ lookup.node = scope.node)

-- This gate uses only the indexed identity and the stored byte lengths.
def charge (remainingRows remainingBytes rowCap rowBytes : Nat) : Option (Nat × Nat) :=
  if 0 < remainingRows ∧ rowBytes ≤ rowCap ∧ rowBytes ≤ remainingBytes
  then some (remainingRows - 1, remainingBytes - rowBytes)
  else none

-- The content query separately checks that the source and index identities agree.
def mayReturn (scope : QueryScope) (lookup source : RecordKey) : Prop :=
  inScope scope lookup ∧ source = lookup

theorem oversized_row_is_not_loaded (rows bytes cap size : Nat)
    (over : cap < size ∨ bytes < size) : charge rows bytes cap size = none := by
  rcases over with h | h <;> simp [charge, Nat.not_le_of_lt h]

theorem accepted_row_charges_exact_budgets (rows bytes cap size rows' bytes' : Nat)
    (accepted : charge rows bytes cap size = some (rows', bytes')) :
    rows' + 1 = rows ∧ bytes' + size = bytes ∧ size ≤ cap := by
  unfold charge at accepted
  split at accepted
  next fits =>
    cases accepted
    rcases fits with ⟨_, _, _⟩
    omega
  next => contradiction

theorem returned_record_has_authoritative_scope
    (scope : QueryScope) (lookup source : RecordKey)
    (accepted : mayReturn scope lookup source) :
    inScope scope source := by
  rcases accepted with ⟨scopeMatch, rfl⟩
  exact scopeMatch

theorem wrong_workflow_cannot_be_returned
    (scope : QueryScope) (lookup source : RecordKey)
    (wrong : source.workflow ≠ scope.workflow) :
    ¬ mayReturn scope lookup source := by
  intro accepted
  exact wrong (returned_record_has_authoritative_scope scope lookup source accepted).1

end NokoSpec.Core.MemorySearch
