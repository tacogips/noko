-- The start, settlement, cancellation, abort and recovery relations of
-- `noko task run`. They cover guards, version and fence only, not SQLite
-- atomicity or evidence reads.
namespace TaskRun

-- The largest counter that fits the signed database columns.
def maxCounter : Nat := 9223372036854775807

inductive Phase where
  | idle
  | running
  | settled
  | needsDecision
  | cancelled
deriving DecidableEq

structure State where
  phase : Phase
  version : Nat
  expected : Nat
  fence : Nat
  preflighted : Bool
  blocked : Bool
  leaseHeld : Bool
  finished : Bool
  cancelPending : Bool
  -- an external reconcile fenced the owner and left the task running
  orphaned : Bool
  prior : Bool
  scheduled : Bool
  -- the prior attempt is latest, reconciled, superseded at this fence, has
  -- generation room and was authorized by a human full rerun
  priorClean : Bool
deriving DecidableEq

structure MayStart (s : State) : Prop where
  waiting : s.phase = .idle
  preflighted : s.preflighted = true
  version : s.version = s.expected
  unblocked : s.blocked = false
  uncancelled : s.cancelPending = false
  history : s.prior = true → s.scheduled = true ∧ s.priorClean = true
  room : s.version + 2 ≤ maxCounter
  fenceRoom : s.fence + 2 ≤ maxCounter

instance (s : State) : Decidable (MayStart s) :=
  decidable_of_iff
    (s.phase = .idle ∧ s.preflighted = true ∧ s.version = s.expected ∧ s.blocked = false ∧
      s.cancelPending = false ∧ (s.prior = true → s.scheduled = true ∧ s.priorClean = true) ∧
      s.version + 2 ≤ maxCounter ∧ s.fence + 2 ≤ maxCounter)
    ⟨fun ⟨a, b, c, d, e, f, g, h⟩ => ⟨a, b, c, d, e, f, g, h⟩,
     fun x => ⟨x.waiting, x.preflighted, x.version, x.unblocked, x.uncancelled, x.history, x.room,
       x.fenceRoom⟩⟩

structure MaySettle (s : State) : Prop where
  running : s.phase = .running
  lease : s.leaseHeld = true
  finished : s.finished = true
  uncancelled : s.cancelPending = false

instance (s : State) : Decidable (MaySettle s) :=
  decidable_of_iff
    (s.phase = .running ∧ s.leaseHeld = true ∧ s.finished = true ∧ s.cancelPending = false)
    ⟨fun ⟨a, b, c, d⟩ => ⟨a, b, c, d⟩,
     fun h => ⟨h.running, h.lease, h.finished, h.uncancelled⟩⟩

structure MayCancel (s : State) : Prop where
  running : s.phase = .running
  lease : s.leaseHeld = true
  asked : s.cancelPending = true

instance (s : State) : Decidable (MayCancel s) :=
  decidable_of_iff (s.phase = .running ∧ s.leaseHeld = true ∧ s.cancelPending = true)
    ⟨fun ⟨a, b, c⟩ => ⟨a, b, c⟩, fun h => ⟨h.running, h.lease, h.asked⟩⟩

structure MayAbort (s : State) : Prop where
  running : s.phase = .running
  lease : s.leaseHeld = true
  uncancelled : s.cancelPending = false

instance (s : State) : Decidable (MayAbort s) :=
  decidable_of_iff (s.phase = .running ∧ s.leaseHeld = true ∧ s.cancelPending = false)
    ⟨fun ⟨a, b, c⟩ => ⟨a, b, c⟩, fun h => ⟨h.running, h.lease, h.uncancelled⟩⟩

structure MayRecover (s : State) : Prop where
  running : s.phase = .running
  unleased : s.leaseHeld = false
  fenced : s.orphaned = true
  uncancelled : s.cancelPending = false

instance (s : State) : Decidable (MayRecover s) :=
  decidable_of_iff
    (s.phase = .running ∧ s.leaseHeld = false ∧ s.orphaned = true ∧ s.cancelPending = false)
    ⟨fun ⟨a, b, c, d⟩ => ⟨a, b, c, d⟩,
     fun h => ⟨h.running, h.unleased, h.fenced, h.uncancelled⟩⟩

def started (s : State) : State :=
  { s with phase := .running, version := s.version + 1, fence := s.fence + 1, leaseHeld := true }

def closed (s : State) : State :=
  { s with phase := .settled, version := s.version + 1, fence := s.fence + 1, leaseHeld := false }

