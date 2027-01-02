-- The decision relations of `noko task decide` and `noko task answer`. They
-- cover the guards, target, version and fence only, not SQLite atomicity,
-- ownership, evidence reads, schema matching or packet verification. The gate
-- contract below starts from normalized evidence.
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

/- Required gate evidence at the writer's decision. Invalid recorded rows
   normalize to none. Malformed outcome arrays refuse before this contract. -/

structure RequiredGate where
  id : String
  step : String

structure GateResult where
  id : String
  step : String
  execution : String
  accepted : Bool
  clearBlockers : Bool

def latestGate (id : String) (rows : List GateResult) : Option GateResult :=
  rows.foldl (fun current row => if row.id = id then some row else current) none

theorem matching_append_latest {id : String} (prefixRows : List GateResult) {row : GateResult}
    (sameId : row.id = id) : latestGate id (prefixRows ++ [row]) = some row := by
  simp [latestGate, List.foldl_append, sameId]

theorem unrelated_append_preserves {id : String} (prefixRows : List GateResult) {row : GateResult}
    (different : row.id ≠ id) : latestGate id (prefixRows ++ [row]) = latestGate id prefixRows := by
  simp [latestGate, List.foldl_append, different]

def soundHistory (rows : List (Option GateResult)) : Bool :=
  rows.all Option.isSome

theorem malformed_history_stays_invalid (prefixRows suffix : List (Option GateResult)) :
    soundHistory (prefixRows ++ none :: suffix) = false := by
  induction prefixRows with
  | nil => rfl
  | cons row rest ih => simp [soundHistory] at ih ⊢

def outcomePasses (d : RequiredGate) (result : GateResult) : Bool :=
  d.id != "" && d.step != "" && result.step == d.step && result.execution != "" &&
    result.accepted && result.clearBlockers

def agreesAndPasses (d : RequiredGate) (result row : GateResult) : Bool :=
  row.step == d.step && row.execution == result.execution && row.accepted && row.clearBlockers

structure Completion where
  required : List RequiredGate
  outcomes : List GateResult
  history : List (Option GateResult)
  hasClause : Bool
  hasJudgment : GateResult → Bool
  completed : Bool
  verified : Bool
  noFindings : Bool
  guards : Bool

def gateClear (f : Completion) (d : RequiredGate) : Bool :=
  soundHistory f.history &&
    (match latestGate d.id f.outcomes with
     | none => false
     | some result =>
         outcomePasses d result &&
         (match latestGate d.id (f.history.filterMap id) with
          | none => !f.hasClause
          | some row => agreesAndPasses d result row && (!f.hasClause || f.hasJudgment row)))

def completionClear (f : Completion) : Bool :=
  f.completed && f.verified && f.noFindings && f.guards &&
    (!f.hasClause || !f.required.isEmpty) && f.required.all (gateClear f)

def withCompletion (s : State) (f : Completion) : State :=
  { s with acceptClear := completionClear f }

theorem accept_requires_latest {s : State} {f : Completion} {n : State}
    (done : decideTask .accept (withCompletion s f) = some n) {d : RequiredGate}
    (required : d ∈ f.required) :
    ∃ result, latestGate d.id f.outcomes = some result ∧ outcomePasses d result = true ∧
      soundHistory f.history = true ∧
      (∀ row, latestGate d.id (f.history.filterMap id) = some row →
        agreesAndPasses d result row = true) := by
  have clear : completionClear f = true := ((application_is_exact done).1.accepted rfl)
  have all : f.required.all (gateClear f) = true :=
    (Bool.and_eq_true_iff.mp clear).2
  have gate := List.all_eq_true.mp all d required
  simp only [gateClear, Bool.and_eq_true_iff] at gate
  cases outcome : latestGate d.id f.outcomes with
  | none => simp [outcome] at gate
  | some result =>
    rw [outcome] at gate
    have facts := Bool.and_eq_true_iff.mp gate.2
    refine ⟨result, rfl, facts.1, gate.1, ?_⟩
    intro row recent
    rw [recent] at facts
    exact (Bool.and_eq_true_iff.mp facts.2).1

theorem uncleared_refusal_preserves (s : State) {f : Completion}
    (blocked : completionClear f = false) :
    step .accept (withCompletion s f) = withCompletion s f := by
  apply refusal_preserves
  intro eligible
  have clear : completionClear f = true := eligible.accepted rfl
  simp [blocked] at clear

theorem malformed_required_refuses (s : State) {f : Completion} {d : RequiredGate}
    (required : d ∈ f.required) (prefixRows suffix : List (Option GateResult))
    (malformed : f.history = prefixRows ++ none :: suffix) :
    step .accept (withCompletion s f) = withCompletion s f := by
  apply uncleared_refusal_preserves
  cases clear : completionClear f
  · rfl
  · have all := (Bool.and_eq_true_iff.mp clear).2
    have gate := List.all_eq_true.mp all d required
    simp [gateClear, malformed, malformed_history_stays_invalid] at gate

