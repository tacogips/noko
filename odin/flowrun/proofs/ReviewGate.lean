namespace ReviewGate

inductive Role where
  | verify | review | repair | accept | done
  deriving DecidableEq

inductive Stop where
  | running | exhausted | converged | cancelled | failed | complete
  deriving DecidableEq

structure Identity where
  work : Nat
  attempt : Nat
  revision : Nat
  deriving DecidableEq

structure State where
  key : Identity
  limit : Nat
  used : Nat := 0
  prior : Nat := 0
  pending : Role := .verify
  verified : Option Identity := none
  approved : Option Identity := none
  stop : Stop := .running

def init (work limit : Nat) : State :=
  { key := ⟨work, 1, 0⟩, limit := limit }

def funded (s : State) : Prop :=
  s.stop = .running ∧ s.used < s.limit ∧ s.pending ≠ .done

def charge (s : State) : State := { s with used := s.used + 1 }

def restart (s : State) : State :=
  { s with
    key := { s.key with attempt := s.key.attempt + 1 }
    prior := s.prior + s.used
    used := 0
    pending := if s.pending = .repair then .repair else .verify
    verified := none
    approved := none
    stop := .running }

inductive Verdict where
  | ok | approve | reject | revoked | invalid
  deriving DecidableEq

inductive Event where
  | issue (role : Role) (key : Identity) (verdict : Verdict)
  | idle

-- A serial effect includes issue and settlement. A revoked or invalid reply
-- still consumes the ticket. The pinned work identity is part of every reply.
inductive Step : State → Event → State → Prop where
  | verify (h : funded s) (p : s.pending = .verify) (reply : key = s.key) :
      Step s (.issue .verify key .ok)
        { charge s with pending := .review, verified := some key }
  | approve (h : funded s) (p : s.pending = .review) (reply : key = s.key) :
      Step s (.issue .review key .approve)
        { charge s with pending := .accept, approved := some key }
  | reject (h : funded s) (p : s.pending = .review) (reply : key = s.key) :
      Step s (.issue .review key .reject)
        { charge s with pending := .repair, verified := none, approved := none }
  | repair (h : funded s) (p : s.pending = .repair) (reply : key = s.key) :
      Step s (.issue .repair key .ok)
        { charge s with pending := .verify, key := { s.key with revision := s.key.revision + 1 } }
  | accept (h : funded s) (p : s.pending = .accept) (reply : key = s.key) :
      Step s (.issue .accept key .ok) { charge s with pending := .done, stop := .complete }
  | revoked (h : funded s) :
      Step s (.issue s.pending key .revoked) { charge s with stop := .cancelled }
  | stale (h : funded s) (reply : key ≠ s.key) :
      Step s (.issue s.pending key verdict) { charge s with stop := .failed }
  | invalid (h : funded s) :
      Step s (.issue s.pending key .invalid) { charge s with stop := .failed }
  | exhaust (h : s.stop = .running) (budget : s.limit ≤ s.used) :
      Step s .idle { s with stop := .exhausted }
  | converge (h : funded s) :
      Step s .idle { s with stop := .converged }
  | cancel (h : s.stop = .running) :
      Step s .idle { s with stop := .cancelled }
  | retry (h : s.stop = .exhausted ∨ s.stop = .converged) :
      Step s .idle (restart s)
  | skip : Step s .idle s

def evidence (s : State) : Prop :=
  (s.verified = if s.pending = .review ∨ s.pending = .accept ∨ s.pending = .done
    then some s.key else none) ∧
  (s.approved = if s.pending = .accept ∨ s.pending = .done
    then some s.key else none)

def total (s : State) : Nat := s.prior + s.used

def cost : Event → Nat
  | .issue _ _ _ => 1
  | .idle => 0

inductive Execution (work cap : Nat) : State → Nat → Prop where
  | initial : Execution work cap (init work cap) 0
  | next : Execution work cap s n → Step s event t → Execution work cap t (n + cost event)

theorem evidence_preserved (before : evidence s) (step : Step s event t) :
    evidence t := by
  cases step with
  | verify _ p reply | approve _ p reply | reject _ p reply | repair _ p reply | accept _ p reply =>
    simp_all [evidence, charge]
  | retry =>
    by_cases p : s.pending = .repair <;> simp [evidence, restart, p]
  | _ => exact before

theorem budget_preserved (before : s.used ≤ s.limit) (step : Step s event t) :
    t.used ≤ t.limit := by
  cases step with
  | verify h | approve h | reject h | repair h | accept h | revoked h | stale h | invalid h =>
    exact h.2.1
  | retry => exact Nat.zero_le _
  | _ => exact before