def cancelled (s : State) : State :=
  { s with
    phase := .cancelled, cancelPending := false, version := s.version + 1, fence := s.fence + 1,
    leaseHeld := false }

def aborted (s : State) : State :=
  { s with
    phase := .needsDecision, version := s.version + 1, fence := s.fence + 1, leaseHeld := false }

def recovered (s : State) : State := { s with phase := .needsDecision, orphaned := false }

def startRun (s : State) : State := if MayStart s then started s else s

def settleRun (s : State) : State := if MaySettle s then closed s else s

def cancelRun (s : State) : State := if MayCancel s then cancelled s else s

def abortRun (s : State) : State := if MayAbort s then aborted s else s

def recoverRun (s : State) : State := if MayRecover s then recovered s else s

theorem start_iff (s : State) : startRun s ≠ s ↔ MayStart s := by
  unfold startRun
  constructor
  · intro changed
    split at changed
    next h => exact h
    next => exact absurd rfl changed
  · intro h same
    simp only [h, ite_true] at same
    have phase := congrArg State.phase same
    simp only [started] at phase
    rw [h.waiting] at phase
    cases phase

theorem no_premature_settlement (s : State) : settleRun s ≠ s ↔ MaySettle s := by
  unfold settleRun
  constructor
  · intro changed
    split at changed
    next h => exact h
    next => exact absurd rfl changed
  · intro h same
    simp only [h, ite_true] at same
    have phase := congrArg State.phase same
    simp only [closed] at phase
    rw [h.running] at phase
    cases phase

theorem start_advances_once {s : State} (h : MayStart s) :
    (startRun s).phase = .running ∧ (startRun s).version = s.version + 1 ∧
      (startRun s).fence = s.fence + 1 := by
  unfold startRun
  simp only [h, ite_true]
  exact ⟨rfl, rfl, rfl⟩

theorem second_start_refused {s : State} (h : MayStart s) : startRun (startRun s) = startRun s := by
  have running := (start_advances_once h).1
  have gone : ¬ MayStart (startRun s) := by
    intro again
    have waiting := again.waiting
    rw [running] at waiting
    cases waiting
  generalize startRun s = n at gone ⊢
  unfold startRun
  split
  next again => exact absurd again gone
  next => rfl

theorem no_second_settlement {s : State} (h : MaySettle s) :
    settleRun (settleRun s) = settleRun s := by
  have ended : (settleRun s).phase = .settled := by
    simp only [settleRun, h, ite_true, closed]
  have gone : ¬ MaySettle (settleRun s) := by
    intro again
    have running := again.running
    rw [ended] at running
    cases running
  generalize settleRun s = n at gone ⊢
  unfold settleRun
  split
  next again => exact absurd again gone
  next => rfl

theorem cancel_closes {s : State} (h : MayCancel s) :
    (cancelRun s).phase = .cancelled ∧ (cancelRun s).leaseHeld = false ∧
      (cancelRun s).cancelPending = false := by
  unfold cancelRun
  simp only [h, ite_true]
  exact ⟨rfl, rfl, rfl⟩

theorem abort_leaves_a_decision {s : State} (h : MayAbort s) :
    (abortRun s).phase = .needsDecision ∧ (abortRun s).leaseHeld = false := by
  unfold abortRun
  simp only [h, ite_true]
  exact ⟨rfl, rfl⟩

theorem recovery_leaves_a_decision {s : State} (h : MayRecover s) :
    (recoverRun s).phase = .needsDecision ∧ (recoverRun s).version = s.version ∧
      (recoverRun s).fence = s.fence := by
  unfold recoverRun
  simp only [h, ite_true]
  exact ⟨rfl, rfl, rfl⟩

-- Whatever the cancellation flag says, the owner of a running task can close it.
theorem owner_is_never_stuck {s : State} (running : s.phase = .running)
    (lease : s.leaseHeld = true) : MayCancel s ∨ MayAbort s := by
  cases asked : s.cancelPending
  · exact Or.inr ⟨running, lease, asked⟩
  · exact Or.inl ⟨running, lease, asked⟩

structure Registration where
  localSource : Bool
  pinned : Bool
  validConfig : Bool
  calleeValid : Bool

def Registration.valid (r : Registration) : Bool :=
  r.localSource && r.pinned && r.validConfig && r.calleeValid

def preflight (graph : List Registration) : Bool := graph.all Registration.valid

