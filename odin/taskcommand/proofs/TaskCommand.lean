-- The decision relations of `noko task decide` and `noko task answer`. They
-- cover the guards, target, version and fence only, not SQLite atomicity,
-- ownership, evidence reads, schema matching or packet verification.
namespace TaskCommand

-- The largest counter that fits the signed database columns.
def maxCounter : Nat := 9223372036854775807

inductive Choice where
  | accept
  | reject
  | rerun
deriving DecidableEq

inductive Target where
  | deciding
  | succeeded
  | failed
  | scheduled
deriving DecidableEq

structure State where
  target : Target
  version : Nat
  expected : Nat
  fence : Nat
  supersededBy : Nat
  reconciled : Bool
  latest : Bool
  busy : Bool
  reserved : Bool
  cancelPending : Bool
  acceptClear : Bool
deriving DecidableEq

structure Eligible (c : Choice) (s : State) : Prop where
  deciding : s.target = .deciding
  version : s.version = s.expected
  latest : s.latest = true
  reconciled : s.reconciled = true
  superseded : s.supersededBy = s.fence
  idle : s.busy = false
  unreserved : s.reserved = false
  quiet : s.cancelPending = false
  accepted : c = .accept → s.acceptClear = true
  room : s.version < maxCounter

instance (c : Choice) (s : State) : Decidable (Eligible c s) :=
  decidable_of_iff
    (s.target = .deciding ∧ s.version = s.expected ∧ s.latest = true ∧ s.reconciled = true ∧
      s.supersededBy = s.fence ∧ s.busy = false ∧ s.reserved = false ∧ s.cancelPending = false ∧
      (c = .accept → s.acceptClear = true) ∧ s.version < maxCounter)
    ⟨fun ⟨a, b, d, e, f, g, h, i, j, k⟩ => ⟨a, b, d, e, f, g, h, i, j, k⟩,
     fun h => ⟨h.deciding, h.version, h.latest, h.reconciled, h.superseded, h.idle, h.unreserved,
       h.quiet, h.accepted, h.room⟩⟩

def targetOf : Choice → Target
  | .accept => .succeeded
  | .reject => .failed
  | .rerun => .scheduled

def applied (c : Choice) (s : State) : State :=
  { s with target := targetOf c, version := s.version + 1 }

def decideTask (c : Choice) (s : State) : Option State :=
  if Eligible c s then some (applied c s) else none

def step (c : Choice) (s : State) : State := (decideTask c s).getD s

theorem applies_iff (c : Choice) (s : State) : (∃ n, decideTask c s = some n) ↔ Eligible c s := by
  unfold decideTask
  constructor
  · intro ⟨_, e⟩
    split at e
    next h => exact h
    next => cases e
  · intro h
    exact ⟨applied c s, by simp only [h, ite_true]⟩

theorem application_is_exact {c : Choice} {s n : State} (done : decideTask c s = some n) :
    Eligible c s ∧ n.target = targetOf c ∧ n.version = s.version + 1 ∧ n.fence = s.fence := by
  unfold decideTask at done
  split at done
  next h =>
    cases done
    exact ⟨h, rfl, rfl, rfl⟩
  next => cases done

theorem refusal_preserves {c : Choice} {s : State} (no : ¬ Eligible c s) : step c s = s := by
  unfold step decideTask
  split
  next h => exact absurd h no
  next => rfl

theorem no_reapplication {c d : Choice} {s n : State} (done : decideTask c s = some n) :
    decideTask d n = none := by
  obtain ⟨_, target, _, _⟩ := application_is_exact done
  have gone : ¬ Eligible d n := by
    intro again
    have still := again.deciding
    rw [target] at still
    cases c <;> cases still
  unfold decideTask
  split
  next h => exact absurd h gone
  next => rfl

/- Cancel records a request only. State, version and fence are preserved. -/

structure CancelState where
  target : Target
  version : Nat
  expected : Nat
  fence : Nat
  cancelPending : Bool
deriving DecidableEq

def CancelEligible (s : CancelState) : Prop := s.version = s.expected ∧ s.cancelPending = false

instance (s : CancelState) : Decidable (CancelEligible s) :=
  inferInstanceAs (Decidable (s.version = s.expected ∧ s.cancelPending = false))