theorem charge_accounted (step : Step s event t) : total t = total s + cost event := by
  cases step <;> simp [total, cost, charge, restart, Nat.add_assoc]

theorem reachable (run : Execution work cap s n) :
    evidence s ∧ s.used ≤ s.limit ∧ total s = n := by
  induction run with
  | initial => simp [init, evidence, total]
  | next _ step ih =>
    exact ⟨evidence_preserved ih.1 step, budget_preserved ih.2.1 step,
      (charge_accounted step).trans (congrArg (· + _) ih.2.2)⟩

theorem issue_origin (step : Step s (.issue role key verdict) t) :
    funded s ∧ s.pending = role := by
  cases step with
  | verify h p | approve h p | reject h p | repair h p | accept h p => exact ⟨h, p⟩
  | revoked h | stale h | invalid h => exact ⟨h, rfl⟩

theorem accept_requires_evidence_and_credit (run : Execution work cap s n)
    (step : Step s (.issue .accept key verdict) t) :
    funded s ∧ s.verified = some s.key ∧ s.approved = some s.key := by
  obtain ⟨fund, phase⟩ := issue_origin step
  exact ⟨fund, by simpa [evidence, phase] using (reachable run).1⟩

theorem exhausted_no_issue (h : s.limit ≤ s.used) :
    ¬ Step s (.issue role key verdict) t :=
  fun step => Nat.not_lt_of_ge h (issue_origin step).1.2.1

theorem stopped_no_issue (h : s.stop ≠ .running) :
    ¬ Step s (.issue role key verdict) t :=
  fun step => h (issue_origin step).1.1

theorem work_pinned (run : Execution work cap s n) : s.key.work = work := by
  induction run with
  | initial => rfl
  | next _ step ih => cases step <;> exact ih

theorem repair_clears (run : Execution work cap s n) (step : Step s (.issue .repair key verdict) t) :
    s.verified = none ∧ s.approved = none := by
  simpa [evidence, (issue_origin step).2] using (reachable run).1

theorem retry_clears (s : State) :
    (restart s).key.attempt > s.key.attempt ∧
    (restart s).verified = none ∧ (restart s).approved = none := by
  simp [restart]

theorem only_accept_commits (fresh : s.stop ≠ .complete) (step : Step s event t)
    (committed : t.stop = .complete) : ∃ key, event = .issue .accept key .ok := by
  cases step <;> simp_all [charge, restart]

theorem stale_input_cannot_commit (step : Step s (.issue role key verdict) t)
    (stale : key ≠ s.key) : t.stop ≠ .complete := by
  intro committed
  cases step <;> simp_all

theorem stale_input_cannot_install (step : Step s (.issue role key verdict) t)
    (stale : key ≠ s.key) : t.verified = s.verified ∧ t.approved = s.approved := by
  cases step <;> simp_all [charge]

theorem last_ticket_attainable :
    ∃ s, Execution 0 3 s 3 ∧ s.stop = .complete ∧ s.used = s.limit := by
  let a := init 0 3
  let b : State := { charge a with pending := .review, verified := some a.key }
  let c : State := { charge b with pending := .accept, approved := some b.key }
  let d : State := { charge c with pending := .done, stop := .complete }
  have ab : Step a (.issue .verify a.key .ok) b := .verify (by simp [funded, a, init]) rfl rfl
  have bc : Step b (.issue .review b.key .approve) c := .approve (by simp [funded, a, b, init, charge]) rfl rfl
  have cd : Step c (.issue .accept c.key .ok) d := .accept (by simp [funded, a, b, c, init, charge]) rfl rfl
  exact ⟨d, .next (.next (.next .initial ab) bc) cd, rfl, rfl⟩

-- The scheduler and gate retain separate views of an issued ticket.  Host
-- authority and join checks are premises of successful settlement.
structure Ticket where
  run : Nat
  serial : Nat
  role : Role
  key : Identity
  deriving DecidableEq

inductive Cause where
  | failed | cancelled | timeout | internal | outOfMemory | exhausted | convergence
  deriving DecidableEq

structure Gate where
  core : State
  run : Nat
  ticket : Option Ticket := none
  schedulerLive : Bool := false
  cause : Option Cause := none
  eligible : Bool := false
  accepted : Bool := false

instance (s : State) : Decidable (funded s) := by
  unfold funded
  infer_instance