theorem conflicting_suffix_refuses (s : State) {f : Completion} {d : RequiredGate}
    (required : d ∈ f.required) {result row : GateResult} (prefixRows : List (Option GateResult))
    (outcome : latestGate d.id f.outcomes = some result)
    (history : f.history = prefixRows ++ [some row]) (sameId : row.id = d.id)
    (conflict : agreesAndPasses d result row = false) :
    step .accept (withCompletion s f) = withCompletion s f := by
  apply uncleared_refusal_preserves
  cases clear : completionClear f
  · rfl
  · have all := (Bool.and_eq_true_iff.mp clear).2
    have gate := List.all_eq_true.mp all d required
    simp [gateClear, outcome, history, List.filterMap_append,
      matching_append_latest _ sameId, conflict] at gate

theorem sound_absence_advances_once (s : State) (f : Completion)
    (eligible : Eligible .accept { s with acceptClear := true })
    (completed : f.completed = true) (verified : f.verified = true)
    (noFindings : f.noFindings = true) (guards : f.guards = true)
    (noClause : f.hasClause = false) (sound : soundHistory f.history = true)
    (outcomeOnly : ∀ d ∈ f.required, ∃ result,
      latestGate d.id f.outcomes = some result ∧ outcomePasses d result = true ∧
      latestGate d.id (f.history.filterMap id) = none) :
    ∃ n, decideTask .accept (withCompletion s f) = some n ∧ n.target = .succeeded ∧
      n.version = s.version + 1 ∧ n.fence = s.fence ∧ ∀ c, decideTask c n = none := by
  have all : f.required.all (gateClear f) = true := by
    apply List.all_eq_true.mpr
    intro d required
    obtain ⟨result, outcome, passed, absent⟩ := outcomeOnly d required
    simp [gateClear, sound, outcome, passed, absent, noClause]
  have clear : completionClear f = true := by
    simp [completionClear, completed, verified, noFindings, guards, noClause, all]
  have supplied : withCompletion s f = { s with acceptClear := true } := by
    simp [withCompletion, clear]
  obtain ⟨n, done⟩ := (applies_iff .accept (withCompletion s f)).2 (supplied ▸ eligible)
  obtain ⟨_, target, version, fence⟩ := application_is_exact done
  exact ⟨n, done, target, version, fence, fun _ => no_reapplication done⟩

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

namespace SuspendedReport

inductive Disposition where | unknown | pending | reported
  deriving DecidableEq

structure Report where
  disposition : Disposition
  version : Nat
  fence : Nat
  messages : Nat
  tickets : Nat

-- Authentication and the live binding are independently verified premises.
-- Storage applies each transition atomically.
def recover (r : Report) (authenticated exactBinding live cancelled : Bool) : Report :=
  if r.disposition = .pending ∧ authenticated = true ∧ exactBinding = true ∧
     live = true ∧ cancelled = false then
    { r with
      disposition := .reported
      version := r.version + 1
      fence := r.fence + 1
      messages := r.messages + 1 }
  else r

theorem report_once (r : Report) (a b l c : Bool) :
    recover (recover r a b l c) a b l c = recover r a b l c := by
  unfold recover
  split <;> rename_i h
  · simp
  · simp

theorem report_advances_once (r : Report)
    (p : r.disposition = .pending) :
    (recover r true true true false).version = r.version + 1 ∧
      (recover r true true true false).fence = r.fence + 1 ∧
      (recover r true true true false).messages = r.messages + 1 := by
  simp [recover, p]

theorem invalid_evidence_is_inert (r : Report) (a b l c : Bool)
    (invalid : a = false ∨ b = false ∨ l = false ∨ c = true) :
    recover r a b l c = r := by
  rcases invalid with h | h | h | h <;> simp [recover, h]

def answer (r : Report) : Report :=
  if r.disposition = .reported then { r with version := r.version + 1 } else r

theorem answer_cannot_start (r : Report) : (answer r).tickets = r.tickets := by
  unfold answer
  split <;> rfl

end SuspendedReport

namespace SuccessorDecision

inductive Operation where
  | answer | start | observe | explicitSuccessor (exact : Bool)
deriving DecidableEq

def independentGrant : Operation → Bool
  | .explicitSuccessor true => true
  | _ => false

theorem answer_mints_no_successor : independentGrant .answer = false := rfl
theorem start_mints_no_successor : independentGrant .start = false := rfl
theorem observation_mints_no_successor : independentGrant .observe = false := rfl

theorem grant_requires_exact_owner_action (op : Operation) :
    independentGrant op = true → op = .explicitSuccessor true := by
  cases op with
  | answer | start | observe => simp [independentGrant]
  | explicitSuccessor exact => cases exact <;> simp [independentGrant]

end SuccessorDecision
