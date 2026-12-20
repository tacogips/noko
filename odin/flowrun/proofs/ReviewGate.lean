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

end ReviewGate