def issueTicket (g : Gate) : Gate :=
  if funded g.core ∧ g.cause = none ∧ g.ticket = none ∧ g.schedulerLive = false ∧ g.accepted = false then
    { g with
      core := charge g.core
      ticket := some ⟨g.run, g.core.used + 1, g.core.pending, g.core.key⟩
      schedulerLive := true
      eligible := false }
  else g

def revokeTicket (g : Gate) (cause : Cause) : Gate :=
  { g with schedulerLive := false, cause := some cause }

def retireTicket (g : Gate) (t : Ticket) (cause : Cause) (joined : Bool) : Gate :=
  if g.ticket = some t ∧ t.run = g.run ∧
      cause ≠ .exhausted ∧ cause ≠ .convergence ∧
      (g.schedulerLive = true ∨
        (g.cause = some cause ∧ t.serial = g.core.used)) then
    { g with
      ticket := none
      schedulerLive := false
      cause := some cause
      core := { g.core with verified := none, approved := none }
      accepted := false
      eligible := g.schedulerLive && (cause == .failed) && joined }
  else g

def retryAllowed (g : Gate) : Prop :=
  g.ticket = none ∧ g.schedulerLive = false ∧ g.accepted = false ∧
    (g.cause = some .exhausted ∨ g.cause = some .convergence ∨
      (g.cause = some .failed ∧ g.eligible = true))

instance (g : Gate) : Decidable (retryAllowed g) := by
  unfold retryAllowed
  infer_instance

def freshRestart (g : Gate) (newRun : Nat) (admitted authority : Bool) : Gate :=
  if retryAllowed g ∧ g.run < newRun ∧ admitted = true ∧ authority = true then
    { core := restart g.core, run := newRun }
  else g

-- A successful completion is permitted only for the exact live ticket and
-- after the host has joined the worker and checked current authority.
def settleAccept (g : Gate) (t : Ticket) (joined authority : Bool) (verdict : Verdict) : Gate :=
  if g.ticket = some t ∧ g.schedulerLive = true ∧ t.run = g.run ∧
      t.key = g.core.key ∧ t.role = .accept ∧ g.core.pending = .accept ∧
      g.core.verified = some g.core.key ∧ g.core.approved = some g.core.key ∧
      joined = true ∧ authority = true ∧ verdict = .ok ∧
      t.serial = g.core.used ∧ 0 < g.core.used ∧ g.core.used ≤ g.core.limit then
    { g with
      ticket := none
      schedulerLive := false
      accepted := true
      core := { g.core with pending := .done, stop := .complete } }
  else g

-- A worker reply may change the phase only while its charged ticket is live.
def settleWork (g : Gate) (t : Ticket) (joined authority : Bool) (verdict : Verdict) : Gate :=
  if g.ticket = some t ∧ g.schedulerLive = true ∧ g.cause = none ∧
      t.run = g.run ∧ t.key = g.core.key ∧ t.role = g.core.pending ∧
      joined = true ∧ authority = true ∧ t.serial = g.core.used ∧
      0 < g.core.used ∧ g.core.used ≤ g.core.limit then
    match t.role, verdict with
    | .verify, .ok =>
      { g with
        ticket := none
        schedulerLive := false
        core := { g.core with pending := .review, verified := some t.key, approved := none } }
    | .review, .approve =>
      if g.core.verified = some t.key then
        { g with
          ticket := none
          schedulerLive := false
          core := { g.core with pending := .accept, approved := some t.key } }
      else g
    | .review, .reject =>
      { g with
        ticket := none
        schedulerLive := false
        core := { g.core with pending := .repair, verified := none, approved := none } }
    | .repair, .ok =>
      { g with
        ticket := none
        schedulerLive := false
        core := { g.core with
          pending := .verify
          key := { g.core.key with revision := g.core.key.revision + 1 }
          verified := none
          approved := none } }
    | _, _ => g
  else g

-- Each edge retains the inputs supplied to the corresponding split operation.
inductive SplitEvent where
  | issue
  | revoke (cause : Cause)
  | retire (ticket : Ticket) (cause : Cause) (joined : Bool)
  | restart (run : Nat) (admitted authority : Bool)
  | work (ticket : Ticket) (joined authority : Bool) (verdict : Verdict)
  | accept (ticket : Ticket) (joined authority : Bool) (verdict : Verdict)

def splitApply (g : Gate) : SplitEvent → Gate
  | .issue => issueTicket g
  | .revoke cause => revokeTicket g cause
  | .retire ticket cause joined => retireTicket g ticket cause joined
  | .restart run admitted authority => freshRestart g run admitted authority
  | .work ticket joined authority verdict => settleWork g ticket joined authority verdict
  | .accept ticket joined authority verdict => settleAccept g ticket joined authority verdict

