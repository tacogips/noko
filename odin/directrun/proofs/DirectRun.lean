/-!
Admission, issue and settlement decisions of `noko run` and `noko workflow-call`
(docs/migration/noko-legacy-direct-run.md).

The definitions mirror the comparisons of `odin/directrun/admit.odin` in the
same order. The proof covers decision logic only. It does not cover argv
scanning, the store, the process, the clock or the adapter.
-/

namespace DirectRun

structure ArgvFacts where
  conflict : Bool
  unsupported : Bool
  missing : Bool
  partialGrant : Bool
  outOfRange : Bool
  badSnapshot : Bool

inductive Admission where
  | admit
  | conflict
  | unsupported
  | missing
  | partialGrant
  | outOfRange
  | badSnapshot
  deriving DecidableEq

def admission (f : ArgvFacts) : Admission :=
  if f.conflict = true then .conflict
  else if f.unsupported = true then .unsupported
  else if f.missing = true then .missing
  else if f.partialGrant = true then .partialGrant
  else if f.outOfRange = true then .outOfRange
  else if f.badSnapshot = true then .badSnapshot
  else .admit

/-- An argv is admitted exactly when it has none of the defects. -/
theorem admit_iff (f : ArgvFacts) :
    admission f = Admission.admit ↔
      f.conflict = false ∧ f.unsupported = false ∧ f.missing = false ∧
      f.partialGrant = false ∧ f.outOfRange = false ∧ f.badSnapshot = false := by
  obtain ⟨a, b, c, d, e, g⟩ := f
  cases a <;> cases b <;> cases c <;> cases d <;> cases e <;> cases g <;> decide

theorem conflict_precedes (f : ArgvFacts) (h : f.conflict = true) :
    admission f = Admission.conflict := by
  unfold admission
  split
  · rfl
  · rename_i hc
    exact absurd h hc

structure Facts where
  runRight : Bool
  callerLive : Bool
  callerMatch : Bool
  targetLive : Bool
  targetMatch : Bool
  sameAuthority : Bool
  distinctWorkflows : Bool
  targetAdmitted : Bool
  routeApproved : Bool
  maxSteps : Nat
  hostMax : Nat
  planMax : Nat
  elapsed : Nat
  timeout : Nat
  cancelled : Bool

inductive Verdict where
  | issue
  | denied
  | callerDead
  | callerStale
  | targetDead
  | targetStale
  | authority
  | selfCall
  | notAdmitted
  | route
  | unreserved
  | spent
  | noBudget
  | cancelled
  | expired
  deriving DecidableEq

def slots (f : Facts) : Nat := min 1 (min f.maxSteps (min f.hostMax f.planMax))

def verdict (f : Facts) (reserved : Bool) (used : Nat) : Verdict :=
  if f.runRight = false then .denied
  else if f.callerLive = false then .callerDead
  else if f.callerMatch = false then .callerStale
  else if f.targetLive = false then .targetDead
  else if f.targetMatch = false then .targetStale
  else if f.sameAuthority = false then .authority
  else if f.distinctWorkflows = false then .selfCall
  else if f.targetAdmitted = false then .notAdmitted
  else if f.routeApproved = false then .route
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

/-- A cross workflow call issues exactly for a live matching caller and target of
one authority, two distinct workflows, an admitted and approved target, an owned
unused reservation, budget left, time before the deadline and no cancellation. -/
theorem workflow_call_issue_iff (f : Facts) (reserved : Bool) (used : Nat) :
    verdict f reserved used = Verdict.issue ↔
      f.runRight = true ∧ f.callerLive = true ∧ f.callerMatch = true ∧
      f.targetLive = true ∧ f.targetMatch = true ∧ f.sameAuthority = true ∧
      f.distinctWorkflows = true ∧ f.targetAdmitted = true ∧ f.routeApproved = true ∧
      reserved = true ∧ used = 0 ∧ 0 < slots f ∧ f.cancelled = false ∧
      f.elapsed < f.timeout := by
  unfold verdict
  rw [gate _ Verdict.denied _ (by decide), gate _ Verdict.callerDead _ (by decide),
    gate _ Verdict.callerStale _ (by decide), gate _ Verdict.targetDead _ (by decide),
    gate _ Verdict.targetStale _ (by decide), gate _ Verdict.authority _ (by decide),
    gate _ Verdict.selfCall _ (by decide), gate _ Verdict.notAdmitted _ (by decide),
    gate _ Verdict.route _ (by decide), gate _ Verdict.unreserved _ (by decide),
    gate _ Verdict.spent _ (by decide), gate _ Verdict.noBudget _ (by decide),
    gate _ Verdict.cancelled _ (by decide), gate _ Verdict.expired _ (by decide)]
  constructor
  · intro ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, _⟩
    exact ⟨(not_false_iff_true _).1 h1, (not_false_iff_true _).1 h2,
      (not_false_iff_true _).1 h3, (not_false_iff_true _).1 h4,
      (not_false_iff_true _).1 h5, (not_false_iff_true _).1 h6,
      (not_false_iff_true _).1 h7, (not_false_iff_true _).1 h8,
      (not_false_iff_true _).1 h9, (not_false_iff_true _).1 h10,
      by omega, by omega, (not_true_iff_false _).1 h13, by omega⟩
  · intro ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14⟩
    exact ⟨(not_false_iff_true _).2 h1, (not_false_iff_true _).2 h2,
      (not_false_iff_true _).2 h3, (not_false_iff_true _).2 h4,
      (not_false_iff_true _).2 h5, (not_false_iff_true _).2 h6,
      (not_false_iff_true _).2 h7, (not_false_iff_true _).2 h8,
      (not_false_iff_true _).2 h9, (not_false_iff_true _).2 h10,
      by omega, by omega, (not_true_iff_false _).2 h13, by omega, rfl⟩