theorem bad_registration_prevents_start (s : State) (graph : List Registration)
    {r : Registration} (member : r ∈ graph) (bad : r.valid = false) :
    startRun { s with preflighted := preflight graph } = { s with preflighted := preflight graph } := by
  have invalid : preflight graph ≠ true := by
    intro ok
    have every := List.all_eq_true.mp ok
    have valid := every r member
    simp [bad] at valid
  have denied : ¬ MayStart { s with preflighted := preflight graph } :=
    fun h => invalid h.preflighted
  simp [startRun, denied]

structure Publication where
  fenceMatches : Bool
  digestMatches : Bool
  unexpired : Bool
  interrupted : Bool
  resultValid : Bool
  recordAccepted : Bool

def MayPublish (s : State) (p : Publication) : Prop :=
  s.phase = .running ∧ s.leaseHeld = true ∧ p.fenceMatches = true ∧
    p.digestMatches = true ∧ p.unexpired = true ∧ s.cancelPending = false ∧
    p.interrupted = false ∧ p.resultValid = true ∧ p.recordAccepted = true

instance (s : State) (p : Publication) : Decidable (MayPublish s p) := by
  unfold MayPublish
  infer_instance

def accepted (s : State) (p : Publication) (staged : Option α) : Option α :=
  if MayPublish s p then staged else none

def publish (s : State) (p : Publication) (previous : α) (staged : Option α) : State × α :=
  (s, (accepted s p staged).getD previous)

theorem accepted_iff (s : State) (p : Publication) (staged : Option α) (value : α) :
    accepted s p staged = some value ↔ MayPublish s p ∧ staged = some value := by
  by_cases h : MayPublish s p <;> simp [accepted, h]

theorem denied_preserves_bindings (s : State) (p : Publication) (previous : α) (staged : Option α)
    (denied : ¬ MayPublish s p ∨ staged = none) :
    (publish s p previous staged).2 = previous := by
  rcases denied with denied | absent
  · simp [publish, accepted, denied]
  · simp [publish, accepted, absent]

theorem publication_preserves_counters (s : State) (p : Publication) (previous : α) (staged : Option α) :
    (publish s p previous staged).1.version = s.version ∧
    (publish s p previous staged).1.fence = s.fence := ⟨rfl, rfl⟩

theorem publication_allows_at_most_one_settlement (s : State) (p : Publication)
    (previous : α) (staged : Option α) (ready : MaySettle s) :
    settleRun (settleRun (publish s p previous staged).1) =
      settleRun (publish s p previous staged).1 := no_second_settlement ready

end TaskRun

namespace WorkCustody

inductive Phase where
  | free | preparing | queued | executing | unresolved
  deriving DecidableEq

structure Slot where
  ticket : Nat
  phase : Phase
  deriving DecidableEq

structure Host where
  first : Slot
  second : Slot
  last : Nat
  closing : Bool

inductive Index where | first | second

def read (h : Host) : Index → Slot
  | .first => h.first
  | .second => h.second

def put (h : Host) (i : Index) (slot : Slot) : Host :=
  match i with
  | .first => { h with first := slot }
  | .second => { h with second := slot }

def empty : Slot := ⟨0, .free⟩
def init : Host := ⟨empty, empty, 0, false⟩

def occupied (h : Host) : Nat :=
  (if h.first.phase = .free then 0 else 1) + (if h.second.phase = .free then 0 else 1)

def boundedTickets (h : Host) : Prop :=
  h.first.ticket ≤ h.last ∧ h.second.ticket ≤ h.last ∧
    (h.first.ticket = 0 ∨ h.second.ticket = 0 ∨ h.first.ticket ≠ h.second.ticket)

inductive Op where | reserve | commit | deliver | rollback | unknown | settle | close

-- Scheduler order and authenticated durable observations are adapter premises.
-- The relation only admits a confirmed commit and a confirmed delivery, and
-- unknown dispositions have no transition to an empty slot.
inductive Step : Host → Op → Host → Prop where
  | reserve {h i} : h.closing = false → (read h i).phase = .free →
      Step h .reserve (put { h with last := h.last + 1 } i ⟨h.last + 1, .preparing⟩)
  | commit {h i t} : h.closing = false → read h i = ⟨t, .preparing⟩ → t > 0 →
      Step h .commit (put h i ⟨t, .queued⟩)
  | deliver {h i t} : read h i = ⟨t, .queued⟩ → t > 0 →
      Step h .deliver (put h i ⟨t, .executing⟩)
  | rollback {h i t} : read h i = ⟨t, .preparing⟩ →
      Step h .rollback (put h i empty)
  | unknown {h i t p} : read h i = ⟨t, p⟩ → (p = .preparing ∨ p = .executing) →
      Step h .unknown (put h i ⟨t, .unresolved⟩)
  | settle {h i t} : read h i = ⟨t, .executing⟩ →
      Step h .settle (put h i empty)
  | close {h} : Step h .close { h with closing := true }