inductive SplitExecution (work cap run : Nat) : List SplitEvent → Gate → Prop where
  | initial : SplitExecution work cap run [] { core := init work cap, run := run }
  | next : SplitExecution work cap run history g →
      SplitExecution work cap run (event :: history) (splitApply g event)

-- These witnesses retain the actual reachable pre-state of each settlement.
-- Histories are newest first, so extending a witness preserves temporal order.
def WorkSettlement (g : Gate) (t : Ticket) (run : Nat) (key : Identity)
    (role : Role) : Prop :=
  g.ticket = some t ∧ g.schedulerLive = true ∧ g.cause = none ∧
  t.run = g.run ∧ t.run = run ∧ t.key = g.core.key ∧ t.key = key ∧
  t.role = role ∧ t.role = g.core.pending ∧ t.serial = g.core.used ∧
  0 < g.core.used ∧ g.core.used ≤ g.core.limit

def AcceptSettlement (g : Gate) (t : Ticket) (run : Nat) (key : Identity) : Prop :=
  g.ticket = some t ∧ g.schedulerLive = true ∧ t.run = g.run ∧
  t.run = run ∧ t.key = g.core.key ∧ t.key = key ∧ t.role = .accept ∧
  g.core.pending = .accept ∧ g.core.verified = some g.core.key ∧
  g.core.approved = some g.core.key ∧ t.serial = g.core.used ∧
  0 < g.core.used ∧ g.core.used ≤ g.core.limit

inductive VerifyHistory (work cap initialRun run : Nat) (key : Identity) : List SplitEvent → Prop where
  | settled : SplitExecution work cap initialRun history g →
      WorkSettlement g t run key .verify →
      VerifyHistory work cap initialRun run key (.work t true true .ok :: history)
  | prepend : VerifyHistory work cap initialRun run key history →
      VerifyHistory work cap initialRun run key (event :: history)

inductive ReviewHistory (work cap initialRun run : Nat) (key : Identity) : List SplitEvent → Prop where
  | settled : SplitExecution work cap initialRun history g →
      VerifyHistory work cap initialRun run key history →
      WorkSettlement g t run key .review → g.core.verified = some t.key →
      ReviewHistory work cap initialRun run key (.work t true true .approve :: history)
  | prepend : ReviewHistory work cap initialRun run key history →
      ReviewHistory work cap initialRun run key (event :: history)

inductive AcceptHistory (work cap initialRun run : Nat) (key : Identity) : List SplitEvent → Prop where
  | settled : SplitExecution work cap initialRun history g →
      ReviewHistory work cap initialRun run key history →
      AcceptSettlement g t run key →
      AcceptHistory work cap initialRun run key (.accept t true true .ok :: history)
  | prepend : AcceptHistory work cap initialRun run key history →
      AcceptHistory work cap initialRun run key (event :: history)

-- Extending a newest-first history preserves each settlement witness.
theorem verify_history_extend
    (h : VerifyHistory work cap initialRun run key history) :
    VerifyHistory work cap initialRun run key (event :: history) :=
  .prepend h

theorem review_history_extend
    (h : ReviewHistory work cap initialRun run key history) :
    ReviewHistory work cap initialRun run key (event :: history) :=
  .prepend h

theorem accept_history_extend
    (h : AcceptHistory work cap initialRun run key history) :
    AcceptHistory work cap initialRun run key (event :: history) :=
  .prepend h

theorem split_issue_installs_charged_ticket (g : Gate)
    (h : funded g.core ∧ g.cause = none ∧ g.ticket = none ∧
      g.schedulerLive = false ∧ g.accepted = false) :
    (issueTicket g).ticket = some ⟨g.run, g.core.used + 1, g.core.pending, g.core.key⟩ ∧
    (issueTicket g).core.used = g.core.used + 1 ∧
    (issueTicket g).schedulerLive = true := by
  simp [issueTicket, charge, h]

theorem denied_work_inert (g : Gate) (t : Ticket) (j : Bool) (v : Verdict) :
    settleWork g t j false v = g := by
  simp [settleWork]

theorem unjoined_work_inert (g : Gate) (t : Ticket) (a : Bool) (v : Verdict) :
    settleWork g t false a v = g := by
  simp [settleWork]

