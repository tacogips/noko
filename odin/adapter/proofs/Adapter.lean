-- Contract obligations for the Noko adapter (odin/adapter/design.md §6–§8).
--
-- Scope: mathematical models of the adapter's pure procedures over natural
-- numbers and finite enumerations: bounded byte/event accounting, the
-- saturating deadline, saturating diagnostic counters, the single-use
-- authorization, the permission ceiling, the terminal-evidence decision list
-- (`classify`) and the effect shell's phase machine (single dispatch, no retry,
-- cause latching, deadline window, join and settlement after cancellation or a
-- failed close). Nothing here speaks for Odin compilation, memory safety, Miko,
-- the Claude CLI, process delivery or scheduling. The link from these models to
-- production is the replay and exhaustive tests named in design.md §8 and §10.
-- No `sorry`, no admits, no added axioms. 2^64 and 2^32 - 1 appear as literals so
-- `omega` sees plain numerals.

namespace Adapter

universe u

/-! ## Local `ite` facts (independent of the Lean 4.36 core renames) -/

theorem iteT {c : Prop} {h : Decidable c} (hc : c) {α : Sort u} {t e : α} :
    (ite c t e) = t := by
  cases h with
  | isTrue _ => rfl
  | isFalse hn => exact absurd hc hn

theorem iteF {c : Prop} {h : Decidable c} (hc : ¬ c) {α : Sort u} {t e : α} :
    (ite c t e) = e := by
  cases h with
  | isTrue hp => exact absurd hp hc
  | isFalse _ => rfl

/-! ## T1/T2 Bounded accounting (`budget_accept`) -/

/-- `budget_accept used n cap`: accept `n` more units iff `used ≤ cap` and
`n ≤ cap - used`. The subtraction never underflows because of the first test,
and the sum is only formed after the test, so it never exceeds `cap`. -/
def budgetAccept (used n cap : Nat) : Nat × Bool :=
  if used ≤ cap ∧ n ≤ cap - used then (used + n, true) else (used, false)

theorem budget_ok_iff (used n cap : Nat) (hu : used ≤ cap) :
    (budgetAccept used n cap).2 = true ↔ n ≤ cap - used := by
  unfold budgetAccept
  constructor
  · intro h
    split at h
    · next hc => exact hc.2
    · simp at h
  · intro h
    simp only [iteT (And.intro hu h)]

theorem budget_accept_value {used n cap : Nat} (hu : used ≤ cap) (h : n ≤ cap - used) :
    budgetAccept used n cap = (used + n, true) ∧ used + n ≤ cap := by
  refine ⟨?_, by omega⟩
  unfold budgetAccept
  exact iteT ⟨hu, h⟩

theorem budget_reject_unchanged {used n cap : Nat} (h : ¬ (used ≤ cap ∧ n ≤ cap - used)) :
    budgetAccept used n cap = (used, false) := by
  unfold budgetAccept
  exact iteF h

/-- The counter never passes the cap. -/
theorem budget_le {used n cap : Nat} (hu : used ≤ cap) :
    (budgetAccept used n cap).1 ≤ cap := by
  unfold budgetAccept
  split
  · next h => dsimp only; omega
  · dsimp only; omega

/-- With a cap representable in 64 bits, neither the stored counter nor the
compared remainder ever needs more than 64 bits. -/
theorem budget_no_overflow {used n cap : Nat} (hc : cap < 18446744073709551616)
    (hu : used ≤ cap) :
    (budgetAccept used n cap).1 < 18446744073709551616 ∧ cap - used < 18446744073709551616 := by
  have := budget_le (n := n) hu
  omega

theorem budget_fst (used n cap : Nat) :
    (budgetAccept used n cap).1 = used + (if (budgetAccept used n cap).2 = true then n else 0) := by
  unfold budgetAccept
  split <;> simp_all

/-- Folding `budget_accept` over a stream, skipping refusals. -/
def budgetFold (cap : Nat) : Nat → List Nat → Nat
  | used, [] => used
  | used, n :: ns => budgetFold cap (budgetAccept used n cap).1 ns

/-- Sum of the elements the fold accepted. -/
def acceptedSum (cap : Nat) : Nat → List Nat → Nat
  | _, [] => 0
  | used, n :: ns =>
      (if (budgetAccept used n cap).2 = true then n else 0) +
        acceptedSum cap (budgetAccept used n cap).1 ns

theorem fold_le (cap : Nat) : ∀ (ns : List Nat) (used : Nat), used ≤ cap → budgetFold cap used ns ≤ cap
  | [], used, hu => by simpa [budgetFold] using hu
  | n :: ns, used, hu => by
      simp only [budgetFold]
      exact fold_le cap ns _ (budget_le hu)

theorem fold_eq (cap : Nat) : ∀ (ns : List Nat) (used : Nat),
    budgetFold cap used ns = used + acceptedSum cap used ns
  | [], used => by simp [budgetFold, acceptedSum]
  | n :: ns, used => by
      simp only [budgetFold, acceptedSum]
      rw [fold_eq cap ns, budget_fst used n cap, Nat.add_assoc]

/-- T2: from zero, the retained total equals the accepted sum and never passes
the cap, whatever the stream. -/
theorem stream_bounded (cap : Nat) (ns : List Nat) :
    budgetFold cap 0 ns = acceptedSum cap 0 ns ∧ budgetFold cap 0 ns ≤ cap := by
  refine ⟨?_, fold_le cap ns 0 (Nat.zero_le _)⟩
  rw [fold_eq]
  simp

/-! ## Saturating counters (`late_events`, `delivered`) -/

def satInc (c : Nat) : Nat := if c < 4294967295 then c + 1 else c

theorem satInc_le {c : Nat} (h : c ≤ 4294967295) : satInc c ≤ 4294967295 := by
  unfold satInc
  split <;> omega

theorem satInc_exact {c : Nat} (h : c < 4294967295) : satInc c = c + 1 := by
  unfold satInc
  exact iteT h

theorem satInc_mono (c : Nat) : c ≤ satInc c := by
  unfold satInc
  split <;> omega

/-! ## T3 Deadline -/

def deadlineAt (start budget : Nat) : Nat := min 18446744073709551615 (start + budget)

def deadlineExpired (dl now : Nat) : Bool := decide (dl ≤ now)

theorem deadline_fits (start budget : Nat) : deadlineAt start budget < 18446744073709551616 := by
  unfold deadlineAt
  rw [Nat.min_def]
  split <;> omega

theorem deadline_exact {start budget : Nat} (h : start + budget < 18446744073709551616) :
    deadlineAt start budget = start + budget := by
  unfold deadlineAt
  rw [Nat.min_def]
  split <;> omega

theorem deadline_iff {start budget now : Nat} (h : start + budget < 18446744073709551616)
    (hn : start ≤ now) :
    deadlineExpired (deadlineAt start budget) now = true ↔ budget ≤ now - start := by
  unfold deadlineExpired deadlineAt
  rw [Nat.min_def]
  simp only [decide_eq_true_eq]
  split <;> constructor <;> intro <;> omega

theorem deadline_mono {dl now now' : Nat} (h : deadlineExpired dl now = true) (hle : now ≤ now') :
    deadlineExpired dl now' = true := by
  unfold deadlineExpired at *
  simp only [decide_eq_true_eq] at *
  omega

/-! ## T6 Permission ceiling -/

/-- Levels: 0 = Unspecified, 1 = Deny_All. Higher numbers stand for any future
level above deny-all and must never be admitted. -/
def admitPermission (request grant : Nat) : Option Nat :=
  if request = 1 ∧ 1 ≤ grant then some 1 else none

theorem perm_admitted_bounded {r g l : Nat} (h : admitPermission r g = some l) :
    l = 1 ∧ l = r ∧ l ≤ g := by
  unfold admitPermission at h
  split at h
  · next hc =>
    injection h with h1
    exact ⟨by omega, by omega, by omega⟩
  · cases h

theorem perm_unspecified_rejected (r g : Nat) (h : r = 0 ∨ g = 0) : admitPermission r g = none := by
  unfold admitPermission
  apply iteF
  intro hc
  omega

theorem perm_escalation_rejected (r g : Nat) (h : g < r ∨ 1 < r) : admitPermission r g = none := by
  unfold admitPermission
  apply iteF
  intro hc
  omega

theorem perm_deny_all_admitted (g : Nat) (h : 1 ≤ g) : admitPermission 1 g = some 1 := by
  unfold admitPermission
  exact iteT ⟨rfl, h⟩

/-! ## T7 Single-use authorization -/

inductive AuthState
  | fresh
  | inFlight
  | spent
  deriving DecidableEq, Repr

/-- `begin` is any call's freshness check (check 1); `finish` is the end of a
call that passed it. Re-entrant and repeated calls are arbitrary interleavings. -/
inductive AuthOp
  | begin
  | finish
  deriving DecidableEq, Repr

def authBegin : AuthState → AuthState × Bool
  | .fresh => (.inFlight, true)
  | s => (s, false)

def authFinish : AuthState → AuthState
  | .inFlight => .spent
  | s => s