inductive Reachable : Host → Prop where
  | init : Reachable init
  | step : Reachable h → Step h op next → Reachable next

theorem capacity (h : Host) : occupied h ≤ 2 := by
  unfold occupied
  split <;> split <;> decide

theorem tickets_preserved {h next : Host} {op : Op} (bounded : boundedTickets h)
    (step : Step h op next) : boundedTickets next := by
  cases step with
  | reserve notClosed vacant =>
    rename_i i
    cases i <;> simp [boundedTickets, read, put] at * <;> omega
  | commit openHost ticket positive =>
    rename_i i t
    all_goals
      have eq := congrArg Slot.ticket ticket
      cases i <;> simp [boundedTickets, read, put] at bounded eq ⊢ <;> omega
  | deliver ticket positive =>
    rename_i i t
    all_goals
      have eq := congrArg Slot.ticket ticket
      cases i <;> simp [boundedTickets, read, put] at bounded eq ⊢ <;> omega
  | rollback ticket =>
    rename_i i t
    cases i <;> simp [boundedTickets, put, empty] at * <;> omega
  | unknown ticket source =>
    rename_i i t p
    all_goals
      have eq := congrArg Slot.ticket ticket
      cases i <;> simp [boundedTickets, read, put] at bounded eq ⊢ <;> omega
  | settle ticket =>
    rename_i i t
    cases i <;> simp [boundedTickets, put, empty] at * <;> omega
  | close => exact bounded

theorem reachable_tickets {h : Host} (r : Reachable h) : boundedTickets h := by
  induction r with
  | init => simp [boundedTickets, init, empty]
  | step _ effect ih => exact tickets_preserved ih effect

@[simp] theorem put_last (h : Host) (i : Index) (s : Slot) :
    (put h i s).last = h.last := by cases i <;> rfl

@[simp] theorem put_closing (h : Host) (i : Index) (s : Slot) :
    (put h i s).closing = h.closing := by cases i <;> rfl

def ticketCost : Op → Nat
  | .reserve => 1
  | _ => 0

theorem ticket_clock {h next : Host} {op : Op} (effect : Step h op next) :
    next.last = h.last + ticketCost op := by
  cases effect <;> simp [ticketCost]

theorem close_monotone {h next : Host} {op : Op} (effect : Step h op next)
    (closed : h.closing = true) : next.closing = true := by
  cases effect <;> simp [closed]

theorem closed_refuses_commit {h next : Host} (closed : h.closing = true) :
    ¬ Step h .commit next := by
  intro effect
  cases effect with
  | commit openHost _ _ => simp [closed] at openHost

theorem delivered_requires_queued {h next : Host} (effect : Step h .deliver next) :
    ∃ i t, read h i = ⟨t, .queued⟩ ∧ t > 0 := by
  cases effect with
  | deliver observed positive => exact ⟨_, _, observed, positive⟩

theorem queued_after_put {h : Host} {i j : Index} {t : Nat} {slot : Slot}
    (other : slot.phase ≠ .queued)
    (after : read (put h j slot) i = ⟨t, .queued⟩) :
    read h i = ⟨t, .queued⟩ := by
  cases i <;> cases j <;> simp [read, put] at after ⊢
  all_goals first | exact after | exact False.elim (other (congrArg Slot.phase after))

theorem queued_is_only_created_by_commit {h next : Host} {op : Op} {i : Index} {t : Nat}
    (effect : Step h op next) (after : read next i = ⟨t, .queued⟩)
    (before : read h i ≠ ⟨t, .queued⟩) : op = .commit := by
  cases effect
  case reserve =>
    have unchanged := queued_after_put (by intro eq; cases eq) after
    cases i <;> exact False.elim (before unchanged)
  case commit => rfl
  case deliver => exact False.elim (before (queued_after_put (by intro eq; cases eq) after))
  case rollback => exact False.elim (before (queued_after_put (by intro eq; cases eq) after))
  case unknown => exact False.elim (before (queued_after_put (by intro eq; cases eq) after))
  case settle => exact False.elim (before (queued_after_put (by intro eq; cases eq) after))
  case close => cases i <;> exact False.elim (before after)