theorem stale_work_inert (g : Gate) (t : Ticket) (j a : Bool) (v : Verdict)
    (stale : t.key ≠ g.core.key) : settleWork g t j a v = g := by
  simp [settleWork, stale]

theorem issue_charges_once (g : Gate)
    (h : funded g.core ∧ g.cause = none ∧ g.ticket = none ∧ g.schedulerLive = false ∧ g.accepted = false) :
    (issueTicket g).core.used = g.core.used + 1 := by
  simp [issueTicket, h, charge]

theorem terminal_cause_cannot_issue (g : Gate) (h : g.cause ≠ none) :
    issueTicket g = g := by
  simp [issueTicket, h]

theorem retired_cannot_issue (g : Gate) (t : Ticket) (c : Cause) (j : Bool)
    (live : g.ticket = some t) (retired : (retireTicket g t c j).ticket = none) :
    issueTicket (retireTicket g t c j) = retireTicket g t c j := by
  apply terminal_cause_cannot_issue
  simp only [retireTicket] at retired ⊢
  split at * <;> simp_all

theorem retire_preserves_charge_revision (g : Gate) (t : Ticket) (c : Cause) (j : Bool) :
    (retireTicket g t c j).core.used = g.core.used ∧
    (retireTicket g t c j).core.key.revision = g.core.key.revision := by
  simp [retireTicket]; split <;> simp

theorem invalid_retirement_inert (g : Gate) (t : Ticket) (c : Cause) (j : Bool)
    (wrong : g.ticket ≠ some t) : retireTicket g t c j = g := by
  simp [retireTicket, wrong]

theorem retired_clears_evidence (g : Gate) (t : Ticket) (c : Cause) (j : Bool)
    (live : g.ticket = some t) (retired : (retireTicket g t c j).ticket = none) :
    (retireTicket g t c j).core.verified = none ∧
    (retireTicket g t c j).core.approved = none := by
  simp only [retireTicket] at retired ⊢
  split at * <;> simp_all

theorem revoked_never_eligible (g : Gate) (t : Ticket) (c : Cause) (j : Bool)
    (revoked : g.schedulerLive = false) (live : g.ticket = some t)
    (retired : (retireTicket g t c j).ticket = none) :
    (retireTicket g t c j).eligible = false := by
  simp only [retireTicket] at retired ⊢
  split at * <;> simp_all

theorem restart_fresh_evidence (g : Gate) (run : Nat)
    (admitted authority : Bool)
    (h : retryAllowed g ∧ g.run < run ∧ admitted = true ∧ authority = true) :
    (freshRestart g run admitted authority).core.verified = none ∧
    (freshRestart g run admitted authority).core.approved = none ∧
    (g.core.pending = .repair → (freshRestart g run admitted authority).core.pending = .repair) := by
  simp [freshRestart, restart, h]

theorem bad_evidence_cannot_accept (g : Gate) (t : Ticket) (j a : Bool) (v : Verdict)
    (before : g.accepted = false)
    (bad : g.core.verified ≠ some g.core.key ∨ g.core.approved ≠ some g.core.key ∨
      j = false ∨ a = false ∨ g.schedulerLive = false ∨ t.key ≠ g.core.key) :
    (settleAccept g t j a v).accepted = false := by
  simp only [settleAccept]
  split <;> simp_all


theorem settlement_requires_funded_current_success (g : Gate) (t : Ticket)
    (j a : Bool) (v : Verdict) (before : g.accepted = false)
    (accepted : (settleAccept g t j a v).accepted = true) :
    g.ticket = some t ∧ g.schedulerLive = true ∧ t.run = g.run ∧
    t.key = g.core.key ∧ t.role = .accept ∧ g.core.pending = .accept ∧
    g.core.verified = some g.core.key ∧ g.core.approved = some g.core.key ∧
    j = true ∧ a = true ∧ v = .ok ∧ t.serial = g.core.used ∧
    0 < g.core.used ∧ g.core.used ≤ g.core.limit := by
  simp only [settleAccept] at accepted
  split at accepted <;> simp_all

theorem revoked_live_cannot_settle (g : Gate) (t : Ticket) (j a : Bool) (v : Verdict)
    (revoked : g.schedulerLive = false) : settleAccept g t j a v = g := by
  simp [settleAccept, revoked]

theorem live_ticket_cannot_retry (g : Gate) (t : Ticket)
    (live : g.ticket = some t) : ¬ retryAllowed g := by
  simp [retryAllowed, live]

theorem live_ticket_cannot_restart (g : Gate) (t : Ticket) (run : Nat)
    (admitted authority : Bool)
    (live : g.ticket = some t) : freshRestart g run admitted authority = g := by
  simp [freshRestart, live_ticket_cannot_retry g t live]


