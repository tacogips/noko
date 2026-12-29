namespace RecordTransactions

structure Receipt where
  ticket : Nat
  args : Nat
  result : Nat
  deriving DecidableEq

structure State where
  revision : Nat
  current : Option Receipt
  archive : Nat → Option Receipt

def lookup (s : State) (ticket : Nat) : Option Receipt :=
  match s.current with
  | some r => if r.ticket = ticket then some r else s.archive ticket
  | none => s.archive ticket

def archival (s : State) : State :=
  match s.current with
  | none => s
  | some r => { s with archive := fun k => if k = r.ticket then some r else s.archive k }

def publish (s : State) (expected : Nat) (r : Receipt) : State :=
  if expected = s.revision ∧ lookup s r.ticket = none then
    { archival s with revision := s.revision + 1, current := some r }
  else s

theorem stale_preserves_state (s : State) (expected : Nat) (r : Receipt)
    (h : expected ≠ s.revision) : publish s expected r = s := by
  simp [publish, h]

theorem existing_delivery_preserves_state (s : State) (expected : Nat) (r prior : Receipt)
    (h : lookup s r.ticket = some prior) : publish s expected r = s := by
  simp [publish, h]

theorem archival_preserves_lookup (s : State) (ticket : Nat) :
    lookup (archival s) ticket = lookup s ticket := by
  cases h : s.current with
  | none => simp [archival, h]
  | some r =>
      by_cases ht : r.ticket = ticket
      · simp [lookup, archival, h, ht]
      · have hn : ticket ≠ r.ticket := Ne.symm ht
        simp [lookup, archival, h, ht, hn]

theorem publication_includes_receipt (s : State) (r : Receipt)
    (h : lookup s r.ticket = none) :
    (publish s s.revision r).revision = s.revision + 1 ∧
      lookup (publish s s.revision r) r.ticket = some r := by
  simp only [publish, h, true_and, ite_true]
  simp [lookup]

theorem prior_receipt_survives_publication (s : State) (r : Receipt) (ticket : Nat)
    (h : ticket ≠ r.ticket) : lookup (publish s s.revision r) ticket = lookup s ticket := by
  by_cases known : lookup s r.ticket = none
  · have hn : r.ticket ≠ ticket := Ne.symm h
    simp only [publish, known, true_and]
    cases hc : s.current with
    | none => simp [lookup, archival, hc, hn]
    | some prior =>
        by_cases hp : prior.ticket = ticket
        · simp [lookup, archival, hc, hn, hp]
        · have hs : ticket ≠ prior.ticket := Ne.symm hp
          simp [lookup, archival, hc, hn, hp, hs]
  · simp [publish, known]

def stage (slots : Nat → Nat) (spare value : Nat) : Nat → Nat :=
  fun slot => if slot = spare then value else slots slot

theorem stage_preserves_reachable (slots : Nat → Nat) (spare value : Nat)
    (reachable : Nat → Prop) (fresh : ¬ reachable spare) :
    ∀ slot, reachable slot → stage slots spare value slot = slots slot := by
  intro slot live
  have different : slot ≠ spare := by
    intro eq
    exact fresh (eq ▸ live)
  simp [stage, different]

end RecordTransactions
