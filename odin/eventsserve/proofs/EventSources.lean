namespace EventSources

inductive Rule where
  | first
  | second
deriving DecidableEq

structure Head where
  cursor : Nat
  present : Bool
  first : Bool
  second : Bool
  marker : Bool
deriving DecidableEq

def mayCommit (head : Head) : Bool :=
  head.present && head.first && head.second && !head.marker

def commit (head : Head) : Head :=
  if mayCommit head then ⟨head.cursor + 1, false, false, false, false⟩ else head

def record (head : Head) (rule : Rule) : Head :=
  match rule with
  | .first => { head with first := true }
  | .second => { head with second := true }

theorem cursor_needs_both_receipts (head : Head) :
    (commit head).cursor ≠ head.cursor → mayCommit head = true := by
  intro moved
  by_cases ready : mayCommit head = true
  · exact ready
  · exact False.elim (moved (by simp [commit, ready]))

theorem marker_preserves_head (head : Head) (held : head.marker = true) :
    commit head = head := by
  simp [commit, mayCommit, held]

theorem commit_preserves_other_source (left right : Head) :
    (commit left, right).2 = right := rfl

theorem receipt_replay_idempotent (head : Head) (rule : Rule) :
    record (record head rule) rule = record head rule := by
  cases rule <;> rfl

#print axioms cursor_needs_both_receipts
#print axioms marker_preserves_head
#print axioms commit_preserves_other_source
#print axioms receipt_replay_idempotent

end EventSources