theorem denied_restart_inert (g : Gate) (run : Nat) (authority : Bool) :
    freshRestart g run false authority = g := by
  simp [freshRestart]

theorem unauthorized_restart_inert (g : Gate) (run : Nat) (admitted : Bool) :
    freshRestart g run admitted false = g := by
  simp [freshRestart]

theorem unfunded_issue_inert (g : Gate) (h : ¬ funded g.core) :
    issueTicket g = g := by
  simp [issueTicket, h]

theorem live_issue_inert (g : Gate) (t : Ticket) (h : g.ticket = some t) :
    issueTicket g = g := by
  simp [issueTicket, h]

theorem non_success_cannot_accept (g : Gate) (t : Ticket) (j a : Bool) (v : Verdict)
    (h : v ≠ .ok) : settleAccept g t j a v = g := by
  simp [settleAccept, h]

-- The successful work guard supplies the witness fields for the current run
-- and key; the role equation is retained separately for the settlement kind.
theorem work_settlement_of_guard (g : Gate) (t : Ticket) (role : Role)
    (h : g.ticket = some t ∧ g.schedulerLive = true ∧ g.cause = none ∧
      t.run = g.run ∧ t.key = g.core.key ∧ t.role = g.core.pending ∧
      t.serial = g.core.used ∧ 0 < g.core.used ∧ g.core.used ≤ g.core.limit)
    (hr : t.role = role) : WorkSettlement g t g.run g.core.key role := by
  exact ⟨h.1, h.2.1, h.2.2.1, h.2.2.2.1, h.2.2.2.1,
    h.2.2.2.2.1, h.2.2.2.2.1, hr, h.2.2.2.2.2.1,
    h.2.2.2.2.2.2.1, h.2.2.2.2.2.2.2.1, h.2.2.2.2.2.2.2.2⟩


-- The accept guard records the settlement against the gate's current identity.
theorem accept_settlement_of_guard (g : Gate) (t : Ticket)
    (h : g.ticket = some t ∧ g.schedulerLive = true ∧ t.run = g.run ∧
      t.key = g.core.key ∧ t.role = .accept ∧ g.core.pending = .accept ∧
      g.core.verified = some g.core.key ∧ g.core.approved = some g.core.key ∧
      t.serial = g.core.used ∧ 0 < g.core.used ∧ g.core.used ≤ g.core.limit) :
    AcceptSettlement g t g.run g.core.key := by
  exact ⟨h.1, h.2.1, h.2.2.1, h.2.2.1, h.2.2.2.1, h.2.2.2.1,
    h.2.2.2.2.1, h.2.2.2.2.2.1, h.2.2.2.2.2.2.1,
    h.2.2.2.2.2.2.2.1, h.2.2.2.2.2.2.2.2.1,
    h.2.2.2.2.2.2.2.2.2.1, h.2.2.2.2.2.2.2.2.2.2⟩

-- Provenance follows the current run and key, and is retained only while
-- the corresponding evidence is present in the gate.
def SplitProvenance (work cap initialRun : Nat) (history : List SplitEvent) (g : Gate) : Prop :=
  (g.core.verified = some g.core.key → VerifyHistory work cap initialRun g.run g.core.key history) ∧
  (g.core.approved = some g.core.key → ReviewHistory work cap initialRun g.run g.core.key history) ∧
  (g.accepted = true → AcceptHistory work cap initialRun g.run g.core.key history)

theorem split_provenance_initial (work cap run : Nat) :
    SplitProvenance work cap run [] { core := init work cap, run := run } := by
  simp [SplitProvenance, init]

-- A transition that preserves the provenance-bearing fields only extends history.
theorem split_provenance_stutter
    (before : SplitProvenance work cap initialRun history g)
    (run_eq : next.run = g.run) (key_eq : next.core.key = g.core.key)
    (verified_eq : next.core.verified = g.core.verified)
    (approved_eq : next.core.approved = g.core.approved)
    (accepted_eq : next.accepted = g.accepted) :
    SplitProvenance work cap initialRun (event :: history) next := by
  rcases before with ⟨hv, hr, ha⟩
  constructor
  · intro h
    apply VerifyHistory.prepend
    rw [run_eq, key_eq]
    apply hv
    simpa [verified_eq, key_eq] using h
  constructor
  · intro h
    apply ReviewHistory.prepend
    rw [run_eq, key_eq]
    apply hr
    simpa [approved_eq, key_eq] using h
  · intro h
    apply AcceptHistory.prepend
    rw [run_eq, key_eq]
    apply ha
    simpa [accepted_eq] using h


