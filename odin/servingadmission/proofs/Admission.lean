-- Decision obligations of generation serving admission
-- (docs/migration/noko-service-generation.md, "Acceptance after approval" item 2).
--
-- Scope: the pure decision relation of odin/servingadmission. The state keeps the
-- generation, the retired flag, the lease flag, the queued and running counts,
-- the slot ticket and the read grant. Flags are 0 or 1 so that every step is
-- plain linear arithmetic. The relation `Step` has one constructor per decision
-- of the Odin package, each with exactly the guard of the production procedure.
-- Lease expiry is its own step, because production runs it first inside every
-- control, queue and start decision.
--
-- Proved by induction from the cold state: queued plus running is at most one,
-- a read grant needs a running slot, a retired generation has nothing queued,
-- a lease never outlives retirement and the ticket is nonzero exactly while a
-- slot is held. Retirement is absorbing and grants nothing new. The start,
-- read and queue decisions hold exactly when their guards hold. A control has an
-- ACK exactly for a current live generation, and an ACK step keeps the counts it
-- reports. The lease deadline, the saturating add and the seconds clamp are
-- bounded and exact at their edges.
--
-- This proves decision properties only. The links to production are the native
-- tests in odin/servingadmission, the replay of Quint traces through the public
-- procedures and the process tests. No `sorry`, no admits, no added axioms.

namespace ServingAdmission

structure S where
  gen : Nat
  retired : Nat
  lease : Nat
  queued : Nat
  running : Nat
  ticket : Nat
  read : Nat

/-- A cold state: open, no lease, no slot. -/
def cold (g : Nat) : S := ⟨g, 0, 0, 0, 0, 0, 0⟩

/-- The invariant of every reachable state. -/
def Inv (s : S) : Prop :=
  s.queued + s.running ≤ 1 ∧
  s.read ≤ 1 ∧
  (s.read = 1 → s.running = 1) ∧
  (s.retired = 1 → s.queued = 0) ∧
  (s.lease = 1 → s.retired = 0) ∧
  (s.queued + s.running = 1 → s.ticket ≠ 0) ∧
  (s.queued + s.running = 0 → s.ticket = 0)

/-- One decision per constructor, with the guard of the Odin procedure. -/
inductive Step : S → S → Prop
  | refuse (s : S) : Step s s
  | close (s : S) (g : Nat) (h1 : s.retired = 0) (h2 : g = s.gen) :
      Step s { s with lease := 1 }
  | confirm (s : S) (g : Nat) (h1 : s.retired = 0) (h2 : g = s.gen) : Step s s
  | openLease (s : S) (g : Nat) (h1 : s.retired = 0) (h2 : g = s.gen) :
      Step s { s with lease := 0 }
  | expire (s : S) (h1 : s.retired = 0) (h2 : s.lease = 1) :
      Step s { s with lease := 0 }
  | retireIdle (s : S) (g : Nat) (h1 : s.retired = 0) (h2 : g = s.gen) (h3 : s.running = 0) :
      Step s { s with retired := 1, lease := 0, queued := 0, ticket := 0 }
  | retireBusy (s : S) (g : Nat) (h1 : s.retired = 0) (h2 : g = s.gen) (h3 : s.running = 1) :
      Step s { s with retired := 1, lease := 0, queued := 0 }
  | queue (s : S) (g k : Nat) (h1 : s.retired = 0) (h2 : g = s.gen) (h3 : k ≠ 0)
      (h4 : s.queued = 0) (h5 : s.running = 0) :
      Step s { s with queued := 1, ticket := k, read := 0 }
  | start (s : S) (g k : Nat) (h1 : s.retired = 0) (h2 : g = s.gen) (h3 : s.queued = 1)
      (h4 : s.ticket = k) (h5 : s.lease = 0) :
      Step s { s with queued := 0, running := 1, read := 0 }
  | read (s : S) (g k : Nat) (h1 : s.retired = 0) (h2 : g = s.gen) (h3 : s.running = 1)
      (h4 : s.ticket = k) (h5 : s.read = 0) :
      Step s { s with read := 1 }
  | finish (s : S) (g k : Nat) (h2 : g = s.gen) (h3 : s.queued + s.running = 1)
      (h4 : s.ticket = k) :
      Step s { s with queued := 0, running := 0, ticket := 0, read := 0 }