theorem unknown_retains_identity {h next : Host} (effect : Step h .unknown next) :
    ∃ i t, read next i = ⟨t, .unresolved⟩ ∧ (read h i).ticket = t := by
  cases effect with
  | unknown observed source =>
    rename_i i t phase
    refine ⟨i, t, ?_, ?_⟩
    · cases i <;> rfl
    · simp [observed]

def OrphanAllowed (expiry binding root suspended uncertain outcome stopped foreground absent inProcess hasPrefix : Bool) : Prop :=
  expiry = true ∧ binding = true ∧ root = true ∧ suspended = false ∧ uncertain = false ∧ outcome = false ∧
    (stopped = true ∨ (foreground = true ∧ absent = true ∧ inProcess = true ∧ hasPrefix = true))

theorem orphan_has_positive_evidence
    (allowed : OrphanAllowed expiry binding root suspended uncertain outcome stopped foreground absent inProcess hasPrefix) :
    expiry = true ∧ (stopped = true ∨ (foreground = true ∧ absent = true ∧ inProcess = true ∧ hasPrefix = true)) :=
  ⟨allowed.1, allowed.2.2.2.2.2.2⟩

end WorkCustody

namespace WorkSuccessor

structure Grant where
  source : Nat
  destination : Nat
  nonce : Nat
  ticket : Nat
  fence : Nat
  suffix : List Nat
deriving DecidableEq

inductive Phase where
  | idle | approved | queued | delivered | uncertain | settled
deriving DecidableEq

structure Custody where
  phase : Phase := .idle
  grant : Option Grant := none
  sources : List Nat := []
  nonces : List Nat := []
  entries : List Nat := []
  accepted : Nat := 0
  receipts : List Nat := []
  claim : Bool := false

inductive Event where
  | approve (ownerDecision : Bool) (g : Grant)
  | spend (g : Grant)
  | deliver (g : Grant)
  | enter (g : Grant) (step : Nat) (liveOwner : Bool)
  | save (g : Grant) (ordinal : Nat) (liveOwner : Bool)
  | publish (g : Grant) (liveOwner : Bool)
  | answer | start | observe | refuse | reopen | unknown

-- Assumptions at the boundary are an independently installed issuer, complete
-- proposal and ownership equality, trustworthy time and OS identity, integrity
-- of signatures and commitments, and serialized durable transactions on the
-- same store. In this relation the booleans represent these external facts.
inductive Step : Custody → Event → Custody → Prop where
  | approve (phase : h.phase = .idle) (source : g.source ∉ h.sources)
      (nonce : g.nonce ∉ h.nonces) :
      Step h (.approve true g) {h with phase := .approved, grant := some g}
  | spend (phase : h.phase = .approved) (grant : h.grant = some g)
      (source : g.source ∉ h.sources) (nonce : g.nonce ∉ h.nonces) :
      Step h (.spend g) {h with phase := .queued, claim := true, sources := g.source :: h.sources, nonces := g.nonce :: h.nonces}
  | deliver (phase : h.phase = .queued) (grant : h.grant = some g) :
      Step h (.deliver g) {h with phase := .delivered}
  | enter (phase : h.phase = .delivered) (grant : h.grant = some g)
      (next : g.suffix[h.entries.length]? = some step) :
      Step h (.enter g step true) {h with entries := h.entries ++ [step]}
  | save (phase : h.phase = .delivered) (grant : h.grant = some g)
      (next : ordinal = h.accepted) (entered : ordinal < h.entries.length) :
      Step h (.save g ordinal true) {h with accepted := h.accepted + 1}
  | publish (phase : h.phase = .delivered) (grant : h.grant = some g)
      (complete : h.accepted = g.suffix.length) (fresh : g.destination ∉ h.receipts) :
      Step h (.publish g true) {h with phase := .settled, grant := none, claim := false, receipts := g.destination :: h.receipts}
  | answer : Step h .answer h
  | start : Step h .start h
  | observe : Step h .observe h
  | refuse : Step h .refuse h
  | reopenIdle (untransferred : h.claim = false) :
      Step h .reopen {h with phase := if h.phase = .settled then .settled else .idle, grant := none}
  | reopenHeld (transferred : h.claim = true) :
      Step h .reopen {h with phase := .uncertain, grant := none}
  | unknown (transferred : h.claim = true) :
      Step h .unknown {h with phase := .uncertain, grant := none}