theorem split_provenance_issue
    (before : SplitProvenance work cap initialRun history g) :
    SplitProvenance work cap initialRun (.issue :: history) (issueTicket g) := by
  unfold issueTicket
  split
  · apply split_provenance_stutter before <;> rfl
  · exact split_provenance_stutter before rfl rfl rfl rfl rfl

theorem split_provenance_revoke
    (before : SplitProvenance work cap initialRun history g) :
    SplitProvenance work cap initialRun (.revoke cause :: history) (revokeTicket g cause) := by
  exact split_provenance_stutter before rfl rfl rfl rfl rfl

theorem split_provenance_retire
    (before : SplitProvenance work cap initialRun history g) :
    SplitProvenance work cap initialRun (.retire t cause joined :: history)
      (retireTicket g t cause joined) := by
  unfold retireTicket
  split
  · simp [SplitProvenance]
  · exact split_provenance_stutter before rfl rfl rfl rfl rfl

theorem split_provenance_restart
    (before : SplitProvenance work cap initialRun history g) :
    SplitProvenance work cap initialRun (.restart run admitted authority :: history)
      (freshRestart g run admitted authority) := by
  unfold freshRestart
  split
  · simp [SplitProvenance, restart]
  · exact split_provenance_stutter before rfl rfl rfl rfl rfl

theorem split_provenance_accept
    (execution : SplitExecution work cap initialRun history g)
    (before : SplitProvenance work cap initialRun history g) :
    SplitProvenance work cap initialRun (.accept t joined authority verdict :: history)
      (settleAccept g t joined authority verdict) := by
  unfold settleAccept
  split
  next guard =>
    rcases guard with ⟨ticket, live, trun, tkey, role, pending, verified, approved,
      join, auth, result, serial, positive, budget⟩
    subst joined
    subst authority
    subst verdict
    have settlement : AcceptSettlement g t g.run g.core.key :=
      accept_settlement_of_guard g t
        ⟨ticket, live, trun, tkey, role, pending, verified, approved, serial, positive, budget⟩
    rcases before with ⟨hv, hr, ha⟩
    constructor
    · intro _
      exact .prepend (hv verified)
    constructor
    · intro _
      exact .prepend (hr approved)
    · intro _
      exact .settled execution (hr approved) settlement
  next _ =>
    exact split_provenance_stutter before rfl rfl rfl rfl rfl

-- A successful verification settlement introduces its actual history witness.
theorem split_verify_history_of_guard
    (execution : SplitExecution work cap initialRun history g)
    (guard : g.ticket = some t ∧ g.schedulerLive = true ∧ g.cause = none ∧
      t.run = g.run ∧ t.key = g.core.key ∧ t.role = g.core.pending ∧
      t.serial = g.core.used ∧ 0 < g.core.used ∧ g.core.used ≤ g.core.limit)
    (role : t.role = .verify) :
    VerifyHistory work cap initialRun g.run g.core.key
      (.work t true true .ok :: history) := by
  exact .settled execution (work_settlement_of_guard g t .verify guard role)

-- An approving settlement extends the verification witness with the actual
-- reachable pre-state and the guard checked by settleWork.
theorem split_review_history_of_guard
    (execution : SplitExecution work cap initialRun history g)
    (verifiedHistory : VerifyHistory work cap initialRun g.run g.core.key history)
    (guard : g.ticket = some t ∧ g.schedulerLive = true ∧ g.cause = none ∧
      t.run = g.run ∧ t.key = g.core.key ∧ t.role = g.core.pending ∧
      t.serial = g.core.used ∧ 0 < g.core.used ∧ g.core.used ≤ g.core.limit)
    (role : t.role = .review) (verified : g.core.verified = some t.key) :
    ReviewHistory work cap initialRun g.run g.core.key
      (.work t true true .approve :: history) := by
  exact .settled execution verifiedHistory
    (work_settlement_of_guard g t .review guard role) verified