def authApply (s : AuthState) : AuthOp → AuthState × Nat
  | .begin => ((authBegin s).1, if (authBegin s).2 = true then 1 else 0)
  | .finish => (authFinish s, 0)

/-- Final state and number of dispatches admitted past check 1. -/
def authRun : AuthState → List AuthOp → AuthState × Nat
  | s, [] => (s, 0)
  | s, op :: ops =>
      ((authRun (authApply s op).1 ops).1, (authApply s op).2 + (authRun (authApply s op).1 ops).2)

theorem authApply_not_fresh {s : AuthState} (h : s ≠ .fresh) (op : AuthOp) :
    (authApply s op).1 ≠ .fresh ∧ (authApply s op).2 = 0 := by
  cases s <;> cases op <;> simp_all [authApply, authBegin, authFinish]

theorem auth_never_refreshed : ∀ (ops : List AuthOp) (s : AuthState), s ≠ .fresh →
    (authRun s ops).1 ≠ .fresh ∧ (authRun s ops).2 = 0
  | [], s, h => by simpa [authRun] using h
  | op :: ops, s, h => by
      have h1 := authApply_not_fresh h op
      have ih := auth_never_refreshed ops _ h1.1
      have h2 := h1.2
      have h3 := ih.2
      simp only [authRun]
      exact ⟨ih.1, by omega⟩

/-- At most one dispatch per authorization value, over every interleaving of
calls, including re-entrant ones. -/
theorem auth_at_most_once : ∀ (ops : List AuthOp) (s : AuthState),
    (authRun s ops).2 ≤ 1
  | [], s => by simp [authRun]
  | op :: ops, s => by
      simp only [authRun]
      cases s with
      | fresh =>
          cases op with
          | begin =>
              have h3 := (auth_never_refreshed ops .inFlight (by decide)).2
              show 1 + (authRun .inFlight ops).2 ≤ 1
              omega
          | finish =>
              have h3 := auth_at_most_once ops .fresh
              show 0 + (authRun .fresh ops).2 ≤ 1
              omega
      | inFlight =>
          have h1 := authApply_not_fresh (s := .inFlight) (by decide) op
          have h2 := h1.2
          have h3 := (auth_never_refreshed ops _ h1.1).2
          omega
      | spent =>
          have h1 := authApply_not_fresh (s := .spent) (by decide) op
          have h2 := h1.2
          have h3 := (auth_never_refreshed ops _ h1.1).2
          omega

/-! ## T4/T5 Terminal evidence and the decision list -/

inductive ErrKind
  | none | unsupportedProtocolVersion | envNotProvided | envConflict | invalidParams
  | unsupportedCapability | interruptUnsupported | cancelled | closeTimeout | process
  | transport | codex | protocol | internal | outOfMemory | emptyResponse
  deriving DecidableEq, Repr

inductive Cause
  | none | hostCancel | sinkClosed | deadline | outputLimit | eventLimit | permissionDenied
  deriving DecidableEq, Repr

inductive StopClass
  | absent | completed | truncated | refused | tool | unrecognized
  deriving DecidableEq, Repr

/-- Admission refusals (§5), a separate type so that no admission reason can be
`None`. -/
inductive AdmitReason
  | duplicateDispatch | invalidDriver | invalidIdentity | authorizationMismatch
  | unsupportedRoute | permissionRequired | permissionEscalation | toolsUnavailable
  | unsupportedFeature | invalidPrompt | invalidModel | invalidExecutable
  | invalidWorkingDir | environmentNotAllowed | invalidEnvironment | invalidLimits
  | cancelled
  deriving DecidableEq, Repr

inductive Reason
  | none
  | duplicateDispatch | authorizationMismatch | unsupportedRoute | permissionRequired
  | permissionEscalation | toolsUnavailable | unsupportedFeature | environmentNotAllowed
  | invalidDriver | invalidIdentity | invalidPrompt | invalidModel | invalidExecutable
  | invalidWorkingDir | invalidEnvironment | invalidLimits
  | cancelled | sinkClosed | timedOut | outputExceeded | permissionDenied
  | driverRejected | capabilityBlocked | processFailed | transportFailed | driverCancelled
  | driverInternal | protocolFailed | emptyResponse | outOfMemory | cleanupFailed
  | truncated | refusedStop | toolStop | unverified | invalidResult | contractViolation
  deriving DecidableEq, Repr

def admitReason : AdmitReason → Reason
  | .duplicateDispatch => .duplicateDispatch
  | .invalidDriver => .invalidDriver
  | .invalidIdentity => .invalidIdentity
  | .authorizationMismatch => .authorizationMismatch
  | .unsupportedRoute => .unsupportedRoute
  | .permissionRequired => .permissionRequired
  | .permissionEscalation => .permissionEscalation
  | .toolsUnavailable => .toolsUnavailable
  | .unsupportedFeature => .unsupportedFeature
  | .invalidPrompt => .invalidPrompt
  | .invalidModel => .invalidModel
  | .invalidExecutable => .invalidExecutable
  | .invalidWorkingDir => .invalidWorkingDir
  | .environmentNotAllowed => .environmentNotAllowed
  | .invalidEnvironment => .invalidEnvironment
  | .invalidLimits => .invalidLimits
  | .cancelled => .cancelled

/-- §6 Miko kind mapping. `.none` is unreachable at D4/D5 and maps to a
violation so that the function stays total and never yields success. -/
def mapKind : ErrKind → Reason
  | .none => .contractViolation
  | .unsupportedProtocolVersion => .driverRejected
  | .invalidParams => .driverRejected
  | .envNotProvided => .driverRejected
  | .envConflict => .driverRejected
  | .unsupportedCapability => .capabilityBlocked
  | .interruptUnsupported => .capabilityBlocked
  | .cancelled => .driverCancelled
  | .closeTimeout => .cleanupFailed
  | .process => .processFailed
  | .transport => .transportFailed
  | .codex => .protocolFailed
  | .protocol => .protocolFailed
  | .internal => .driverInternal
  | .outOfMemory => .outOfMemory
  | .emptyResponse => .emptyResponse

def mapCause : Cause → Reason
  | .none => .contractViolation
  | .hostCancel => .cancelled
  | .sinkClosed => .sinkClosed
  | .deadline => .timedOut
  | .outputLimit => .outputExceeded
  | .eventLimit => .outputExceeded
  | .permissionDenied => .permissionDenied

def mapStop : StopClass → Reason
  | .completed => .contractViolation
  | .truncated => .truncated
  | .refused => .refusedStop
  | .tool => .toolStop
  | .absent => .unverified
  | .unrecognized => .unverified

theorem admitReason_ne_none (r : AdmitReason) : admitReason r ≠ .none := by
  cases r <;> simp [admitReason]

theorem mapKind_ne_none (k : ErrKind) : mapKind k ≠ .none := by
  cases k <;> simp [mapKind]

theorem mapCause_ne_none (c : Cause) : mapCause c ≠ .none := by
  cases c <;> simp [mapCause]

theorem mapStop_ne_none (s : StopClass) : mapStop s ≠ .none := by
  cases s <;> simp [mapStop]

/-- The scalar facts the shell records (design §6 `Facts`). -/
structure Facts where
  admission   : Option AdmitReason  -- none: admission passed
  violation   : Bool                -- a call-order rule was broken (faults or leak)
  cause       : Cause               -- first stop cause recorded by the adapter
  innerErr    : ErrKind             -- first error returned by the wrapped open or prompt
  coreErr     : ErrKind             -- agent.Outcome.err.kind
  attempts    : Nat                 -- agent.Outcome.attempts
  opened      : Bool                -- wrapped open returned .None with a handle
  promptOk    : Bool                -- wrapped prompt returned .None, once
  closeRan    : Bool                -- wrapped close ran once
  closeErr    : ErrKind             -- its error
  stop        : StopClass
  resultBytes : Nat
  resultCap   : Nat
  resultUtf8  : Bool

/-- The nine evidence bits, defined from the facts independently of `classify`. -/
structure Evidence (f : Facts) : Prop where
  admitted    : f.admission = none
  opened      : f.opened = true
  promptOk    : f.promptOk = true ∧ f.innerErr = .none
  closedOk    : f.closeRan = true ∧ f.closeErr = .none
  coreOk      : f.coreErr = .none ∧ f.attempts = 1
  stopOk      : f.stop = .completed
  resultOk    : f.resultUtf8 = true ∧ f.resultBytes ≤ f.resultCap
  noViolation : f.violation = false
  noCause     : f.cause = .none

/-- Decision list D2–D10, after admission passed.