/-- Reachable from a cold state by decisions. -/
inductive Reach : S → Prop
  | cold (g : Nat) : Reach (cold g)
  | step {s t : S} : Reach s → Step s t → Reach t

theorem inv_cold (g : Nat) : Inv (cold g) := by
  first
    | (unfold Inv cold; (try dsimp only); omega)
    | simp [Inv, cold]

theorem inv_step {s t : S} (h : Inv s) (st : Step s t) : Inv t := by
  unfold Inv at h ⊢
  cases st <;> (try dsimp only at h ⊢) <;> (first | omega | (simp_all <;> omega))

/-- Count conservation, grants and lease facts hold in every reachable state. -/
theorem reach_inv {s : S} (h : Reach s) : Inv s := by
  induction h with
  | cold g => exact inv_cold g
  | step _ st ih => exact inv_step ih st

/-- Queued plus running never exceeds one. -/
theorem reach_counts {s : S} (h : Reach s) : s.queued + s.running ≤ 1 :=
  (reach_inv h).1

/-- A read grant needs a running slot. -/
theorem reach_read_needs_running {s : S} (h : Reach s) : s.read = 1 → s.running = 1 :=
  (reach_inv h).2.2.1

/-- Retirement is absorbing. -/
theorem retired_absorbing {s t : S} (st : Step s t) (h : s.retired = 1) : t.retired = 1 := by
  cases st <;> (try dsimp only at h ⊢) <;> (first | omega | (simp_all <;> omega))

/-- A retired generation queues nothing and grants no new slot or read. -/
theorem retired_closure {s t : S} (hi : Inv s) (st : Step s t) (h : s.retired = 1) :
    t.queued = 0 ∧ (t.running = 1 → s.running = 1) ∧ (t.read = 1 → s.read = 1) := by
  unfold Inv at hi
  cases st <;> (try dsimp only at h hi ⊢) <;> (first | omega | (simp_all <;> omega))

/-- A lease never survives retirement. -/
theorem retire_clears_lease {s t : S} (st : Step s t) (h : s.retired = 0) (h2 : t.retired = 1) :
    t.lease = 0 := by
  cases st <;> (try dsimp only at h h2 ⊢) <;> (first | omega | (simp_all <;> omega))

/-- The decisions as Booleans, each equal to its guard. -/
def queueOk (s : S) (g k : Nat) : Bool :=
  decide (s.retired = 0 ∧ g = s.gen ∧ k ≠ 0 ∧ s.queued = 0 ∧ s.running = 0)

def startOk (s : S) (g k : Nat) : Bool :=
  decide (s.retired = 0 ∧ g = s.gen ∧ s.queued = 1 ∧ s.ticket = k ∧ s.lease = 0)

def readOk (s : S) (g k : Nat) : Bool :=
  decide (s.retired = 0 ∧ g = s.gen ∧ s.running = 1 ∧ s.ticket = k ∧ s.read = 0)

theorem queueOk_iff (s : S) (g k : Nat) :
    queueOk s g k = true ↔ (s.retired = 0 ∧ g = s.gen ∧ k ≠ 0 ∧ s.queued = 0 ∧ s.running = 0) :=
  Iff.intro (fun h => of_decide_eq_true h) (fun h => decide_eq_true h)

theorem startOk_iff (s : S) (g k : Nat) :
    startOk s g k = true ↔ (s.retired = 0 ∧ g = s.gen ∧ s.queued = 1 ∧ s.ticket = k ∧ s.lease = 0) :=
  Iff.intro (fun h => of_decide_eq_true h) (fun h => decide_eq_true h)

theorem readOk_iff (s : S) (g k : Nat) :
    readOk s g k = true ↔ (s.retired = 0 ∧ g = s.gen ∧ s.running = 1 ∧ s.ticket = k ∧ s.read = 0) :=
  Iff.intro (fun h => of_decide_eq_true h) (fun h => decide_eq_true h)