inductive History : Custody → List Event → Custody → Prop where
  | nil : History h [] h
  | cons : Step h e m → History m es n → History h (e :: es) n

def Unique (h : Custody) : Prop :=
  h.sources.Nodup ∧ h.nonces.Nodup ∧ h.receipts.Nodup

theorem step_unique (transition : Step h e n) (before : Unique h) : Unique n := by
  cases transition
  case spend phase grant source nonce =>
    exact ⟨List.nodup_cons.mpr ⟨source, before.1⟩,
      List.nodup_cons.mpr ⟨nonce, before.2.1⟩, before.2.2⟩
  case publish phase grant complete fresh =>
    exact ⟨before.1, before.2.1, List.nodup_cons.mpr ⟨fresh, before.2.2⟩⟩
  all_goals exact before

theorem history_unique (history : History h es n) (before : Unique h) : Unique n := by
  induction history with
  | nil => exact before
  | cons transition _ ih => exact ih (step_unique transition before)

theorem empty_history_unique (history : History {} es n) : Unique n :=
  history_unique history (by simp [Unique])

theorem source_persists (transition : Step h e n) (spent : source ∈ h.sources) : source ∈ n.sources := by
  cases transition <;> first | exact spent | exact List.mem_cons_of_mem _ spent

theorem history_source_persists (history : History h es n) (spent : source ∈ h.sources) : source ∈ n.sources := by
  induction history with
  | nil => exact spent
  | cons transition _ ih => exact ih (source_persists transition spent)

theorem second_spend_refused (history : History h es n) (spent : g.source ∈ h.sources) :
    ¬ Step n (.spend g) after := by
  intro transition
  cases transition with
  | spend _ _ fresh _ => exact fresh (history_source_persists history spent)

theorem approval_is_independent (transition : Step h (.approve decision g) n) :
    decision = true ∧ n.grant = some g := by cases transition; exact ⟨rfl, rfl⟩

theorem delivery_requires_commit (transition : Step h (.deliver g) n) :
    h.phase = .queued ∧ h.grant = some g ∧ n.phase = .delivered := by
  cases transition with
  | deliver queued grant => exact ⟨queued, grant, rfl⟩

theorem answer_and_start_preserve_authority (transition : Step h e n) (op : e = .answer ∨ e = .start) :
    n.grant = h.grant ∧ n.sources = h.sources ∧ n.claim = h.claim := by
  rcases op with rfl | rfl <;> cases transition <;> exact ⟨rfl, rfl, rfl⟩

theorem entry_requires_delivery (transition : Step h (.enter g step live) n) :
    live = true ∧ h.phase = .delivered ∧ h.grant = some g ∧
    g.suffix[h.entries.length]? = some step ∧ n.entries = h.entries ++ [step] := by
  cases transition with
  | enter delivered grant next => exact ⟨rfl, delivered, grant, next, rfl⟩

theorem save_is_fenced (transition : Step h (.save g ordinal live) n) :
    live = true ∧ h.grant = some g ∧ ordinal = h.accepted ∧ n.accepted = ordinal + 1 := by
  cases transition with
  | save _ grant index _ => exact ⟨rfl, grant, index, by rw [index]⟩

theorem publication_is_fenced (transition : Step h (.publish g live) n) :
    live = true ∧ h.grant = some g ∧ g.destination ∉ h.receipts ∧ n.claim = false := by
  cases transition with
  | publish _ grant _ fresh => exact ⟨rfl, grant, fresh, rfl⟩

theorem reopen_preserves_spends (transition : Step h .reopen n) :
    n.grant = none ∧ n.sources = h.sources ∧ n.nonces = h.nonces ∧
    n.receipts = h.receipts ∧ n.claim = h.claim := by cases transition <;> exact ⟨rfl, rfl, rfl, rfl, rfl⟩

theorem unknown_keeps_claim (transition : Step h .unknown n) :
    n.grant = none ∧ n.phase = .uncertain ∧ n.claim = true ∧ n.sources = h.sources := by
  cases transition with
  | unknown held => exact ⟨rfl, rfl, held, rfl⟩

theorem observation_is_inert (transition : Step h .observe n) : n = h := by cases transition; rfl

end WorkSuccessor
