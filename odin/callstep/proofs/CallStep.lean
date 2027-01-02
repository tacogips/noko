/-!
Issue and settlement decisions of one catalog step call
(docs/migration/noko-catalog-single-step.md).

The definitions mirror the comparisons of `odin/callstep/decide` in the same
order. The proof covers decision logic only. It does not cover the store, the
process, the clock or the adapter.
-/

namespace CallStep

structure Facts where
  runRight : Bool
  admitted : Bool
  live : Bool
  sourceMatch : Bool
  routeApproved : Bool
  selectedUnique : Bool
  selected : Nat
  candidate : Nat
  maxSteps : Nat
  hostMax : Nat
  planMax : Nat
  elapsed : Nat
  timeout : Nat
  cancelled : Bool

inductive Verdict where
  | issue
  | denied
  | notAdmitted
  | stale
  | route
  | entry
  | unreserved
  | spent
  | noBudget
  | cancelled
  | expired
  deriving DecidableEq

def slots (f : Facts) : Nat := min 1 (min f.maxSteps (min f.hostMax f.planMax))

def verdict (f : Facts) (reserved : Bool) (used : Nat) : Verdict :=
  if f.runRight = false then .denied
  else if f.admitted = false then .notAdmitted
  else if f.live = false ∨ f.sourceMatch = false then .stale
  else if f.routeApproved = false then .route
  else if f.selectedUnique = false ∨ f.selected ≠ f.candidate then .entry
  else if reserved = false then .unreserved
  else if 1 ≤ used then .spent
  else if slots f = 0 then .noBudget
  else if f.cancelled = true then .cancelled
  else if f.timeout ≤ f.elapsed then .expired
  else .issue

theorem gate (c : Prop) [Decidable c] (v rest : Verdict) (h : v ≠ Verdict.issue) :
    (if c then v else rest) = Verdict.issue ↔ ¬c ∧ rest = Verdict.issue := by
  split
  · rename_i hc
    exact ⟨fun e => absurd e h, fun k => absurd hc k.1⟩
  · rename_i hc
    exact ⟨fun e => ⟨hc, e⟩, fun k => k.2⟩

theorem not_false_iff_true (b : Bool) : ¬ b = false ↔ b = true := by
  cases b <;> decide

theorem not_true_iff_false (b : Bool) : ¬ b = true ↔ b = false := by
  cases b <;> decide

/-- Issue exactly for an admitted live matching source and route, the selected
ordinal as candidate, an owned fresh reservation, an unused ticket, budget left,
time strictly before the deadline and no cancellation. -/
theorem issue_iff (f : Facts) (reserved : Bool) (used : Nat) :
    verdict f reserved used = Verdict.issue ↔
      f.runRight = true ∧ f.admitted = true ∧ f.live = true ∧ f.sourceMatch = true ∧
      f.routeApproved = true ∧ f.selectedUnique = true ∧ f.selected = f.candidate ∧
      reserved = true ∧ used = 0 ∧ 0 < slots f ∧ f.cancelled = false ∧ f.elapsed < f.timeout := by
  unfold verdict
  rw [gate _ Verdict.denied _ (by decide), gate _ Verdict.notAdmitted _ (by decide),
    gate _ Verdict.stale _ (by decide), gate _ Verdict.route _ (by decide),
    gate _ Verdict.entry _ (by decide), gate _ Verdict.unreserved _ (by decide),
    gate _ Verdict.spent _ (by decide), gate _ Verdict.noBudget _ (by decide),
    gate _ Verdict.cancelled _ (by decide), gate _ Verdict.expired _ (by decide)]
  constructor
  · intro ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, _⟩
    refine ⟨(not_false_iff_true _).1 h1, (not_false_iff_true _).1 h2,
      (not_false_iff_true _).1 (fun e => h3 (Or.inl e)),
      (not_false_iff_true _).1 (fun e => h3 (Or.inr e)),
      (not_false_iff_true _).1 h4,
      (not_false_iff_true _).1 (fun e => h5 (Or.inl e)),
      Decidable.byContradiction (fun e => h5 (Or.inr e)),
      (not_false_iff_true _).1 h6, by omega, by omega,
      (not_true_iff_false _).1 h9, by omega⟩
  · intro ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12⟩
    exact ⟨(not_false_iff_true _).2 h1, (not_false_iff_true _).2 h2,
      fun e => e.elim ((not_false_iff_true _).2 h3) ((not_false_iff_true _).2 h4),
      (not_false_iff_true _).2 h5,
      fun e => e.elim ((not_false_iff_true _).2 h6) (fun x => x h7),
      (not_false_iff_true _).2 h8, by omega, by omega,
      (not_true_iff_false _).2 h11, by omega, rfl⟩