/-- The only slot is consumed by the first issue. -/
theorem issue_consumes_slot (f : Facts) (reserved : Bool) (used : Nat) :
    verdict f reserved (used + 1) ≠ Verdict.issue := by
  intro e
  obtain ⟨_, _, _, _, _, _, _, _, _, _, h, _, _, _⟩ :=
    (workflow_call_issue_iff f reserved (used + 1)).1 e
  omega

theorem deadline_equality_never_issues (f : Facts) (reserved : Bool) (used : Nat)
    (h : f.elapsed = f.timeout) : verdict f reserved used ≠ Verdict.issue := by
  intro e
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, _, _, hlt⟩ :=
    (workflow_call_issue_iff f reserved used).1 e
  omega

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
  identity : Nat
  ticket : Nat

def terminalStatus (executed : Status) (cancelled expired : Bool) : Status :=
  if cancelled = true ∨ executed = .cancelled then .cancelled
  else if expired = true ∨ executed = .timedOut then .timedOut
  else if executed = .completed then .completed
  else .failed

def maySettle (s : State) (identity ticket : Nat) (cancelled expired : Bool) : Bool :=
  decide (ticket = s.ticket) && decide (s.identity = identity) &&
    (decide (s.phase = .joined) || (decide (s.phase = .reserved) && (cancelled || expired)))

theorem settle_requires_binding_and_ticket (s : State) (identity ticket : Nat)
    (cancelled expired : Bool) (h : maySettle s identity ticket cancelled expired = true) :
    ticket = s.ticket ∧ s.identity = identity := by
  unfold maySettle at h
  simp only [Bool.and_eq_true, decide_eq_true_eq] at h
  exact ⟨h.1.1, h.1.2⟩

theorem cancellation_replaces_success (executed : Status) (expired : Bool) :
    terminalStatus executed true expired = .cancelled := by
  unfold terminalStatus
  split
  · rfl
  · rename_i h
    exact absurd (Or.inl rfl) h

theorem expiry_replaces_success : terminalStatus .completed false true = .timedOut := by decide

def ready : Facts :=
  { runRight := true, callerLive := true, callerMatch := true, targetLive := true,
    targetMatch := true, sameAuthority := true, distinctWorkflows := true,
    targetAdmitted := true, routeApproved := true, maxSteps := 3, hostMax := 256,
    planMax := 4, elapsed := 4, timeout := 5, cancelled := false }

theorem witness_issue : verdict ready true 0 = Verdict.issue := by decide

theorem witness_deadline_equality :
    verdict { ready with elapsed := 5 } true 0 = Verdict.expired := by decide

theorem witness_missing_caller :
    verdict { ready with callerLive := false } true 0 = Verdict.callerDead := by decide

theorem witness_stale_target :
    verdict { ready with targetMatch := false } true 0 = Verdict.targetStale := by decide

theorem witness_authority :
    verdict { ready with sameAuthority := false } true 0 = Verdict.authority := by decide

theorem witness_self_call :
    verdict { ready with distinctWorkflows := false } true 0 = Verdict.selfCall := by decide

theorem witness_unsupported_flag :
    admission ⟨false, true, false, false, false, false⟩ = Admission.unsupported := by decide

theorem witness_partial_grant :
    admission ⟨false, false, false, true, false, false⟩ = Admission.partialGrant := by decide

end DirectRun