def cancelTask (s : CancelState) : Option CancelState :=
  if CancelEligible s then some { s with cancelPending := true } else none

def cancelStep (s : CancelState) : CancelState := (cancelTask s).getD s

theorem cancel_applies_iff (s : CancelState) : (∃ n, cancelTask s = some n) ↔ CancelEligible s := by
  unfold cancelTask
  constructor
  · intro ⟨_, e⟩
    split at e
    next h => exact h
    next => cases e
  · intro h
    exact ⟨{ s with cancelPending := true }, by simp only [h, ite_true]⟩

theorem cancel_is_exact {s n : CancelState} (done : cancelTask s = some n) :
    CancelEligible s ∧ n.cancelPending = true ∧ n.target = s.target ∧ n.version = s.version ∧
      n.fence = s.fence := by
  unfold cancelTask at done
  split at done
  next h =>
    cases done
    exact ⟨h, rfl, rfl, rfl, rfl⟩
  next => cases done

theorem cancel_refusal_preserves {s : CancelState} (no : ¬ CancelEligible s) : cancelStep s = s := by
  unfold cancelStep cancelTask
  split
  next h => exact absurd h no
  next => rfl

theorem cancel_no_reapplication {s n : CancelState} (done : cancelTask s = some n) :
    cancelTask n = none := by
  have pending := (cancel_is_exact done).2.1
  have gone : ¬ CancelEligible n := by
    intro again
    have still := again.2
    rw [pending] at still
    cases still
  unfold cancelTask
  split
  next h => exact absurd h gone
  next => rfl

/- Answer schedules a waiting task once and reserves takeover. -/

inductive AnswerTarget where
  | waiting
  | scheduled
  | other
deriving DecidableEq

structure AnswerState where
  target : AnswerTarget
  version : Nat
  fence : Nat
  verified : Bool
  sealedPacket : Bool
  questionOk : Bool
  schemaOk : Bool
  reserved : Bool
deriving DecidableEq

structure Answerable (s : AnswerState) : Prop where
  waiting : s.target = .waiting
  verified : s.verified = true
  sealedPacket : s.sealedPacket = true
  question : s.questionOk = true
  schema : s.schemaOk = true
  room : s.version < maxCounter

instance (s : AnswerState) : Decidable (Answerable s) :=
  decidable_of_iff
    (s.target = .waiting ∧ s.verified = true ∧ s.sealedPacket = true ∧ s.questionOk = true ∧
      s.schemaOk = true ∧ s.version < maxCounter)
    ⟨fun ⟨a, b, c, d, e, f⟩ => ⟨a, b, c, d, e, f⟩,
     fun h => ⟨h.waiting, h.verified, h.sealedPacket, h.question, h.schema, h.room⟩⟩

def answered (s : AnswerState) : AnswerState :=
  { s with version := s.version + 1, target := .scheduled, reserved := true }

def answerTask (s : AnswerState) : Option AnswerState :=
  if Answerable s then some (answered s) else none

def answerStep (s : AnswerState) : AnswerState := (answerTask s).getD s

theorem answer_applies_iff (s : AnswerState) : (∃ n, answerTask s = some n) ↔ Answerable s := by
  unfold answerTask
  constructor
  · intro ⟨_, e⟩
    split at e
    next h => exact h
    next => cases e
  · intro h
    exact ⟨answered s, by simp only [h, ite_true]⟩

theorem answer_is_exact {s n : AnswerState} (done : answerTask s = some n) :
    Answerable s ∧ n.target = .scheduled ∧ n.version = s.version + 1 ∧ n.fence = s.fence ∧
      n.reserved = true := by
  unfold answerTask at done
  split at done
  next h =>
    cases done
    exact ⟨h, rfl, rfl, rfl, rfl⟩
  next => cases done

theorem answer_refusal_preserves {s : AnswerState} (no : ¬ Answerable s) : answerStep s = s := by
  unfold answerStep answerTask
  split
  next h => exact absurd h no
  next => rfl

theorem answer_no_reapplication {s n : AnswerState} (done : answerTask s = some n) :
    answerTask n = none := by
  have target := (answer_is_exact done).2.1
  have gone : ¬ Answerable n := by
    intro again
    have still := again.waiting
    rw [target] at still
    cases still
  unfold answerTask
  split
  next h => exact absurd h gone
  next => rfl

end TaskCommand