theorem deadline_equality_never_issues (f : Facts) (reserved : Bool) (used : Nat)
    (h : f.elapsed = f.timeout) : verdict f reserved used ≠ Verdict.issue := by
  intro e
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, hlt⟩ := (issue_iff f reserved used).1 e
  omega

/-- The only slot is consumed by the first issue. -/
theorem issue_consumes_slot (f : Facts) (reserved : Bool) (used : Nat) :
    verdict f reserved (used + 1) ≠ Verdict.issue := by
  intro e
  obtain ⟨_, _, _, _, _, _, _, _, h, _, _, _⟩ := (issue_iff f reserved (used + 1)).1 e
  omega

structure Binding where
  authority : Nat
  workflow : Nat
  sequence : Nat
  revision : Nat
  instanceId : Nat
  step : Nat
  ordinal : Nat
  node : Nat
  route : Nat
  input : Nat
  deriving DecidableEq

def sameBinding (a b : Binding) : Bool :=
  decide (a.authority = b.authority) && decide (a.workflow = b.workflow) &&
    decide (a.sequence = b.sequence) && decide (a.revision = b.revision) &&
    decide (a.instanceId = b.instanceId) && decide (a.step = b.step) &&
    decide (a.ordinal = b.ordinal) && decide (a.node = b.node) &&
    decide (a.route = b.route) && decide (a.input = b.input)

theorem same_binding_iff (a b : Binding) : sameBinding a b = true ↔ a = b := by
  constructor
  · intro h
    unfold sameBinding at h
    simp only [Bool.and_eq_true, decide_eq_true_eq] at h
    obtain ⟨⟨⟨⟨⟨⟨⟨⟨⟨h1, h2⟩, h3⟩, h4⟩, h5⟩, h6⟩, h7⟩, h8⟩, h9⟩, h10⟩ := h
    cases a
    cases b
    simp_all
  · intro h
    subst h
    simp [sameBinding]

inductive Phase where
  | absent
  | reserved
  | issued
  | joined
  | terminal
  deriving DecidableEq

inductive Status where
  | none
  | completed
  | failed
  | cancelled
  | timedOut
  deriving DecidableEq

structure State where
  phase : Phase
  binding : Binding
  ticket : Nat
  issues : Nat

def terminalStatus (executed : Status) (cancelled expired : Bool) : Status :=
  if cancelled = true ∨ executed = .cancelled then .cancelled
  else if expired = true ∨ executed = .timedOut then .timedOut
  else if executed = .completed then .completed
  else .failed

def maySettle (s : State) (b : Binding) (ticket : Nat) (cancelled expired : Bool) : Bool :=
  decide (ticket = s.ticket) && sameBinding s.binding b &&
    (decide (s.phase = .joined) || (decide (s.phase = .reserved) && (cancelled || expired)))

theorem settlement_needs_binding_and_ticket (s : State) (b : Binding) (ticket : Nat)
    (cancelled expired : Bool) (h : maySettle s b ticket cancelled expired = true) :
    ticket = s.ticket ∧ s.binding = b := by
  unfold maySettle at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  exact ⟨h.1.1, (same_binding_iff _ _).1 h.1.2⟩

theorem cancellation_replaces_success (executed : Status) (expired : Bool) :
    terminalStatus executed true expired = .cancelled := by
  unfold terminalStatus
  split
  · rfl
  · rename_i h
    exact absurd (Or.inl rfl) h

def issueStep (s : State) (b : Binding) (f : Facts) : State :=
  if verdict f (sameBinding s.binding b) s.issues = Verdict.issue ∧ s.phase = .reserved then
    { s with phase := .issued, issues := s.issues + 1 }
  else s

theorem at_most_one_issue (s : State) (b : Binding) (f : Facts) (h : s.issues ≤ 1) :
    (issueStep s b f).issues ≤ 1 := by
  unfold issueStep
  split
  · rename_i k
    obtain ⟨_, _, _, _, _, _, _, _, u, _, _, _⟩ := (issue_iff _ _ _).1 k.1
    show s.issues + 1 ≤ 1
    omega
  · exact h

def ready : Facts :=
  { runRight := true, admitted := true, live := true, sourceMatch := true, routeApproved := true,
    selectedUnique := true, selected := 2, candidate := 2, maxSteps := 5, hostMax := 256,
    planMax := 9, elapsed := 4, timeout := 5, cancelled := false }

theorem witness_issue : verdict ready true 0 = Verdict.issue := by decide

theorem witness_deadline_equality : verdict { ready with elapsed := 5 } true 0 = Verdict.expired := by
  decide

theorem witness_entry_substitution : verdict { ready with candidate := 0 } true 0 = Verdict.entry := by
  decide

theorem witness_second_issue : verdict ready true 1 = Verdict.spent := by decide

theorem witness_late_success : terminalStatus .completed true false = .cancelled := by decide

end CallStep