/-- An accepted start is exactly a `start` step. -/
theorem start_step {s : S} {g k : Nat} (h : startOk s g k = true) :
    Step s { s with queued := 0, running := 1, read := 0 } := by
  obtain ⟨h1, h2, h3, h4, h5⟩ := (startOk_iff s g k).1 h
  exact Step.start s g k h1 h2 h3 h4 h5

/-- An accepted read is exactly a `read` step, and it never repeats. -/
theorem read_step {s : S} {g k : Nat} (h : readOk s g k = true) :
    Step s { s with read := 1 } := by
  obtain ⟨h1, h2, h3, h4, h5⟩ := (readOk_iff s g k).1 h
  exact Step.read s g k h1 h2 h3 h4 h5

theorem read_once (s : S) (g k : Nat) (h : s.read = 1) : readOk s g k = false :=
  decide_eq_false (fun hh => by omega)

/-- A retired generation never starts, reads or queues. -/
theorem retired_refuses (s : S) (g k : Nat) (h : s.retired = 1) :
    startOk s g k = false ∧ readOk s g k = false ∧ queueOk s g k = false :=
  ⟨decide_eq_false (fun hh => by omega), decide_eq_false (fun hh => by omega),
   decide_eq_false (fun hh => by omega)⟩

/-- A live close lease refuses the start. -/
theorem lease_refuses_start (s : S) (g k : Nat) (h : s.lease = 1) : startOk s g k = false :=
  decide_eq_false (fun hh => by omega)

/-- The outcome of a control: 0 ACK, 1 stale, 2 ignored. -/
def outcome (retired g gen : Nat) : Nat :=
  if retired = 1 then 2 else if g = gen then 0 else 1

theorem outcome_ignored (retired g gen : Nat) (h : retired = 1) : outcome retired g gen = 2 := by
  simp [outcome, h]

theorem outcome_stale (retired g gen : Nat) (h : retired = 0) (hg : g ≠ gen) :
    outcome retired g gen = 1 := by
  simp [outcome, h, hg]

theorem outcome_ack (retired g gen : Nat) (h : retired = 0) (hg : g = gen) :
    outcome retired g gen = 0 := by
  simp [outcome, h, hg]

/-- The counts an ACK reports are the counts after the transition: the lease
steps keep both. -/
theorem lease_steps_keep_counts (s : S) :
    ({ s with lease := 1 } : S).queued = s.queued ∧ ({ s with lease := 1 } : S).running = s.running ∧
    ({ s with lease := 0 } : S).queued = s.queued ∧ ({ s with lease := 0 } : S).running = s.running :=
  ⟨rfl, rfl, rfl, rfl⟩

/-- Deadline equality: a lease is gone exactly at or past its deadline. -/
def expired (now deadline : Nat) : Bool := decide (deadline ≤ now)

theorem expired_iff (now d : Nat) : expired now d = true ↔ d ≤ now :=
  Iff.intro (fun h => of_decide_eq_true h) (fun h => decide_eq_true h)

theorem live_before_deadline (now d : Nat) (h : now < d) : expired now d = false :=
  decide_eq_false (fun hh => by omega)

/-- Checked maxima. -/
def MAXV : Nat := 18446744073709551615

def satAdd (a b : Nat) : Nat := min (a + b) MAXV

theorem satAdd_le (a b : Nat) : satAdd a b ≤ MAXV := by
  unfold satAdd
  omega

theorem satAdd_exact (a b : Nat) (h : a + b ≤ MAXV) : satAdd a b = a + b := by
  unfold satAdd
  omega

theorem satAdd_saturates (a b : Nat) (h : MAXV < a + b) : satAdd a b = MAXV := by
  unfold satAdd
  omega

def clamp (s : Int) : Int := max 1 (min s 600)

theorem clamp_bounds (s : Int) : 1 ≤ clamp s ∧ clamp s ≤ 600 := by
  unfold clamp
  omega

theorem clamp_id (s : Int) (h1 : 1 ≤ s) (h2 : s ≤ 600) : clamp s = s := by
  unfold clamp
  omega

end ServingAdmission
