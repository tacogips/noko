set_option linter.unusedSimpArgs false

namespace UsageRoute

inductive Event where
  | authorize (verified committed optIn : Bool)
  | cancel | seal | render | renderFail | attemptUsage | usageResult (success : Bool)
  | cleanup | verify | redelivery | lateAnswer
  | answer | answerResult (success : Bool) | retry
  deriving DecidableEq

-- Write results retain the attempt and the settled seal. Usage is best effort;
-- an answer write failure is terminal.
inductive State where
  | pending | rejected | cancelled
  | ready (optIn : Bool) | sealed (optIn : Bool)
  | renderRefused | rendered | usagePending | usageWritten | usageFailed
  | answerPending (optIn : Bool) | finished (optIn : Bool) | answerFailed (optIn : Bool)
  deriving DecidableEq

inductive Effect where
  | seal | render | usage | answer
  deriving DecidableEq

def step (s : State) (e : Event) : State :=
  match s, e with
  | .pending, .authorize v k opt => if v && k then .ready opt else .rejected
  | .pending, .cancel => .cancelled
  | .ready _, .cancel => .cancelled
  | .ready opt, .seal => .sealed opt
  | .sealed true, .render => .rendered
  | .sealed true, .renderFail => .renderRefused
  | .rendered, .attemptUsage => .usagePending
  | .usagePending, .usageResult true => .usageWritten
  | .usagePending, .usageResult false => .usageFailed
  | .usageWritten, .answer => .answerPending true
  | .usageFailed, .answer => .answerPending true
  | .sealed false, .answer => .answerPending false
  | .answerPending opt, .answerResult true => .finished opt
  | .answerPending opt, .answerResult false => .answerFailed opt
  | _, _ => s

def runFrom : State → List Event → State
  | s, [] => s
  | s, e :: es => runFrom (step s e) es

def run (es : List Event) := runFrom .pending es

-- Each phase uniquely determines the publication attempts already performed.
def effects : State → List Effect
  | .pending | .rejected | .cancelled | .ready _ => []
  | .sealed _ | .renderRefused => [.seal]
  | .rendered => [.seal, .render]
  | .usagePending | .usageWritten | .usageFailed => [.seal, .render, .usage]
  | .answerPending true | .finished true | .answerFailed true => [.seal, .render, .usage, .answer]
  | .answerPending false | .finished false | .answerFailed false => [.seal, .answer]

-- Emissions are determined by the transition, not reconstructed from its result.
def emitted (s : State) (e : Event) : List Effect :=
  match s, e with
  | .ready _, .seal => [.seal]
  | .sealed true, .render => [.render]
  | .rendered, .attemptUsage => [.usage]
  | .usageWritten, .answer | .usageFailed, .answer | .sealed false, .answer => [.answer]
  | _, _ => []

def historyFrom : State → List Event → List Effect
  | _, [] => []
  | s, e :: es => emitted s e ++ historyFrom (step s e) es

def history (es : List Event) := historyFrom .pending es

-- The state projection is only an invariant relating state to actual emissions.
theorem emission_step (s : State) (e : Event) :
    effects s ++ emitted s e = effects (step s e) := by
  cases s <;> cases e <;> simp [effects, emitted, step] <;>
    (all_goals try (rename_i b; cases b <;> simp [effects, emitted, step])) <;>
    (all_goals try (rename_i b; cases b <;> simp [effects, emitted, step])) <;>
    (all_goals try (rename_i b; cases b <;> simp [effects, emitted, step])) <;>
    (all_goals split <;> simp_all [effects] <;> split at * <;> simp_all)

theorem history_invariant (s : State) (es : List Event) :
    effects s ++ historyFrom s es = effects (runFrom s es) := by
  induction es generalizing s with
  | nil => simp [historyFrom, runFrom]
  | cons e es ih =>
    simp only [historyFrom, runFrom, ← List.append_assoc, emission_step, ih]

def settled : State → Bool
  | .pending | .rejected | .cancelled | .ready _ => false
  | _ => true

theorem settlement_step_stable (s : State) (e : Event) :
    settled s = true → settled (step s e) = true := by
  cases s <;> cases e <;> simp_all [settled, step] <;>
    (all_goals try (rename_i b; cases b <;> simp_all [settled, step])) <;>
    (all_goals try (rename_i b; cases b <;> simp_all [settled, step]))

theorem settlement_trace_stable (s : State) (es : List Event) :
    settled s = true → settled (runFrom s es) = true := by
  induction es generalizing s with
  | nil => simp [runFrom]
  | cons e es ih =>
    intro h
    exact ih (step s e) (settlement_step_stable s e h)

theorem at_most_once (es : List Event) :
    (history es).count .seal ≤ 1 ∧
    (history es).count .usage ≤ 1 ∧
    (history es).count .answer ≤ 1 := by
  have h := history_invariant .pending es
  simp only [effects, List.nil_append] at h
  rw [show history es = effects (run es) from h]
  generalize run es = s
  cases s <;> simp [effects] <;> (all_goals split <;> simp_all [effects] <;> split at * <;> simp_all)