D4a (round 3, finding F6): Miko's core ran out of memory while buffering an
event, refused it without any adapter cause, and the driver reacted to the
refused sink with `.Cancelled`. The local allocation failure decides, not the
driver's reaction to it. Every other combination keeps the round-2 row. -/
def classifyAdmitted (f : Facts) : Reason :=
  if f.violation = true then .contractViolation                     -- D2
  else if f.cause ≠ .none then mapCause f.cause                      -- D3
  else if f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory
    then .outOfMemory                                               -- D4a
  else if f.innerErr ≠ .none then mapKind f.innerErr                 -- D4
  else if f.coreErr ≠ .none then mapKind f.coreErr                   -- D5
  else if f.closeRan = true ∧ f.closeErr ≠ .none then .cleanupFailed -- D6
  else if f.stop ≠ .completed then mapStop f.stop                    -- D7
  else if f.resultCap < f.resultBytes then .outputExceeded           -- D8
  else if f.resultUtf8 = false then .invalidResult                   -- D8
  else if f.opened = true ∧ f.promptOk = true ∧ f.closeRan = true ∧ f.attempts = 1
    then .none                                                      -- D9
  else .contractViolation                                           -- D10

/-- Decision list D1–D10. -/
def classify (f : Facts) : Reason :=
  match f.admission with
  | some r => admitReason r                                         -- D1
  | none => classifyAdmitted f

theorem classify_of_some (f : Facts) (r : AdmitReason) (h : f.admission = some r) :
    classify f = admitReason r := by
  unfold classify
  rw [h]

theorem classify_of_none (f : Facts) (h : f.admission = none) :
    classify f = classifyAdmitted f := by
  unfold classify
  rw [h]

/-- The round-2 decision list, kept only to prove that the round-3 revision
changes exactly one cell (`revision_conservative`, `revision_only_cell`). -/
def classifyPrevAdmitted (f : Facts) : Reason :=
  if f.violation = true then .contractViolation
  else if f.cause ≠ .none then mapCause f.cause
  else if f.innerErr ≠ .none then mapKind f.innerErr
  else if f.coreErr ≠ .none then mapKind f.coreErr
  else if f.closeRan = true ∧ f.closeErr ≠ .none then .cleanupFailed
  else if f.stop ≠ .completed then mapStop f.stop
  else if f.resultCap < f.resultBytes then .outputExceeded
  else if f.resultUtf8 = false then .invalidResult
  else if f.opened = true ∧ f.promptOk = true ∧ f.closeRan = true ∧ f.attempts = 1
    then .none
  else .contractViolation

def classifyPrev (f : Facts) : Reason :=
  match f.admission with
  | some r => admitReason r
  | none => classifyPrevAdmitted f

theorem classifyPrev_of_some (f : Facts) (r : AdmitReason) (h : f.admission = some r) :
    classifyPrev f = admitReason r := by
  unfold classifyPrev
  rw [h]

theorem classifyPrev_of_none (f : Facts) (h : f.admission = none) :
    classifyPrev f = classifyPrevAdmitted f := by
  unfold classifyPrev
  rw [h]

/-- With no wrapped-call error the D4a condition is false. -/
theorem not_oomMask_of_inner_none {f : Facts} (h : f.innerErr = .none) :
    ¬ (f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory) := by
  intro hn
  have hc := hn.1
  rw [h] at hc
  cases hc

theorem bool_false_of_not_true {b : Bool} (h : ¬ b = true) : b = false := by
  cases b
  · rfl
  · exact absurd rfl h

theorem bool_true_of_not_false {b : Bool} (h : ¬ b = false) : b = true := by
  cases b
  · exact absurd rfl h
  · rfl

/-- T4: success exactly when every evidence bit is set. -/
theorem classify_none_iff (f : Facts) : classify f = .none ↔ Evidence f := by
  constructor
  · intro h
    cases hadm : f.admission with
    | some r =>
      rw [classify_of_some f r hadm] at h
      exact absurd h (admitReason_ne_none r)
    | none =>
      rw [classify_of_none f hadm] at h
      unfold classifyAdmitted at h
      by_cases h1 : f.violation = true
      · rw [iteT h1] at h; cases h
      rw [iteF h1] at h
      by_cases h2 : f.cause ≠ .none
      · rw [iteT h2] at h; exact absurd h (mapCause_ne_none _)
      rw [iteF h2] at h
      by_cases h25 : f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory
      · rw [iteT h25] at h; cases h
      rw [iteF h25] at h
      by_cases h3 : f.innerErr ≠ .none
      · rw [iteT h3] at h; exact absurd h (mapKind_ne_none _)
      rw [iteF h3] at h
      by_cases h4 : f.coreErr ≠ .none
      · rw [iteT h4] at h; exact absurd h (mapKind_ne_none _)
      rw [iteF h4] at h
      by_cases h5 : f.closeRan = true ∧ f.closeErr ≠ .none
      · rw [iteT h5] at h; cases h
      rw [iteF h5] at h
      by_cases h6 : f.stop ≠ .completed
      · rw [iteT h6] at h; exact absurd h (mapStop_ne_none _)
      rw [iteF h6] at h
      by_cases h7 : f.resultCap < f.resultBytes
      · rw [iteT h7] at h; cases h
      rw [iteF h7] at h
      by_cases h8 : f.resultUtf8 = false
      · rw [iteT h8] at h; cases h
      rw [iteF h8] at h
      by_cases h9 : f.opened = true ∧ f.promptOk = true ∧ f.closeRan = true ∧ f.attempts = 1
      · obtain ⟨g1, g2, g3, g4⟩ := h9
        exact {
          admitted := hadm
          opened := g1
          promptOk := ⟨g2, Classical.byContradiction h3⟩
          closedOk := ⟨g3, Classical.byContradiction (fun hn => h5 ⟨g3, hn⟩)⟩
          coreOk := ⟨Classical.byContradiction h4, g4⟩
          stopOk := Classical.byContradiction h6
          resultOk := ⟨bool_true_of_not_false h8, Nat.le_of_not_lt h7⟩
          noViolation := bool_false_of_not_true h1
          noCause := Classical.byContradiction h2 }
      · rw [iteF h9] at h; cases h
  · intro e
    rw [classify_of_none f e.admitted]
    unfold classifyAdmitted
    have n1 : ¬ f.violation = true := by rw [e.noViolation]; decide
    have n2 : ¬ f.cause ≠ .none := fun hn => hn e.noCause
    have n25 := not_oomMask_of_inner_none e.promptOk.2
    have n3 : ¬ f.innerErr ≠ .none := fun hn => hn e.promptOk.2
    have n4 : ¬ f.coreErr ≠ .none := fun hn => hn e.coreOk.1
    have n5 : ¬ (f.closeRan = true ∧ f.closeErr ≠ .none) := fun hn => hn.2 e.closedOk.2
    have n6 : ¬ f.stop ≠ .completed := fun hn => hn e.stopOk
    have n7 : ¬ f.resultCap < f.resultBytes := Nat.not_lt.mpr e.resultOk.2
    have n8 : ¬ f.resultUtf8 = false := by rw [e.resultOk.1]; decide
    have p9 : f.opened = true ∧ f.promptOk = true ∧ f.closeRan = true ∧ f.attempts = 1 :=
      ⟨e.opened, e.promptOk.1, e.closedOk.1, e.coreOk.2⟩
    rw [iteF n1, iteF n2, iteF n25, iteF n3, iteF n4, iteF n5, iteF n6, iteF n7,
      iteF n8, iteT p9]

/-- T5, row by row: each row decides when every earlier row is negative. -/
theorem d1 (f : Facts) (r : AdmitReason) (h : f.admission = some r) :
    classify f = admitReason r := classify_of_some f r h

theorem d2 (f : Facts) (h0 : f.admission = none) (h : f.violation = true) :
    classify f = .contractViolation := by
  rw [classify_of_none f h0]; unfold classifyAdmitted; rw [iteT h]

theorem d3 (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h : f.cause ≠ .none) : classify f = mapCause f.cause := by
  rw [classify_of_none f h0]; unfold classifyAdmitted
  rw [iteF (by rw [h1]; decide), iteT h]