-- A matching verified key supplies the earlier verification witness needed
-- when an approving review is settled.
theorem split_review_history_from_provenance
    (execution : SplitExecution work cap initialRun history g)
    (before : SplitProvenance work cap initialRun history g)
    (guard : g.ticket = some t ∧ g.schedulerLive = true ∧ g.cause = none ∧
      t.run = g.run ∧ t.key = g.core.key ∧ t.role = g.core.pending ∧
      t.serial = g.core.used ∧ 0 < g.core.used ∧ g.core.used ≤ g.core.limit)
    (role : t.role = .review) (verified : g.core.verified = some t.key) :
    ReviewHistory work cap initialRun g.run g.core.key
      (.work t true true .approve :: history) := by
  have current : g.core.verified = some g.core.key := by
    simpa [guard.2.2.2.2.1] using verified
  exact split_review_history_of_guard execution (before.1 current) guard role verified

-- The remaining work-settlement case can be supplied separately from the
-- structural induction over executions.
theorem split_provenance_induction
    (workStep : ∀ {history g t joined authority verdict},
      SplitExecution work cap initialRun history g →
      SplitProvenance work cap initialRun history g →
      SplitProvenance work cap initialRun (.work t joined authority verdict :: history)
        (settleWork g t joined authority verdict))
    (execution : SplitExecution work cap initialRun history g) :
    SplitProvenance work cap initialRun history g := by
  induction execution with
  | initial => exact split_provenance_initial _ _ _
  | next execution ih =>
    rename_i event
    cases event with
    | issue => exact split_provenance_issue ih
    | revoke cause => exact split_provenance_revoke ih
    | retire ticket cause joined => exact split_provenance_retire ih
    | restart run admitted authority => exact split_provenance_restart ih
    | work ticket joined authority verdict => exact workStep execution ih
    | accept ticket joined authority verdict => exact split_provenance_accept execution ih


theorem split_accepted_not_live
    (execution : SplitExecution work cap initialRun history g) :
    g.accepted = true → g.schedulerLive = false := by
  induction execution with
  | initial => simp
  | next execution ih =>
    rename_i event
    cases event with
    | issue =>
      simp only [splitApply, issueTicket]
      split <;> simp_all
    | revoke cause => simp [splitApply, revokeTicket]
    | retire ticket cause joined =>
      simp only [splitApply, retireTicket]
      split <;> simp_all
    | restart run admitted authority =>
      simp only [splitApply, freshRestart]
      split <;> simp_all
    | work ticket joined authority verdict =>
      simp only [splitApply, settleWork]
      split
      · cases ticket.role <;> cases verdict <;> simp_all
        all_goals split <;> simp_all
      · exact ih
    | accept ticket joined authority verdict =>
      simp only [splitApply, settleAccept]
      split <;> simp_all


theorem split_provenance_work
    (execution : SplitExecution work cap initialRun history g)
    (before : SplitProvenance work cap initialRun history g) :
    SplitProvenance work cap initialRun (.work t joined authority verdict :: history)
      (settleWork g t joined authority verdict) := by
  unfold settleWork
  split
  next guard =>
    have accepted : g.accepted = false := by
      cases h : g.accepted with
      | false => rfl
      | true =>
        have live := split_accepted_not_live execution h
        rw [guard.2.1] at live
        contradiction
    rcases guard with ⟨ticket, live, cause, run, key, pending, join, auth, serial, positive, budget⟩
    subst joined
    subst authority
    have guard : g.ticket = some t ∧ g.schedulerLive = true ∧ g.cause = none ∧
        t.run = g.run ∧ t.key = g.core.key ∧ t.role = g.core.pending ∧
        t.serial = g.core.used ∧ 0 < g.core.used ∧ g.core.used ≤ g.core.limit :=
      ⟨ticket, live, cause, run, key, pending, serial, positive, budget⟩
    cases role : t.role <;> cases verdict <;> simp only
    all_goals try { exact split_provenance_stutter before rfl rfl rfl rfl rfl }
    · simpa [SplitProvenance, key, accepted] using
        (split_verify_history_of_guard execution guard role)
    · split
      next verified =>
        simp only [SplitProvenance, accepted, Bool.false_eq_true, false_implies,
          and_true]
        constructor
        · intro h
          exact VerifyHistory.prepend (before.1 h)
        · intro _
          exact split_review_history_from_provenance execution before guard role verified
      next _ => exact split_provenance_stutter before rfl rfl rfl rfl rfl
    · simp [SplitProvenance, accepted]
    · simp [SplitProvenance, accepted]
  next _ => exact split_provenance_stutter before rfl rfl rfl rfl rfl

theorem split_acceptance_provenance
    (execution : SplitExecution work cap initialRun history g)
    (accepted : g.accepted = true) :
    AcceptHistory work cap initialRun g.run g.core.key history := by
  exact (split_provenance_induction (fun execution before =>
    split_provenance_work execution before) execution).2.2 accepted

end ReviewGate