theorem publication_order (es : List Event) :
    history es ∈ [[], [.seal], [.seal, .render],
      [.seal, .render, .usage], [.seal, .render, .usage, .answer], [.seal, .answer]] := by
  have h := history_invariant .pending es
  simp only [effects, List.nil_append] at h
  rw [show history es = effects (run es) from h]
  generalize run es = s
  cases s <;> simp [effects] <;> (all_goals split <;> simp_all [effects] <;> split at * <;> simp_all)

theorem rejected_exclusion (es : List Event) : runFrom .rejected es = .rejected := by
  induction es with
  | nil => rfl
  | cons e es ih => cases e <;> simpa [runFrom, step] using ih

theorem cancellation_exclusion (es : List Event) : runFrom .cancelled es = .cancelled := by
  induction es with
  | nil => rfl
  | cons e es ih => cases e <;> simpa [runFrom, step] using ih

-- The reporter attempts the answer even when its best-effort usage write fails.
theorem failed_usage_still_allows_answer :
    step (step .usagePending (.usageResult false)) .answer = .answerPending true := by
  rfl

theorem opt_out_never_renders (es : List Event) :
    (historyFrom (.sealed false) es).count .render = 0 := by
  have h : ∀ s, s = State.sealed false ∨ s = .answerPending false ∨
      s = .finished false ∨ s = .answerFailed false →
      (historyFrom s es).count .render = 0 := by
    induction es with
    | nil => simp [historyFrom]
    | cons e es ih =>
      intro s h
      rcases h with h | h | h | h <;> subst s <;> cases e <;>
        simp only [historyFrom, emitted, List.nil_append, step] <;>
        try (exact ih _ (by simp [step] <;> (try split) <;> simp_all)) <;>
        try (apply ih; rename_i b; cases b <;> simp [step]) <;>
        try (rename_i b; cases b <;> simp [step, emitted, historyFrom, ih]) <;>
        (all_goals try (rename_i b; cases b <;> simp [step]))
  exact h _ (Or.inl rfl)

end UsageRoute

namespace UsageRoute

theorem opted_in_success_order (es : List Event) (h : run es = .finished true) :
    history es = [.seal, .render, .usage, .answer] := by
  have inv := history_invariant .pending es
  change history es = effects (run es) at inv
  rw [h] at inv
  simpa [effects] using inv

theorem opt_out_admission_commit_equivalence (v k : Bool) :
    (step .pending (.authorize v k true) = .ready true) ↔
    (step .pending (.authorize v k false) = .ready false) := by
  cases v <;> cases k <;> simp [step]

-- Both flag values reach settlement and emit the same seal after the same
-- authorization and optional final cancellation.
theorem opt_out_seal_equivalence (v k cancelled : Bool) :
    let events := [.authorize v k true] ++ (if cancelled then [.cancel] else []) ++ [.seal]
    let eventsOut := [.authorize v k false] ++ (if cancelled then [.cancel] else []) ++ [.seal]
    (run events = .sealed true ↔ run eventsOut = .sealed false) ∧
    (history events = [.seal] ↔ history eventsOut = [.seal]) ∧
    (run events = .sealed true ↔ v = true ∧ k = true ∧ cancelled = false) ∧
    (run eventsOut = .sealed false ↔ v = true ∧ k = true ∧ cancelled = false) := by
  cases v <;> cases k <;> cases cancelled <;>
    simp [run, runFrom, step, history, historyFrom, emitted]

theorem failed_authorization_excludes_effects (v k opt : Bool) (es : List Event)
    (h : v && k = false) :
    historyFrom (step .pending (.authorize v k opt)) es = [] := by
  have inv := history_invariant .rejected es
  have state := rejected_exclusion es
  have hs : step .pending (.authorize v k opt) = .rejected := by
    cases v <;> cases k <;> simp_all [step]
  rw [hs]
  simpa [effects, state] using inv

theorem cancelled_excludes_effects (es : List Event) : historyFrom .cancelled es = [] := by
  have inv := history_invariant .cancelled es
  simpa [effects, cancellation_exclusion] using inv

theorem render_refusal_absorbing (es : List Event) :
    runFrom .renderRefused es = .renderRefused := by
  induction es with
  | nil => rfl
  | cons e es ih => cases e <;> simpa [runFrom, step] using ih

theorem render_refusal_excludes_effects (es : List Event) :
    historyFrom .renderRefused es = [] := by
  have inv := history_invariant .renderRefused es
  simpa [effects, render_refusal_absorbing] using inv

theorem final_absorbing (opt : Bool) (es : List Event) :
    runFrom (.finished opt) es = .finished opt ∧
    runFrom (.answerFailed opt) es = .answerFailed opt := by
  induction es with
  | nil => simp [runFrom]
  | cons e es ih => cases e <;> simpa [runFrom, step] using ih

theorem final_no_further_effects (opt : Bool) (es : List Event) :
    historyFrom (.finished opt) es = [] ∧ historyFrom (.answerFailed opt) es = [] := by
  have a := history_invariant (.finished opt) es
  have b := history_invariant (.answerFailed opt) es
  have h := final_absorbing opt es
  rw [h.1] at a
  rw [h.2] at b
  cases opt <;> simp [effects] at a b ⊢ <;> exact ⟨a, b⟩

end UsageRoute