/-- D4a: a cause-less driver `.Cancelled` over Miko's own `.OutOfMemory`. -/
theorem d4a (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (h : f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory) :
    classify f = .outOfMemory := by
  rw [classify_of_none f h0]; unfold classifyAdmitted
  rw [iteF (by rw [h1]; decide), iteF (fun hn => hn h2), iteT h]

theorem d4 (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (hm : ¬ (f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory))
    (h : f.innerErr ≠ .none) : classify f = mapKind f.innerErr := by
  rw [classify_of_none f h0]; unfold classifyAdmitted
  rw [iteF (by rw [h1]; decide), iteF (fun hn => hn h2), iteF hm, iteT h]

theorem d5 (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (h3 : f.innerErr = .none) (h : f.coreErr ≠ .none) :
    classify f = mapKind f.coreErr := by
  rw [classify_of_none f h0]; unfold classifyAdmitted
  rw [iteF (by rw [h1]; decide), iteF (fun hn => hn h2), iteF (not_oomMask_of_inner_none h3),
    iteF (fun hn => hn h3), iteT h]

theorem d6 (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (h3 : f.innerErr = .none) (h4 : f.coreErr = .none)
    (h : f.closeRan = true ∧ f.closeErr ≠ .none) : classify f = .cleanupFailed := by
  rw [classify_of_none f h0]; unfold classifyAdmitted
  rw [iteF (by rw [h1]; decide), iteF (fun hn => hn h2), iteF (not_oomMask_of_inner_none h3),
    iteF (fun hn => hn h3), iteF (fun hn => hn h4), iteT h]

theorem d7 (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (h3 : f.innerErr = .none) (h4 : f.coreErr = .none)
    (h5 : ¬ (f.closeRan = true ∧ f.closeErr ≠ .none)) (h : f.stop ≠ .completed) :
    classify f = mapStop f.stop := by
  rw [classify_of_none f h0]; unfold classifyAdmitted
  rw [iteF (by rw [h1]; decide), iteF (fun hn => hn h2), iteF (not_oomMask_of_inner_none h3),
    iteF (fun hn => hn h3), iteF (fun hn => hn h4), iteF h5, iteT h]

/-! ### Round 3 (F6): the revised wrapped-error rule -/

/-- The exact revised rule for a wrapped open or prompt error with no recorded
cause: Miko's `.OutOfMemory` replaces only a driver `.Cancelled`; any other driver
error keeps its own mapping. -/
theorem d4_rule (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (h : f.innerErr ≠ .none) :
    classify f = (if f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory then .outOfMemory
                  else mapKind f.innerErr) := by
  by_cases hm : f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory
  · rw [d4a f h0 h1 h2 hm, iteT hm]
  · rw [d4 f h0 h1 h2 hm h, iteF hm]

/-- Genuine driver cancellation is preserved: a cause-less driver `.Cancelled`
whose core error is anything other than `.OutOfMemory` stays `Driver_Cancelled`. -/
theorem genuine_driver_cancel (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (hi : f.innerErr = .cancelled) (hc : f.coreErr ≠ .outOfMemory) :
    classify f = .driverCancelled := by
  have hm : ¬ (f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory) := fun hn => hc hn.2
  have hn : f.innerErr ≠ .none := by rw [hi]; decide
  rw [d4 f h0 h1 h2 hm hn, hi]
  rfl

/-- Unrelated driver faults are preserved, whatever Miko's core reported,
including `.OutOfMemory`. -/
theorem unrelated_inner_fault (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (hn : f.innerErr ≠ .none) (hk : f.innerErr ≠ .cancelled) :
    classify f = mapKind f.innerErr :=
  d4 f h0 h1 h2 (fun hm => hk hm.1) hn

/-- The revision changes nothing outside the D4a cell: earlier rows (admission,
violation, recorded cause) and every later row decide exactly as in round 2. -/
theorem revision_conservative (f : Facts)
    (h : ¬ (f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory)) :
    classify f = classifyPrev f := by
  cases hadm : f.admission with
  | some r => rw [classify_of_some f r hadm, classifyPrev_of_some f r hadm]
  | none =>
    rw [classify_of_none f hadm, classifyPrev_of_none f hadm]
    unfold classifyAdmitted classifyPrevAdmitted
    by_cases h1 : f.violation = true
    · rw [iteT h1, iteT h1]
    · rw [iteF h1, iteF h1]
      by_cases h2 : f.cause ≠ .none
      · rw [iteT h2, iteT h2]
      · rw [iteF h2, iteF h2, iteF h]

/-- Precedence: the revision can only differ from round 2 when admission passed,
no violation and no cause were recorded, and the facts are exactly a driver
`.Cancelled` over Miko `.OutOfMemory`. So admission refusals, contract
violations and every recorded cause (host cancel, sink closed, deadline,
output and event limits, permission denial) still win over D4a. -/
theorem revision_only_cell (f : Facts) (hd : classify f ≠ classifyPrev f) :
    f.admission = none ∧ f.violation = false ∧ f.cause = .none ∧
    f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory := by
  have hm : f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory :=
    Classical.byContradiction (fun hn => hd (revision_conservative f hn))
  cases hadm : f.admission with
  | some r =>
    exfalso; apply hd
    rw [classify_of_some f r hadm, classifyPrev_of_some f r hadm]
  | none =>
    have hv : f.violation = false := by
      cases hb : f.violation with
      | false => rfl
      | true =>
        exfalso; apply hd
        rw [classify_of_none f hadm, classifyPrev_of_none f hadm]
        unfold classifyAdmitted classifyPrevAdmitted
        rw [iteT hb, iteT hb]
    have hc : f.cause = .none := by
      by_cases hn : f.cause ≠ .none
      · exfalso; apply hd
        rw [classify_of_none f hadm, classifyPrev_of_none f hadm]
        unfold classifyAdmitted classifyPrevAdmitted
        have hv' : ¬ f.violation = true := by rw [hv]; decide
        rw [iteF hv', iteF hv', iteT hn, iteT hn]
      · exact Classical.byContradiction hn
    exact ⟨rfl, hv, hc, hm.1, hm.2⟩

/-- In the D4a cell the round-2 list said `Driver_Cancelled` (the F6 defect) and
the revised list says `Out_Of_Memory`. -/
theorem revision_cell_values (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (hm : f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory) :
    classify f = .outOfMemory ∧ classifyPrev f = .driverCancelled := by
  refine ⟨d4a f h0 h1 h2 hm, ?_⟩
  have hn : f.innerErr ≠ .none := by rw [hm.1]; decide
  rw [classifyPrev_of_none f h0]; unfold classifyPrevAdmitted
  rw [iteF (by rw [h1]; decide), iteF (fun hn' => hn' h2), iteT hn, hm.1]
  rfl

/-- §6 `miko_kind`: Miko's `.OutOfMemory` replaces a driver `.Cancelled` that it
caused; otherwise the first wrapped open/prompt error, then Miko's outcome error,
then the close error. -/
def diagKind (f : Facts) : ErrKind :=
  if f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory then .outOfMemory
  else if f.innerErr ≠ .none then f.innerErr
  else if f.coreErr ≠ .none then f.coreErr
  else f.closeErr

/-- Whenever D4a, D4 or D5 decides, the reason is the mapping of the reported
`miko_kind`, so the diagnostic never contradicts the reason. -/
theorem reason_matches_diag (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (he : f.innerErr ≠ .none ∨ f.coreErr ≠ .none) :
    classify f = mapKind (diagKind f) := by
  unfold diagKind
  by_cases hm : f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory
  · rw [d4a f h0 h1 h2 hm, iteT hm]
    rfl
  · rw [iteF hm]
    by_cases hi : f.innerErr ≠ .none
    · rw [d4 f h0 h1 h2 hm hi, iteT hi]
    · rw [iteF hi]
      have hi' : f.innerErr = .none := Classical.byContradiction hi
      have hc : f.coreErr ≠ .none := he.resolve_left hi
      rw [d5 f h0 h1 h2 hi' hc, iteT hc]

theorem diag_oom (f : Facts) (hm : f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory) :
    diagKind f = .outOfMemory := by
  unfold diagKind
  rw [iteT hm]

theorem diag_genuine_cancel (f : Facts) (hi : f.innerErr = .cancelled)
    (hc : f.coreErr ≠ .outOfMemory) : diagKind f = .cancelled := by
  have hm : ¬ (f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory) := fun hn => hc hn.2
  have hn : f.innerErr ≠ .none := by rw [hi]; decide
  unfold diagKind
  rw [iteF hm, iteT hn, hi]

/-- §6 categories. -/
inductive Category
  | none | invalidInput | policyBlocked | cancelled | timeout | providerError
  | invalidOutput | internal
  deriving DecidableEq, Repr

def reasonCategory : Reason → Category
  | .none => .none
  | .duplicateDispatch => .policyBlocked
  | .authorizationMismatch => .policyBlocked
  | .unsupportedRoute => .policyBlocked
  | .permissionRequired => .policyBlocked
  | .permissionEscalation => .policyBlocked
  | .toolsUnavailable => .policyBlocked
  | .unsupportedFeature => .policyBlocked
  | .environmentNotAllowed => .policyBlocked
  | .invalidDriver => .invalidInput
  | .invalidIdentity => .invalidInput
  | .invalidPrompt => .invalidInput
  | .invalidModel => .invalidInput
  | .invalidExecutable => .invalidInput
  | .invalidWorkingDir => .invalidInput
  | .invalidEnvironment => .invalidInput
  | .invalidLimits => .invalidInput
  | .cancelled => .cancelled
  | .sinkClosed => .cancelled
  | .timedOut => .timeout
  | .outputExceeded => .invalidOutput
  | .permissionDenied => .policyBlocked
  | .driverRejected => .invalidInput
  | .capabilityBlocked => .policyBlocked
  | .processFailed => .providerError
  | .transportFailed => .providerError
  | .driverCancelled => .providerError
  | .driverInternal => .providerError
  | .protocolFailed => .invalidOutput
  | .emptyResponse => .invalidOutput
  | .outOfMemory => .internal
  | .cleanupFailed => .providerError
  | .truncated => .invalidOutput
  | .refusedStop => .providerError
  | .toolStop => .policyBlocked
  | .unverified => .invalidOutput
  | .invalidResult => .invalidOutput
  | .contractViolation => .internal

/-- §6 `retry_safe`: advice only, and only for `Transport_Failed`. -/
def retryAdvice (r : Reason) (retryable known noEvents : Bool) : Bool :=
  match r with
  | .transportFailed => retryable && known && noEvents
  | _ => false

/-- §6: result bytes exposed to the host; zero on every reason but `None`. -/
def exposedBytes (f : Facts) : Nat :=
  if classify f = .none then f.resultBytes else 0

/-- The D4a outcome in full: reason `Out_Of_Memory`, category `Internal`,
`miko_kind` `.OutOfMemory`, never success, no result exposed and no retry advice,
whatever the driver marked retryable. -/
theorem oom_rule_outcome (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h2 : f.cause = .none) (hm : f.innerErr = .cancelled ∧ f.coreErr = .outOfMemory) :
    classify f = .outOfMemory ∧ reasonCategory (classify f) = .internal ∧
    diagKind f = .outOfMemory ∧ classify f ≠ .none ∧ exposedBytes f = 0 ∧
    ∀ (a b c : Bool), retryAdvice (classify f) a b c = false := by
  have hr := d4a f h0 h1 h2 hm
  have hne : ¬ classify f = .none := by rw [hr]; decide
  refine ⟨hr, by rw [hr]; rfl, diag_oom f hm, hne, ?_, ?_⟩
  · unfold exposedBytes
    rw [iteF hne]
  · intro a b c
    rw [hr]
    rfl

/-- A genuine driver cancellation keeps category `Provider_Error` and
`miko_kind` `.Cancelled`. -/
theorem genuine_cancel_outcome (f : Facts) (h0 : f.admission = none)
    (h1 : f.violation = false) (h2 : f.cause = .none) (hi : f.innerErr = .cancelled)
    (hc : f.coreErr ≠ .outOfMemory) :
    classify f = .driverCancelled ∧ reasonCategory (classify f) = .providerError ∧
    diagKind f = .cancelled ∧ exposedBytes f = 0 := by
  have hr := genuine_driver_cancel f h0 h1 h2 hi hc
  have hne : ¬ classify f = .none := by rw [hr]; decide
  refine ⟨hr, by rw [hr]; rfl, diag_genuine_cancel f hi hc, ?_⟩
  unfold exposedBytes
  rw [iteF hne]

/-- A recorded cause still wins over the D4a facts (first cause, then D4a). -/
theorem cause_beats_oom (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (hc : f.cause ≠ .none) : classify f = mapCause f.cause ∧ classify f ≠ .outOfMemory := by
  have hr := d3 f h0 h1 hc
  refine ⟨hr, ?_⟩
  rw [hr]
  cases hcc : f.cause with
  | none => exact absurd hcc hc
  | hostCancel => decide
  | sinkClosed => decide
  | deadline => decide
  | outputLimit => decide
  | eventLimit => decide
  | permissionDenied => decide

/-- Safety corollaries the shell relies on. -/
theorem cause_never_success (f : Facts) (h : f.cause ≠ .none) : classify f ≠ .none :=
  fun hc => h ((classify_none_iff f).1 hc).noCause

theorem violation_never_success (f : Facts) (h : f.violation = true) : classify f ≠ .none := by
  intro hc
  have hv := ((classify_none_iff f).1 hc).noViolation
  rw [h] at hv
  cases hv

theorem close_failure_never_success (f : Facts) (h : f.closeErr ≠ .none) :
    classify f ≠ .none :=
  fun hc => h ((classify_none_iff f).1 hc).closedOk.2

theorem missing_stop_never_success (f : Facts) (h : f.stop ≠ .completed) :
    classify f ≠ .none :=
  fun hc => h ((classify_none_iff f).1 hc).stopOk

theorem oversized_never_success (f : Facts) (h : f.resultCap < f.resultBytes) :
    classify f ≠ .none := by
  intro hc
  have hb := ((classify_none_iff f).1 hc).resultOk.2
  omega

theorem retry_count_required (f : Facts) (h : f.attempts ≠ 1) : classify f ≠ .none :=
  fun hc => h ((classify_none_iff f).1 hc).coreOk.2

theorem inner_error_never_success (f : Facts) (h : f.innerErr ≠ .none) : classify f ≠ .none :=
  fun hc => h ((classify_none_iff f).1 hc).promptOk.2

theorem host_cancel_is_cancelled (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h : f.cause = .hostCancel) : classify f = .cancelled := by
  have hn : f.cause ≠ .none := by rw [h]; decide
  rw [d3 f h0 h1 hn, h]
  rfl

theorem deadline_is_timeout (f : Facts) (h0 : f.admission = none) (h1 : f.violation = false)
    (h : f.cause = .deadline) : classify f = .timedOut := by
  have hn : f.cause ≠ .none := by rw [h]; decide
  rw [d3 f h0 h1 hn, h]
  rfl

/-! ## Shell machine: single dispatch, no retry, latching, join, settlement -/

inductive Phase
  | idle | admitted | opening | ready | prompting | prompted | closing | released | done
  deriving DecidableEq, Repr

structure M where
  phase     : Phase
  auth      : AuthState
  admitted  : Bool
  held      : Bool
  everHeld  : Bool
  opens     : Nat
  prompts   : Nat
  closes    : Nat
  events    : Nat
  bytes     : Nat
  late      : Nat
  cause     : Cause
  violation : Bool
  closeOk   : Bool
  maxBytes  : Nat
  maxEvents : Nat

def init (auth : AuthState) (maxBytes maxEvents : Nat) : M :=
  { phase := .idle, auth := auth, admitted := false, held := false, everHeld := false,
    opens := 0, prompts := 0, closes := 0, events := 0, bytes := 0, late := 0,
    cause := .none, violation := false, closeOk := false,
    maxBytes := maxBytes, maxEvents := maxEvents }

inductive Op
  | admit (ok : Bool)           -- checks 1–18; ok = checks 3–18 passed
  | hostCancel                  -- caller's cancel poll returned true
  | sinkClosed                  -- caller's sink returned false
  | clockTick (expired : Bool)  -- cancel wrapper read the clock
  | openStart
  | openDone (ok : Bool)
  | promptStart
  | event (n : Nat) (denied : Bool)
  | promptDone (ok : Bool) (expired : Bool)
  | leak                        -- run_turn returned with a handle held
  | closeStart
  | closeDone (ok : Bool)
  | finish

/-- Phases in which the deadline is still live: from admission until the wrapped
prompt returns. A deadline that passes afterwards never fails the step. -/
def deadlineLive : Phase → Bool
  | .admitted => true
  | .opening => true
  | .ready => true
  | .prompting => true
  | _ => false

def recordCause (m : M) (c : Cause) : M :=
  if m.cause = .none ∧ m.phase ≠ .idle ∧ m.phase ≠ .done then { m with cause := c } else m

def fault (m : M) : M := { m with violation := true }

def step (m : M) : Op → M
  | .admit ok =>
    if m.phase = .idle then
      if m.auth = .fresh then
        if ok = true then { m with phase := .admitted, auth := .inFlight, admitted := true }
        else { m with phase := .released, auth := .inFlight }
      else { m with phase := .done }
    else fault m
  | .hostCancel => recordCause m .hostCancel
  | .sinkClosed => recordCause m .sinkClosed
  | .clockTick e =>
    if e = true ∧ deadlineLive m.phase = true then recordCause m .deadline else m
  | .openStart =>
    if m.phase = .admitted ∧ m.opens = 0 then
      if m.cause = .none then { m with phase := .opening, opens := m.opens + 1 }
      else { m with phase := .released }
    else fault m
  | .openDone ok =>
    if m.phase = .opening then
      if ok = true then { m with phase := .ready, held := true, everHeld := true }
      else { m with phase := .released }
    else fault m
  | .promptStart =>
    if m.phase = .ready ∧ m.held = true ∧ m.prompts = 0 then
      if m.cause = .none then { m with phase := .prompting, prompts := m.prompts + 1 }
      else { m with phase := .prompted }
    else fault m
  | .event n denied =>
    if m.phase = .prompting then
      if m.cause ≠ .none then { m with late := satInc m.late }
      else if denied = true then { m with cause := .permissionDenied }
      else if m.maxEvents < m.events + 1 then { m with cause := .eventLimit }
      else if (budgetAccept m.bytes n m.maxBytes).2 = true then
        { m with events := m.events + 1, bytes := (budgetAccept m.bytes n m.maxBytes).1 }
      else { m with cause := .outputLimit }
    else { m with violation := true, late := satInc m.late }
  | .promptDone ok e =>
    if m.phase = .prompting then
      if ok = false ∧ e = true ∧ m.cause = .none then { m with phase := .prompted, cause := .deadline }
      else { m with phase := .prompted }
    else fault m
  | .leak => fault m
  | .closeStart =>
    if m.held = true ∧ m.closes = 0 ∧ (m.phase = .ready ∨ m.phase = .prompted) then
      { m with phase := .closing }
    else fault m
  | .closeDone ok =>
    if m.phase = .closing then
      { m with phase := .released, held := false, closes := m.closes + 1, closeOk := ok }
    else fault m
  | .finish =>
    if m.held = false ∧ (m.phase = .admitted ∨ m.phase = .released) then
      { m with phase := .done, auth := .spent }
    else fault m

def run (m : M) : List Op → M
  | [] => m
  | op :: ops => run (step m op) ops

/-- The safety predicate (design S1–S5). -/
def Inv (m : M) : Prop :=
  m.opens ≤ 1 ∧                                                         -- 1
  m.prompts ≤ m.opens ∧                                                 -- 2
  m.closes ≤ m.opens ∧                                                  -- 3
  (m.admitted = false → m.opens = 0) ∧                                  -- 4
  (m.phase = .admitted → m.admitted = true) ∧                           -- 5
  (m.held = true → m.everHeld = true ∧ m.closes = 0) ∧                  -- 6
  (m.everHeld = true → m.held = true ∨ m.closes = 1) ∧                  -- 7
  (m.closes = 1 → m.everHeld = true) ∧                                  -- 8
  (m.everHeld = true → m.opens = 1) ∧                                   -- 9
  (m.held = true → m.phase = .ready ∨ m.phase = .prompting ∨            -- 10
                    m.phase = .prompted ∨ m.phase = .closing) ∧
  (m.phase = .idle → m.opens = 0 ∧ m.everHeld = false ∧                 -- 11
                     m.admitted = false ∧ m.held = false) ∧
  (m.phase = .prompting → m.prompts = 1) ∧                              -- 12
  m.events ≤ m.maxEvents ∧                                              -- 13
  m.bytes ≤ m.maxBytes ∧                                                -- 14
  m.late ≤ 4294967295 ∧                                                 -- 15
  (m.phase = .admitted → m.everHeld = false ∧ m.opens = 0) ∧            -- 16
  -- 17: Opening owns no handle yet and has invoked neither prompt nor close.
  (m.phase = .opening → m.everHeld = false ∧ m.opens = 1 ∧ m.closes = 0 ∧
                        m.held = false ∧ m.prompts = 0) ∧
  -- 18: Closing still owns the handle (the close obligation) and the close
  -- has been invoked but not yet counted; `closes` moves only at closeDone.
  (m.phase = .closing → m.held = true ∧ m.everHeld = true ∧ m.opens = 1 ∧
                        m.closes = 0)

theorem init_inv (a : AuthState) (b e : Nat) : Inv (init a b e) := by
  simp [Inv, init]

syntax "inv_tac" : tactic
macro_rules
  | `(tactic| inv_tac) =>
    `(tactic| first
        | omega
        | (simp_all [budget_le, satInc_le] <;> omega))

/-- One operation, one obligation: introduce the invariant, unfold that
operation's arm only, split its reached branches and discharge each clause. -/
syntax "inv_step" : tactic
macro_rules
  | `(tactic| inv_step) =>
    `(tactic| (
        intro h
        unfold Inv at h
        obtain ⟨h1, h2, h3, h4, h5, h6, h7, h8, h9, h10, h11, h12, h13, h14, h15, h16, h17,
          h18⟩ := h
        simp only [step, recordCause, fault]
        (repeat' split) <;>
          (unfold Inv; refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_,
            ?_⟩) <;>
          inv_tac))

set_option maxHeartbeats 4000000 in
theorem step_inv_admit (m : M) (ok : Bool) : Inv m → Inv (step m (.admit ok)) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_hostCancel (m : M) : Inv m → Inv (step m .hostCancel) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_sinkClosed (m : M) : Inv m → Inv (step m .sinkClosed) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_clockTick (m : M) (e : Bool) : Inv m → Inv (step m (.clockTick e)) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_openStart (m : M) : Inv m → Inv (step m .openStart) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_openDone (m : M) (ok : Bool) : Inv m → Inv (step m (.openDone ok)) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_promptStart (m : M) : Inv m → Inv (step m .promptStart) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_event (m : M) (n : Nat) (d : Bool) : Inv m → Inv (step m (.event n d)) := by
  inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_promptDone (m : M) (ok e : Bool) : Inv m → Inv (step m (.promptDone ok e)) := by
  inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_leak (m : M) : Inv m → Inv (step m .leak) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_closeStart (m : M) : Inv m → Inv (step m .closeStart) := by inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_closeDone (m : M) (ok : Bool) : Inv m → Inv (step m (.closeDone ok)) := by
  inv_step

set_option maxHeartbeats 4000000 in
theorem step_inv_finish (m : M) : Inv m → Inv (step m .finish) := by inv_step

theorem step_inv (m : M) (op : Op) (h : Inv m) : Inv (step m op) := by
  cases op with
  | admit ok => exact step_inv_admit m ok h
  | hostCancel => exact step_inv_hostCancel m h
  | sinkClosed => exact step_inv_sinkClosed m h
  | clockTick e => exact step_inv_clockTick m e h
  | openStart => exact step_inv_openStart m h
  | openDone ok => exact step_inv_openDone m ok h
  | promptStart => exact step_inv_promptStart m h
  | event n d => exact step_inv_event m n d h
  | promptDone ok e => exact step_inv_promptDone m ok e h
  | leak => exact step_inv_leak m h
  | closeStart => exact step_inv_closeStart m h
  | closeDone ok => exact step_inv_closeDone m ok h
  | finish => exact step_inv_finish m h

theorem run_inv : ∀ (ops : List Op) (m : M), Inv m → Inv (run m ops)
  | [], _, h => h
  | op :: ops, m, h => run_inv ops (step m op) (step_inv m op h)

/-- Every reachable state satisfies the invariant. -/
theorem reachable_inv (a : AuthState) (b e : Nat) (ops : List Op) :
    Inv (run (init a b e) ops) :=
  run_inv ops _ (init_inv a b e)

/-- No retry and single dispatch inside one run: at most one open and at most
one prompt on every trace, whatever Miko or the driver attempt. -/
theorem at_most_one_dispatch (a : AuthState) (b e : Nat) (ops : List Op) :
    (run (init a b e) ops).opens ≤ 1 ∧ (run (init a b e) ops).prompts ≤ 1 := by
  have h := reachable_inv a b e ops
  unfold Inv at h
  have g1 := h.1
  have g2 := h.2.1
  exact ⟨g1, by omega⟩

/-- S5: the stream budget and the event budget hold on every trace. -/
theorem budgets_hold (a : AuthState) (b e : Nat) (ops : List Op) :
    (run (init a b e) ops).bytes ≤ b ∧ (run (init a b e) ops).events ≤ e := by
  have h := reachable_inv a b e ops
  unfold Inv at h
  obtain ⟨_, _, _, _, _, _, _, _, _, _, _, _, g13, g14, _⟩ := h
  have hb : ∀ (ops : List Op) (m : M), (run m ops).maxBytes = m.maxBytes ∧
      (run m ops).maxEvents = m.maxEvents := by
    intro ops
    induction ops with
    | nil => intro m; exact ⟨rfl, rfl⟩
    | cons op ops ih =>
      intro m
      have hs : (step m op).maxBytes = m.maxBytes ∧ (step m op).maxEvents = m.maxEvents := by
        cases op <;> simp only [step, recordCause, fault] <;> (repeat' split) <;> simp
      have := ih (step m op)
      simp only [run]
      exact ⟨this.1.trans hs.1, this.2.trans hs.2⟩
  have hm := hb ops (init a b e)
  have e1 : (run (init a b e) ops).maxBytes = b := hm.1
  have e2 : (run (init a b e) ops).maxEvents = e := hm.2
  rw [e1] at g14
  rw [e2] at g13
  exact ⟨g14, g13⟩

/-- S3 join: whenever a run is done, no handle is held and exactly one close
happened if and only if a handle was ever acquired. -/
theorem join_on_done (a : AuthState) (b e : Nat) (ops : List Op)
    (hd : (run (init a b e) ops).phase = .done) :
    (run (init a b e) ops).held = false ∧
    (run (init a b e) ops).closes = (if (run (init a b e) ops).everHeld = true then 1 else 0) := by
  have h := reachable_inv a b e ops
  unfold Inv at h
  obtain ⟨g1, _, g3, _, _, _, g7, g8, _, g10, _⟩ := h
  have hheld : (run (init a b e) ops).held = false := by
    cases hh : (run (init a b e) ops).held
    · rfl
    · have hp := g10 hh
      rw [hd] at hp
      simp at hp
  refine ⟨hheld, ?_⟩
  cases he : (run (init a b e) ops).everHeld
  · have hne : (run (init a b e) ops).closes ≠ 1 := fun hc => by
      have := g8 hc
      rw [he] at this
      cases this
    rw [iteF (c := false = true) (by decide)]
    omega
  · have hc := g7 he
    rw [hheld] at hc
    rw [iteT (c := true = true) rfl]
    cases hc with
    | inl hf => cases hf
    | inr h1 => exact h1

/-- S6: a recorded cause is never replaced by any operation. -/
theorem cause_latched (m : M) (op : Op) (h : m.cause ≠ .none) : (step m op).cause = m.cause := by
  cases op <;> simp only [step, recordCause, fault] <;> (repeat' split) <;> simp_all

theorem cause_latched_run : ∀ (ops : List Op) (m : M), m.cause ≠ .none → (run m ops).cause = m.cause
  | [], _, _ => rfl
  | op :: ops, m, h => by
      have h1 := cause_latched m op h
      have h2 : (step m op).cause ≠ .none := by rw [h1]; exact h
      simp only [run]
      rw [cause_latched_run ops _ h2, h1]

/-- Cancellation propagation: once a cause is recorded, no inner open or prompt
starts and no further event is accepted into the budget. -/
theorem no_call_after_cause (m : M) (h : m.cause ≠ .none) :
    (step m .openStart).opens = m.opens ∧ (step m .promptStart).prompts = m.prompts ∧
    ∀ n d, (step m (.event n d)).events = m.events ∧ (step m (.event n d)).bytes = m.bytes := by
  refine ⟨?_, ?_, ?_⟩
  · simp only [step, fault]
    (repeat' split) <;> simp_all
  · simp only [step, fault]
    (repeat' split) <;> simp_all
  · intro n d
    simp only [step]
    (repeat' split) <;> simp_all

/-- Deadline window: once the wrapped prompt has returned, the clock no longer
changes anything, so a deadline passing after success never fails the step. -/
theorem deadline_closed_after_prompt (m : M) (e : Bool) (h : deadlineLive m.phase = false) :
    step m (.clockTick e) = m := by
  simp only [step]
  split
  · next hc =>
    rw [h] at hc
    cases hc.2
  · rfl

theorem prompt_success_not_timed_out (m : M) (e : Bool) (hp : m.phase = .prompting)
    (hc : m.cause = .none) :
    (step m (.promptDone true e)).cause = .none ∧
    deadlineLive (step m (.promptDone true e)).phase = false := by
  simp [step, hp, hc, deadlineLive]

/-- A deadline that passes before the prompt returns does fail it. -/
theorem prompt_failure_after_deadline (m : M) (hp : m.phase = .prompting) (hc : m.cause = .none) :
    (step m (.promptDone false true)).cause = .deadline := by
  simp [step, hp, hc]

/-- Settlement: from any state where a handle is held after the prompt (or
before it, once a cause stops the prompt), close-then-finish always reaches
`done` with exactly one close, whether the close succeeds or fails, and keeps
whatever cause was recorded. -/
theorem settle_after_prompt (m : M) (ok : Bool) (hi : Inv m) (hh : m.held = true)
    (hp : m.phase = .ready ∨ m.phase = .prompted) :
    (run m [.closeStart, .closeDone ok, .finish]).phase = .done ∧
    (run m [.closeStart, .closeDone ok, .finish]).held = false ∧
    (run m [.closeStart, .closeDone ok, .finish]).closes = 1 ∧
    (run m [.closeStart, .closeDone ok, .finish]).cause = m.cause ∧
    (run m [.closeStart, .closeDone ok, .finish]).auth = .spent ∧
    (run m [.closeStart, .closeDone ok, .finish]).closeOk = ok := by
  unfold Inv at hi
  have hc0 := (hi.2.2.2.2.2.1 hh).2
  rcases hp with hp | hp <;> simp [run, step, hh, hc0, hp]

/-- Settlement from an in-flight prompt after a cancellation cause: the prompt
returns (any result), then close and finish settle exactly as above. -/
theorem settle_cancel_mid_prompt (m : M) (pok e cok : Bool) (hi : Inv m) (hh : m.held = true)
    (hp : m.phase = .prompting) (hc : m.cause ≠ .none) :
    (run m [.promptDone pok e, .closeStart, .closeDone cok, .finish]).phase = .done ∧
    (run m [.promptDone pok e, .closeStart, .closeDone cok, .finish]).held = false ∧
    (run m [.promptDone pok e, .closeStart, .closeDone cok, .finish]).closes = 1 ∧
    (run m [.promptDone pok e, .closeStart, .closeDone cok, .finish]).cause = m.cause := by
  unfold Inv at hi
  have hc0 := (hi.2.2.2.2.2.1 hh).2
  simp [run, step, hh, hc0, hp, hc]

/-- Leak recovery: if Miko returns while a handle is held, the shell records a
violation, closes, and settles; by `violation_never_success` the outcome is
never success. -/
theorem leak_settles (m : M) (ok : Bool) (hi : Inv m) (hh : m.held = true)
    (hp : m.phase = .ready ∨ m.phase = .prompted) :
    (run m [.leak, .closeStart, .closeDone ok, .finish]).phase = .done ∧
    (run m [.leak, .closeStart, .closeDone ok, .finish]).held = false ∧
    (run m [.leak, .closeStart, .closeDone ok, .finish]).closes = 1 ∧
    (run m [.leak, .closeStart, .closeDone ok, .finish]).violation = true := by
  unfold Inv at hi
  have hc0 := (hi.2.2.2.2.2.1 hh).2
  rcases hp with hp | hp <;> simp [run, step, fault, hh, hc0, hp]

theorem dup_step (m : M) (op : Op) (ha : m.auth ≠ .fresh) (hd : m.admitted = false) :
    (step m op).auth ≠ .fresh ∧ (step m op).admitted = false := by
  cases op <;> simp only [step, recordCause, fault] <;> (repeat' split) <;> simp_all

theorem dup_run : ∀ (ops : List Op) (m : M), m.auth ≠ .fresh → m.admitted = false →
    (run m ops).auth ≠ .fresh ∧ (run m ops).admitted = false
  | [], _, ha, hd => ⟨ha, hd⟩
  | op :: ops, m, ha, hd => by
      have h1 := dup_step m op ha hd
      exact dup_run ops (step m op) h1.1 h1.2

/-- S7 duplicate: a run whose authorization is not fresh makes zero inner opens,
prompts and closes on every trace, and never makes the authorization fresh. -/
theorem duplicate_zero_calls (a : AuthState) (ha : a ≠ .fresh) (b e : Nat) (ops : List Op) :
    (run (init a b e) ops).opens = 0 ∧ (run (init a b e) ops).prompts = 0 ∧
    (run (init a b e) ops).closes = 0 ∧ (run (init a b e) ops).auth ≠ .fresh := by
  have hd := dup_run ops (init a b e) (by simpa [init] using ha) (by simp [init])
  have h := reachable_inv a b e ops
  unfold Inv at h
  have g2 := h.2.1
  have g3 := h.2.2.1
  have g0 := h.2.2.2.1 hd.2
  exact ⟨g0, by omega, by omega, hd.1⟩

/-- A fresh authorization that is admitted (or refused after check 1) and
finished ends `spent`: a failed admission still consumes it. -/
theorem admission_spends (ok : Bool) (b e : Nat) :
    (run (init .fresh b e) [.admit ok, .finish]).auth = .spent := by
  cases ok <;> simp [run, step, init]

/-! ## Antigravity (ACP) admission, spent authority and uncertainty

Scope: scalar models of the production admission conjunction in `plan.odin`
(`admission_reason` with the ACP entry enabled), of the single-use reservation
(reusing `authBegin`/`authRun`), and of the exposure classification applied to
Miko's ACP evidence. Miko's exposure evidence is an INPUT ASSUMPTION here: its
first positive prompt write latches `exposed`, and `terminal` is true only after a
verified terminal stop. The link to production is the offline fake-agy tests and
the replayed Quint traces. -/

structure AcpReq where
  freshAuth : Bool
  acpEntry : Bool
  antigravity : Bool
  grant : List Nat
  model : List Nat
  grammar : Bool
  denyAll : Bool
  effortUnset : Bool
  noTools : Bool
  noSystemPrompt : Bool
  envEmpty : Bool
  cleanPaths : Bool

/-- Every condition the ACP entry requires before the first callback. -/
def AcpAdmit (r : AcpReq) : Prop :=
  r.freshAuth = true ∧ r.acpEntry = true ∧ r.antigravity = true ∧ r.grant ≠ [] ∧
  r.model = r.grant ∧ r.grammar = true ∧ r.denyAll = true ∧ r.effortUnset = true ∧
  r.noTools = true ∧ r.noSystemPrompt = true ∧ r.envEmpty = true ∧ r.cleanPaths = true

/-- Admission implies the exact, nonempty, valid grant: byte-identical to the
requested model, no alias, trimming or default. -/
theorem acp_admit_exact_grant {r : AcpReq} (h : AcpAdmit r) :
    r.model = r.grant ∧ r.grant ≠ [] ∧ r.grammar = true := by
  obtain ⟨_, _, _, hne, hm, hg, _, _, _, _, _, _⟩ := h
  exact ⟨hm, hne, hg⟩

/-- Admission implies only supported options: Deny_All, no effort, no tools, no
system prompt, no environment. -/
theorem acp_admit_supported_options {r : AcpReq} (h : AcpAdmit r) :
    r.denyAll = true ∧ r.effortUnset = true ∧ r.noTools = true ∧
    r.noSystemPrompt = true ∧ r.envEmpty = true := by
  obtain ⟨_, _, _, _, _, _, hd, he, ht, hs, hv, _⟩ := h
  exact ⟨hd, he, ht, hs, hv⟩

/-- A generic (non-ACP) entry point can never admit an ACP request. -/
theorem acp_generic_entry_rejected {r : AcpReq} (h : r.acpEntry = false) : ¬ AcpAdmit r := by
  intro hA
  obtain ⟨_, he, _⟩ := hA
  exact absurd (he.symm.trans h) (by decide)

theorem acp_mismatched_model_rejected {r : AcpReq} (h : r.model ≠ r.grant) : ¬ AcpAdmit r := by
  intro hA
  obtain ⟨_, _, _, _, hm, _⟩ := hA
  exact h hm

theorem acp_empty_grant_rejected {r : AcpReq} (h : r.grant = []) : ¬ AcpAdmit r := by
  intro hA
  obtain ⟨_, _, _, hne, _⟩ := hA
  exact hne h

theorem acp_effort_rejected {r : AcpReq} (h : r.effortUnset = false) : ¬ AcpAdmit r := by
  intro hA
  obtain ⟨_, _, _, _, _, _, _, he, _⟩ := hA
  exact absurd (he.symm.trans h) (by decide)

/-- Reserving before any callback: a re-entrant call that sees the reserved value
dispatches nothing, and a spent authorization never dispatches on any trace. -/
theorem acp_reentry_refused : (authBegin (authBegin .fresh).1).2 = false := by decide

theorem acp_spent_cannot_dispatch (s : AuthState) (h : s ≠ .fresh) (ops : List AuthOp) :
    (authRun s ops).2 = 0 := (auth_never_refreshed ops s h).2

/-- Exposure classification: a turn is uncertain exactly when the prompt was
exposed and no verified terminal followed. -/
def acpUnknown (exposed terminal : Bool) : Bool := exposed && !terminal

/-- Publication needs success and a verified terminal. -/
def acpPublish (ok terminal : Bool) : Bool := ok && terminal

/-- ACP never advertises retry safety, known refusal included. -/
def acpRetryAdvice (_known : Bool) : Bool := false

theorem acp_uncertain_excludes_publication (e t k : Bool) (h : acpUnknown e t = true) :
    acpPublish k t = false := by
  cases e <;> cases t <;> simp_all [acpUnknown, acpPublish]

theorem acp_never_retry (b : Bool) : acpRetryAdvice b = false := rfl

/-- Refusal before exposure is known, and interruption after it is uncertain. -/
theorem acp_pre_exposure_known (t : Bool) : acpUnknown false t = false := by
  cases t <;> rfl

theorem acp_interrupted_uncertain : acpUnknown true false = true := rfl

/-! ## Entry authority and client deadline provenance

The theorems assume that the drivers behind the owned entries report `-1001`
only for their own expired budget. Native fixtures check that assumption
against the pinned Miko. -/

inductive Entry
  | plain | antigravity | protocol | cursor | http
  deriving DecidableEq, Repr

inductive Target
  | unspecified | claudeCode | codex | antigravity | piRpc | cursorAcp | kiroAcp
  | openCodeAcp | museAcp | cursor | cursorApi | openAi | anthropic | gemini | openRouter
  deriving DecidableEq, Repr

def protocolTarget : Target → Bool
  | .piRpc => true
  | .cursorAcp => true
  | .kiroAcp => true
  | .openCodeAcp => true
  | .museAcp => true
  | _ => false

/-- The entries that built a concrete client with its own budget. -/
def ownsClientClock : Entry → Target → Bool
  | .antigravity, .antigravity => true
  | .protocol, t => protocolTarget t
  | .cursor, .cursor => true
  | _, _ => false

def localExpiry (e : Entry) (t : Target) (k : ErrKind) (code : Int) : Bool :=
  ownsClientClock e t && decide (k = .transport) && decide (code = -1001)

/-- The cause after a valid Prompting return. -/
def promptCause (prior : Cause) (e : Entry) (t : Target) (k : ErrKind) (code : Int)
    (sampled : Bool) : Cause :=
  if k ≠ .none ∧ (sampled = true ∨ localExpiry e t k code = true) ∧ prior = .none then .deadline
  else prior

theorem localExpiry_iff (e : Entry) (t : Target) (k : ErrKind) (code : Int) :
    localExpiry e t k code = true ↔ ownsClientClock e t = true ∧ k = .transport ∧ code = -1001 := by
  simp [localExpiry, and_assoc]

theorem new_deadline_iff (e : Entry) (t : Target) (k : ErrKind) (code : Int) :
    promptCause .none e t k code false = .deadline ↔ localExpiry e t k code = true := by
  unfold promptCause
  constructor
  · intro h
    by_cases hx : localExpiry e t k code = true
    · exact hx
    · have hc : ¬ (k ≠ .none ∧ (false = true ∨ localExpiry e t k code = true) ∧ Cause.none = .none) := by
        intro hc
        cases hc.2.1 with
        | inl hf => exact Bool.noConfusion hf
        | inr ht => exact hx ht
      rw [iteF hc] at h
      exact Cause.noConfusion h
  · intro h
    have hk : k ≠ .none := by
      intro hk
      have ht := ((localExpiry_iff e t k code).mp h).2.1
      rw [hk] at ht
      exact ErrKind.noConfusion ht
    exact iteT ⟨hk, Or.inr h, rfl⟩

theorem prompt_prior_stable (prior : Cause) (e : Entry) (t : Target) (k : ErrKind) (code : Int)
    (sampled : Bool) (h : prior ≠ .none) : promptCause prior e t k code sampled = prior := by
  unfold promptCause
  exact iteF (fun hc => h hc.2.2)

theorem prompt_success_preserved (prior : Cause) (e : Entry) (t : Target) (code : Int)
    (sampled : Bool) : promptCause prior e t .none code sampled = prior := by
  unfold promptCause
  exact iteF (fun hc => hc.1 rfl)

/-- With no sampled expiry a new deadline appears exactly when the cause was
empty and the owned pair failed the prompt. -/
theorem new_deadline_exact (prior : Cause) (e : Entry) (t : Target) (k : ErrKind) (code : Int) :
    (prior ≠ .deadline ∧ promptCause prior e t k code false = .deadline) ↔
      (prior = .none ∧ ownsClientClock e t = true ∧ k = .transport ∧ code = -1001) := by
  constructor
  · intro h
    by_cases hp : prior = .none
    · rw [hp] at h
      exact ⟨hp, (localExpiry_iff e t k code).mp ((new_deadline_iff e t k code).mp h.2)⟩
    · rw [prompt_prior_stable prior e t k code false hp] at h
      exact absurd h.2 h.1
  · intro h
    rw [h.1]
    exact ⟨fun hc => Cause.noConfusion hc,
      (new_deadline_iff e t k code).mpr ((localExpiry_iff e t k code).mpr h.2)⟩

/-- The shell machine reaches the same cause on a Prompting return. -/
theorem prompting_return_cause (m : M) (hp : m.phase = .prompting) (e : Entry) (t : Target)
    (k : ErrKind) (code : Int) (sampled : Bool) :
    (step m (.promptDone (decide (k = .none)) (sampled || localExpiry e t k code))).cause
      = promptCause m.cause e t k code sampled := by
  unfold promptCause
  by_cases hc : k ≠ .none ∧ (sampled = true ∨ localExpiry e t k code = true) ∧ m.cause = .none
  · have hs : decide (k = .none) = false ∧ (sampled || localExpiry e t k code) = true ∧ m.cause = .none :=
      ⟨decide_eq_false hc.1, (Bool.or_eq_true _ _).mpr hc.2.1, hc.2.2⟩
    rw [iteT hc]
    simp only [step]
    rw [iteT hp, iteT hs]
  · have hs : ¬ (decide (k = .none) = false ∧ (sampled || localExpiry e t k code) = true ∧ m.cause = .none) := by
      intro h
      exact hc ⟨of_decide_eq_false h.1, (Bool.or_eq_true _ _).mp h.2.1, h.2.2⟩
    rw [iteF hc]
    simp only [step]
    rw [iteT hp, iteF hs]

theorem plain_never_local (t : Target) (k : ErrKind) (code : Int) :
    localExpiry .plain t k code = false := by
  cases t <;> rfl

theorem http_never_local (t : Target) (k : ErrKind) (code : Int) :
    localExpiry .http t k code = false := by
  cases t <;> rfl

theorem claude_codex_never_local (e : Entry) (k : ErrKind) (code : Int) :
    localExpiry e .claudeCode k code = false ∧ localExpiry e .codex k code = false := by
  cases e <;> exact ⟨rfl, rfl⟩

theorem boundary_pi_local : localExpiry .protocol .piRpc .transport (-1001) = true := by decide
theorem boundary_adjacent_code : localExpiry .protocol .piRpc .transport (-1000) = false := by decide
theorem boundary_peer_kind : localExpiry .protocol .museAcp .protocol (-1001) = false := by decide
theorem boundary_wrong_entry : localExpiry .cursor .antigravity .transport (-1001) = false := by decide

end Adapter
